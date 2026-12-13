import json
import logging
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit
from signal_bus import ACTIONS
from .local_server import LocalTrigger


class LocalHTTPServer(ThreadingHTTPServer):
    allow_reuse_address = False
    daemon_threads = False


class ControlHandler(BaseHTTPRequestHandler):
    timeout = 3

    def reply(self, code, data):
        payload = json.dumps(data, ensure_ascii=False).encode('utf-8')
        self.send_response(code)
        self.send_header('Content-Type', 'application/json; charset=utf-8')
        self.send_header('Content-Length', str(len(payload)))
        self.send_header('Cache-Control', 'no-store')
        self.end_headers()
        self.wfile.write(payload)

    def handle_command(self):
        port = self.server.server_port
        hosts = {f'127.0.0.1:{port}', f'localhost:{port}'}
        if port == 80:
            hosts.update({'localhost', '127.0.0.1'})
        origin = self.headers.get('Origin')
        if self.headers.get('Host', '').lower() not in hosts or (
                origin and origin.lower() not in {'http://' + h for h in hosts}):
            self.reply(403, dict(ok=False, error='仅允许本机脚本或同源请求'))
            return
        try:
            url = urlsplit(self.path)
            action = url.path.removeprefix('/')
            if action not in ACTIONS:
                self.reply(404, dict(ok=False, error='找不到此接口'))
                return
            if action != 'status' and self.headers.get('Sec-Fetch-Site', '').lower() == 'cross-site':
                self.reply(403, dict(ok=False, error='控制操作仅允许本机脚本或同源请求'))
                return
            if self.command == 'GET' and action not in ('status', 'random'):
                self.reply(405, dict(ok=False, error='切换或重载请使用 POST'))
                return
            query = parse_qs(url.query, strict_parsing=True, keep_blank_values=True, max_num_fields=4)
            if any(len(values) != 1 for values in query.values()):
                raise ValueError('参数重复')
            args = {k: v[0] for k, v in query.items()}
            if 'index' in args:
                args['index'] = int(args['index'])
            length = int(self.headers.get('Content-Length', 0))
            if not 0 <= length <= 8192 or self.headers.get('Transfer-Encoding'):
                raise ValueError('请求体仅支持 8192 字节以内的定长 JSON')
            if length:
                body = json.loads(self.rfile.read(length).decode('utf-8-sig'))
                if not isinstance(body, dict) or args.keys() & body.keys():
                    raise ValueError('请求体应为 JSON 对象，参数不能重复')
                args.update(body)
            result = self.server.bus.dispatch(action, **args)
        except (ValueError, TypeError, RecursionError) as exc:
            self.reply(400, dict(ok=False, error=str(exc)))
            return
        except (OSError, MemoryError) as exc:
            logging.exception('请求执行失败')
            self.reply(500, dict(ok=False, error=str(exc)))
            return
        self.reply(200, result)

    do_GET = do_POST = handle_command

    def log_message(self, fmt, *args):
        logging.debug('HTTP %s', fmt % args)


class HttpTrigger(LocalTrigger):
    server_type, handler_type = LocalHTTPServer, ControlHandler
