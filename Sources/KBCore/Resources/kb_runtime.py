"""KernelBeat 커널 런타임 (KBP/1).

원격 Jupyter 커널에 `kb` 모듈로 주입된다. 학습 코드는 작업 스레드나 별도 프로세스에서
돌리고, 메인 스레드는 비워 두어 데몬이 언제든 `kb.poll()`을 실행할 수 있게 한다.

표준 라이브러리만 사용하고 Python 3.8 이상에서 동작한다. 규격은 docs/protocol.md 참고.
"""
import ast
import base64
import ctypes
import io
import json
import linecache
import math
import os
import re
import shutil
import signal
import subprocess
import sys
import threading
import time
import traceback
import types
import uuid
import zlib
from collections import deque

PROTOCOL = 1
FRAME_LIMIT = 256 * 1024        # 조회 한 번에 싣는 기록의 최대 바이트
COMPRESS_OVER = 16 * 1024
LINE_LIMIT = 16 * 1024          # 로그 한 줄의 최대 글자 수
JOURNAL_LIMIT = 512 * 1024 * 1024
INDEX_EVERY = 256
IS_CHILD = os.environ.get("KB_CHILD") == "1"


class JobCancelled(KeyboardInterrupt):
    """작업 중단 요청. 학습 라이브러리의 Ctrl+C 처리와 같은 경로를 타게 한다."""


# --------------------------------------------------------------------------- 값 변환

def _clean(value, depth=0):
    """numpy, torch 등의 값을 JSON으로 표현할 수 있는 값으로 바꾼다."""
    if value is None or isinstance(value, (bool, str)):
        return value
    if isinstance(value, int):
        return int(value)
    if isinstance(value, float):
        if math.isnan(value):
            return "NaN"
        if math.isinf(value):
            return "Infinity" if value > 0 else "-Infinity"
        return float(value)
    if depth > 8:
        return repr(value)[:500]
    if isinstance(value, dict):
        return {str(k): _clean(v, depth + 1) for k, v in value.items()}
    if isinstance(value, (list, tuple, set, frozenset, deque)):
        return [_clean(v, depth + 1) for v in value]
    size = getattr(value, "size", None)
    try:
        count = size() if callable(size) else size
        if hasattr(count, "numel"):
            count = count.numel()
        elif isinstance(count, tuple):
            count = math.prod(count)
    except Exception:
        count = None
    if hasattr(value, "item") and count == 1:
        try:
            return _clean(value.item(), depth + 1)
        except Exception:
            pass
    if hasattr(value, "tolist") and isinstance(count, int) and count <= 10000:
        try:
            return _clean(value.tolist(), depth + 1)
        except Exception:
            pass
    return repr(value)[:500]


def _dumps(obj):
    return json.dumps(obj, ensure_ascii=False, separators=(",", ":"), allow_nan=False)


# --------------------------------------------------------------------------- 텍스트 문법

_TOKEN = re.compile(r'"((?:[^"\\]|\\.)*)"|(\S+)')
_STEP = re.compile(r"^(\d+)(?:/(\d+))?$")
_PAIR = re.compile(r'([^\s=,"]+)=("(?:[^"\\]|\\.)*"|[^\s,]+),?\s*')
_TYPE = re.compile(r"^(?:x\.)?[A-Za-z][\w.-]*$")
_TQDM = re.compile(
    r"^\s*(?:(?P<desc>.*?):\s*)?(?P<pct>\d+)%\|.*?\|\s*(?P<n>[\d.]+[kMGT]?)/(?P<total>[\d.]+[kMGT]?)"
    r"\s*\[(?P<elapsed>[\d:?]+)<(?P<eta>[\d:?]+)(?:,\s*(?P<rest>.*?))?\]?\s*$"
)
_ANSI = re.compile(r"\x1b\[[0-9;?]*[ -/]*[@-~]")
_LEVEL = re.compile(r"\b(CRITICAL|FATAL|ERROR|WARNING|WARN|DEBUG)\b|\b(\w*(?:Error|Exception)):|\b(\w*Warning):")


def _scalar(text):
    if text[:1] == '"' and text[-1:] == '"' and len(text) >= 2:
        try:
            return json.loads(text)
        except ValueError:
            return text[1:-1]
    low = text.lower()
    if low in ("true", "false"):
        return low == "true"
    if low in ("none", "null"):
        return None
    try:
        return int(text)
    except ValueError:
        pass
    try:
        return float(text)
    except ValueError:
        return text


def parse_line(line):
    """`@kb ...` 한 줄을 레코드 필드로 바꾼다. 형식에 맞지 않으면 None."""
    line = line.strip()
    if not line.startswith("@kb "):
        return None
    body = line[4:].strip()
    if body.startswith("{"):
        try:
            rec = json.loads(body)
        except ValueError:
            return None
        if not isinstance(rec, dict) or not isinstance(rec.get("type"), str):
            return None
        if not isinstance(rec.get("data", {}), dict):
            return None
        keep = ("type", "src", "level", "step", "total", "tags", "data")
        return {k: rec[k] for k in keep if k in rec}
    kind, _, rest = body.partition(" ")
    if not _TYPE.match(kind):
        return None
    rec = {"type": kind, "data": {}}
    rest = rest.strip()
    head = _TOKEN.match(rest)
    if head and not (head.group(2) or "").startswith("{") and "=" not in (head.group(2) or ""):
        rec["src"] = head.group(2) if head.group(1) is None else json.loads('"%s"' % head.group(1))
        rest = rest[head.end():].strip()
    first, _, tail = rest.partition(" ")
    m = _STEP.match(first)
    if m:
        rec["step"] = int(m.group(1))
        if m.group(2):
            rec["total"] = int(m.group(2))
        rest = tail.strip()
    pos = 0
    while pos < len(rest) and rest[pos] != "{":
        m = _PAIR.match(rest, pos)
        if not m:
            if rec["data"]:
                return None
            rec["data"]["text"] = rest[pos:]        # `@kb phase 전처리 중`처럼 문장이 오는 경우
            return rec
        rec["data"][m.group(1)] = _scalar(m.group(2))
        pos = m.end()
    if pos < len(rest):
        try:
            extra = json.loads(rest[pos:])
        except ValueError:
            return None
        if not isinstance(extra, dict):
            return None
        rec["data"].update(extra)
    return rec


