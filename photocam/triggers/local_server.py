"""Shared lifecycle for the two loopback listeners."""
import logging
import socket
import threading
from signal_bus import BaseTrigger


class LocalTrigger(BaseTrigger):
    def __init__(self, bus, port):
        self.bus, self.port = bus, port
        self.server = self.thread = None

    def start(self):
        server = self.server_type(('127.0.0.1', self.port), self.handler_type, bind_and_activate=False)
        try:
            if hasattr(socket, 'SO_EXCLUSIVEADDRUSE'):
                server.socket.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
            server.server_bind()
            server.server_activate()
        except OSError as exc:
            server.server_close()
            raise OSError(f'{type(self).__name__} 无法监听 127.0.0.1:{self.port} ({exc})') from exc
        server.bus = self.bus
        self.server, self.port = server, server.server_address[1]
        self.thread = threading.Thread(target=server.serve_forever, args=(0.1,),
                                       name=type(self).__name__, daemon=True)
        self.thread.start()
        logging.info('%s 正在监听 127.0.0.1:%d', self.thread.name, self.port)

    def close(self):
        if self.server is not None:
            self.server.shutdown()
            self.server.server_close()
            self.thread.join()
            self.server = None
