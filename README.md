# Sonar

듣는 동안 논리의 빈틈을 탐지해, 지금 던질 질문을 미리 준비해 주는 Mac 앱입니다.

강의와 미팅을 들으며 음성과 화면을 이 Mac에서 기록합니다. 실시간 기록·누적 요약·추천 질문·AI 대화·시간 메모를 하나의 문서로 연결합니다.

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

## 데이터 처리

- 음성 전사는 Mac 안에서 처리합니다.
- 요약·질문·대화에는 선택한 AI 서비스로 전사 텍스트를 보냅니다. 화면 요약을 켜면 선택한 화면 이미지도 보냅니다.

## 포함한 외부 코드

- [marked](https://github.com/markedjs/marked) — `200 Work/Vendor/marked` (라이선스 동봉)
- [SpeexDSP](https://gitlab.xiph.org/xiph/speexdsp) 1.2.1 — `200 Work/Vendor/speexdsp` (COPYING 동봉)
- 메모 편집기 의존성 라이선스 — `200 Work/Editor/dist/editor-LICENSES.txt`
