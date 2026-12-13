import json
import socket
import tempfile
import unittest
import urllib.error
import urllib.request
from pathlib import Path
from PIL import Image

from image_store import ImageStore
from signal_bus import SignalBus


class InputTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name)
        for name in ['01.png', '蓝.png']:
            Image.new('RGB', (8, 8)).save(root / name)
        self.bus = SignalBus(ImageStore(root, 32, 32, 'cover'), 30)
        self.bus.dispatch('reload')

    def test_http(self):
        from triggers.http_trigger import HttpTrigger
        http = HttpTrigger(self.bus, 0)
        http.start()
        self.addCleanup(http.close)
        base = f'http://127.0.0.1:{http.port}'
        with urllib.request.urlopen(base + '/status') as response:
            self.assertEqual(json.load(response)['count'], 2)
        command = urllib.request.Request(base + '/set?index=1', method='POST')
        with urllib.request.urlopen(command) as response:
            self.assertEqual(json.load(response)['name'], '蓝.png')
        with self.assertRaises(urllib.error.HTTPError):
            urllib.request.urlopen(base + '/next')
        with self.assertRaises(urllib.error.HTTPError):
            urllib.request.urlopen(urllib.request.Request(base + '/set?index=99', method='POST'))

    def test_udp(self):
        from triggers.udp_trigger import UdpTrigger
        udp = UdpTrigger(self.bus, 0)
        udp.start()
        self.addCleanup(udp.close)
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
            sock.settimeout(2)
            for msg, expected in [(b'next', 1), (b'{"action":"set","index":0}', 0)]:
                sock.sendto(msg, ('127.0.0.1', udp.port))
                self.assertEqual(json.loads(sock.recv(4096))['index'], expected)

    def test_serial_commands(self):
        from triggers.serial_trigger import SerialDecoder
        cfg = json.loads((Path(__file__).resolve().parents[1] / 'config.json').read_text())['serial']
        decoder = SerialDecoder(cfg)
        self.assertEqual(list(decoder.feed(b'NE', 0)), [])
        self.assertEqual(list(decoder.feed(b'XT\r\nNEXT\n', 0)), ['next'])
        self.assertEqual(list(decoder.feed(b'PREV\n', .2)), ['prev'])
        decoder = SerialDecoder(dict(cfg, mode='byte'))
        self.assertEqual(list(decoder.feed(b'\x02\x02', 0)), ['prev'])
