"""실제 ipykernel에 런타임을 주입해 검증한다: Tests/.venv/bin/pytest Tests/runtime"""
import base64, json, os, pathlib, time, zlib
import pytest
from jupyter_client.manager import start_new_kernel

SOURCE = pathlib.Path(os.environ.get("KB_RUNTIME") or pathlib.Path(__file__).parents[2] / "Sources/KBCore/Resources/kb_runtime.py").read_text()
BOOT = '''
import sys, types
_m = types.ModuleType("kb"); _m.__file__ = "<kb>"; sys.modules["kb"] = _m
exec(compile(%r, "<kb>", "exec"), _m.__dict__); _m._install(%r)
''' % (SOURCE, SOURCE)


class Kernel:
    def __init__(self, cwd):
        self.km, self.kc = start_new_kernel(cwd=str(cwd))
        self.cursor, self.records = 0, []
        out = self.run(BOOT)
        assert out == "", out

    def run(self, code):
        out = []
        def hook(m):
            if m["msg_type"] == "stream": out.append(m["content"]["text"])
            if m["msg_type"] == "error": out.append("\n".join(m["content"]["traceback"]))
        self.kc.execute_interactive(code, store_history=False, output_hook=hook, timeout=30)
        return "".join(out)

    def frame(self, code):
        out = self.run(code)
        line = [l for l in out.splitlines() if l.startswith("<<KB1")][-1]
        if line.startswith("<<KB1z "):
            return json.loads(zlib.decompress(base64.b64decode(line[7:-7]), -15))
        return json.loads(line[6:-6])

    def poll(self):
        while True:
            f = self.frame("kb.poll(%d)" % self.cursor)
            assert [r["seq"] for r in f["records"]] == list(range(self.cursor + 1, f["to"] + 1))
            self.cursor = f["to"]; self.records += f["records"]
            if not f["more"]:
                self.last = f["state"]
                return self.last

    def submit(self, *jobs):
        self.frame("import json; kb.reply(kb.submit(json.loads(%r)))" % json.dumps(jobs))

    def wait(self, job, timeout=20):
        end = time.time() + timeout
        while time.time() < end:
            s = self.poll()
            j = next(j for j in s["jobs"] if j["id"] == job)
            if j["status"] not in ("queued", "running"): return j
            time.sleep(0.05)
        raise TimeoutError(job)

    def of(self, kind, job=None):
        return [r for r in self.records if r["type"] == kind and (job is None or r.get("job") == job)]


@pytest.fixture
def k(tmp_path):
    k = Kernel(tmp_path)
    yield k
    k.kc.stop_channels(); k.km.shutdown_kernel(now=True)


def test_poll_during_cpu_bound_job(k):
    k.submit({"id": "a", "code": "import time\nt=time.time()\nn=0\nwhile time.time()-t<4: n+=1\nprint('끝', n>0)"})
    time.sleep(0.3)
    waits = []
    for _ in range(5):
        t = time.time(); s = k.poll(); waits.append(time.time() - t)
        assert s["job"] == "a"
    assert max(waits) < 2, waits
    assert k.wait("a")["status"] == "done"
    assert k.of("log", "a")[-1]["data"]["text"] == "끝 True"


def test_record_forms(k):
    k.submit({"id": "a", "code": '''
import kb, sys, logging
import numpy as np
kb.metric("한글 모델", 3, total=10, loss=np.float32(0.5), bad=float("nan"))
print("@kb metric resnet50 120/5000 loss=0.3421 acc=0.912 val/loss=1e-3")
print('@kb x.custom "이름 둘" note="a b" {"list":[1,2]}')
print("@kb phase 데이터 전처리 중")
print("@kb metric broken {oops")
print("일반 <<KB1 출력 KB1>>")
logging.getLogger("t").warning("조심")
print("ValueError: x", file=sys.stderr)
print("줄바꿈 없음", end="")
'''})
    assert k.wait("a")["status"] == "done"
    m = k.of("metric")
    assert m[0]["src"] == "한글 모델" and m[0]["data"] == {"loss": 0.5, "bad": "NaN"} and m[0]["total"] == 10
    assert m[1]["step"] == 120 and m[1]["data"] == {"loss": 0.3421, "acc": 0.912, "val/loss": 0.001}
    assert k.of("x.custom")[0]["src"] == "이름 둘"
    assert k.of("x.custom")[0]["data"] == {"note": "a b", "list": [1, 2]}
    assert k.of("phase")[0]["data"]["text"].endswith("전처리 중") or k.of("phase")[0]["src"]
    logs = {r["data"]["text"]: r["level"] for r in k.of("log")}
    assert logs["@kb metric broken {oops"] == "info"
    assert logs["일반 <<KB1 출력 KB1>>"] == "info"
    assert logs["ValueError: x"] == "error"
    assert "줄바꿈 없음" in logs and any("조심" in t for t in logs)


def test_tqdm_image_and_last_value(k):
    k.submit({"id": "a", "code": '''
from tqdm import tqdm
import time, matplotlib.pyplot as plt
for _ in tqdm(range(30), desc="학습"): time.sleep(0.005)
plt.plot([1,2]); plt.show()
{"lr": 0.1}
'''})
    j = k.wait("a", 40)
    assert j["status"] == "done", j
    p = k.of("progress")
    assert p[-1]["src"] == "학습" and p[-1]["data"]["n"] == 30
    ref = k.of("image")[0]["data"]["ref"]
    f = k.frame("kb.fetch(%r)" % ref)
    assert base64.b64decode(f["base64"])[:4] == b"\x89PNG"
    assert k.of("params")[-1]["data"] == {"lr": 0.1}


