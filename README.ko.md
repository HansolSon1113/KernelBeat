<p align="center"><img src="docs/images/icon.png" width="128" alt="KernelBeat 아이콘"></p>
<h1 align="center">KernelBeat</h1>
<p align="center">캐글과 Colab의 원격 Jupyter 커널을 위한 macOS 앱이자 MCP 서버입니다.<br>
커널이 무엇을 하는지 보고, 세션을 유지하고, AI가 토큰을 낭비하지 않고 커널에서 일하게 합니다.</p>
<p align="center"><a href="https://github.com/HansolSon1113/KernelBeat/releases/latest">다운로드</a> · <a href="README.md">English</a> · <a href="docs/protocol.ko.md">통신 규격</a></p>

![지표 화면](docs/images/metrics.jpg)

## 왜 만들었나

AI가 원격 노트북에서 모델을 학습시키면 진행 상황을 보려고 셀을 계속 실행합니다. 그 셀은 학습 셀이 끝나기를 기다리고, 긴 출력은 컨텍스트를 채우고, 아무도 조회하지 않으면 세션이 끝납니다.

KernelBeat은 학습을 커널의 백그라운드 작업으로 돌립니다. 맥에서 도는 작은 데몬이 커널을 조회해 출력을 모두 저장하고, 질문에는 그 사본으로 답합니다.

- **학습 중 상태 확인.** 셀이 끝나기를 기다리지 않고 바로 조회합니다.
- **빠지지 않는 로그.** 커널에서 기록마다 번호를 매깁니다. 연결이 끊겨도 멈춘 곳부터 이어 받습니다.
- **재사용 블록.** 준비 코드를 파일로 둡니다. 블록을 실행하면 바뀌었거나 아직 실행되지 않은 상위 블록만 실행되므로 AI가 다시 보낼 필요가 없습니다.
- **짧은 응답.** MCP 도구 9개가 각각 약 2KB로 답합니다. 전체 로그는 맥에 남습니다.
- **파일.** 커널의 파일을 탐색하고 체크포인트와 데이터를 양방향으로 옮깁니다.

![파일 화면](docs/images/files.jpg)

## 설치

Apple silicon 맥과 macOS 26 이상이 필요합니다.

