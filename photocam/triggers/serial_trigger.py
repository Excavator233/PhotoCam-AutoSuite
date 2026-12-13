import logging
import threading
import time
import serial
from signal_bus import BaseTrigger, StableEdge


class SerialDecoder:
    """Text uses newline framing. Raw bytes map to individual button pulses."""
    def __init__(self, cfg):
        self.raw = cfg['mode'] == 'byte'
        self.mapping = ({int(k, 16): v for k, v in cfg['byte_commands'].items()} if self.raw
                        else {k.upper(): v for k, v in cfg['text_commands'].items()})
        self.interval = cfg['debounce_ms'] / 1000
        self.line = bytearray()
        self.overflow = False
        self.last = {}

    def feed(self, data, now):
        for value in data:
            if self.raw:
                key = value
            elif value == 10:
                key = None if self.overflow else self.line.strip().upper()
                key = key.decode('ascii', 'replace') if key is not None else None
                self.line.clear()
                self.overflow = False
            else:
                if len(self.line) < 256:
                    self.line.append(value)
                else:
                    self.overflow = True
                continue
            action = self.mapping.get(key)
            if action and now - self.last.get(action, -float('inf')) >= self.interval:
                self.last[action] = now
                yield action


class SerialTrigger(BaseTrigger):
    def __init__(self, bus, cfg):
        self.bus, self.cfg = bus, cfg
        self.stop = threading.Event()
        self.thread = None

    def start(self):
        self.thread = threading.Thread(target=self._run, name='SerialTrigger', daemon=True)
        self.thread.start()

    def _run(self):
        cfg = self.cfg
        poll = cfg['poll_ms'] / 1000
        while not self.stop.is_set():
            try:
                with serial.Serial(cfg['port'], cfg['baudrate'], timeout=poll) as port:
                    logging.info('串口 %s 已连接，模式 %s', cfg['port'], cfg['mode'])
                    edge = StableEdge(cfg['edge'], cfg['debounce_ms'])
                    decoder = SerialDecoder(cfg)
                    while not self.stop.is_set():
                        if cfg['mode'] == 'pin':
                            # On Windows pySerial silently returns False if a modem-pin
                            # status read fails. This checked query detects USB removal.
                            _ = port.in_waiting
                            level = getattr(port, cfg['pin'].lower())
                            if edge.update(level, time.monotonic()):
                                self.bus.dispatch(cfg['action'])
                            self.stop.wait(poll)
                        else:
                            data = port.read(min(4096, port.in_waiting) or 1)
                            for action in decoder.feed(data, time.monotonic()):
                                self.bus.dispatch(action)
            except (OSError, serial.SerialException) as exc:
                logging.warning('串口 %s 暂时不可用，将重连 (%s)', cfg['port'], exc)
                self.stop.wait(cfg['reconnect_ms'] / 1000)

    def close(self):
        self.stop.set()
        if self.thread:
            self.thread.join()
