import json
import re
from pathlib import Path


def integer(section, key, low, high):
    value = section[key]
    if type(value) is not int or not low <= value <= high:
        raise ValueError(f'{key} 需要 {low} 到 {high} 之间的整数')
    return value


def choice(section, key, options):
    if section[key] not in options:
        raise ValueError(f'{key} 可选值为 {", ".join(options)}')


def load_config(path):
    path = Path(path).resolve()
    cfg = json.loads(path.read_text(encoding='utf-8-sig'))
    if not isinstance(cfg, dict):
        raise ValueError('配置文件的顶层需要 JSON 对象')
    for key in ('camera', 'photos', 'http', 'udp', 'serial'):
        if not isinstance(cfg.get(key), dict):
            raise ValueError(f'配置缺少 {key} 对象')
    cam, photos, ser = cfg['camera'], cfg['photos'], cfg['serial']
    for key in ('width', 'height'):
        if integer(cam, key, 2, 16384) % 2:
            raise ValueError(f'OBS 画面 {key} 需要偶数')
    integer(cam, 'fps', 1, 240)
    choice(photos, 'fit', ('letterbox', 'cover'))
    directory = photos.get('directory', '')
    if not isinstance(directory, str):
        raise ValueError('photos.directory 需要照片目录路径')
    photos['directory'] = path.parent / directory if directory.strip() else None
    photos.setdefault('cache_size', 16)
    integer(photos, 'cache_size', 2, 512)
    photos.setdefault('switch_mode', 'sequential')
    choice(photos, 'switch_mode', ('sequential', 'random'))
    for key, default in [('recursive', False), ('ask_folder_on_start', False),
                         ('shuffle_no_repeat', True), ('random_zoom', True)]:
        if type(photos.setdefault(key, default)) is not bool:
            raise ValueError(f'photos.{key} 需要 true 或 false')
    for key in ('http', 'udp', 'serial'):
        if type(cfg[key]['enabled']) is not bool:
            raise ValueError(f'{key}.enabled 需要 true 或 false')
    for key in ('http', 'udp'):
        integer(cfg[key], 'port', 1, 65535)
    choice(ser, 'mode', ('text', 'byte', 'pin'))
    choice(ser, 'pin', ('CTS', 'DSR', 'CD'))
    choice(ser, 'edge', ('rising', 'falling', 'both'))
    choice(ser, 'action', ('next', 'prev', 'random'))
    if not isinstance(ser['port'], str) or not ser['port'].strip():
        raise ValueError('serial.port 需要串口名，例如 COM3')
    integer(ser, 'baudrate', 1, 16000000)
    integer(ser, 'poll_ms', 1, 1000)
    integer(ser, 'debounce_ms', 0, 60000)
    integer(ser, 'reconnect_ms', 100, 60000)
    for key, pattern in [('text_commands', r'[!-~](?:[ -~]{0,254}[!-~])?'), ('byte_commands', r'[0-9a-fA-F]{2}')]:
        mapping = ser[key]
        if not isinstance(mapping, dict) or not mapping or any(
                not re.fullmatch(pattern, token) or action not in ('next', 'prev', 'random')
                for token, action in mapping.items()):
            raise ValueError(f'{key} 需要有效的指令到 next/prev/random 的映射')
        if len({k.upper() for k in mapping}) != len(mapping):
            raise ValueError(f'{key} 存在大小写重复的指令')
    if 'RANDOM' not in {token.upper() for token in ser['text_commands']}:
        ser['text_commands']['RANDOM'] = 'random'
    return cfg
