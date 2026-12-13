"""Decode photos off the output thread. Published RGB frames are read-only."""
import logging
import os
import random
import re
import stat
import threading
from collections import OrderedDict
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageFont, ImageOps


EXTENSIONS = {'.jpg', '.jpeg', '.png', '.bmp', '.webp'}
IMAGE_ERRORS = (OSError, ValueError, SyntaxError, Image.DecompressionBombError)


def natural_key(path):
    name = path.as_posix()
    parts = re.split(r'([0-9]+)', name.casefold())
    return [int(p) if i % 2 else p for i, p in enumerate(parts)], name


def photo_paths(folder, recursive):
    pending = [folder]
    while pending:
        with os.scandir(pending.pop()) as entries:
            for entry in entries:
                path = Path(entry.path)
                if entry.is_dir(follow_symlinks=False):
                    if recursive:
                        attrs = getattr(entry.stat(follow_symlinks=False), 'st_file_attributes', 0)
                        if not attrs & stat.FILE_ATTRIBUTE_REPARSE_POINT:
                            pending.append(path)
                elif path.suffix.lower() in EXTENSIONS and entry.is_file():
                    yield path.relative_to(folder)


class ImageStore:
    def __init__(self, folder, width, height, fit, *, recursive=False,
                 switch_mode='sequential', shuffle_no_repeat=True, random_zoom=True, cache_size=16):
        self.folder = Path(folder).resolve()
        self.recursive = recursive
        self.switch_mode = switch_mode
        self.shuffle_no_repeat = shuffle_no_repeat
        self.random_zoom = random_zoom
        self._zoom_by_name = {}
        self._deck = []
        self.size = width, height
        self.fit = fit
        self._lock = threading.Lock()
        self._reload_lock = threading.Lock()
        self._names = ()
        self.cache_size = max(2, int(cache_size))
        self._frame_cache = OrderedDict()
        self._paths_by_name = {}
        self._generation = 0
        self._prefetch_thread = None
        self._pending = ()
        self._closed = False
        self._index = self._published_index = 0
        self._request = 0
        blank = Image.new('RGB', self.size, '#18202a')
        font = ImageFont.load_default(size=max(9, min(width // 10, height // 9)))
        ImageDraw.Draw(blank).text((width / 2, height / 2), 'No Photos Found',
                                   font=font, fill='white', anchor='mm')
        self._blank = np.asarray(blank)
        self._current = (None, self._blank)

    def _decode(self, path, zoom_percent):
        with Image.open(path) as source:
            img = ImageOps.exif_transpose(source)
            if 'A' in img.getbands() or 'transparency' in img.info:
                rgba = img.convert('RGBA')
                img = Image.new('RGB', rgba.size)
                img.paste(rgba, mask=rgba.getchannel('A'))
            else:
                img = img.convert('RGB')
            width, height = self.size
            scaled = (round(width * zoom_percent / 100), round(height * zoom_percent / 100))
            if self.fit == 'cover':
                out = ImageOps.fit(img, scaled, method=Image.Resampling.LANCZOS)
            else:
                out = ImageOps.pad(img, scaled, method=Image.Resampling.LANCZOS, color='black')
            if scaled != self.size:
                left, top = (scaled[0] - width) // 2, (scaled[1] - height) // 2
                out = out.crop((left, top, left + width, top + height))
            return np.asarray(out)

    def _photo_zoom(self, path, previous):
        info = path.stat()
        signature = (info.st_ino, info.st_size, info.st_mtime_ns)
        if previous is not None and previous[0] == signature:
            return previous
        percent = random.randint(110, 130) if self.random_zoom else 100
        return signature, percent

    @staticmethod
    def _validate_image(path):
        with Image.open(path) as source:
            source.verify()

    @staticmethod
    def _warn(path, exc):
        logging.warning('跳过不能读取的照片 %s (%s)', path.name, exc)

    def _trim(self):
        while len(self._frame_cache) > self.cache_size:
            oldest = next(iter(self._frame_cache))
            if oldest == self._current[0]:
                self._frame_cache.move_to_end(oldest)
            else:
                self._frame_cache.popitem(last=False)

    def _schedule_prefetch(self):
        # Called under _lock. Coalesce rapid changes; never queue one thread per click.
        count = len(self._names)
        self._pending = ()
        if self._closed or count <= self.cache_size:
            return
        candidates = list(reversed(self._deck[-2:])) + [(self._index + 1) % count, (self._index - 1) % count]
        targets = list(dict.fromkeys(self._names[i] for i in candidates))[:min(3, self.cache_size - 1)]
        self._pending = tuple(name for name in targets if name not in self._frame_cache)
        if self._pending and self._prefetch_thread is None:
            self._prefetch_thread = threading.Thread(target=self._prefetch, name='PhotoPrefetch', daemon=True)
            self._prefetch_thread.start()

    def _prefetch(self):
        while True:
            with self._lock:
                if not self._pending or self._closed:
                    self._prefetch_thread = None
                    return
                name, *self._pending = self._pending
                if name in self._frame_cache:
                    continue
                generation, request = self._generation, self._request
                path, zoom = self._paths_by_name[name], self._zoom_by_name[name][1]
            try:
                frame = self._decode(path, zoom)
            except IMAGE_ERRORS as exc:
                self._warn(path, exc)
                continue
            with self._lock:
                if not self._closed and generation == self._generation and request == self._request:
                    self._frame_cache.setdefault(name, frame)
                    self._trim()

    def close(self):
        with self._lock:
            self._closed = True
            worker = self._prefetch_thread
        if worker is not None:
            worker.join(timeout=1)

    def reload(self, folder=None):
        # Only competing scans wait. Selection and camera output continue on the old cache.
        with self._reload_lock:
            # Resolve the active root after acquiring the scan lock, including for /reload.
            target = self.folder if folder is None else Path(folder).resolve()
            try:
                paths = sorted(photo_paths(target, self.recursive), key=natural_key)
            except (FileNotFoundError, NotADirectoryError, PermissionError) as exc:
                raise ValueError(f'无法读取图库目录 {target} ({exc})') from exc
            same_folder = target == self.folder
            previous_zooms = self._zoom_by_name if same_folder else {}
            lazy = len(paths) > self.cache_size
            catalog, zooms, cache = {}, {}, OrderedDict()
            for relative in paths:
                if self._closed:
                    raise ValueError('图库已关闭')
                path = target / relative
                name = relative.as_posix()
                try:
                    if lazy:
                        self._validate_image(path)
                    zoom = self._photo_zoom(path, previous_zooms.get(name))
                    if not lazy:
                        cache[name] = self._decode(path, zoom[1])
                except IMAGE_ERRORS as exc:
                    self._warn(path, exc)
                    continue
                catalog[name] = path
                zooms[name] = zoom

            def warm(name):
                try:
                    cache[name] = self._decode(catalog[name], zooms[name][1])
                    if len(cache) > self.cache_size:
                        cache.popitem(last=False)
                except IMAGE_ERRORS as exc:
                    self._warn(catalog.pop(name), exc)
                    del zooms[name]

            if lazy:
                previous = self._current[0] if same_folder else None
                candidates = ([previous] if previous in catalog else []) + list(catalog)[:3]
                for name in dict.fromkeys(candidates):
                    if len(cache) == min(3, self.cache_size):
                        break
                    warm(name)

            # A selection can complete while the new catalog is being built.
            # Recheck after every unlocked decode, then publish one atomic snapshot.
            while True:
                with self._lock:
                    previous = self._current[0] if same_folder else None
                    wanted = previous if previous in catalog else next(iter(catalog), None)
                    if wanted is None or wanted in cache:
                        names = tuple(catalog)
                        old = self._frame_cache
                        if not same_folder or names != self._names:
                            self._deck.clear()
                        self.folder, self._zoom_by_name = target, zooms
                        self._names, self._paths_by_name, self._frame_cache = names, catalog, cache
                        self._generation += 1
                        self._index = names.index(wanted) if wanted else 0
                        self._publish()
                        result = self._state()
                        break
                warm(wanted)
            del old
            logging.info('照片已重载，%s 共 %s 张', target, len(names))
            return result

    def _state(self):
        name = self._current[0]
        return dict(name=name, zoom_percent=self._zoom_by_name[name][1] if name else None,
                    index=self._published_index if self._names else None, count=len(self._names),
                    folder=str(self.folder), switch_mode=self.switch_mode,
                    recursive=self.recursive, shuffle_no_repeat=self.shuffle_no_repeat)

    def _publish(self):
        self._published_index = self._index
        if self._names:
            name = self._names[self._index]
            self._frame_cache.move_to_end(name)
            self._current = name, self._frame_cache[name]
        else:
            self._current = None, self._blank
        self._trim()
        self._schedule_prefetch()

    def _random_index(self, count):
        if count < 2:
            return 0
        if not self.shuffle_no_repeat:
            draw = random.randrange(count - 1)
            return draw + (draw >= self._index)
        if not self._deck:
            self._deck = list(range(count))
            random.shuffle(self._deck)
            if self._deck[-1] == self._index:
                other = random.randrange(count - 1)
                self._deck[-1], self._deck[other] = self._deck[other], self._deck[-1]
        return self._deck.pop()

    def select(self, action, index=None, name=None):
        with self._lock:
            count = len(self._names)
            if action == 'status':
                return self._state()
            previous = self._index
            draw = action == 'random' or (action == 'next' and self.switch_mode == 'random')
            if action == 'set':
                if index is not None:
                    if type(index) is not int or not 0 <= index < count:
                        raise ValueError('index 超出范围，从 0 开始计数')
                    self._index = index
                else:
                    try:
                        self._index = self._names.index(name.replace('\\', '/'))
                    except ValueError:
                        raise ValueError('找不到照片，请检查完整文件名或先 reload') from None
            elif count and draw:
                self._index = self._random_index(count)
            elif count and action in ('next', 'prev'):
                self._index = (self._index + (1 if action == 'next' else -1)) % count
            if not count:
                return self._state()
            if not draw and self._index != previous:
                self._deck.clear()
            new_index = self._index
            target = self._names[new_index]
            self._request += 1
            request, generation = self._request, self._generation
            if target in self._frame_cache:
                self._publish()
                return self._state()
            path, zoom = self._paths_by_name[target], self._zoom_by_name[target][1]

        try:
            frame = self._decode(path, zoom)
        except IMAGE_ERRORS as exc:
            with self._lock:
                if generation == self._generation and request == self._request:
                    self._index = self._published_index
                    self._deck.clear()
            raise ValueError(f'照片 {target} 已损坏或不可用，请重载图库') from exc
        with self._lock:
            if self._generation == generation:
                self._frame_cache[target] = frame
                if request == self._request and self._index == new_index:
                    self._publish()
                else:
                    self._trim()
            return self._state()

    def current(self):
        # CPython reads one immutable (name, frame) reference; a scan, shuffle or
        # selection never makes the output thread wait for the catalog lock.
        return self._current

    def frame(self):
        return self.current()[1]
