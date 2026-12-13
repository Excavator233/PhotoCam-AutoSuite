import json
import socket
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
from test_streaming import RecordingCamera
from triggers.http_trigger import HttpTrigger
from triggers.udp_trigger import UdpTrigger


ROOT = Path(__file__).resolve().parents[1]


class EnhancementTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)

    @staticmethod
    def request(port, action, method='GET', **headers):
        req = Request(f'http://127.0.0.1:{port}/{action}', method=method, headers=headers)
        with urlopen(req, timeout=3) as response:
            return json.load(response)

    def test_local_shutdown_only(self):
        stop = threading.Event()
        bus = SignalBus(ImageStore(self.root, 32, 24, 'cover'), 30, stop)
        http = HttpTrigger(bus, 0)
        http.start()
        self.addCleanup(http.close)
        for method, headers, status in [('GET', {}, 405), ('POST', {'Sec-Fetch-Site': 'cross-site'}, 403),
                                        ('POST', {'Origin': 'https://invalid.example'}, 403),
                                        ('POST', {'Host': 'invalid.example'}, 403)]:
            with self.assertRaises(HTTPError) as error:
                self.request(http.port, 'shutdown', method, **headers)
            self.assertEqual(error.exception.code, status)
            self.assertFalse(stop.is_set())
        with self.assertRaises(ValueError):
            bus.dispatch('shutdown', index=1)
        self.assertFalse(stop.is_set())
        self.assertTrue(self.request(http.port, 'shutdown', 'POST')['stopping'])
        self.assertTrue(stop.is_set())

    def test_udp_cannot_shutdown(self):
        stop = threading.Event()
        bus = SignalBus(ImageStore(self.root, 32, 24, 'cover'), 30, stop)
        udp = UdpTrigger(bus, 0)
        udp.start()
        self.addCleanup(udp.close)
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as client:
            client.settimeout(2)
            for data in (b'shutdown', b'{"action":"shutdown"}'):
                client.sendto(data, ('127.0.0.1', udp.port))
                self.assertFalse(json.loads(client.recv(4096))['ok'])
                self.assertFalse(stop.is_set())

    def test_cache_config(self):
        cfg = json.loads((ROOT / 'config.json').read_text(encoding='utf-8-sig'))
        cfg['photos'].pop('cache_size', None)
        path = self.root / 'test.json'
        path.write_text(json.dumps(cfg))
        self.assertEqual(load_config(path)['photos']['cache_size'], 16)
        for size in (True, 1, 513, 2.5):
            cfg['photos']['cache_size'] = size
            path.write_text(json.dumps(cfg))
            with self.assertRaises(ValueError):
                load_config(path)

    def test_bounded_frames_and_stable_zoom(self):
        for i in range(12):
            Image.new('RGB', (40, 30), (i, 21, 74)).save(self.root / f'{i}.png')
        (self.root / 'bad.png').write_bytes(b'broken')
        store = ImageStore(self.root, 32, 24, 'cover', cache_size=4)
        self.addCleanup(store.close)
        with self.assertLogs(level='WARNING'):
            self.assertEqual(store.reload()['count'], 12)
        zooms = store._zoom_by_name.copy()
        for i in range(12):
            for action in ('next', 'prev', 'random', 'set'):
                state = store.select(action, index=i if action == 'set' else None)
                name, frame = store.current()
                self.assertEqual(state['name'], name)
                self.assertEqual(tuple(frame[12, 16]), (state['index'], 21, 74))
                self.assertEqual(state['zoom_percent'], zooms[name][1])
                with store._lock:
                    self.assertLessEqual(len(store._frame_cache), 4)
                    self.assertIn(name, store._frame_cache)
        with self.assertLogs(level='WARNING'):
            self.assertEqual(store.reload()['index'], 11)
        self.assertEqual(store._zoom_by_name, zooms)

    def test_status_during_cache_miss_and_folder_change(self):
        for i in range(8):
            Image.new('RGB', (32, 24), 'red').save(self.root / f'{i}.png')
        second = self.root / 'other'
        second.mkdir()
        Image.new('RGB', (32, 24), 'blue').save(second / '4.png')
        store = ImageStore(self.root, 32, 24, 'cover', cache_size=2)
        self.addCleanup(store.close)
        store.reload()
        started, release = threading.Event(), threading.Event()
        original = store._decode

        def delayed(path, zoom):
            if path == self.root / '4.png':
                started.set()
                self.assertTrue(release.wait(5))
            return original(path, zoom)

        with patch.object(store, '_decode', delayed):
            result = []
            thread = threading.Thread(target=lambda: result.append(store.select('set', index=4)))
            thread.start()
            try:
                self.assertTrue(started.wait(2))
                self.assertEqual(store.select('status')['index'], 0)
                self.assertEqual(store.current()[0], '0.png')
                self.assertEqual(store.reload(second)['count'], 1)
            finally:
                release.set()
                thread.join(4)
            self.assertEqual(result[0]['folder'], str(second))
            self.assertEqual(tuple(store.frame()[12, 16]), (0, 0, 255))

    def test_status_available_before_first_decode_and_graceful_exit(self):
        cfg = load_config(ROOT / 'config.json')
        cfg['photos']['directory'] = self.root
        cfg['camera'].update(width=32, height=24)
        cfg['http'].update(enabled=True, port=0)
        cfg['udp']['enabled'] = cfg['serial']['enabled'] = False
        Image.new('RGB', (32, 24), 'red').save(self.root / 'first.png')
        camera, stop = RecordingCamera(), threading.Event()
        started, release = threading.Event(), threading.Event()
        decode = ImageStore._decode
        listeners = []

        def listener(bus, port):
            listeners.append(HttpTrigger(bus, port))
            return listeners[-1]

        def slow(store, path, zoom):
            started.set()
            if not release.wait(8):
                raise RuntimeError('decoder not released')
            return decode(store, path, zoom)

        with patch.object(main, 'PyVirtualCamBackend', return_value=camera), \
                patch.object(main, 'HttpTrigger', listener), patch.object(ImageStore, '_decode', slow):
            service = threading.Thread(target=main.serve, args=(cfg, stop), daemon=True)
            service.start()
            try:
                self.assertTrue(started.wait(4))
                port = listeners[0].port
                self.assertGreater(port, 0)
                status = self.request(port, 'status')
                self.assertTrue(status['ok'] and status['loading'])
                release.set()
                self.assertTrue(camera.expect((255, 0, 0)))
                status = self.request(port, 'status')
                self.assertFalse(status['loading'])
                self.assertTrue(status['running'])
                self.assertEqual(status['last_sent_name'], 'first.png')
                self.assertTrue(self.request(port, 'shutdown', 'POST')['stopping'])
                service.join(4)
                self.assertFalse(service.is_alive())
                self.assertTrue(camera.closed)
            finally:
                release.set()
                stop.set()
                service.join(4)
