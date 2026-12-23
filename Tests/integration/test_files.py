"""원격 파일 관리와 전송. 삭제는 이 테스트가 임시 폴더에 만든 항목에만 실행한다.

보호 위치(`/`, 홈 등)는 판정 함수의 결과만 확인한다. 로컬 Jupyter로 시험하므로 실제 삭제 요청을 보내면 안 된다.
"""
import hashlib, os, pathlib, time, unicodedata
import pytest
from test_system import World


def digest(path): return hashlib.sha256(pathlib.Path(path).read_bytes()).hexdigest()


def tree(root):
    return {unicodedata.normalize("NFC", str(f.relative_to(root))): f.read_bytes() for f in root.rglob("*") if f.is_file()}


@pytest.fixture
def make(request):
    worlds = []
    def build(http=True):
        w = World(colab=True); worlds.append(w)
        if not http: w.env["KBEAT_NO_HTTP_FILES"] = "1"
        w.cli("connect", input=w.url.split("?")[0])
        return w
    yield build
    for w in worlds: w.close()


@pytest.mark.parametrize("http", [True, False])
def test_round_trip(make, http):
    w = make(http)
    kernel = w.dir / "kernel"
    big = w.ws / "큰 파일 #1.bin"; big.write_bytes(os.urandom(5_300_000 if http else 3_000_000))
    out = w.cli("files", "action=upload", f"path={big}", "to=in/sub")
    assert digest(kernel / "in/sub" / big.name) == digest(big), out
    assert "Already exists" in w.cli("files", "action=upload", f"path={big}", "to=in/sub", ok=False)
    assert big.name in w.cli("files", "path=in/sub")
    w.cli("files", "action=download", f"path=in/sub/{big.name}", "to=got")
    assert digest(w.ws / "got" / big.name) == digest(big)
    assert "Already exists" in w.cli("files", "action=download", f"path=in/sub/{big.name}", "to=got", ok=False)
    folder = w.ws / "folder"; (folder / "a/b").mkdir(parents=True)
    (folder / "a/b/x.txt").write_text("x"); (folder / "empty.txt").write_text(""); (folder / "한글.txt").write_text("가")
    assert "3 files" in w.cli("files", "action=upload", f"path={folder}")
    assert "3 files" in w.cli("files", "action=download", "path=folder", "to=back")
    assert tree(folder) == tree(w.ws / "back/folder") == {"a/b/x.txt": b"x", "empty.txt": b"", "한글.txt": "가".encode()}
    assert "한글.txt" in os.listdir(kernel / "folder")         # 자모가 풀리지 않은 이름 그대로여야 한다
    left = [f.name for root in (kernel, w.ws) for f in root.rglob("*") if "kbpart" in f.name or "kb-probe" in f.name]
    assert not left


def test_manage(make):
    w = make()
    def ask(m, **p): return w.raw(m, p)
    def names(p=None): return [e["name"] for e in ask("files.list", **({"path": p} if p else {}))["result"]["entries"]]
    w.cli("run", "code=import os\nos.makedirs('d/e'); open('d/f.txt','w').write('hi'); os.makedirs('keep')")
    assert names() == ["d", "keep"]
    assert ask("files.rename", path="d/f.txt", to="d/g.txt")["result"] is True and names("d") == ["e", "g.txt"]
    assert "exists" in ask("files.rename", path="d/g.txt", to="d/e")["error"]
    ask("files.mkdir", path="new"); assert "new" in names()
    assert "not found" in ask("files.delete", paths=["d", "nothing"])["error"] and "d" in names()   # 하나라도 틀리면 아무것도 안 지운다
    ask("files.delete", paths=["d", "new"]); assert names() == ["keep"]
    assert "No such file" in ask("files.list", path="nope")["error"]
    out = w.cli("run", "code=import os\n[kb._protected(p) for p in ('/', os.path.expanduser('~'), os.getcwd(), os.path.dirname(os.getcwd()), '.kb', '.kb/lib', 'keep')]")
    assert "[True, True, True, True, True, True, False]" in out


def test_cancel_and_status_during_transfer(make):
    w = make(http=False)
    w.cli("run", "code=import os; open('big.bin','wb').write(os.urandom(30_000_000)); 1")
    t = w.raw("files.download", {"path": "big.bin", "folder": str(w.ws)})["result"]
    time.sleep(2)
    start = time.time(); assert "RAM" in w.cli("status"); assert time.time() - start < 2
    w.raw("files.cancel", {"id": t["id"]})
    assert w.raw("files.wait", {"id": t["id"], "timeout": 10})["result"]["state"] == "cancelled"
    assert not [f for f in w.ws.iterdir() if "big" in f.name]
