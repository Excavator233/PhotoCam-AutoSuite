"""Output contract. A new backend owns its frame timing and device lifetime."""
from abc import ABC, abstractmethod
from contextlib import AbstractContextManager

import pyvirtualcam


class VirtualCamBackend(AbstractContextManager, ABC):
    @abstractmethod
    def send(self, frame):
        """Publish one height × width × 3 uint8 RGB frame."""

    @abstractmethod
    def wait(self):
        """Wait until the next scheduled frame."""


class PyVirtualCamBackend(VirtualCamBackend):
    def __init__(self, width, height, fps):
        self.camera = pyvirtualcam.Camera(width=width, height=height, fps=fps,
                                          fmt=pyvirtualcam.PixelFormat.RGB, backend='obs')

    def send(self, frame):
        self.camera.send(frame)

    def wait(self):
        self.camera.sleep_until_next_frame()

    def __exit__(self, *exc):
        self.camera.close()
