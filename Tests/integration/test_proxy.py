"""로컬 Jupyter와 다르게 동작하는 프록시를 흉내 낸다."""
import os, socket, threading, time
import pytest
from test_system import Relay, World


class PinglessRelay(Relay):
    """클라이언트의 WebSocket ping을 서버로 넘기지 않아 pong이 오지 않는 프록시."""
    dropped = 0

    def pump(self, x, y):
        if not any(x is a for a, _ in self.pairs): return super().pump(x, y)
        data, upgraded = b"", False
        try:
            while (d := x.recv(65536)):
                data += d
                if not upgraded:
                    if data.lower().find(b"upgrade: websocket") < 0:
                        y.sendall(data); data = b""; continue
                    if b"\r\n\r\n" not in data: continue
                    head, data = data.split(b"\r\n\r\n", 1); y.sendall(head + b"\r\n\r\n"); upgraded = True
                while len(data) >= 2:
                    n, at = data[1] & 127, 2
                    if n == 126:
                        if len(data) < 4: break
                        n, at = int.from_bytes(data[2:4], "big"), 4
                    elif n == 127:
                        if len(data) < 10: break
                        n, at = int.from_bytes(data[2:10], "big"), 10
                    size = at + 4 + n
                    if len(data) < size: break
                    if data[0] & 15 == 9: PinglessRelay.dropped += 1
                    else: y.sendall(data[:size])
                    data = data[size:]
        except OSError: pass
        for s in (x, y):
            try: s.shutdown(socket.SHUT_RDWR)
            except OSError: pass


def test_proxy_without_pong():
    w = World(colab=True)
    try:
        relay = PinglessRelay(w.relay.target)
        w.cli("connect", input=f"http://127.0.0.1:{relay.port}/k/1/test/proxy")
        assert "online" in w.cli("status"), w.raw("status")["result"].get("message")
        assert "done" in w.cli("run", "code=print('ok')", "wait=10")
        time.sleep(40)              # 주기적 확인이 멀쩡한 연결을 끊지 않아야 한다
        assert PinglessRelay.dropped > 0
        assert w.sql("SELECT COUNT(*) FROM records WHERE line='ok'") == [(1,)]
        assert w.raw("status")["result"]["link"] == "online"
    finally: w.close()
