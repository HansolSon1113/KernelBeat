"""로컬 Jupyter, 데몬, CLI, MCP를 실제로 띄워 검증한다.

swift build && Tests/.venv/bin/pytest -n 4 --timeout 90 Tests/integration
"""
import json, os, pathlib, shutil, signal, socket, sqlite3, stat, subprocess, tempfile, threading, time
import pytest

ROOT = pathlib.Path(__file__).parents[2]
KBEAT = ROOT / ".build/debug/kbeat"
TOKEN = "testtoken"


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class Relay:
    """중간에서 연결을 끊을 수 있는 TCP 중계기."""
    def __init__(self, target):
        self.target, self.port, self.up, self.pairs = target, free_port(), True, []
        self.server = socket.create_server(("127.0.0.1", self.port))
        threading.Thread(target=self.accept, daemon=True).start()

    def accept(self):
        while True:
            try: a, _ = self.server.accept()
            except OSError: return
            if not self.up: a.close(); continue
            b = socket.create_connection(("127.0.0.1", self.target))
            self.pairs.append((a, b))
            for x, y in ((a, b), (b, a)): threading.Thread(target=self.pump, args=(x, y), daemon=True).start()

    def pump(self, x, y):
        try:
            while (d := x.recv(65536)): y.sendall(d)
        except OSError: pass
        for s in (x, y):
            try: s.shutdown(socket.SHUT_RDWR)
            except OSError: pass

    def cut(self):
        self.up = False
        for p in self.pairs:
            for s in p:
                try: s.shutdown(socket.SHUT_RDWR)
                except OSError: pass
        self.pairs = []


