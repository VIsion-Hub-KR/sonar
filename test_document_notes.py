"""Isolated Swift document pipeline regression test. Run python3 test_document_notes.py."""
from pathlib import Path
import subprocess
import sys
import tempfile

from build_echo import build_echo

ROOT = Path(__file__).resolve().parent
# No credentials, live transcripts, post-document hook or AI clients are needed.
BRIDGE = r'''
from pathlib import Path
import json, sys, time
prompt = sys.stdin.read()
case = Path("scenario").read_text()
retry = "직전 응답 오류" in prompt
if prompt.startswith("[메모 의도 분석]"):
    stage = "A"
    data = json.loads(prompt.split("\n직전 응답 오류", 1)[0].splitlines()[-1])
    assert len(data["notes"]) == 2 and len(data["transcript"]) == 3
    assert data["notes"][0]["near"] == [3] and data["transcript"][0]["text"] == "멀리 있는 근거"
    items = [{"note":1,"intent":"첫 조건","sources":[1]},
             {"note":1,"intent":"두 번째 조건","sources":[2]},
             {"note":2,"intent":"확인할 가격","sources":[]}]
    if case == "badSource": items[0]["sources"] = [99]
    if case == "retryPlan" and not retry: items.pop()
    answer = json.dumps({"items":items})
elif prompt.startswith("[메모 반영 검사]"):
    stage = "R"
    data = json.loads(prompt.split("\n직전 응답 오류", 1)[0].splitlines()[-1])
    assert len(data["sections"]) == 2 and data["evidence"][0]["id"] == "far"
    checks = [{"item":1,"result":"covered","detail":"첫 번째 근거가 여기에 있다"},
              {"item":2,"result":"added","section":1,"detail":"빠진 조건을 보완한다."},
              {"item":3,"result":"unverified","detail":"전사에 가격 정보가 없다."}]
    if case == "retryReview" and not retry: checks.pop()
    if case == "badQuote": checks[0]["detail"] = "가짜 인용"
    if case == "duplicate": checks[1]["item"] = 1
    if case == "badSection": checks[1]["section"] = 7
    if case == "unsupported": checks[2] = {"item":3,"result":"added","section":1,"detail":"가격을 추측한다."}
    answer = json.dumps({"checks":checks})
else:
    stage = "D"
    if case != "empty": assert '"note_focus"' in prompt and "가격" not in prompt and "첫 조건과 두 번째 조건" in prompt
    answer = "## 개요\n설명\n## 주요 학습 포인트\n첫 번째 근거가 여기에 있다\n## 요약\n### 1. 조건\n"
    answer += "기존 설명을 보존한다. " * 20 + "\n~~~\n### 건너뛸 예시\n~~~\n### 2. 적용\n마지막 설명"
with open("calls","a") as f: f.write(stage)
time.sleep(.05)
print(json.dumps({"text":answer}))
'''

CHECK = r'''
import Foundation

@main struct CheckDocumentNotes {
    @MainActor static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let cases = ["normal":"ADR","retryPlan":"AADR","retryReview":"ADRR","empty":"D",
                     "badQuote":"ADRR","duplicate":"ADRR","badSection":"ADRR","badSource":"AA",
                     "unsupported":"ADRR","edit":"A","switch":"ADR"]
        for (name, expected) in cases.sorted(by: { $0.key < $1.key }) {
            let run = root.appendingPathComponent(name, isDirectory: true)
            var s = LectureSession()
            s.title = "사용자 제목"
            s.document = "기존 문서"
            s.paragraphs = [
                Paragraph(id:"far", start:0, end:5, text:"수정 전", editedText:"멀리 있는 근거"),
                Paragraph(id:"other", start:30, end:50, text:"두 번째 근거"),
                Paragraph(id:"near", start:895, end:905, text:"다른 주제")]
            s.personalNotes = [PersonalNote(elapsed:0, text:"  "), PersonalNote(elapsed:1, text:"삭제", deletedAt:2)]
            if name != "empty" {
                s.personalNotes?.append(PersonalNote(elapsed:900, text:"첫 조건과 두 번째 조건"))
                s.personalNotes?.append(PersonalNote(elapsed:910, text:"가격은?"))
            }
            try LectureStore.save(s, in:run)
            let model = LectureModel(testProject:root, testRun:run, testSession:s)
            let calls = root.appendingPathComponent("calls")
            try Data().write(to:calls)
            try name.write(to:root.appendingPathComponent("scenario"),atomically:true,encoding:.utf8)
            await model.requestDocument()
            if name == "edit" { model.session.personalNotes?[2].text = "새 메모" }
            if name == "switch" { model.run = root.appendingPathComponent("other"); model.session = LectureSession() }
            for _ in 0..<500 {
                if model.documentTokens.isEmpty { break }
                try await Task.sleep(nanoseconds:20_000_000)
            }
            let saved = try LectureStore.load(run)
            let sequence = try String(contentsOf:calls,encoding:.utf8)
            precondition(model.documentStages.isEmpty && sequence == expected, name + sequence + model.aiError)
            precondition(saved.title == s.title)
            if ["normal","retryPlan","retryReview","switch"].contains(name) {
                precondition(saved.documentGenerationState == "complete")
                let review = saved.documentNoteReview!
                precondition(review.items.map(\.result) == ["covered","added","unverified"])
                precondition(review.items[0].sourceIDs == ["far"])
                precondition(saved.document.contains("빠진 조건을 보완한다.\n\n### 2. 적용"))
                precondition(!saved.document.contains("가격") && saved.document.contains("기존 설명을 보존한다."))
                if name == "switch" { precondition(model.session.document.isEmpty) }
            } else if name == "empty" {
                precondition(saved.documentGenerationState == "complete" && saved.documentNoteReview == nil)
            } else {
                precondition(saved.documentGenerationState == "failed" && saved.document == s.document)
                if name == "edit" { precondition(saved.personalNotes?[2].text == "새 메모") }
            }
            print("PASS",name,sequence)
        }
    }
}
'''


def main():
    with tempfile.TemporaryDirectory(prefix="sonar-notes-") as folder:
        project = Path(folder)
        for source in ROOT.glob("*.swift"):
            text = source.read_text().replace("@main struct LectureAssistantApp:", "struct LectureAssistantApp:")
            (project/source.name).write_text(text)
        (project/"Check.swift").write_text(CHECK)
        (project/"ai_bridge.py").write_text(BRIDGE)
        python = project/".venv/bin/python"
        python.parent.mkdir(parents=True)
        python.symlink_to(sys.executable)
        template = project/"100 Docs/최종 문서 프롬프트.md"
        template.parent.mkdir()
        template.write_text("<Transcript>\n\n</Transcript>")
        binary = project/"check"
        subprocess.run(["swiftc", "-j", "5", "-DDEBUG", "-parse-as-library", "-target", "arm64-apple-macos15.0",
                        *project.glob("*.swift"), *build_echo(ROOT, project), "-o", binary], check=True)
        subprocess.run([binary, project], check=True)


if __name__ == "__main__":
    main()
