"""Standalone local signal sender. Uses only the Python standard library."""
import argparse
import json
import socket
import sys
import time
import urllib.error
import urllib.request


def send(protocol, port, action, args, timeout):
    if protocol == 'udp':
        packet = json.dumps(dict(action=action, **args)).encode()
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
            sock.settimeout(timeout)
            sock.connect(('127.0.0.1', port))
            sock.send(packet)
            return json.loads(sock.recv(65535))
    data = json.dumps(args).encode() if args else None
    req = urllib.request.Request(f'http://127.0.0.1:{port}/{action}', data=data,
                                 method='GET' if action == 'status' else 'POST',
                                 headers={'Content-Type': 'application/json'})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as response:
            return json.load(response)
    except urllib.error.HTTPError as exc:
        with exc:
            return json.load(exc)


def main():
    p = argparse.ArgumentParser(description='发送切图信号。省略动作时，每按一次回车切下一张。')
    p.add_argument('action', nargs='?', choices=['status', 'next', 'prev', 'set', 'reload', 'folder', 'random'])
    p.add_argument('--protocol', choices=['http', 'udp'], default='http')
    p.add_argument('--port', type=int)
    g = p.add_mutually_exclusive_group()
    g.add_argument('--index', type=int)
    g.add_argument('--name')
    p.add_argument('--path', help='folder 指令选择的图库目录')
    p.add_argument('--interval', type=float, help='循环间隔，单位秒，Ctrl+C 退出')
    p.add_argument('--timeout', type=float, default=15)
    opts = p.parse_args()
    args = {k: v for k, v in [('index', opts.index), ('name', opts.name)] if v is not None}
    if bool(args) != (opts.action == 'set'):
        p.error('set 需要 --index 或 --name，其他指令无需选择器')
    if (opts.path is not None) != (opts.action == 'folder'):
        p.error('folder 需要 --path，其他指令无需目录')
    if opts.path is not None:
        args['path'] = opts.path
    if (opts.interval is not None and opts.interval <= 0) or opts.timeout <= 0:
        p.error('间隔和超时必须大于 0')
    port = opts.port or (8765 if opts.protocol == 'http' else 8766)
    try:
        while True:
            if opts.action is None and opts.interval is None:
                input('回车切下一张，Ctrl+C 退出 ')
            result = send(opts.protocol, port, opts.action or 'next', args, opts.timeout)
            print(json.dumps(result, ensure_ascii=not sys.stdout.isatty()))
            if not result.get('ok'):
                return 1
            if opts.interval is not None:
                time.sleep(opts.interval)
            elif opts.action is not None:
                return 0
    except (EOFError, KeyboardInterrupt):
        return 0
    except (OSError, ValueError) as exc:
        print(f'发送失败 ({exc})', file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
