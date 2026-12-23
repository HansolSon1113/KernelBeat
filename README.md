<p align="center"><img src="docs/images/icon.png" width="128" alt="KernelBeat icon"></p>
<h1 align="center">KernelBeat</h1>
<p align="center">A macOS app and MCP server for remote Jupyter kernels on Kaggle and Colab.<br>
See what your kernel is doing, keep its session alive, and let your AI agent work on it without wasting tokens.</p>
<p align="center"><a href="https://github.com/HansolSon1113/KernelBeat/releases/latest">Download</a> · <a href="README.ko.md">한국어</a> · <a href="docs/protocol.md">Protocol</a></p>

![Metrics page](docs/images/metrics.jpg)

## Why

When an AI agent trains models on a remote notebook, it keeps running cells just to look at progress. Those cells wait behind the training cell, long output fills the context, and the session ends when nobody is polling.

KernelBeat runs training as a background job on the kernel. A small daemon on your Mac polls the kernel, stores everything it prints, and answers questions from that copy.

- **Status during training.** Queries run right away instead of waiting for the cell to finish.
- **Nothing lost.** Records are numbered on the kernel. After a disconnect, collection resumes where it stopped.
- **Reusable blocks.** Setup code lives in files. Running a block runs only the upstream blocks that changed or have not run yet, so an agent never resends it.
- **Short answers.** Nine MCP tools reply in about 2 KB each. The full logs stay on your Mac.
- **Files.** Browse the kernel's files, and move checkpoints and datasets in both directions.

![Files page](docs/images/files.jpg)

## Install

Requires macOS 26 or later on Apple silicon.

1. Download `KernelBeat-0.1.1.zip` from [Releases](https://github.com/HansolSon1113/KernelBeat/releases/latest), unzip it, and move the app to Applications.
2. Open it once. macOS blocks it because the app is not notarized by Apple.
3. Go to **System Settings > Privacy & Security**, scroll down, and click **Open Anyway**.

If you prefer not to bypass that check, [build it yourself](#build-from-source).

To use the `kbeat` command in Terminal:

```bash
sudo mkdir -p /usr/local/bin
sudo ln -s /Applications/KernelBeat.app/Contents/Helpers/kbeat /usr/local/bin/kbeat
```

## Connect a kernel

### Kaggle

In a running notebook, open **Run > Kaggle Jupyter Server** and copy the **VS Code Compatible URL**. Paste it into the app (⌘K) or into `kbeat connect`.

The URL contains an access token. KernelBeat stores it in the macOS keychain and hides it in logs and MCP answers.

### Colab

Colab support uses Google's [google-colab-cli](https://github.com/googlecolab/google-colab-cli), installed into its own Python environment. It is intended for paid plans, because Colab restricts remote control on free runtimes.

```bash
kbeat colab setup
kbeat colab login
kbeat colab connect
```

`connect` attaches to a runtime that is already open. `kbeat colab new T4` starts one, which uses compute units until you run `kbeat colab release`.

### Any Jupyter server

Paste its URL with `?token=...`. Plain `http` is accepted only for localhost.

## Use it with an AI agent

Add the MCP server to your project. For Claude Code, that is `.mcp.json`:

```json
{
  "mcpServers": {
    "kernelbeat": {
      "command": "/Applications/KernelBeat.app/Contents/Helpers/kbeat",
      "args": ["mcp"]
    }
  }
}
```

The server explains itself to the agent. `blocks/` and `probes/` are read from the folder the agent runs in.

| Tool | What it does |
|---|---|
| `status` | Queries the kernel now and summarizes it |
| `run` | Runs a block, one-off code, or a shell command as a job |
| `wait` | Waits for a job to end, or for a condition such as `val/loss<0.3` |
| `query` | Runs a registered probe |
| `logs` | Reads the part of the logs you ask for |
| `metrics` | Last, min, max, and a condensed trend |
| `blocks` | Lists blocks and probes with their state |
| `files` | Lists kernel folders and copies files, within the project folder only |
| `control` | Cancels a job, interrupts a cell, or restarts the kernel |

An agent with these tools can run any code on the connected kernel. Connect only kernels where that is acceptable.

## Blocks

A block is a Python file in `blocks/` with a short header:

```python
# kb: desc=Train the model
# kb: needs=config,data   provides=model
# kb: params=epochs:3,lr:0.001   mode=thread
for step, batch in enumerate(loader):
    ...
    kb.metric("resnet50", step, total=total, loss=loss, **{"val/acc": acc})
```

`kbeat run block=train` runs `config` and `data` first if they are missing or changed. After a kernel restart, running the last block restores everything before it.

`mode=thread` shares variables between blocks. `mode=process` runs separately; use it for multi-GPU training and for libraries that need the main thread.

## Probes

A probe is a function in `probes/` that reports something about the running kernel:

```python
@kb.probe("samples", every=30, desc="Latest predictions")
def samples():
    return predictions.head(10)
```

Probes with `every` refresh on the Results page while the app is visible.

## Logging

`print`, `logging`, tqdm bars, and `plt.show()` are collected without changes to your code. For charts, call `kb.metric`, or print one line from a script that cannot import `kb`:

```
@kb metric resnet50 120/5000 loss=0.3421 acc=0.912
```

See the [protocol](docs/protocol.md) for every record type.

## Good to know

- **Quota.** Polling keeps an idle session alive, and an idle session keeps using your GPU quota or compute units. Settings can stop polling after a set time.
- **Closing.** Closing the window quits the app. If a kernel is connected, the daemon stays in the background to keep the session alive. Stop it with `kbeat down` or **Kernel > Quit and Stop Daemon**.
- **Sleep.** The Mac stays awake while a kernel is connected, except when you close the lid.
- **Large files.** If a provider blocks HTTP downloads, files arrive through the kernel at about 0.6 MB per second.
- **Language.** English by default. Switch to Korean in Settings or with `kbeat language ko`.
- **Data.** Logs are stored in `~/Library/Application Support/KernelBeat`. Nothing is sent anywhere except to the kernel you connect.

## Status

Version 0.1.1 is an early release. Connecting, status queries, and file listing are confirmed on a real Kaggle session. Everything else is tested against local Jupyter servers, and Colab only against a simulated adapter. Reports are welcome in [Issues](https://github.com/HansolSon1113/KernelBeat/issues). Remove tokens from anything you post.

KernelBeat is not affiliated with Kaggle or Google.

## Build from source

Requires Xcode 26.6 with the Metal toolchain.

```bash
xcodebuild -downloadComponent MetalToolchain
scripts/release.sh
open dist/KernelBeat.app
```

If the toolchain download fails after an Xcode update, run `sudo xcodebuild -runFirstLaunch` first.

### Tests

```bash
swift test
python3 -m venv Tests/.venv
Tests/.venv/bin/pip install jupyter_server ipykernel numpy matplotlib tqdm pytest pytest-xdist pytest-timeout
Tests/.venv/bin/pytest -n 4 --timeout 60 Tests/runtime
swift build && Tests/.venv/bin/pytest -n 4 --timeout 80 Tests/integration
```

## License

[MIT](LICENSE). Bundled open source software is listed in [ThirdPartyNotices.txt](App/KernelBeat/ThirdPartyNotices.txt).
