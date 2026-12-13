import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from image_store import ImageStore
from signal_bus import SignalBus
from triggers.http_trigger import HttpTrigger
from triggers.udp_trigger import UdpTrigger


class SenderTests(unittest.TestCase):
    def test_sender_and_duplicate_listener(self):
        sender = Path(__file__).resolve().parents[1] / 'test_signal_sender.py'
        with tempfile.TemporaryDirectory() as tmp:
            bus = SignalBus(ImageStore(tmp, 64, 48, 'letterbox'), 30)
            for protocol, cls in [('http', HttpTrigger), ('udp', UdpTrigger)]:
                with self.subTest(protocol=protocol):
                    listener = cls(bus, 0)
                    listener.start()
                    try:
                        with self.assertRaises(OSError):
                            cls(bus, listener.port).start()
                        cmd = [sys.executable, str(sender), '--protocol', protocol, '--port', str(listener.port)]
                        result = subprocess.run(cmd + ['status'], capture_output=True, timeout=5)
                        self.assertEqual(result.returncode, 0, result.stderr)
                        self.assertEqual(json.loads(result.stdout)['count'], 0)
                        invalid = subprocess.run(cmd + ['set', '--index', '3'], capture_output=True, timeout=5)
                        self.assertEqual(invalid.returncode, 1)
                        self.assertFalse(json.loads(invalid.stdout)['ok'])
                    finally:
                        listener.close()