def _count(text):
    scale = {"k": 1e3, "M": 1e6, "G": 1e9, "T": 1e12}.get(text[-1])
    return float(text[:-1]) * scale if scale else float(text)


def _parse_tqdm(line):
    m = _TQDM.match(line)
    if not m:
        return None
    try:
        n, total = _count(m.group("n")), _count(m.group("total"))
    except ValueError:
        return None
    data = {"n": n, "total": total, "elapsed": m.group("elapsed"), "eta": m.group("eta")}
    if m.group("rest"):
        data["rate"] = m.group("rest")
    return {"type": "progress", "src": (m.group("desc") or "progress").strip(), "data": data}


# --------------------------------------------------------------------------- 상태

class _State:
    def __init__(self):
        self.boot = uuid.uuid4().hex[:12]
        self.root = os.path.abspath(os.environ.get("KB_HOME") or ".kb")
        self.dir = os.path.join(self.root, self.boot)
        self.started = time.time()
        self.lock = threading.RLock()
        self.seq = 0
        self.size = 0
        self.full = False
        self.index = [0]                # INDEX_EVERY개마다의 파일 위치
        self.file = None
        self.shell = threading.get_ident()
        self.jobs = {}
        self.order = []
        self.queue = deque()
        self.wake = threading.Condition(self.lock)
        self.current = None
        self.last = None
        self.worker = None
        self.blocks = {}
        self.probes = {}
        self.capture = threading.local()
        self.buffers = {}
        self.system = {}
        self.system_at = 0.0
        self.fork_pipe = None
        self.pid = os.getpid()


def _state():
    return sys.modules["__kb_state__"]


if "__kb_state__" not in sys.modules:
    sys.modules["__kb_state__"] = _State()      # 런타임을 다시 주입해도 유지된다
_S = _state()


def _open_journal():
    if _S.file is None:
        os.makedirs(os.path.join(_S.dir, "files"), exist_ok=True)
        _S.file = open(os.path.join(_S.dir, "journal.jsonl"), "ab")


def emit(type, data=None, src=None, step=None, total=None, level=None, tags=None, _job=None):
    """레코드 하나를 저널에 기록한다. 규격에 없는 종류는 `x.이름`을 쓴다."""
    rec = {"type": type}
    for key, value in (("src", src), ("level", level), ("step", step), ("total", total), ("tags", tags)):
        if value is not None:
            rec[key] = _clean(value)
    rec["data"] = _clean(data if isinstance(data, dict) else {} if data is None else {"value": data})
    captured = getattr(_S.capture, "records", None)
    if captured is not None:
        captured.append(rec)
        return rec
    if IS_CHILD:
        sys.stdout.write("@kb " + _dumps(rec) + "\n")
        sys.stdout.flush()
        return rec
    return _append(rec, _job)


def _append(rec, job=None):
    with _S.lock:
        _open_journal()
        if _S.full:
            return rec
        job = job or _S.current
        _S.seq += 1
        out = {"seq": _S.seq, "ts": round(time.time(), 3)}
        if job:
            out["job"] = job
        out.update(rec)
        line = (_dumps(out) + "\n").encode("utf-8", "replace")
        _S.file.write(line)
        _S.file.flush()
        _S.size += len(line)
        if _S.seq % INDEX_EVERY == 0:
            _S.index.append(_S.size)
        if _S.size > JOURNAL_LIMIT:
            _S.full = True
        return out


# --------------------------------------------------------------------------- 출력 가로채기

class _Lines:
    """쓰기 조각을 줄 단위로 모아 레코드로 바꾼다. `\\r`로 덮어쓰는 줄은 진행률로 본다."""

    def __init__(self, stream, job=None):
        self.stream = stream
        self.job = job
        self.pending = ""
        self.last_progress = {}

    def feed(self, text):
        self.pending += text
        while True:
            cut = min((i for i in (self.pending.find("\n"), self.pending.find("\r")) if i >= 0), default=-1)
            if cut < 0:
                break
            line, end = self.pending[:cut], self.pending[cut]
            if end == "\r" and self.pending[cut:cut + 2] == "\r\n":
                self.pending, end = self.pending[cut + 2:], "\n"
            else:
                self.pending = self.pending[cut + 1:]
            self.line(line, end == "\r")
        while len(self.pending) > LINE_LIMIT:
            self.line(self.pending[:LINE_LIMIT], False)
            self.pending = self.pending[LINE_LIMIT:]

    def flush(self):
        if self.pending:
            line, self.pending = self.pending, ""
            self.line(line, False)

    def line(self, raw, transient):
        line = _ANSI.sub("", raw).rstrip()
        if not line.strip():
            return
        bar = _parse_tqdm(line)
        if bar:
            now, src = time.time(), bar["src"]
            done = bar["data"]["n"] >= bar["data"]["total"]
            if done or now - self.last_progress.get(src, 0) >= 1.0:
                self.last_progress[src] = now
                _append(bar, self.job)
            return
        if transient:
            return
        rec = parse_line(line)
        if rec is None:
            m = _LEVEL.search(line)
            level = "info"
            if m:
                word = m.group(1) or ""
                level = ("error" if m.group(2) or word in ("CRITICAL", "FATAL", "ERROR")
                         else "debug" if word == "DEBUG" else "warn")
            rec = {"type": "log", "src": self.stream, "level": level, "data": {"text": line[:LINE_LIMIT]}}
        _append(rec, self.job)


