import argparse
import logging
import os
import signal
import sys
import threading
from contextlib import ExitStack
from pathlib import Path

from cam_backend import PyVirtualCamBackend
from image_store import ImageStore
from settings import load_config
from signal_bus import SignalBus
from triggers.http_trigger import HttpTrigger
from triggers.serial_trigger import SerialTrigger
from triggers.udp_trigger import UdpTrigger


def pick_folder(initial):
    from tkinter import TclError, Tk, filedialog

    try:
        window = Tk()
        try:
            window.withdraw()
            folder = filedialog.askdirectory(parent=window, title='选择图片文件夹',
                                             initialdir=str(initial), mustexist=True)
        finally:
            window.destroy()
    except TclError as exc:
        raise RuntimeError(f'无法打开文件夹选择框。可使用 --dir 指定图库。({exc})') from exc
    return Path(folder) if folder else None


def startup_folder(photos, override):
    candidate = override if override is not None else photos['directory']
    valid = None
    if candidate is not None:
        try:
            with os.scandir(candidate):
                valid = Path(candidate).resolve()
        except (OSError, ValueError):
            logging.warning('无法读取目录 %s，请选择图片文件夹', candidate)
    if valid is not None and (override is not None or not photos['ask_folder_on_start']):
        return valid
    return pick_folder(valid or Path.cwd())


def serve(cfg, stop):
    cam = cfg['camera']
    photos = cfg['photos']
    store = ImageStore(photos['directory'], cam['width'], cam['height'], photos['fit'],
                       recursive=photos['recursive'], switch_mode=photos['switch_mode'],
                       shuffle_no_repeat=photos['shuffle_no_repeat'], random_zoom=photos['random_zoom'],
                       cache_size=photos.get('cache_size', 16))
    bus = SignalBus(store, cam['fps'], stop_event=stop)
    load_errors = []

    def load_catalog():
        try:
            bus.dispatch('reload')
        except Exception as exc:
            load_errors.append(exc)
            stop.set()
        finally:
            bus.set_loading(False)

    logging.info('照片目录 %s', store.folder)
    with ExitStack() as stack:
        stack.callback(store.close)
        try:
            backend = stack.enter_context(PyVirtualCamBackend(**cam))
        except RuntimeError as exc:
            raise RuntimeError(f'无法打开 OBS Virtual Camera。请检查驱动是否已注册，以及其他程序是否正在向虚拟摄像头送画面。驱动信息：{exc}') from exc
        bus.set_loading(True)
        for key, cls in (('http', HttpTrigger), ('udp', UdpTrigger), ('serial', SerialTrigger)):
            if cfg[key]['enabled']:
                trigger = cls(bus, cfg[key] if key == 'serial' else cfg[key]['port'])
                trigger.start()
                stack.callback(trigger.close)
        stack.callback(bus.stopped)
        loader = threading.Thread(target=load_catalog, name='InitialPhotoLoad', daemon=True)
        loader.start()
        stack.callback(loader.join, timeout=1.0)
        logging.info('正在向 OBS Virtual Camera 输出 %d × %d / %d fps，按 Ctrl+C 停止',
                     cam['width'], cam['height'], cam['fps'])
        while not stop.is_set():
            name, frame = store.current()
            backend.send(frame)
            bus.sent(name)
            backend.wait()
    logging.info('摄像头及监听端口已释放')
    if load_errors:
        raise RuntimeError(f'图库加载失败：{load_errors[0]}') from load_errors[0]


def main():
    folder = Path(sys.executable if getattr(sys, 'frozen', False) else __file__).resolve().parent
    parser = argparse.ArgumentParser(description='OBS 虚拟摄像头信号切图服务')
    parser.add_argument('--config', type=Path, default=folder / 'config.json')
    parser.add_argument('--dir', type=Path, metavar='FOLDER', help='本次启动使用的图库目录')
    args = parser.parse_args()
    logging.basicConfig(level=logging.INFO, format='%(asctime)s %(levelname)s %(message)s')
    stop = threading.Event()
    signal.signal(signal.SIGINT, lambda *_: stop.set())
    if hasattr(signal, 'SIGBREAK'):
        signal.signal(signal.SIGBREAK, lambda *_: stop.set())
    try:
        cfg = load_config(args.config)
        folder = startup_folder(cfg['photos'], args.dir)
        if folder is None:
            logging.info('已取消选择图库，服务未启动')
            return 0
        cfg['photos']['directory'] = folder
        serve(cfg, stop)
    except (OSError, RuntimeError, KeyError, TypeError, ValueError, MemoryError) as exc:
        logging.error('服务启动或运行失败 (%s)', exc)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
