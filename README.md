# Sonar

듣는 동안 논리의 빈틈을 탐지해, 지금 던질 질문을 미리 준비해 주는 Mac 앱입니다.

강의와 미팅을 들으며 음성과 화면을 이 Mac에서 기록합니다. 실시간 기록·누적 요약·추천 질문·AI 대화·시간 메모를 하나의 문서로 연결합니다.

## 왜 Sonar인가

소나(SONAR, Sound Navigation And Ranging)는 소리로 눈에 보이지 않는 물속을 읽는 장비입니다. 음파를 듣고 해석해 수면 아래의 지형과 물체를 그리고, 부딪히기 전에 방향을 정하게 합니다.

이 앱이 하는 일이 같습니다. 강의나 미팅의 말소리를 듣고, 말의 겉면 아래에 있는 구조와 빈틈을 읽어, 지금 던질 질문을 미리 준비합니다.

### 이름에 담은 세 가지

1. **소리에서 보이지 않는 구조를 읽는다 (Sound → Mapping)**
   소나가 음파로 지형도를 그리듯, Sonar는 흘러가는 말을 받아쓰기로 쌓아 두는 데서 멈추지 않습니다. 40~60초 구간마다 주제와 요약을 세우고 전체 흐름을 누적 요약으로 묶어, 지금 어떤 논리가 어디까지 왔는지 보이게 합니다.
2. **겉말 아래의 빈틈을 찾는다 (Surface → Depth)**
   단답형 사실 확인이나 표면 요약은 수면 위만 훑는 일입니다. Sonar는 발언 아래에 있는 숨은 전제, 성립 한계, 반례, 근거 부족, 앞뒤 상충을 찾아 질문으로 띄웁니다. 질문마다 근거가 된 실제 발언을 함께 보여 줍니다.
3. **끝난 뒤 정리가 아니라 미리 대비한다 (After → Ahead)**
   기존 녹음·요약 도구가 끝난 뒤 되돌아보는 블랙박스라면, Sonar는 듣는 중에 신호를 잡는 탐지기입니다. 강의나 미팅이 끝난 뒤 요약본을 받는 것이 아니라, 진행 중에 지금 물어야 할 질문을 미리 손에 쥐게 합니다.

### 소나의 작동 원리와 기능

| 소나의 작동 원리 | Sonar의 기능 | 연결 |
|---|---|---|
| 패시브 청취 (Passive Listening) | 마이크·컴퓨터 소리 수신, 이 Mac 안에서 하는 전사 | 잠수함이 신호를 내보내지 않고 조용히 듣듯, 음성은 이 Mac 안에서만 받아씁니다. |
| 지형 스캔 (Mapping) | 실시간 기록, 누적 요약, 화면을 함께 넣은 요약 | 흘러가는 발언을 시간대별 주제와 핵심 구조로 그립니다. |
| 신호 포착 (Ping / Detection) | 추천 질문 0~3개와 근거 발언 | 억지 질문을 채우지 않습니다. 빈틈이 감지될 때만 근거와 함께 질문을 띄우고, 없으면 0개입니다. |
| 주파수 조율 (Tuning) | 내 맥락, 질문 평가 학습 | 내가 하는 일과 이 자리에서 얻고 싶은 것에 맞추고, 좋다고 체크한 질문의 형태를 다음 추천에 반영합니다. |
| 항해 일지 (Log) | 시각 메모, 답변 메모, 최종 문서, Notion 붙여넣기 | 탐지한 질문, 들은 답, 내 생각을 하나의 문서로 남깁니다. |

> **Sonar** — 말소리 속에서 지금 던질 질문을 미리 탐지합니다.

이름은 강의 전용이 아니라 강의와 미팅에 두루 쓰도록 지었습니다. 처음 이름은 "강의 도우미"였습니다. 코드 품질 도구 SonarQube와는 관계가 없습니다.

## 기능

