import tempfile
import unittest
from pathlib import Path
from PIL import Image


class ServiceTests(unittest.TestCase):
    def test_switch_and_reload(self):
        from image_store import ImageStore
        from signal_bus import SignalBus
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            store = ImageStore(root, 64, 48, 'letterbox')
            bus = SignalBus(store, 30)
            self.assertEqual(bus.dispatch('reload')['count'], 0)
            for name, color in [('10.png', 'blue'), ('2.png', 'red')]:
                Image.new('RGB', (20, 10), color).save(root / name)
            self.assertEqual(bus.dispatch('reload')['name'], '2.png')
            self.assertEqual(tuple(store.frame()[0, 0]), (0, 0, 0))
            self.assertEqual(tuple(store.frame()[24, 32]), (255, 0, 0))
            self.assertEqual(bus.dispatch('prev')['name'], '10.png')
            self.assertEqual(bus.dispatch('reload')['name'], '10.png')
            self.assertEqual(bus.dispatch('next')['index'], 0)
            self.assertEqual(bus.dispatch('set', name='10.png')['index'], 1)
            with self.assertRaises(ValueError):
                bus.dispatch('set', index=-1)

    def test_switch_bounce(self):
        from signal_bus import StableEdge
        edge = StableEdge('rising', 100)
        samples = [(False, 0), (True, .01), (False, .02), (True, .03), (True, .14), (True, .4)]
        self.assertEqual([edge.update(v, t) for v,t in samples], [False]*4 + [True, False])