1. [Releases](https://github.com/HansolSon1113/KernelBeat/releases/latest)에서 `KernelBeat-0.1.1.zip`을 받아 압축을 풀고 앱을 응용 프로그램 폴더로 옮깁니다.
2. 앱을 한 번 엽니다. Apple 공증을 받지 않은 앱이라 macOS가 막습니다.
3. **시스템 설정 > 개인정보 보호 및 보안**에서 아래로 내려가 **그래도 열기**를 누릅니다.

이 확인을 건너뛰고 싶지 않으면 [직접 빌드](#직접-빌드)하세요.

터미널에서 `kbeat` 명령을 쓰려면 다음을 실행합니다.

```bash
sudo mkdir -p /usr/local/bin
sudo ln -s /Applications/KernelBeat.app/Contents/Helpers/kbeat /usr/local/bin/kbeat
```

## 커널 연결

### 캐글

실행 중인 노트북에서 **Run > Kaggle Jupyter Server**를 열고 **VS Code Compatible URL**을 복사합니다. 앱(⌘K)이나 `kbeat connect`에 붙여넣습니다.

이 주소에는 접속 토큰이 들어 있습니다. KernelBeat은 주소를 macOS 키체인에 저장하고 로그와 MCP 응답에서 가립니다.

### Colab

구글의 [google-colab-cli](https://github.com/googlecolab/google-colab-cli)를 전용 파이썬 환경에 설치해 사용합니다. Colab이 무료 런타임의 원격 제어를 제한하므로 유료 요금제를 기준으로 만들었습니다.

```bash
kbeat colab setup
kbeat colab login
kbeat colab connect
```

`connect`는 이미 열려 있는 런타임에 붙습니다. `kbeat colab new T4`는 새 런타임을 만들며, `kbeat colab release`를 실행할 때까지 컴퓨팅 단위를 씁니다.

### 일반 Jupyter 서버

`?token=...`이 붙은 주소를 붙여넣습니다. 암호화되지 않은 `http`는 localhost에서만 됩니다.

## AI와 함께 쓰기

프로젝트에 MCP 서버를 추가합니다. Claude Code라면 `.mcp.json`입니다.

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

사용법은 서버가 AI에게 직접 알려 줍니다. `blocks/`와 `probes/`는 AI가 실행되는 폴더에서 읽습니다.

| 도구 | 하는 일 |
|---|---|
| `status` | 커널을 바로 조회해 요약 |
| `run` | 블록, 임시 코드, 셸 명령을 작업으로 실행 |
| `wait` | 작업이 끝나거나 `val/loss<0.3` 같은 조건이 될 때까지 대기 |
| `query` | 등록된 프로브 실행 |
| `logs` | 로그에서 필요한 부분만 읽기 |
| `metrics` | 마지막, 최소, 최대와 축약된 추이 |
| `blocks` | 블록과 프로브의 상태 목록 |
| `files` | 커널 폴더 목록과 파일 복사(맥에서는 프로젝트 폴더 안으로 제한) |
| `control` | 작업 중단, 셀 인터럽트, 커널 재시작 |

이 도구를 쓰는 AI는 연결된 커널에서 어떤 코드든 실행할 수 있습니다. 그래도 괜찮은 커널만 연결하세요.

## 블록

블록은 짧은 머리글이 붙은 `blocks/`의 파이썬 파일입니다.

```python
# kb: desc=모델 학습
# kb: needs=config,data   provides=model
# kb: params=epochs:3,lr:0.001   mode=thread
for step, batch in enumerate(loader):
    ...
    kb.metric("resnet50", step, total=total, loss=loss, **{"val/acc": acc})
```

`kbeat run block=train`을 실행하면 `config`와 `data`가 없거나 바뀌었을 때만 먼저 실행합니다. 커널을 재시작한 뒤에도 마지막 블록만 실행하면 앞 단계가 모두 복원됩니다.

`mode=thread`는 블록끼리 변수를 공유합니다. `mode=process`는 따로 실행되며, 멀티 GPU 학습이나 메인 스레드가 필요한 라이브러리에 씁니다.

## 프로브

프로브는 실행 중인 커널의 상태를 알려 주는 `probes/`의 함수입니다.

```python
@kb.probe("samples", every=30, desc="최근 예측")
def samples():
    return predictions.head(10)
```

`every`를 지정한 프로브는 앱이 보이는 동안 Results 화면에서 자동으로 갱신됩니다.

## 로그

`print`, `logging`, tqdm 진행률, `plt.show()`는 코드를 바꾸지 않아도 수집됩니다. 그래프를 그리려면 `kb.metric`을 부르거나, `kb`를 불러올 수 없는 스크립트에서 한 줄을 출력합니다.

```
@kb metric resnet50 120/5000 loss=0.3421 acc=0.912
```

모든 기록 종류는 [통신 규격](docs/protocol.ko.md)에 있습니다.

## 알아 둘 점

- **할당량.** 조회는 유휴 세션을 유지하고, 유휴 세션은 GPU 할당량이나 컴퓨팅 단위를 계속 씁니다. 설정에서 일정 시간 뒤 조회를 멈추게 할 수 있습니다.
- **닫기.** 창을 닫으면 앱이 종료됩니다. 커널이 연결되어 있으면 데몬은 남아 세션을 유지합니다. `kbeat down`이나 **Kernel > Quit and Stop Daemon**으로 끕니다.
- **잠자기.** 커널이 연결된 동안 맥은 잠들지 않습니다. 덮개를 닫으면 잠듭니다.
- **큰 파일.** 제공자가 HTTP 내려받기를 막으면 커널을 거쳐 초당 약 0.6MB로 받습니다.
- **언어.** 기본은 영어입니다. 설정이나 `kbeat language ko`로 한국어로 바꿉니다.
- **데이터.** 로그는 `~/Library/Application Support/KernelBeat`에 저장됩니다. 연결한 커널 말고는 어디로도 보내지 않습니다.

## 현재 상태

0.1.1은 초기 버전입니다. 연결, 상태 조회, 파일 목록은 실제 캐글 세션에서 확인했습니다. 나머지는 로컬 Jupyter 서버로, Colab은 가짜 어댑터로만 시험했습니다. 써 본 결과를 [Issues](https://github.com/HansolSon1113/KernelBeat/issues)에 알려 주시면 도움이 됩니다. 올리는 내용에서 토큰은 지워 주세요.

KernelBeat은 Kaggle, Google과 관련이 없습니다.

## 직접 빌드

Metal 도구가 설치된 Xcode 26.6이 필요합니다.

```bash
xcodebuild -downloadComponent MetalToolchain
scripts/release.sh
open dist/KernelBeat.app
```

Xcode를 업데이트한 뒤 다운로드가 실패하면 먼저 `sudo xcodebuild -runFirstLaunch`를 실행하세요. 테스트 방법은 [영문 README](README.md#tests)에 있습니다.

## 라이선스

[MIT](LICENSE). 포함된 오픈소스는 [ThirdPartyNotices.txt](App/KernelBeat/ThirdPartyNotices.txt)에 있습니다.