class World:
    def __init__(self, colab=False):
        self.dir = pathlib.Path(tempfile.mkdtemp(prefix="kb"))
        self.home, self.ws = self.dir / "home", self.dir / "ws"
        (self.ws / "blocks").mkdir(parents=True); (self.ws / "probes").mkdir()
        self.env = dict(os.environ, KBEAT_HOME=str(self.home), KBEAT_SECRETS="memory", KBEAT_WORKSPACE=str(self.ws))
        self.env.pop("KBEAT_LANG", None)
        port = free_port()
        # Colab은 토큰을 전용 헤더로 받으므로 시험용 서버는 토큰 없이 띄운다(127.0.0.1 전용).
        open_server = dict(KB_TEST_TOKEN="", KB_TEST_OPEN="True") if colab else {}
        self.jupyter = subprocess.Popen([ROOT / "Tests/jupyter.sh", str(port), str(self.dir / "kernel")], env=dict(os.environ, **open_server),
                                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
        for _ in range(150):
            try: socket.create_connection(("127.0.0.1", port), 0.2).close(); break
            except OSError: time.sleep(0.1)
        self.relay = Relay(port)
        self.url = f"http://127.0.0.1:{self.relay.port}/k/1/test/proxy?token={TOKEN}"
        if not colab: self.cli("connect", input=self.url)

    def cli(self, *args, input=None, ok=True):
        r = subprocess.run([KBEAT, *args], env=self.env, input=input, capture_output=True, text=True, timeout=80)
        assert (r.returncode == 0) == ok, r.stdout + r.stderr
        return r.stdout + r.stderr

    def block(self, name, text): (self.ws / "blocks" / f"{name}.py").write_text(text)

    def sql(self, q, *a):
        with sqlite3.connect(self.home / "kernelbeat.sqlite") as db: return db.execute(q, a).fetchall()

    def raw(self, method, params={}):
        s = socket.socket(socket.AF_UNIX); s.connect(str(self.home / "kbeatd.sock")); f = s.makefile("rw")
        f.write(json.dumps({"id": 1, "method": method, "params": params}) + "\n"); f.flush()
        r = json.loads(f.readline()); s.close()
        return r

    def close(self):
        subprocess.run([KBEAT, "down"], env=self.env, capture_output=True)
        os.killpg(self.jupyter.pid, signal.SIGTERM); self.jupyter.wait(20)
        shutil.rmtree(self.dir, ignore_errors=True)


@pytest.fixture
def w():
    w = World()
    yield w
    w.close()


def test_status_is_fast_while_training(w):
    w.cli("run", "wait=0.1", "code=import time\nt=time.time()\nn=0\nwhile time.time()-t<8: n+=1")
    times = []
    for _ in range(6):
        t = time.time(); out = w.cli("status"); times.append(time.time() - t)
        assert "j1 inline running" in out
        time.sleep(0.3)
    print(times)
    assert max(times) < 2


def test_disconnect_loses_and_repeats_nothing(w):
    w.cli("run", "wait=1", "code=import time\nfor i in range(400):\n    kb.metric('m', i, v=i); print('줄', i); time.sleep(0.02)")
    w.relay.cut(); time.sleep(4)
    assert "connect" in w.raw("status")["result"]["link"]
    assert "줄" in w.cli("logs", "job=j1", "lines=5")            # 끊긴 동안에도 저장된 로그는 보인다
    w.relay.up = True
    assert "finished" in w.cli("wait", "job=j1", "timeout=40")
    seqs = [r[0] for r in w.sql("SELECT seq FROM records ORDER BY id")]
    assert seqs == list(range(1, len(seqs) + 1))
    assert [r[0] for r in w.sql("SELECT value FROM points WHERE key='v' ORDER BY id")] == list(range(400))


def test_run_during_outage_executes_once(w):
    w.relay.cut()
    threading.Timer(3, lambda: setattr(w.relay, "up", True)).start()
    out = w.cli("run", "wait=20", "code=print('한 번')")
    assert "done" in out
    assert w.sql("SELECT COUNT(*) FROM records WHERE line='한 번'") == [(1,)]


@pytest.mark.parametrize("args", [["code=import time\nwhile True: time.sleep(0.05)"], ["command=sleep 100"]])
def test_cancel(w, args):
    w.cli("run", "wait=0.5", *args)
    w.cli("control", "action=cancel")
    assert "cancelled" in w.cli("wait", "job=j1", "timeout=15")
    assert "No job to cancel" in w.cli("control", "action=cancel", ok=False)


def test_restart_restores_blocks(w):
    w.block("a", "# kb: provides=x params=n:2\nx = n\nprint('a 실행')")
    w.block("b", "# kb: needs=a provides=z\nz = x * 10\nprint('b', z)")
    assert "b 20" in w.cli("run", "block=b")
    assert "fresh, skipped: a, b" in w.cli("run", "block=b")
    out = w.cli("run", "block=b", "params.n=5")
    assert "running first: a" in out and "b 50" in out
    w.block("b", "# kb: needs=a provides=z\nz = x * 100\nprint('b', z)")
    out = w.cli("run", "block=b", "params.n=5")
    assert "fresh, skipped: a" in out and "b 500" in out
    w.cli("run", "code=del x")
    assert "missing variables: x" in w.cli("blocks")
    w.cli("control", "action=restart")
    out = w.cli("run", "block=b", "wait=30")
    assert "running first: a" in out and "b 200" in out, out
    assert w.sql("SELECT COUNT(DISTINCT boot) FROM records") == [(2,)]


def test_failure_report(w):
    w.block("bad", "# kb: provides=q\ndef f(v):\n    return v / 0\nq = f(1)")
    w.block("next", "# kb: needs=bad\nprint(q)")
    out = w.cli("run", "block=next", "wait=20")
    assert "ZeroDivisionError" in out and "<bad>:3 return v / 0" in out and len(out) < 1500
    w.block("c1", "# kb: needs=c2\n1"); w.block("c2", "# kb: needs=c1\n1")
    assert "depend on each other" in w.cli("run", "block=c1", ok=False)
    assert "Block not found" in w.cli("run", "block=none", ok=False)


def test_blocked_kernel_returns_last_state(w):
    (w.ws / "probes/slow.py").write_text("import time\n@kb.probe('slow', timeout=30)\ndef slow(): time.sleep(14)")
    t = threading.Thread(target=lambda: w.cli("query", "name=slow")); t.start(); time.sleep(1)
    start = time.time(); out = w.cli("status")
    assert time.time() - start < 10 and "blocked by an external cell" in out, out
    t.join()


def test_secrets_and_permissions(w):
    w.cli("run", "code=print(1)")
    assert stat.S_IMODE(os.stat(w.home / "kbeatd.sock").st_mode) == 0o600
    assert stat.S_IMODE(os.stat(w.home).st_mode) == 0o700
    assert TOKEN not in json.dumps(w.raw("status"))
    for f in w.home.iterdir():
        if f.is_file(): assert TOKEN.encode() not in f.read_bytes(), f
    assert "Unencrypted" in w.cli("connect", input="http://example.com/?token=a", ok=False)
    bad = w.cli("connect", input=w.url.replace(TOKEN, "wrong"), ok=False)
    assert "Access denied" in bad and "wrong" not in bad


def test_colab(tmp_path):
    w = World(colab=True)
    try:
        fake = w.dir / "colab"
        def answer(body):
            fake.write_text(f"#!/bin/sh\necho \"$@\" >> {w.dir}/calls\ncat <<'E'\n{json.dumps(body)}\nE\n"); fake.chmod(0o755)
        def runtime(id, token, expires): return {"id": id, "accelerator": "T4", "url": w.url.split("?")[0], "token": token, "expires_in": expires}
        w.env["KBEAT_COLAB"] = str(fake)
        answer({"error": "login"})
        assert "kbeat colab login" in w.cli("colab", "list")
        assert "kbeat colab login" in w.cli("colab", "connect", ok=False)
        answer({"runtimes": [runtime("a", "secretone", 60), runtime("b", "x", 60)]})
        assert "Choose which" in w.cli("colab", "connect", ok=False)
        assert "a  T4" in w.cli("colab", "list")
        assert "colab online" in w.cli("colab", "connect", "a")
        assert "done" in w.cli("run", "code=print(1)")
        assert "secretone" not in json.dumps([w.raw("status"), w.raw("colab.status")])
        answer({"runtimes": [runtime("a", "secrettwo", 3600)]})      # 토큰이 곧 만료되니 재접속할 때 새로 받아야 한다
        before = (w.dir / "calls").read_text().count("list")
        w.relay.cut(); w.relay.up = True
        assert "done" in w.cli("run", "code=print(2)", "wait=20")
        assert (w.dir / "calls").read_text().count("list") == before + 1
        w.cli("colab", "release")
        assert "stop a" in (w.dir / "calls").read_text() and "No kernel connected" in w.cli("status")
    finally: w.close()


def test_daemon_leaves_only_when_unused():
    w = World(colab=True)               # 아직 아무 커널에도 연결하지 않은 상태
    try:
        w.env["KBEAT_IDLE_EXIT"] = "1"
        sock = w.home / "kbeatd.sock"
        w.cli("status"); assert sock.exists()
        time.sleep(2.5); assert not sock.exists()
        w.cli("connect", input=w.url.split("?")[0])
        time.sleep(2.5); assert "jupyter online" in w.cli("status")
        w.cli("disconnect"); time.sleep(2.5); assert not sock.exists()
    finally: w.close()


def test_language(w):
    hangul = lambda t: any("가" <= c <= "힣" for c in t)
    assert w.cli("language").strip() == "en"
    for args in (["status"], ["blocks"], ["help"], ["metrics"]): assert not hangul(w.cli(*args)), args
    assert not hangul(w.cli("control", "action=cancel", ok=False))
    w.cli("language", "ko")
    assert "중단할 작업이 없습니다" in w.cli("control", "action=cancel", ok=False) and hangul(w.cli("help"))
    assert "en 또는 ko" in w.cli("language", "xx", ok=False)
    w.cli("language", "en")
    assert "No job to cancel" in w.cli("control", "action=cancel", ok=False)


def test_mcp(w):
    p = subprocess.Popen([KBEAT, "mcp"], env=w.env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    n = 0
    def rpc(method, params):
        nonlocal n; n += 1
        p.stdin.write(json.dumps({"jsonrpc": "2.0", "id": n, "method": method, "params": params}) + "\n"); p.stdin.flush()
        while True:
            m = json.loads(p.stdout.readline())
            if m.get("id") == n: return m["result"]
    def tool(tool_name, **a):
        r = rpc("tools/call", {"name": tool_name, "arguments": a})
        return r["content"][0]["text"], r.get("isError", False)
    init = rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "t", "version": "1"}})
    assert "blocks/" in init["instructions"]
    p.stdin.write(json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}) + "\n"); p.stdin.flush()
    listed = rpc("tools/list", {})["tools"]
    assert {t["name"] for t in listed} == {"status", "run", "wait", "query", "logs", "metrics", "blocks", "files", "control"}
    assert not any("가" <= c <= "힣" for c in json.dumps(listed, ensure_ascii=False) + init["instructions"])
    print("도구 정의 크기", len(json.dumps(listed, ensure_ascii=False)) + len(init["instructions"]))
    w.block("noisy", "# kb: desc=시끄러움\nfor i in range(3000):\n    print('반복' if i % 2 else 'x' * 500, i)\n    kb.metric('m', i, loss=1/(i+1), acc=i)")
    text, err = tool("run", block="noisy", wait=30)
    assert not err and "done" in text and len(text) < 3000
    for name, a in (("status", {}), ("wait", {"job": "j1"}), ("logs", {}), ("metrics", {}), ("blocks", {}), ("query", {"name": "vars"})):
        text, err = tool(name, **a)
        assert not err and 0 < len(text) < 3000, (name, len(text))
    assert "2999" in tool("logs", search="반복 2999")[0]
    (w.ws / "up.txt").write_text("ok"); (w.dir / "secret.txt").write_text("no"); (w.ws / "link").symlink_to(w.dir)
    assert not tool("files", action="upload", path="up.txt")[1] and "up.txt" in tool("files", action="list")[0]
    assert not tool("files", action="download", path="up.txt", to="d")[1] and (w.ws / "d/up.txt").read_text() == "ok"
    for args in (dict(action="upload", path="../secret.txt"), dict(action="upload", path=str(w.dir / "secret.txt")),
                 dict(action="upload", path="link/secret.txt"), dict(action="download", path="up.txt", to="..")):
        text, err = tool("files", **args)
        assert err and "inside the workspace" in text, args
    text, err = tool("control", action="cancel")
    assert err and "No job to cancel" in text
    p.stdin.close(); assert p.wait(10) == 0