def _in_job():
    """조회를 실행하는 셸 스레드가 아니면서 작업이 도는 중이면 작업 출력으로 본다."""
    return _S.current is not None and threading.get_ident() != _S.shell


def _route(name, text):
    if os.getpid() != _S.pid:                       # DataLoader 워커처럼 fork된 프로세스
        try:
            os.write(_S.fork_pipe[1], text.encode("utf-8", "replace"))
        except OSError:
            pass
        return
    with _S.lock:
        key = (threading.get_ident(), name)
        if key not in _S.buffers:
            _S.buffers[key] = _Lines(name)
        _S.buffers[key].feed(text)


def _patch_streams():
    """ipykernel의 `OutStream.write` 함수 객체의 코드를 바꾼다.

    IPython 9는 셀마다 `stream.write`를 교체하고, 끝나면 미리 잡아 둔 메서드로 되돌린다.
    그래서 인스턴스나 클래스의 속성을 바꾸는 패치는 사라지거나 가려진다. 함수 객체의 코드를
    바꾸면 이미 저장된 메서드에도 똑같이 적용된다.
    """
    kind = type(sys.stdout)
    if kind.__module__ != "ipykernel.iostream":
        return
    target = kind.write
    scope = target.__globals__
    if "_kb_original" not in scope:
        scope["_kb_original"] = types.FunctionType(
            target.__code__, scope, "write", target.__defaults__, target.__closure__)
        try:
            target.__code__ = (lambda self, string: _kb_write(self, string)).__code__   # noqa: F821
        except ValueError:                          # 클로저가 있는 버전이면 클래스 속성으로 대신한다
            kind.write = lambda self, string: scope["_kb_write"](self, string)
    original = scope["_kb_original"]

    def write(stream, string):
        if isinstance(string, str) and (_in_job() or (os.getpid() != _S.pid and _S.current)):
            _route("stderr" if getattr(stream, "name", "") == "stderr" else "stdout", string)
            return len(string)
        return original(stream, string)

    scope["_kb_write"] = write


def _fork_reader(fd):
    lines = _Lines("worker")
    import codecs
    decoder = codecs.getincrementaldecoder("utf-8")("replace")
    while True:
        chunk = os.read(fd, 65536)
        if not chunk:
            return
        with _S.lock:
            lines.job = _S.current or _S.last       # 작업이 끝난 직후에 도착한 출력도 그 작업의 것이다
            lines.feed(decoder.decode(chunk))


def _patch_display(ip):
    """작업 스레드의 `plt.show()`와 `display()`를 레코드로 바꾼다."""
    pub = getattr(ip, "display_pub", None)
    if pub is None:
        return
    original = getattr(pub, "_kb_original", None) or pub.publish

    def publish(data, *args, **kwargs):
        if _in_job() or getattr(_S.capture, "records", None) is not None:
            _emit_mime(data)
            return
        return original(data, *args, **kwargs)

    pub._kb_original = original
    pub.publish = publish


def _emit_mime(data, src="output"):
    for mime in ("image/png", "image/jpeg"):
        if mime in data:
            raw = data[mime]
            raw = base64.b64decode(raw) if isinstance(raw, str) else raw
            return _emit_image(raw, mime, src)
    if "text/plain" in data:
        return emit("text", {"text": str(data["text/plain"])[:LINE_LIMIT]}, src=src)


def _emit_image(raw, mime, src, step=None):
    ref = uuid.uuid4().hex[:12] + (".png" if mime.endswith("png") else ".jpg")
    folder = os.environ.get("KB_FILES") or os.path.join(_S.dir, "files")
    os.makedirs(folder, exist_ok=True)
    with open(os.path.join(folder, ref), "wb") as f:
        f.write(raw)
    return emit("image", {"ref": ref, "mime": mime, "bytes": len(raw)}, src=src, step=step)


# --------------------------------------------------------------------------- 기록 헬퍼

def metric(src, step=None, total=None, tags=None, **values):
    """스텝별 수치. `val/loss`처럼 `/`가 든 이름은 `**{"val/loss": x}`로 넘긴다."""
    return emit("metric", values, src=src, step=step, total=total, tags=tags)


def log(*parts, level="info", src=None):
    return emit("log", {"text": " ".join(str(p) for p in parts)}, src=src, level=level)


def progress(src, n, total, **extra):
    return emit("progress", dict(extra, n=n, total=total), src=src)


def phase(name, **extra):
    return emit("phase", dict(extra, text=name))


def params(src=None, **values):
    return emit("params", values, src=src)


def text(name, content, step=None):
    return emit("text", {"text": str(content)}, src=name, step=step)


