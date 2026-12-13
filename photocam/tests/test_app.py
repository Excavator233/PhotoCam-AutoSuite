import json
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class ConfigTests(unittest.TestCase):
    def test_config_relative_to_its_file(self):
        from settings import load_config
        cfg = load_config(ROOT / 'config.json')
        self.assertEqual(Path(cfg['photos']['directory']), ROOT / 'photos')

    def test_invalid_camera_or_serial(self):
        from settings import load_config
        with tempfile.TemporaryDirectory() as tmp:
            for section, key, value in [('camera', 'width', 641), ('serial', 'edge', 'typo'), ('http', 'port', True)]:
                cfg = json.loads((ROOT / 'config.json').read_text())
                cfg[section][key] = value
                path = Path(tmp) / 'config.json'
                path.write_text(json.dumps(cfg))
                with self.assertRaises(ValueError):
                    load_config(path)
