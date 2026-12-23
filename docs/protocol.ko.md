# KBP/1 통신 규격

[English](protocol.md)

커널에서 나오는 모든 정보는 **레코드** 하나의 형식을 쓴다. 커널 런타임이 레코드를 저널에 순번대로 적고, 데몬이 `kb.poll()`을 실행해 새 레코드를 읽는다.

## 레코드

```json
{"seq":1043,"ts":1766480000.12,"job":"j7","type":"metric","src":"resnet50",
 "level":"info","step":120,"total":5000,"tags":{"fold":1},"data":{"loss":0.3421,"val/acc":0.912}}
```

| 필드 | 필수 | 뜻 |
|---|---|---|
| `seq` | 예 | 커널이 켜진 뒤의 순번. 1부터 빈틈없이 증가한다 |
| `ts` | 예 | 유닉스 시각(초) |
| `type` | 예 | 아래 표의 종류 |
| `data` | 예 | 종류별 내용(객체) |
| `job` | | 기록을 남긴 작업 |
| `src` | | 출처. 모델 이름, 표 이름, `stdout`, `stderr`, `worker` |
| `level` | | `debug`, `info`, `warn`, `error` |
| `step`, `total` | | 현재 스텝과 전체 스텝(정수) |
| `tags` | | 같은 지표를 나누는 기준. 예: `{"fold": 1}` |

`NaN`과 무한대는 JSON에 없으므로 문자열 `"NaN"`, `"Infinity"`, `"-Infinity"`로 적는다. 그래프에서는 끊긴 구간이 된다.

## 종류

| type | data |
|---|---|
| `log` | `text` |
| `metric` | `지표 이름: 숫자`. `val/loss`처럼 `/`로 묶으면 `loss`와 같은 그래프에 그린다 |
| `progress` | `n`, `total`, 선택: `elapsed`, `eta`, `rate` |
| `phase` | `text` |
| `params` | 자유로운 키와 값 |
| `table` | `columns`, `rows`, `count`(자르기 전 행 수). 최대 500행 |
| `image` | `ref`, `mime`, `bytes`. 본문은 `kb.fetch(ref)`로 받는다 |
| `text` | `text` |
| `artifact` | `path`, `bytes` |
| `job` | `name`, `mode`, `status`, `seconds` |
| `error` | `name`, `message`, `frames`, `traceback` |
| `x.<이름>` | 자유. 키-값으로 표시한다 |

받는 쪽은 모르는 `type`이나 필드를 만나도 레코드를 버리지 않는다. 새 종류는 `x.`을 붙이면 규격을 바꾸지 않고 바로 쓸 수 있다.

GPU, RAM, 디스크 사용량은 레코드가 아니라 조회 응답의 `state.system`에 담긴다.

## 기록하는 방법

```python
kb.metric("resnet50", step, total=5000, loss=loss, **{"val/acc": acc})
kb.log("메시지", level="warn")
kb.phase("전처리")
kb.progress("다운로드", n, total)
kb.params("resnet50", lr=1e-4, batch=64)
kb.table("혼동 행렬", df)
kb.image("샘플", fig)
kb.text("생성 결과", output, step=step)
kb.artifact("model.pt")
kb.emit("x.router", {"expert": 3})
```

`kb`를 불러올 수 없는 스크립트나 다른 언어에서는 한 줄을 출력한다.

```
@kb metric resnet50 120/5000 loss=0.3421 acc=0.912
@kb phase 전처리 중
@kb x.router "이름에 공백" expert=3 {"weights":[0.1,0.9]}
@kb {"type":"metric","src":"resnet50","step":120,"data":{"loss":0.3421}}
```

문법은 `@kb <type> [src] [step[/total]] key=value … [{JSON}]`이다. 읽을 수 없는 줄은 일반 `log`로 남는다.

그 밖의 출력은 자동으로 바뀐다. `print`, `logging`, 경고는 `log`, tqdm 진행률 표시줄은 `progress`(1초에 한 번), `plt.show()`는 `image`가 된다.

## 조회

데몬이 커널에서 `kb.poll(cursor)`를 실행하면 런타임이 한 줄을 출력한다.

```
<<KB1 {"v":1,"kind":"poll","boot":"a81f…","from":1042,"to":1097,"more":false,"state":{…},"records":[…]} KB1>>
```

- 16KB를 넘으면 `<<KB1z <base64> KB1z>>`로 압축한다(raw deflate).
- 기록은 한 번에 256KB까지 싣는다. `more`가 참이면 `to`부터 이어서 조회한다.
- `boot`는 커널이 켜질 때마다 바뀐다. `(boot, seq)`가 레코드의 고유 번호다.
- 상태를 먼저 정하고 기록을 읽으므로, 완료로 보이는 작업에는 마지막 출력이 항상 함께 온다.
- `state.boot`가 바뀌었으면 `kb.poll(cursor, boot=이전값)`으로 재시작 전의 남은 기록을 먼저 읽는다.

| kind | 실행 | 내용 |
|---|---|---|
| `poll` | `kb.poll(cursor)` | `state`, `records` |
| `query` | `kb.query(name, **args)` | 프로브 결과 `records` |
| `reply` | `kb.submit(jobs)`, `kb.cancel(job)`, `kb.files(동작, ...)` | `value` |
| `file` | `kb.fetch(ref, offset)`, `kb.read(path, offset, limit)` | `base64`, `size` |

`kb.submit`은 같은 작업 `id`를 한 번만 실행하므로, 응답을 받지 못했을 때 다시 보내도 안전하다.

## 파일

`kb.files(동작, ...)`이 `list`, `walk`, `rename`, `mkdir`, `delete`, `check`, `write`를 처리한다. 오류는 응답의 `{"error": "..."}`로 돌아온다.

Jupyter는 커널 출력을 초당 1MB로 제한하고 넘치면 버린다. 그래서 내려받기는 서버의 HTTP 파일 경로를 먼저 쓰고, 쓸 수 없으면 제한을 넘지 않는 속도로 `kb.read`를 쓴다. 올리기는 제한이 없는 커널 입력으로 조각을 보내 임시 파일에 모은 뒤 제자리로 옮긴다.
