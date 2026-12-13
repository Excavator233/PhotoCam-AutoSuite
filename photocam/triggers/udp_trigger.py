import json
import logging
from socketserver import BaseRequestHandler, UDPServer
from .local_server import LocalTrigger


class DatagramHandler(BaseRequestHandler):
    def handle(self):
        payload, sock = self.request
        try:
            if len(payload) > 8192:
                raise ValueError('数据报过长')
            message = payload.decode('utf-8').strip()
            if message.startswith('{'):
                args = json.loads(message)
                action = args.pop('action', '')
            else:
                action, args = message.lower(), {}
            if action == 'shutdown':
                raise ValueError('shutdown 仅允许通过本机 HTTP POST 调用')
            result = self.server.bus.dispatch(action, **args)
        except (TypeError, ValueError, RecursionError) as exc:
            result = dict(ok=False, error=str(exc))
        except (OSError, MemoryError) as exc:
            logging.exception('UDP 指令执行失败')
            result = dict(ok=False, error=str(exc))
        sock.sendto(json.dumps(result, ensure_ascii=False).encode('utf-8'), self.client_address)


class LocalUDPServer(UDPServer):
    max_packet_size = 65535


class UdpTrigger(LocalTrigger):
    server_type, handler_type = LocalUDPServer, DatagramHandler
