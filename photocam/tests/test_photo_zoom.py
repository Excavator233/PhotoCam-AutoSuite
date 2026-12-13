import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import numpy as np
from PIL import Image, ImageDraw

from image_store import ImageStore
from signal_bus import SignalBus


class PhotoZoomTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.path = self.root / 'marker.png'
        picture = Image.new('RGB', (400, 200), 'white')
        ImageDraw.Draw(picture).rectangle((150, 50, 249, 149), fill='red')
        picture.save(self.path)

    def test_pixels_show_centered_zoom_at_both_endpoints(self):
        original = self.path.read_bytes()
        for mode in ('letterbox', 'cover'):
            for percent in (110, 130):
                with self.subTest(mode=mode, percent=percent):
                    store = ImageStore(self.root, 400, 400, mode)
                    with patch('image_store.random.randint', return_value=percent) as draw:
                        state = store.reload()
                    draw.assert_called_once_with(110, 130)
                    self.assertEqual(state['zoom_percent'], percent)
                    frame = store.frame()
                    self.assertEqual(frame.shape, (400, 400, 3))
                    red = (frame[:, :, 0] > 200) & (frame[:, :, 1] < 80)
                    yy, xx = np.where(red)
                    expected = percent if mode == 'letterbox' else 2 * percent
                    for axis in (xx, yy):
                        self.assertLessEqual(abs((axis.max() - axis.min() + 1) - expected), 2)
                        self.assertAlmostEqual((axis.max() + axis.min()) / 2, 199.5, delta=1)
                    if mode == 'letterbox':
                        bright = np.flatnonzero(frame[:, 5, 0] >= 128)
                        self.assertLessEqual(abs(len(bright) - 2 * percent), 2)
        self.assertEqual(self.path.read_bytes(), original)

    def test_cache_switch_reload_new_image_and_folder(self):
        store = ImageStore(self.root, 200, 100, 'cover')
        bus = SignalBus(store, 30)
        with patch('image_store.random.randint', side_effect=[112, 129, 118, 120]) as draw:
            self.assertEqual(bus.dispatch('reload')['zoom_percent'], 112)
            first = store.frame()
            self.assertIs(first, store.frame())
            Image.new('RGB', (30, 30)).save(self.root / 'other.png')
            self.assertEqual(bus.dispatch('reload')['zoom_percent'], 112)
            np.testing.assert_array_equal(first, store.frame())
            self.assertEqual(bus.dispatch('random')['zoom_percent'], 129)
            self.assertEqual(bus.dispatch('set', name='marker.png')['zoom_percent'], 112)
            Image.new('RGB', (61, 43)).save(self.path)
            self.assertEqual(bus.dispatch('reload')['zoom_percent'], 118)
            new = self.root / 'new'
            new.mkdir()
            self.assertIsNone(bus.dispatch('folder', path=str(new))['zoom_percent'])
            Image.new('RGB', (64, 32)).save(new / 'marker.png')
            self.assertEqual(bus.dispatch('reload')['zoom_percent'], 120)
            self.assertEqual(draw.call_count, 4)

    def test_disabled_uses_original_geometry(self):
        store = ImageStore(self.root, 400, 200, 'cover', random_zoom=False)
        self.assertEqual(store.reload()['zoom_percent'], 100)
        with Image.open(self.path) as source:
            np.testing.assert_array_equal(store.frame(), np.asarray(source))
