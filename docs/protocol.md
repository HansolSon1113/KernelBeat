# KBP/1 protocol

[한국어](protocol.ko.md)

Everything that comes out of the kernel uses one format, the **record**. The kernel runtime writes records to a journal in order, and the daemon runs `kb.poll()` to read the new ones.

## Record

```json
{"seq":1043,"ts":1766480000.12,"job":"j7","type":"metric","src":"resnet50",
 "level":"info","step":120,"total":5000,"tags":{"fold":1},"data":{"loss":0.3421,"val/acc":0.912}}
```

| Field | Required | Meaning |
|---|---|---|
| `seq` | yes | Position since the kernel started. Begins at 1 with no gaps |
| `ts` | yes | Unix time in seconds |
| `type` | yes | One of the types below |
| `data` | yes | Object whose content depends on the type |
| `job` | | Job that wrote the record |
| `src` | | Source: model name, table name, `stdout`, `stderr`, `worker` |
| `level` | | `debug`, `info`, `warn`, `error` |
| `step`, `total` | | Current and total steps (integers) |
| `tags` | | Splits one metric into several series, for example `{"fold": 1}` |

JSON has no `NaN` or infinity, so they are written as the strings `"NaN"`, `"Infinity"`, and `"-Infinity"`. Charts skip them.

## Types

| type | data |
|---|---|
| `log` | `text` |
| `metric` | `metric name: number`. Names grouped with `/`, such as `val/loss`, share a chart with `loss` |
| `progress` | `n`, `total`, optional `elapsed`, `eta`, `rate` |
| `phase` | `text` |
| `params` | Any keys and values |
| `table` | `columns`, `rows`, `count` (rows before truncation). Up to 500 rows |
| `image` | `ref`, `mime`, `bytes`. Fetch the content with `kb.fetch(ref)` |
| `text` | `text` |
| `artifact` | `path`, `bytes` |
| `job` | `name`, `mode`, `status`, `seconds` |
| `error` | `name`, `message`, `frames`, `traceback` |
| `x.<name>` | Free form, shown as keys and values |

Readers keep records with unknown types or fields. Prefix a new type with `x.` to use it without changing the protocol.

GPU, RAM, and disk usage are not records. They are in `state.system` of the poll response.

## Writing records

```python
kb.metric("resnet50", step, total=5000, loss=loss, **{"val/acc": acc})
kb.log("message", level="warn")
kb.phase("Preprocessing")
kb.progress("download", n, total)
kb.params("resnet50", lr=1e-4, batch=64)
kb.table("confusion", df)
kb.image("samples", fig)
kb.text("generated", output, step=step)
kb.artifact("model.pt")
kb.emit("x.router", {"expert": 3})
```

Scripts that cannot import `kb`, or programs in other languages, print one line:

```
@kb metric resnet50 120/5000 loss=0.3421 acc=0.912
@kb phase Preprocessing
@kb x.router "name with spaces" expert=3 {"weights":[0.1,0.9]}
@kb {"type":"metric","src":"resnet50","step":120,"data":{"loss":0.3421}}
```

The grammar is `@kb <type> [src] [step[/total]] key=value … [{JSON}]`. Lines that do not parse stay as plain `log` records.

Other output is converted automatically: `print`, `logging`, and warnings become `log`; tqdm bars become `progress`, at most once a second; `plt.show()` becomes `image`.

## Polling

The daemon runs `kb.poll(cursor)` on the kernel, and the runtime prints one line:

```
<<KB1 {"v":1,"kind":"poll","boot":"a81f…","from":1042,"to":1097,"more":false,"state":{…},"records":[…]} KB1>>
```

- Above 16 KB the body is compressed as `<<KB1z <base64> KB1z>>` (raw deflate).
- One response carries up to 256 KB of records. When `more` is true, poll again from `to`.
- `boot` changes every time the kernel starts. `(boot, seq)` identifies a record.
- When `state.boot` differs, read what remains from before the restart with `kb.poll(cursor, boot=previous)`.
- The state is taken before the records, so a job shown as finished always comes with its last output.

| kind | Call | Content |
|---|---|---|
| `poll` | `kb.poll(cursor)` | `state`, `records` |
| `query` | `kb.query(name, **args)` | Probe result in `records` |
| `reply` | `kb.submit(jobs)`, `kb.cancel(job)`, `kb.files(action, ...)` | `value` |
| `file` | `kb.fetch(ref, offset)`, `kb.read(path, offset, limit)` | `base64`, `size` |

`kb.submit` runs each job `id` once, so resending a request after a lost response is safe.

## Files

`kb.files(action, ...)` handles `list`, `walk`, `rename`, `mkdir`, `delete`, `check`, and `write`. Errors come back as `{"error": "..."}` in the reply.

Jupyter limits kernel output to 1 MB per second and drops the rest. Downloads therefore use the server's HTTP file route when it is reachable, and fall back to `kb.read` at a pace that stays under the limit. Uploads send chunks as kernel input, which is not limited, to a temporary file that replaces the target when it is complete.
