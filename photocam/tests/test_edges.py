import tempfile
import threading
import unittest
from pathlib import Path
from unittest.mock import patch
from PIL import Image
from image_store import ImageStore
from settings import load_config
from signal_bus import StableEdge
from triggers.serial_trigger import SerialTrigger

ROOT = Path(__file__).resolve().parents[1]


class EdgeCases(unittest.TestCase):
    def test_bad_config_root(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / 'config.json'
            path.write_text('[]')
            with self.assertRaises(ValueError):
                load_config(path)

    def test_bad_picture_and_cover(self):
        with tempfile.TemporaryDirectory() as temp:
            folder = Path(temp)
            for ext in ['jpg', 'jpeg', 'png', 'bmp', 'webp']:
                Image.new('RGB', (12, 4), 'white').save(folder / ('ok.' + ext))
            (folder / 'corrupt.jpg').write_bytes(b'bad')
            s = ImageStore(folder, 16, 16, 'cover')
            with self.assertLogs(level='WARNING'):
                self.assertEqual(s.reload()['count'], 5)
            self.assertEqual(tuple(s.frame()[0, 0]), (255, 255, 255))

    def test_falling_edge_fires_after_stability(self):
        edge = StableEdge('falling', 100)
        trace = [(True, 0), (False, .01), (True, .03), (False, .05), (False, .16), (False, .24)]
        self.assertEqual([edge.update(v, t) for v,t in trace], [False]*4 + [True, False])

    def test_pin_mode_recovers_when_windows_status_read_silently_returns_false(self):
        # pySerial on Windows ignores the return code from GetCommModemStatus.
        # Its checked in_waiting property reports a removed device via ClearCommError.
        opened_again = threading.Event()

        class TestPort:
            cts = False
            def __init__(self, connected):
                self.connected = connected
            def __enter__(self):
                if self.connected:
                    opened_again.set()
                return self
            def __exit__(self, *_):
                return False
            @property
            def in_waiting(self):
                if not self.connected:
                    raise OSError('device unplugged')
                return 0

        cfg = load_config(ROOT / 'config.json')['serial']
        trigger = SerialTrigger(None, dict(cfg, mode='pin', reconnect_ms=100))
        with patch('triggers.serial_trigger.serial.Serial', side_effect=[TestPort(False), TestPort(True)]):
            try:
                trigger.start()
                self.assertTrue(opened_again.wait(.8))
            finally:
                trigger.close()