| 단계 | 하는 일 |
|---|---|
| 듣기 | 마이크와 컴퓨터 소리를 받아 이 Mac에서 한국어로 전사합니다. 에코 제거, 화면 캡처, 전체 녹음 저장. |
| 정리 | 40~60초 구간마다 주제와 요약을 쌓는 실시간 기록, 핵심 3개와 주제별 누적 요약, 화면을 함께 넣은 요약. |
| 묻기 | 발언의 숨은 전제·한계·반례를 찌르는 추천 질문(근거 발언 포함), 내 맥락 반영, 질문 평가 학습, AI 대화. |
| 적기 | ⌘Enter로 녹음 시각이 붙는 메모, 떠 있는 메모 창, 메모를 반영한 최종 문서. |
| 남기기 | Notion 서식 붙여넣기, 기록 링크, 녹음 재생과 구간 강조, 본문 검색. |

## 요구 사항

- Apple Silicon Mac, macOS 15 이상 (macOS 26에서는 SpeechAnalyzer 사용)
- Xcode 명령줄 도구(`swiftc`, `clang`, `make`), [uv](https://docs.astral.sh/uv/)와 Python 3.12
- 요약·질문·대화: 구독 중인 [Codex CLI](https://developers.openai.com/codex/cli) 또는 [Claude Code](https://code.claude.com/docs/en/setup) 로그인. API 키를 쓰지 않습니다.

## 빌드와 설치

```bash
uv venv --python 3.12 .venv && VIRTUAL_ENV=$PWD/.venv uv pip install --no-deps -r requirements-vad.txt   # 말소리 감지 런타임
python3 build.py           # 300 Outputs/Sonar.app 생성
python3 install_app.py     # /Applications/Sonar.app 설치
```

- 처음 빌드할 때 로컬 서명 인증서를 만들어 키체인에 넣습니다(`local_signing.py`). 화면·마이크 권한을 빌드마다 다시 받지 않기 위해서입니다.
- 메모 편집기를 고쳤다면 `200 Work/Editor`에서 다시 빌드합니다(`build_editor.py`).
- 기록은 이 폴더의 `200 Work/Runs/`에 저장됩니다. 저장소에는 포함하지 않습니다.

## 배포용 .dmg 만들기 (관리자용)

다른 Mac에서 바로 열리는 설치 파일을 만듭니다. Python을 앱에 넣으므로 받는 사람은 개발 도구가 필요 없습니다. 요약·질문·대화에는 여전히 Codex CLI 또는 Claude Code 로그인이 필요합니다.

1. [Apple Developer Program](https://developer.apple.com/programs/)에 가입하고 `Developer ID Application` 인증서를 키체인에 설치합니다.
2. 공증 프로필을 한 번 등록합니다: `xcrun notarytool store-credentials sonar-notary`
3. 공개용 사본에서 위의 `.venv`를 만든 뒤 `python3 build.py --release`를 실행합니다. 서명·공증을 마친 `300 Outputs/Sonar-<버전>.dmg`가 나옵니다.

`python3 build.py --release --test`는 인증서 없이 포장만 시험합니다. 이 파일은 다른 Mac에서 차단되므로 배포하지 않습니다. 배포본의 기록은 `~/Library/Application Support/Sonar/`에 저장됩니다.

## 데이터 처리

- 음성 전사는 Mac 안에서 처리합니다.
- 요약·질문·대화에는 선택한 AI 서비스로 전사 텍스트를 보냅니다. 화면 요약을 켜면 선택한 화면 이미지도 보냅니다.
- 최종 문서를 저장하면 화면 이미지와 전사용 음성 조각을 지웁니다. 녹음본은 남깁니다.
- [LAME](https://lame.sourceforge.io/)(`brew install lame`)이 있으면 녹음본을 64kbps MP3로 줄여 보관합니다. WAV보다 약 75% 작습니다. 없으면 WAV를 그대로 둡니다.

## 포함한 외부 코드

- [marked](https://github.com/markedjs/marked) — `200 Work/Vendor/marked` (라이선스 동봉)
- [SpeexDSP](https://gitlab.xiph.org/xiph/speexdsp) 1.2.1 — `200 Work/Vendor/speexdsp` (COPYING 동봉)
- 메모 편집기 의존성 라이선스 — `200 Work/Editor/dist/editor-LICENSES.txt`