def table(name, data, columns=None, step=None):
    """DataFrame, dict의 리스트, 2차원 리스트를 받는다. 500행까지 보낸다."""
    return emit("table", _table(data, columns), src=name, step=step)


def _table(data, columns=None):
    if hasattr(data, "columns") and hasattr(data, "itertuples"):
        columns = columns or [str(c) for c in data.columns]
        count = len(data)
        rows = [list(r) for r in data.head(500).itertuples(index=False)]
    else:
        rows = data.tolist() if hasattr(data, "tolist") else list(data)
        count = len(rows)
        rows = rows[:500]
        if rows and isinstance(rows[0], dict):
            columns = columns or list(dict.fromkeys(k for r in rows for k in r))
            rows = [[r.get(c) for c in columns] for r in rows]
        rows = [list(r) if isinstance(r, (list, tuple)) else [r] for r in rows]
        columns = columns or [str(i) for i in range(max((len(r) for r in rows), default=0))]
    return {"columns": [str(c) for c in columns], "rows": rows, "count": count}


def image(name, value, step=None):
    """matplotlib Figure, PIL 이미지, PNG/JPEG 바이트, 파일 경로를 받는다."""
    buf = io.BytesIO()
    if isinstance(value, (bytes, bytearray)):
        raw = bytes(value)
    elif isinstance(value, (str, os.PathLike)):
        with open(value, "rb") as f:
            raw = f.read()
    elif hasattr(value, "savefig"):
        value.savefig(buf, format="png", bbox_inches="tight")
        raw = buf.getvalue()
    elif hasattr(value, "save"):
        value.save(buf, format="PNG")
        raw = buf.getvalue()
    else:
        raise TypeError("unsupported image type: %s" % value.__class__.__name__)
    mime = "image/jpeg" if raw[:3] == b"\xff\xd8\xff" else "image/png"
    return _emit_image(raw, mime, name, step)


def artifact(path, **extra):
    path = os.path.abspath(path)
    return emit("artifact", dict(extra, path=path, bytes=os.path.getsize(path)), src=os.path.basename(path))


# --------------------------------------------------------------------------- 작업

def _ip():
    try:
        from IPython import get_ipython
        return get_ipython()
    except ImportError:
        return None


def _namespace():
    ip = _ip()
    return ip.user_ns if ip else sys.modules["__main__"].__dict__


def submit(jobs):
    """작업 목록을 순서대로 실행한다. 앞 작업이 실패하면 같은 묶음의 나머지는 건너뛴다."""
    _touch()
    group = uuid.uuid4().hex[:8]
    ids = []
    with _S.lock:
        for spec in jobs:
            ids.append(spec["id"])
            if spec["id"] in _S.jobs:               # 재접속 뒤 같은 요청이 다시 와도 한 번만 실행한다
                continue
            job = dict(spec, group=group, status="queued", created=time.time())
            _S.jobs[job["id"]] = job
            _S.order.append(job["id"])
            _S.queue.append(job["id"])
        if _S.worker is None or not _S.worker.is_alive():
            _S.worker = threading.Thread(target=_work, name="kb-worker", daemon=True)
            _S.worker.start()
        _S.wake.notify_all()
    return ids


def _work():
    while True:
        with _S.lock:
            while not _S.queue:
                _S.wake.wait()
            job = _S.jobs[_S.queue.popleft()]
            if job["status"] != "queued":
                continue
            job["status"] = "running"
            job["start"] = time.time()
            _S.current = job["id"]
        info = {"name": job.get("name"), "mode": job.get("mode", "thread")}
        emit("job", dict(info, status="running"), _job=job["id"])
        runner = _run_process if job.get("mode") == "process" or job.get("command") else _run_thread
        body = threading.Thread(target=_guard, args=(runner, job), name="kb-" + job["id"], daemon=True)
        job["thread"] = body
        body.start()
        body.join()
        with _S.lock:
            for lines in _S.buffers.values():
                lines.flush()
            _S.buffers.clear()
            # 완료 상태는 남은 출력과 블록 등록까지 끝난 뒤에, 잠금 안에서 한 번에 바꾼다.
            # 먼저 바꾸면 조회가 마지막 기록이 빠진 완료 상태를 볼 수 있다.
            outcome = "cancelled" if job.get("cancel") else job.pop("outcome", "failed")
            job["end"] = time.time()
            if outcome == "done" and job.get("block"):
                _finish_block(job)
            job["status"] = outcome
            emit("job", dict(info, status=job["status"], seconds=round(job["end"] - job["start"], 2)), _job=job["id"])
            _S.last, _S.current = job["id"], None
            if job["status"] != "done":
                for other in list(_S.queue):
                    if _S.jobs[other]["group"] == job["group"]:
                        _S.queue.remove(other)
                        _S.jobs[other]["status"] = "skipped"
                        emit("job", {"name": _S.jobs[other].get("name"), "status": "skipped"}, _job=other)
            job.pop("thread", None)
            job.pop("code", None)


def _guard(runner, job):
    try:
        runner(job)
        job["outcome"] = "done"
    except JobCancelled:
        job["cancel"] = True
    except BaseException as error:              # SystemExit도 작업 실패로 기록한다
        if isinstance(error, SystemExit) and not error.code:
            job["outcome"] = "done"
            return
        job["outcome"] = "failed"
        job["error"] = "%s: %s" % (error.__class__.__name__, str(error)[:500])
        if not isinstance(error, _ProcessFailed):
            _emit_error(error, job)


