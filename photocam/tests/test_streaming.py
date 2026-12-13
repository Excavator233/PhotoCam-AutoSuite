import json
import socket
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest.mock import patch
from urllib.request import Request, urlopen

from PIL import Image
import main
from cam_backend import VirtualCamBackend
from image_store import ImageStore
from settings import load_config


class RecordingCamera(VirtualCamBackend):
    """In-process receiver for running the normal service without claiming OBS."""
    def __init__(self, *args, **kwargs):
        self.changed = threading.Condition()
        self.count = 0
        self.rgb = None
        self.closed = False

    def send(self, frame):
        with self.changed:
            self.rgb = tuple(frame[12, 16])
            self.count += 1
            self.changed.notify_all()

    def wait(self):
        time.sleep(.01)

    def __exit__(self, *exc):
        self.closed = True

    def expect(self, rgb, after=0):
        with self.changed:
            return self.changed.wait_for(lambda: self.rgb == rgb and self.count > after, 4)


class StreamingTests(unittest.TestCase):
    def test_slow_reload_keeps_sending_and_honors_newest_selection(self):
        root = Path(__file__).resolve().parents[1]
        cfg = load_config(root / 'config.json')
        with tempfile.TemporaryDirectory() as tmp:
            cfg['photos']['directory'] = Path(tmp)
            cfg['camera'].update(width=32, height=24)
            with socket.socket() as probe:
                probe.bind(('127.0.0.1', 0))
                port = probe.getsockname()[1]
            cfg['http']['port'] = port
            for name, color in [('1.png','red'), ('2.png','blue')]:
                Image.new('RGB', (32, 24), color).save(Path(tmp) / name)
            camera, stop = RecordingCamera(), threading.Event()
            decoding, resume = threading.Event(), threading.Event()
            actual_decode = ImageStore._decode

            def slow_decode(store, path, zoom_percent):
                decoding.set()
                if not resume.wait(8):
                    raise RuntimeError('test did not release decoder')
                return actual_decode(store, path, zoom_percent)

            def post(action):
                req = Request(f'http://127.0.0.1:{port}/{action}', method='POST')
                with urlopen(req, timeout=8) as res:
                    return json.load(res)

            with patch.object(main, 'PyVirtualCamBackend', return_value=camera):
                server = threading.Thread(target=main.serve, args=(cfg, stop), daemon=True)
                server.start()
                try:
                    self.assertTrue(camera.expect((255, 0, 0)))
                    result = []
                    with patch.object(ImageStore, '_decode', slow_decode):
                        reload_thread = threading.Thread(target=lambda: result.append(post('reload')), daemon=True)
                        reload_thread.start()
                        try:
                            self.assertTrue(decoding.wait(3))
                            self.assertTrue(camera.expect((255, 0, 0), camera.count + 3))
                            self.assertEqual(post('next')['name'], '2.png')
                            self.assertTrue(camera.expect((0, 0, 255)))
                        finally:
                            resume.set()
                            reload_thread.join(5)
                        self.assertEqual(result[0]['name'], '2.png')
                        self.assertTrue(camera.expect((0, 0, 255), camera.count + 2))
                finally:
                    stop.set()
                    server.join(5)
                self.assertFalse(server.is_alive())
                self.assertTrue(camera.closed)
            with socket.socket() as probe:
                self.assertNotEqual(probe.connect_ex(('127.0.0.1', port)), 0)
