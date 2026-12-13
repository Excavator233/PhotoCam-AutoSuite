"""Every adapter calls SignalBus.dispatch(action, **selector)."""
import threading
import time
from abc import ABC, abstractmethod


ACTIONS = ('next', 'prev', 'random', 'set', 'folder', 'reload', 'status', 'shutdown')


class BaseTrigger(ABC):
    @abstractmethod
    def start(self):
        """Acquire resources and start listening. Raise on bind failure."""

    @abstractmethod
    def close(self):
        """Stop listening and release resources."""


class StableEdge:
    """Accept a new level only after it has remained stable for debounce_ms."""
    def __init__(self, edge, debounce_ms):
        self.edge = edge
        self.interval = debounce_ms / 1000
        self.candidate = self.stable = None
        self.since = 0.0

    def update(self, level, now):
        if self.stable is None:
            self.stable = self.candidate = level
            return False
        if level != self.candidate:
            self.candidate, self.since = level, now
        if level == self.stable or now - self.since < self.interval:
            return False
        self.stable = level
        return self.edge == 'both' or (self.edge == 'rising') == level


class SignalBus:
    def __init__(self, store, fps, stop_event=None):
        self.store, self.fps = store, fps
        self._stop_event = stop_event
        self._lock = threading.Lock()
        self._stream = dict(running=False, loading=False, frames_sent=0, measured_fps=0.0, last_sent_name=None)
        self._sample = None

    def set_loading(self, loading: bool):
        with self._lock:
            self._stream['loading'] = loading

    def sent(self, name):
        now = time.monotonic()
        with self._lock:
            count = self._stream['frames_sent'] + 1
            self._stream.update(running=True, frames_sent=count, last_sent_name=name)
            if self._sample is None:
                self._sample = now, count
            elif now - self._sample[0] >= 1:
                self._stream['measured_fps'] = round((count - self._sample[1]) / (now - self._sample[0]), 2)
                self._sample = now, count

    def stopped(self):
        with self._lock:
            self._stream['running'] = False

    def dispatch(self, action, **args):
        if action not in ACTIONS:
            raise ValueError('未知指令，支持 ' + ' / '.join(ACTIONS))
        if action == 'set':
            if set(args) not in ({'index'}, {'name'}):
                raise ValueError('set 需要 index 或 name 其中一个参数')
            if 'name' in args and not isinstance(args['name'], str):
                raise ValueError('name 需要完整文件名')
            if 'index' in args and type(args['index']) is not int:
                raise ValueError('index 需要整数')
        elif action == 'folder':
            if set(args) != {'path'} or not isinstance(args['path'], str) or not args['path'].strip():
                raise ValueError('folder 需要非空的 path 文件夹路径')
        elif args:
            raise ValueError('此指令没有参数')
        if action == 'shutdown':
            if self._stop_event is not None:
                self._stop_event.set()
            selected = self.store.select('status')
            selected['stopping'] = self._stop_event is not None
        elif action in ('reload', 'folder'):
            selected = self.store.reload(args.get('path'))
        else:
            selected = self.store.select(action, **args)
        with self._lock:
            return dict(ok=True, **selected, resolution=list(self.store.size), fps=self.fps, **self._stream)
