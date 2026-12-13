import json
import tempfile
import threading
import unittest
from pathlib import Path
from unittest.mock import patch
from urllib.error import HTTPError
from urllib.request import Request, urlopen

from PIL import Image

import main
from image_store import ImageStore
from settings import load_config
from signal_bus import SignalBus
from triggers.http_trigger import HttpTrigger
from triggers.serial_trigger import SerialDecoder


class PoolTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.first = self.root / 'A'
        self.second = self.root / '图库 B'
        self.first.mkdir()
        self.second.mkdir()
        for i in range(5):
            Image.new('RGB', (16, 16), 'red').save(self.first / f'{i}.png')
        for sub in ['子2', '子10']:
            (self.second / sub).mkdir()
            Image.new('RGB', (16, 16), 'blue').save(self.second / sub / 'same.png')

    def bus(self, **options):
        bus = SignalBus(ImageStore(self.first, 16, 16, 'letterbox', **options), 30)
        bus.dispatch('reload')
        return bus

    def test_shuffle_full_rounds_no_boundary_repeat(self):
        bus = self.bus(switch_mode='random', shuffle_no_repeat=True)
        previous = bus.dispatch('status')['index']
        for _ in range(10):
            seen = []
            for action in ['next', 'random', 'next', 'random', 'next']:
                index = bus.dispatch(action)['index']
                self.assertNotEqual(index, previous)
                previous = index
                seen.append(index)
                bus.dispatch('reload')  # Identical pool must keep the round.
            self.assertEqual(set(seen), set(range(5)))

    def test_with_replacement_and_sequential_controls(self):
        for mode in ('sequential', 'random'):
            bus = self.bus(switch_mode=mode, shuffle_no_repeat=False)
            for _ in range(20):
                state = bus.dispatch('status')
                nxt = bus.dispatch('next' if mode == 'random' else 'random')
                self.assertNotEqual(state['index'], nxt['index'])
                self.assertEqual(nxt['switch_mode'], mode)
            bus.dispatch('set', index=2)
            self.assertEqual(bus.dispatch('prev')['index'], 1)
            if mode == 'sequential':
                self.assertEqual(bus.dispatch('next')['index'], 2)

    def test_empty_single_and_flat_folder(self):
        bus = self.bus(switch_mode='random')
        self.assertEqual(bus.dispatch('folder', path=str(self.second))['count'], 0)
        self.assertIsNone(bus.dispatch('random')['index'])
        Image.new('RGB', (16, 16)).save(self.second / 'top.png')
        self.assertEqual(bus.dispatch('reload')['count'], 1)
        self.assertEqual(bus.dispatch('next')['name'], 'top.png')

    def test_http_folder_and_random(self):
        bus = self.bus(recursive=True)
        server = HttpTrigger(bus, 0)
        server.start()
        self.addCleanup(server.close)
        def request(action, method='GET', **args):
            data = json.dumps(args).encode() if args else None
            req = Request(f'http://127.0.0.1:{server.port}/{action}', method=method, data=data)
            with urlopen(req, timeout=3) as resp:
                return json.load(resp)
        state = request('folder', 'POST', path=str(self.second))
        self.assertEqual((state['folder'], state['count'], state['name']),
                         (str(self.second), 2, '子2/same.png'))
        self.assertEqual(request('random')['name'], '子10/same.png')
        self.assertEqual(request('random', 'POST')['name'], '子2/same.png')
        self.assertEqual(request('set', 'POST', name='子10/same.png')['index'], 1)
        for path in ('', str(self.root / 'missing'), str(self.first / '0.png')):
            with self.assertRaises(HTTPError) as failure:
                request('folder', 'POST', path=path)
            self.assertEqual(failure.exception.code, 400)
        self.assertEqual(request('status')['folder'], str(self.second))

    def test_folder_publication_during_decode(self):
        bus = self.bus(recursive=True)
        entered, release = threading.Event(), threading.Event()
        decode = bus.store._decode
        def paused(path, zoom_percent):
            entered.set()
            if not release.wait(4):
                raise AssertionError('decode timed out')
            return decode(path, zoom_percent)
        with patch.object(bus.store, '_decode', paused):
            changes = []
            t = threading.Thread(target=lambda: changes.append(bus.dispatch('folder', path=str(self.second))))
            t.start()
            try:
                self.assertTrue(entered.wait(2))
                self.assertEqual(bus.dispatch('next')['folder'], str(self.first))
                self.assertEqual(tuple(bus.store.frame()[0, 0]), (255, 0, 0))
            finally:
                release.set()
                t.join(5)
        self.assertEqual(changes[0]['folder'], str(self.second))
        self.assertEqual(tuple(bus.store.frame()[0, 0]), (0, 0, 255))

    def test_startup_priority_cancel_and_legacy_config(self):
        cfg = json.loads((Path(__file__).resolve().parents[1] / 'config.json').read_text())
        cfg['photos'] = dict(directory='A', fit='cover')
        cfg['serial']['text_commands'] = {'NEXT': 'next'}
        path = self.root / 'config.json'
        path.write_text(json.dumps(cfg))
        loaded = load_config(path)
        photos = loaded['photos']
        self.assertEqual(photos['switch_mode'], 'sequential')
        self.assertFalse(photos['recursive'])
        self.assertFalse(photos['ask_folder_on_start'])
        self.assertEqual(list(SerialDecoder(loaded['serial']).feed(b'RANDOM\n', 0)), ['random'])
        with patch.object(main, 'pick_folder', return_value=self.second) as picker:
            self.assertEqual(main.startup_folder(photos, None), self.first)
            photos['ask_folder_on_start'] = True
            self.assertEqual(main.startup_folder(photos, self.first), self.first)
            picker.assert_not_called()
            self.assertEqual(main.startup_folder(photos, None), self.second)
            photos.update(ask_folder_on_start=False, directory=self.root / 'missing')
            self.assertEqual(main.startup_folder(photos, None), self.second)
            picker.return_value = None
            self.assertIsNone(main.startup_folder(photos, None))