def _emit_error(error, job=None):
    frames = []
    for frame in traceback.extract_tb(error.__traceback__):
        if frame.filename != __file__ and frame.filename != "<kb>":
            frames.append({"file": frame.filename, "line": frame.lineno, "name": frame.name, "code": frame.line or ""})
    mine = [f for f in frames if f["file"].startswith("<") or "site-packages" not in f["file"]
            and "/lib/python" not in f["file"]]
    full = "".join(traceback.format_exception(error.__class__, error, error.__traceback__))
    emit("error", {
        "name": error.__class__.__name__, "message": str(error)[:4000],
        "frames": mine[-8:], "traceback": full[-20000:],
    }, level="error", _job=job and job["id"])


def _run_thread(job):
    ip, ns = _ip(), _namespace()
    ns.update(job.get("params") or {})
    source = job["code"]
    code = ip.transform_cell(source) if ip else source
    filename = "<%s>" % (job.get("name") or job["id"])
    linecache.cache[filename] = (len(code), None, code.splitlines(True), filename)
    tree = ast.parse(code, filename)
    last = tree.body.pop() if tree.body and isinstance(tree.body[-1], ast.Expr) else None
    if source.rstrip().endswith(";"):
        tree.body.extend([last] if last else [])
        last = None
    exec(compile(tree, filename, "exec"), ns)
    if last is not None:
        value = eval(compile(ast.Expression(last.value), filename, "eval"), ns)
        if value is not None:
            _render(value, "output")


def _render(value, src):
    """마지막 식의 값이나 프로브 반환값을 알맞은 종류의 레코드로 바꾼다."""
    if hasattr(value, "columns") and hasattr(value, "itertuples"):
        return table(src, value)
    if hasattr(value, "savefig") or value.__class__.__module__.startswith("PIL."):
        return image(src, value)
    if isinstance(value, dict):
        return emit("params", value, src=src)
    if isinstance(value, (list, tuple)) and value and isinstance(value[0], dict):
        return table(src, value)
    return emit("text", {"text": value if isinstance(value, str) else repr(value)[:LINE_LIMIT]}, src=src)


class _ProcessFailed(Exception):
    pass


