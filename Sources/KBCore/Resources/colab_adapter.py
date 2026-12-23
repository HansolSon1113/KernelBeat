"""구글 공식 google-colab-cli로 로그인과 런타임 조회만 처리하고 결과를 JSON 한 줄로 돌려준다.

커널 통신은 하지 않는다. 데몬이 전용 가상환경의 파이썬으로 실행한다.
사용법: colab_adapter.py login | list | new <가속기> | stop <endpoint>
"""
import json
import sys


def runtime(a, accelerator=None):
    info = a.runtime_proxy_info
    kind = getattr(a, "accelerator", None) or accelerator
    return {"id": a.endpoint, "accelerator": getattr(kind, "value", kind) or "NONE", "url": info.url,
            "token": info.token, "expires_in": info.token_expires_in_seconds}


def main(args):
    from colab_cli.client import Accelerator, TooManyAssignmentsError, Variant
    from colab_cli.common import state

    action = args[0]
    try:
        if action == "login":
            state.client.list_assignments()
            return {"ok": True}
        if action == "list":
            return {"runtimes": [runtime(a) for a in state.client.list_assignments()]}
        if action == "new":
            import uuid
            accelerator = Accelerator(args[1])
            variant = (Variant.DEFAULT if accelerator == Accelerator.NONE else
                       Variant.TPU if accelerator.value.startswith("V") else Variant.GPU)
            made = state.client.assign(uuid.uuid4(), variant, None if accelerator == Accelerator.NONE else accelerator)
            return {"runtimes": [runtime(made, accelerator)]}
        if action == "stop":
            state.client.unassign(args[1])
            return {"ok": True}
        return {"error": "unknown", "message": action}
    except EOFError:            # 데몬은 표준 입력 없이 실행하므로 로그인이 필요하면 여기로 온다
        return {"error": "login"}
    except TooManyAssignmentsError:
        return {"error": "too_many"}
    except Exception as error:
        return {"error": "failed", "message": "%s: %s" % (type(error).__name__, str(error)[:300])}


if __name__ == "__main__":
    out = sys.stdout
    sys.stdout = sys.stderr     # 라이브러리의 안내 문구가 JSON에 섞이지 않게 한다
    out.write(json.dumps(main(sys.argv[1:])) + "\n")