@pytest.mark.parametrize("mode", ["thread", "process"])
def test_cancel(k, mode):
    k.submit({"id": "a", "mode": mode, "code": "import time\nprint('go')\nwhile True: time.sleep(0.05)"},
             {"id": "b", "code": "1"})
    while not k.of("log", "a"): k.poll()
    assert k.frame("kb.reply(kb.cancel())")["value"] is True
    assert k.wait("a")["status"] == "cancelled"
    assert k.wait("b")["status"] == "skipped"
    k.submit({"id": "c", "code": "print('다음')"})
    assert k.wait("c")["status"] == "done"


def test_process_mode(k):
    k.submit({"id": "a", "mode": "process", "params": {"n": 3}, "code":
              "# 주석\nimport kb, sys\nfor i in range(n): kb.metric('m', i, v=i)\nprint('e', file=sys.stderr)\nraise ValueError('x')"})
    j = k.wait("a")
    assert j["status"] == "failed" and "exit code 1" in j["error"]
    assert [r["data"]["v"] for r in k.of("metric", "a")] == [0, 1, 2]
    assert any("line 5" in r["data"]["text"] for r in k.of("log", "a"))
    k.submit({"id": "s", "command": "echo hi; exit 0"})
    assert k.wait("s")["status"] == "done"


def test_error_frames(k):
    k.submit({"id": "a", "name": "블록", "code": "def f():\n    return 1/0\nf()"})
    assert k.wait("a")["status"] == "failed"
    e = k.of("error")[0]["data"]
    assert e["name"] == "ZeroDivisionError"
    assert [(f["file"], f["line"], f["code"]) for f in e["frames"]] == [("<블록>", 3, "f()"), ("<블록>", 2, "return 1/0")]


def test_blocks_and_probes(k):
    k.submit({"id": "a", "block": "data", "hash": "h1", "provides": ["x"], "code": "x=[1,2]"},
             {"id": "b", "block": "model", "hash": "h2", "needs": ["data"], "provides": ["y"], "code": "y=len(x)"})
    k.wait("b")
    b = k.poll()["blocks"]
    assert b["model"]["deps"] == {"data": "a"} and not b["data"]["missing"]
    k.run("del y; x = 3")
    b = k.poll()["blocks"]
    assert b["model"]["missing"] == ["y"] and b["data"]["changed"] == ["x"]
    k.run("import time\n@kb.probe('t', every=5, timeout=1)\ndef t(n=1):\n    return [{'a': n}]\n"
          "@kb.probe('slow', timeout=0.3)\ndef slow(): time.sleep(5)")
    r = k.frame("kb.query('t', n=4)")["records"]
    assert r == [{"type": "table", "src": "t", "data": {"columns": ["a"], "rows": [[4]], "count": 1}}]
    assert k.frame("kb.query('slow')")["records"][0]["data"]["name"] == "TimeoutError"
    for name in ("system", "vars", "files", "jobs"):
        assert k.frame("kb.query(%r)" % name)["records"][0]["type"] != "error"


def test_paging_and_fork(k):
    k.submit({"id": "a", "code": "for i in range(20000): print('줄', i, 'x'*40)"})
    k.wait("a", 60)
    logs = k.of("log", "a")
    assert len(logs) == 20000 and logs[-1]["data"]["text"].startswith("줄 19999")
    k.submit({"id": "f", "code": '''
import os, time
pid = os.fork()
if pid == 0:
    print("자식 출력"); os._exit(0)
os.waitpid(pid, 0); time.sleep(0.3)
'''})
    k.wait("f"); k.poll()
    assert [r["data"]["text"] for r in k.of("log", "f") if r["src"] == "worker"] == ["자식 출력"]


def test_previous_boot_is_readable(tmp_path):
    k = Kernel(tmp_path)
    k.submit({"id": "a", "code": "print('죽기 전')"}); k.wait("a")
    old = k.poll()["boot"]
    k.km.restart_kernel(now=True); k.kc.wait_for_ready(timeout=30)
    k.run(BOOT)
    f = k.frame("kb.poll(0, boot=%r)" % old)
    assert f["boot"] == old != f["state"]["boot"]
    assert any(r["data"].get("text") == "죽기 전" for r in f["records"])
    k.kc.stop_channels(); k.km.shutdown_kernel(now=True)


def test_done_means_everything_was_recorded(k):
    """'완료'가 보인 조회에는 마지막 출력, 작업 기록, 블록 등록이 모두 들어 있어야 한다."""
    # 작업 스레드가 끝난 뒤 마무리까지의 짧은 틈을 넓혀 조회가 그 사이에 끼게 한다.
    k.run("import threading, time\n_join = threading.Thread.join\n"
          "def slow(self, *a):\n    _join(self, *a)\n    if self.name.startswith('kb-'): time.sleep(0.2)\n"
          "threading.Thread.join = slow")
    for i in range(3):
        k.submit({"id": "a%d" % i, "block": "b%d" % i, "hash": "h", "code": "print('끝', end='')"})
        k.wait("a%d" % i)
        assert [r["type"] for r in k.records if r.get("job") == "a%d" % i] == ["job", "log", "job"]
        assert "b%d" % i in k.last["blocks"]