def _run_process(job):
    env = dict(os.environ, KB_CHILD="1", KB_FILES=os.path.join(_S.dir, "files"), PYTHONUNBUFFERED="1")
    library = os.path.join(_S.root, "lib")
    env["PYTHONPATH"] = library + os.pathsep + env.get("PYTHONPATH", "")
    if job.get("command"):
        args, shell = job["command"], True
    else:
        lines = job["code"].split("\n")
        head = "import json as _j; globals().update(_j.loads(%r))" % json.dumps(job.get("params") or {})
        if lines[0].startswith("#"):
            lines[0] = head                     # 주석 줄을 바꿔 오류의 줄 번호를 유지한다
        else:
            lines.insert(0, head)
        path = os.path.join(_S.dir, "%s.py" % job["id"])
        with open(path, "w", encoding="utf-8") as f:
            f.write("\n".join(lines))
        args, shell = [sys.executable, "-u", path], False
    proc = subprocess.Popen(args, shell=shell, env=env, stdin=subprocess.DEVNULL,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
    job["pid"] = proc.pid

    def pump(pipe, name):
        reader = io.TextIOWrapper(pipe, encoding="utf-8", errors="replace", newline="")
        lines = _Lines(name, job["id"])
        for chunk in iter(reader.readline, ""):     # newline=""이라 \r에서도 끊긴다
            with _S.lock:
                lines.feed(chunk)
        with _S.lock:
            lines.flush()

    pumps = [threading.Thread(target=pump, args=a, daemon=True)
             for a in ((proc.stdout, "stdout"), (proc.stderr, "stderr"))]
    for t in pumps:
        t.start()
    code = proc.wait()
    for t in pumps:
        t.join(timeout=5)
    if code and not job.get("cancel"):
        raise _ProcessFailed("exit code %d" % code)


def cancel(job_id=None):
    """실행 중이거나 대기 중인 작업을 중단한다."""
    _touch()
    with _S.lock:
        job = _S.jobs.get(job_id or _S.current)
        if job is None:
            return False
        if job["status"] == "queued":
            job["status"] = "cancelled"
            _S.queue.remove(job["id"])
            emit("job", {"name": job.get("name"), "status": "cancelled"}, _job=job["id"])
            return True
        if job["status"] != "running":
            return False
        job["cancel"] = True
        thread, pid = job.get("thread"), job.get("pid")
    if pid:
        def stop():
            for sig, wait in ((signal.SIGTERM, 8), (signal.SIGKILL, 0)):
                try:
                    os.killpg(pid, sig)
                except (ProcessLookupError, PermissionError):
                    return
                until = time.time() + wait
                while time.time() < until and job["status"] == "running":
                    time.sleep(0.1)
                if job["status"] != "running":
                    return
        threading.Thread(target=stop, daemon=True).start()
    elif thread is not None and thread.ident:
        ctypes.pythonapi.PyThreadState_SetAsyncExc(ctypes.c_ulong(thread.ident), ctypes.py_object(JobCancelled))
    return True


def _finish_block(job):
    ns = _namespace()
    names = job.get("provides") or []
    _S.blocks[job["block"]] = {
        "hash": job.get("hash"), "job": job["id"],
        "deps": {d: _S.blocks[d]["job"] for d in job.get("needs") or [] if d in _S.blocks},
        "ids": {n: id(ns[n]) for n in names if n in ns},
        "provides": names if job.get("mode") != "process" else [],
    }


def _block_state():
    ns, out = _namespace(), {}
    for name, b in _S.blocks.items():
        out[name] = {
            "hash": b["hash"], "job": b["job"], "deps": b["deps"],
            "missing": [n for n in b["provides"] if n not in ns],
            "changed": [n for n in b["provides"] if n in ns and b["ids"].get(n) != id(ns[n])],
        }
    return out


# --------------------------------------------------------------------------- 프로브

def probe(name, every=None, desc="", timeout=10):
    """현재 상태를 돌려주는 조회 함수를 등록한다. `every`(초)를 주면 주기적으로 실행된다."""
    def register(fn):
        _S.probes[name] = {"fn": fn, "every": every, "timeout": timeout,
                           "desc": desc or (fn.__doc__ or "").strip().split("\n")[0]}
        return fn
    return register


def _call_probe(name, args):
    entry = _S.probes.get(name)
    if entry is None:
        raise KeyError("unknown probe: %s" % name)
    records = _S.capture.records = []
    main = threading.current_thread() is threading.main_thread()

    def expire(signum, frame):
        raise TimeoutError("probe exceeded its %ss limit" % entry["timeout"])

    try:
        if main:
            before = signal.signal(signal.SIGALRM, expire)
            signal.setitimer(signal.ITIMER_REAL, entry["timeout"])
        try:
            value = entry["fn"](**args)
        finally:
            if main:
                signal.setitimer(signal.ITIMER_REAL, 0)
                signal.signal(signal.SIGALRM, before)
        if value is not None and not any(value is r for r in records):
            _render(value, name)
        return records
    except Exception as error:
        del records[:]
        _emit_error(error)
        return records
    finally:
        _S.capture.records = None


def _smi():
    if not shutil.which("nvidia-smi"):
        return []
    fields = "index,name,utilization.gpu,memory.used,memory.total,temperature.gpu,power.draw"
    out = subprocess.run(["nvidia-smi", "--query-gpu=" + fields, "--format=csv,noheader,nounits"],
                         stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=3).stdout.decode()
    gpus = []
    for line in out.strip().splitlines():
        v = [x.strip() for x in line.split(",")]
        num = [_scalar(x) if re.match(r"^[\d.]+$", x) else None for x in v]
        gpus.append({"index": num[0], "name": v[1], "util": num[2], "mem_used_mb": num[3],
                     "mem_total_mb": num[4], "temp": num[5], "power": num[6]})
    return gpus


def _memory():
    try:
        with open("/proc/meminfo") as f:
            info = {l.split(":")[0]: int(l.split()[1]) for l in f if ":" in l}
        total, free = info["MemTotal"] // 1024, info["MemAvailable"] // 1024
        return {"ram_used_mb": total - free, "ram_total_mb": total}
    except (OSError, KeyError, ValueError):
        pass
    try:
        import psutil
        m = psutil.virtual_memory()
        return {"ram_used_mb": (m.total - m.available) >> 20, "ram_total_mb": m.total >> 20}
    except ImportError:
        return {}


def _system(max_age=4.0):
    if time.time() - _S.system_at > max_age:
        sample = _memory()
        try:
            sample["load"] = round(os.getloadavg()[0], 2)
            disk = shutil.disk_usage(os.getcwd())
            sample.update(disk_used_mb=disk.used >> 20, disk_total_mb=disk.total >> 20, cpus=os.cpu_count())
            sample["gpus"] = _smi()
        except (OSError, subprocess.SubprocessError):
            pass
        _S.system, _S.system_at = sample, time.time()
    return _S.system


def _vars(limit=60):
    rows = []
    for name, value in list(_namespace().items()):
        if name.startswith("_") or name in ("In", "Out", "get_ipython", "exit", "quit", "open", "kb"):
            continue
        kind = value.__class__.__name__
        if kind in ("module", "function", "type", "builtin_function_or_method", "ABCMeta"):
            continue
        shape = getattr(value, "shape", None)
        if shape is not None:
            note = "x".join(str(s) for s in shape) + " " + str(getattr(value, "dtype", ""))
        elif isinstance(value, (list, tuple, dict, set)):
            note = "len=%d" % len(value)
        elif isinstance(value, (int, float, str, bool)):
            note = repr(value)[:60]
        else:
            note = ""
        rows.append({"name": name, "type": kind, "value": note.strip()})
    return rows[:limit] or {"count": 0}


def _files(path=".", limit=100):
    rows = []
    for entry in sorted(os.scandir(path), key=lambda e: e.name):
        if entry.name == ".kb":
            continue
        info = entry.stat(follow_symlinks=False)
        rows.append({"name": entry.name + ("/" if entry.is_dir() else ""), "bytes": info.st_size,
                     "modified": time.strftime("%m-%d %H:%M", time.localtime(info.st_mtime))})
    return rows[:limit] or {"count": 0}


probe("system", desc="GPU, RAM, disk usage")(lambda: _system(0))
probe("vars", desc="names, types, shapes of kernel variables")(_vars)
probe("files", desc="files in a folder (path)")(_files)
probe("jobs", desc="jobs and their status")(lambda: _job_list(50) or {"count": 0})


# --------------------------------------------------------------------------- 조회

def _touch():
    _S.shell = threading.get_ident()


def _job_list(limit=20):
    keep = ("id", "name", "block", "mode", "status", "created", "start", "end", "error")
    with _S.lock:
        return [{k: j[k] for k in keep if j.get(k) is not None} for j in (_S.jobs[i] for i in _S.order[-limit:])]


def _read(boot, cursor, limit):
    """`cursor` 다음 순번부터 저널을 읽는다. (JSON 조각 목록, 마지막 순번, 남았는지)"""
    path = os.path.join(_S.root, os.path.basename(boot), "journal.jsonl")
    if not os.path.exists(path):
        return [], cursor, False
    live = boot == _S.boot
    with _S.lock:
        slot = min(cursor // INDEX_EVERY, len(_S.index) - 1) if live else 0
        offset = _S.index[slot] if live else 0
        end = _S.size if live else os.path.getsize(path)
    parts, size, last = [], 0, cursor
    with open(path, "rb") as f:
        f.seek(offset)
        while f.tell() < end:
            line = f.readline()
            if not line.endswith(b"\n"):
                break
            seq = int(line[7:line.index(b",")])      # {"seq":N,...
            if seq <= cursor:
                continue
            if parts and size + len(line) > limit:
                return parts, last, True
            parts.append(line[:-1].decode("utf-8", "replace"))
            size += len(line)
            last = seq
    return parts, last, False


def _print_frame(body):
    out = sys.stdout
    original = getattr(sys.modules.get("ipykernel.iostream"), "_kb_original", None)
    write = (lambda s: original(out, s)) if original else out.write
    if len(body) > COMPRESS_OVER:
        packed = zlib.compress(body.encode("utf-8"), 6)[2:-4]       # raw deflate
        write("<<KB1z %s KB1z>>\n" % base64.b64encode(packed).decode())
    else:
        write("<<KB1 %s KB1>>\n" % body)
    out.flush()


def poll(cursor=0, boot=None, limit=FRAME_LIMIT):
    """현재 상태와 `cursor` 이후의 새 기록을 출력한다. 이전 부팅의 남은 기록도 읽을 수 있다."""
    _touch()
    boot = boot or _S.boot
    # 상태를 먼저 정하고 기록을 읽는다. 순서가 반대면 완료로 보이는데 마지막 기록이 빠질 수 있다.
    system = _system()
    with _S.lock:
        state = {
            "boot": _S.boot, "uptime": round(time.time() - _S.started, 1), "seq": _S.seq,
            "job": _S.current, "queued": len(_S.queue), "jobs": _job_list(), "blocks": _block_state(),
            "probes": [{"name": n, "every": p["every"], "desc": p["desc"]} for n, p in _S.probes.items()],
            "system": system, "full": _S.full, "time": time.time(),
        }
    records, last, more = _read(boot, cursor, limit)
    head = _dumps(_clean({"v": PROTOCOL, "kind": "poll", "boot": boot, "from": cursor, "to": last,
                          "more": more, "state": state}))
    _print_frame(head[:-1] + ',"records":[' + ",".join(records) + "]}")


def query(name, **args):
    """프로브를 실행하고 결과를 출력한다."""
    _touch()
    started = time.time()
    records = _call_probe(name, args)
    _print_frame(_dumps({"v": PROTOCOL, "kind": "query", "name": name, "ts": round(started, 3),
                         "records": records}))


def reply(value):
    """데몬이 보낸 제어 호출의 결과를 출력한다."""
    _print_frame(_dumps({"v": PROTOCOL, "kind": "reply", "value": _clean(value)}))


def fetch(ref, offset=0, limit=512 * 1024):
    """이미지 등 첨부 파일을 나눠 출력한다."""
    _touch()
    path = os.path.join(_S.dir, "files", os.path.basename(ref))
    for boot in os.listdir(_S.root):                # 재시작 전에 만든 파일도 찾는다
        if not os.path.exists(path):
            path = os.path.join(_S.root, boot, "files", os.path.basename(ref))
    with open(path, "rb") as f:
        f.seek(offset)
        chunk = f.read(limit)
    _print_frame(_dumps({"v": PROTOCOL, "kind": "file", "ref": ref, "offset": offset,
                         "size": os.path.getsize(path), "base64": base64.b64encode(chunk).decode()}))


# --------------------------------------------------------------------------- 파일 관리

def _resolve(path):
    return os.path.abspath(os.path.expanduser(path or "."))


def _protected(path):
    """지우거나 옮기면 커널 전체가 망가지는 위치."""
    real, here = os.path.realpath(path), os.path.realpath(os.getcwd())
    keep = [here, os.path.realpath(_S.root), os.path.realpath(os.path.expanduser("~"))]
    return os.path.dirname(real) == real or any(k == real or k.startswith(real + os.sep) for k in keep) \
        or real.startswith(os.path.realpath(_S.root) + os.sep)


def _entry(path, name=None):
    info = os.stat(path) if os.path.exists(path) else os.lstat(path)
    folder = os.path.isdir(path)
    return {"name": name or os.path.basename(path), "dir": folder, "bytes": 0 if folder else info.st_size,
            "modified": round(info.st_mtime, 3), "link": os.path.islink(path)}


def _list(path):
    path, rows = _resolve(path), []
    for item in os.scandir(path):
        if item.name == ".kb":
            continue
        try:
            rows.append(_entry(item.path))
        except OSError:
            continue
    rows.sort(key=lambda r: (not r["dir"], r["name"].lower()))
    places = [os.getcwd()] + [p for p in ("/kaggle/input", "/kaggle/working", "/content", "/content/drive/MyDrive")
                              if os.path.isdir(p)]
    return {"path": path, "parent": os.path.dirname(path), "entries": rows[:5000], "count": len(rows),
            "writable": os.access(path, os.W_OK), "free": shutil.disk_usage(path).free,
            "places": list(dict.fromkeys(places))}


def _walk(path, limit=5000):
    """폴더를 내려받을 때 쓰는 파일 목록. 이름은 폴더 기준 상대 경로다."""
    path, rows = _resolve(path), []
    if not os.path.isdir(path):
        return {"path": path, "dir": False, "files": [_entry(path)]}
    for folder, names, files in os.walk(path):
        names[:] = [n for n in names if n != ".kb"]
        for name in files:
            full = os.path.join(folder, name)
            if os.path.isfile(full):
                rows.append(_entry(full, os.path.relpath(full, path)))
            if len(rows) > limit:
                raise ValueError("more than %d files; zip the folder first" % limit)
    return {"path": path, "dir": True, "files": rows}


def _free_name(path):
    if os.path.lexists(path):
        raise FileExistsError("already exists: %s" % path)
    return path


def _delete(paths):
    paths = [_resolve(p) for p in paths]
    for path in paths:                              # 일부만 지워지지 않도록 먼저 모두 확인한다
        if _protected(path):
            raise PermissionError("protected location: %s" % path)
        if not os.path.lexists(path):
            raise FileNotFoundError("not found: %s" % path)
    for path in paths:
        if os.path.isdir(path) and not os.path.islink(path):
            shutil.rmtree(path)
        else:
            os.remove(path)
    return len(paths)


def _rename(path, to):
    path, to = _resolve(path), _resolve(to)
    if _protected(path):
        raise PermissionError("protected location: %s" % path)
    os.rename(path, _free_name(to))
    return to


def _mkdir(path):
    os.makedirs(_free_name(_resolve(path)))
    return _resolve(path)


def _check(paths):
    """올리기 전에 같은 이름이 있는지 확인한다."""
    return [p for p in map(_resolve, paths) if os.path.lexists(p)]


def _write(path, token, offset, data, size):
    """조각을 임시 파일에 이어 쓰고 다 모이면 제자리로 옮긴다. 같은 조각이 다시 와도 결과가 같다."""
    path = _resolve(path)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    part = "%s.%s.kbpart" % (path, token)
    raw = base64.b64decode(data)
    if offset + len(raw) >= size and not os.path.exists(part) and offset > 0:
        if os.path.exists(path) and os.path.getsize(path) == size:
            return size                             # 응답만 유실된 마지막 조각
    with open(part, "r+b" if os.path.exists(part) else "wb") as f:
        f.seek(0, os.SEEK_END)
        if offset > f.tell():
            raise ValueError("missing data before %d" % offset)
        f.seek(offset)
        f.write(raw)
        f.truncate()
    if offset + len(raw) >= size:
        os.replace(part, path)
    return offset + len(raw)


def _discard(path, token):
    part = "%s.%s.kbpart" % (_resolve(path), token)
    if os.path.exists(part):
        os.remove(part)


def _marker(make):
    """HTTP 파일 전송이 가능한지 데몬이 확인할 때 잠깐 두는 작은 파일."""
    path = os.path.join(os.getcwd(), "kb-probe-%s.txt" % _S.boot)
    if make:
        with open(path, "w") as f:
            f.write(_S.boot)
    elif os.path.exists(path):
        os.remove(path)
    return path


_FILE_ACTIONS = {"list": _list, "walk": _walk, "delete": _delete, "rename": _rename, "mkdir": _mkdir,
                 "check": _check, "write": _write, "discard": _discard, "marker": _marker}


def files(action, *args):
    """파일 요청을 처리한다. 오류도 응답으로 돌려줘 데몬이 연결 문제와 구분할 수 있게 한다."""
    _touch()
    try:
        reply({"ok": _FILE_ACTIONS[action](*args)})
    except (OSError, ValueError) as error:
        reply({"error": "%s" % (error.strerror + ": " + str(error.filename) if getattr(error, "strerror", None)
                                and error.filename else error)})


def read(path, offset=0, limit=512 * 1024):
    """파일 조각을 출력한다. HTTP 전송을 쓸 수 없을 때의 경로다."""
    _touch()
    path = _resolve(path)
    try:
        with open(path, "rb") as f:
            f.seek(offset)
            chunk = f.read(limit)
        _print_frame(_dumps({"v": PROTOCOL, "kind": "file", "ref": path, "offset": offset,
                             "size": os.path.getsize(path), "base64": base64.b64encode(chunk).decode()}))
    except OSError as error:
        reply({"error": "%s: %s" % (error.strerror, path)})


def _install(source):
    """데몬이 주입할 때 한 번 호출한다."""
    _touch()
    _open_journal()
    _patch_streams()
    ip = _ip()
    if ip:
        _patch_display(ip)
        ip.user_ns["kb"] = sys.modules["kb"]
    if _S.fork_pipe is None:
        _S.fork_pipe = os.pipe()
        threading.Thread(target=_fork_reader, args=(_S.fork_pipe[0],), daemon=True).start()
    library = os.path.join(_S.root, "lib")
    os.makedirs(library, exist_ok=True)
    with open(os.path.join(library, "kb.py"), "w", encoding="utf-8") as f:
        f.write(source)                             # process 작업에서 `import kb`로 쓴다
