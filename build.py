#!/usr/bin/env python3
"""Build the native local app using the installed macOS SDK."""
import json
from pathlib import Path
import plistlib
import subprocess
import tempfile
import shutil
import sys
from local_signing import signing_identity

root = Path(__file__).resolve().parent
# --release makes a .dmg for other Macs; --release --test signs it ad hoc.
RELEASE = "--release" in sys.argv[1:]
if RELEASE:
    import release
    release.preflight(root, test="--test" in sys.argv[1:])
app = root / "300 Outputs/Sonar.app"
# A bare segmented Picker leaks SwiftUI observation records on every redraw and
# made long sessions lag (build84). Only SegmentedTabs in RecordingView may use it.
segmented = {source.name: source.read_text().count(".pickerStyle(.segmented)") for source in root.glob("*.swift")}
if sum(segmented.values()) != 1 or segmented.get("RecordingView.swift") != 1:
    raise SystemExit("segmented Picker는 SegmentedTabs(...).equatable()로만 사용하세요: " + str({k: v for k, v in segmented.items() if v}))
# Compile and validate a separate bundle. A failed build must leave the
# installed, permission-approved app and its signature intact.
staging = tempfile.TemporaryDirectory(prefix="lecture-build-")
staged_app = Path(staging.name) / app.name
contents = staged_app / "Contents"
for name in ["MacOS", "Resources"]:
    (contents / name).mkdir(parents=True, exist_ok=True)
info = {
    "CFBundleName": "Sonar",
    "CFBundleDisplayName": "Sonar",
    "CFBundleIdentifier": "com.visionhub.locallecture",
    "CFBundleVersion": "129",
    "CFBundleURLTypes": [{"CFBundleURLName": "com.visionhub.locallecture.record", "CFBundleURLSchemes": ["lecturehelper"], "CFBundleTypeRole": "Viewer"}],
    "CFBundleShortVersionString": "2.1.0",
    "CFBundleExecutable": "LectureAssistant",
    "CFBundlePackageType": "APPL",
    "CFBundleIconFile": "AppIcon.icns",
    "LSApplicationCategoryType": "public.app-category.productivity",
    "LSMinimumSystemVersion": "15.0",
    "NSHighResolutionCapable": True,
    "NSLocalNetworkUsageDescription": "Even G2 설정에서 같은 네트워크의 휴대폰과 연결합니다. 실시간 질문을 시작하면 질문과 근거를 보냅니다.",
    "NSAudioCaptureUsageDescription": "컴퓨터 소리는 이 Mac에서 전사합니다. 화면 요약을 켜면 선택한 AI에 전사와 해당 구간의 화면 이미지를 전달합니다.",
    "NSScreenCaptureUsageDescription": "선택한 모니터의 화면과 컴퓨터 소리를 이 Mac에서 강의 전사와 요약에 사용합니다.",
    "NSMicrophoneUsageDescription": "선택한 마이크의 강의 음성을 이 Mac에서 전사하고 요약하기 위해 마이크를 사용합니다.",
    "NSSpeechRecognitionUsageDescription": "한국어 강의 음성을 이 Mac에서 전사하기 위해 음성 인식 권한을 사용합니다. 음성은 기기 내에서 처리합니다.",
}
(contents / "Info.plist").write_bytes(plistlib.dumps(info))
from build_vad import build_vad, verify_vad, publish_vad
speech_runtime = contents / "Resources/LocalSpeech"
if RELEASE:
    release.bundle_python(root, contents/"Resources")
build_vad(root, speech_runtime, release.PYTHON_FROM_SPEECH if RELEASE else None)
print("Local speech runtime:", verify_vad(speech_runtime))
(contents / "Resources/config.json").write_text(json.dumps({"projectRoot": "" if RELEASE else str(root)}, ensure_ascii=False))
shutil.copy2(root/"100 Docs/최종 문서 프롬프트.md", contents/"Resources/final-document-prompt.md")
for name in ("even-g2.html", "even-g2-LICENSES.txt"):
    shutil.copy2(root/"200 Work/EvenG2"/name, contents/"Resources"/name)
shutil.copy2(root/"record_links.py", contents/"Resources/record_links.py")
shutil.copy2(root/"content-search.js", contents/"Resources/content-search.js")
shutil.copy2(root/"300 Outputs/AppIcon.icns", contents/"Resources/AppIcon.icns")
for resource in ["marked.umd.js", "markdown.html", "LICENSE.md", "provenance.json"]:
    shutil.copy2(root/"200 Work/Vendor/marked"/resource, contents/"Resources"/resource)
for resource in ["editor.html", "editor-LICENSES.txt", "editor-provenance.json"]:
    shutil.copy2(root/"200 Work/Editor/dist"/resource, contents/"Resources"/resource)
shutil.copy2(root/"200 Work/Vendor/speexdsp/speexdsp-1.2.1/COPYING", contents/"Resources/SpeexDSP-LICENSE.txt")
from build_echo import build_echo
native_echo = build_echo(root, Path(staging.name))
# File Provider may update a hydrated archive's metadata while Swift compiles.
# Link an immutable local snapshot, as for the staged speech runtime.
for index, argument in enumerate(native_echo):
    if argument.endswith(".a"):
        local_archive = Path(staging.name)/Path(argument).name
        shutil.copyfile(argument, local_archive)
        native_echo[index] = str(local_archive)
binary = contents / "MacOS/LectureAssistant"
temporary = binary.with_suffix(".building")
subprocess.run(["swiftc", "-parse-as-library", "-O", "-target", "arm64-apple-macos15.0",
                *[str(root / name) for name in ["LectureAssistant.swift", "EvenG2.swift", "EvenG2Server.swift", "AudioFileImport.swift", "AudioImportCoordinator.swift", "RecordLinks.swift", "LecturePlayback.swift", "AudioTextAlignment.swift", "AcousticEcho.swift", "UIScale.swift", "PersonalNotes.swift", "PersonalNotesPane.swift", "FloatingPersonalNotes.swift", "RecordingView.swift", "SheetOutsideDismiss.swift", "TranscriptPane.swift", "MarkdownPane.swift", "ContentSearch.swift", "SummaryMethod.swift", "FinalDocumentMethod.swift", "FinalDocumentCoordinator.swift", "DocumentNoteReview.swift", "FinalMediaCleanup.swift", "QuestionMethod.swift", "QuestionPipeline.swift", "QuestionCoordinator.swift", "LiveNotes.swift", "ScreenContext.swift", "LectureState.swift", "AIClient.swift", "AIConnections.swift", "CaptureEngine.swift", "CaptureControls.swift", "ScreenHoverPreview.swift", "CaptureSettings.swift", "WorkerLifecycle.swift", "LiveSpeech.swift", "SpeechStream.swift", "CohereSpeech.swift"]],
                str(root/"QuestionFeedback.swift"), str(root/"QuestionFeedbackController.swift"), str(root/"QuestionFeedbackView.swift"), str(root/"PostDocumentHook.swift"),
                *native_echo, "-o", str(temporary), "-framework", "SwiftUI", "-framework", "AppKit",
                "-framework", "ScreenCaptureKit", "-framework", "AVFoundation", "-framework", "CoreMedia",
                "-framework", "CoreImage", "-framework", "CryptoKit", "-framework", "Vision", "-framework", "Speech", "-framework", "WebKit"], check=True)
temporary.replace(binary)
if RELEASE:
    release.package(root, staged_app, test="--test" in sys.argv[1:])
    staging.cleanup()
    raise SystemExit
identity = signing_identity()
subprocess.run(["codesign", "--force", "--sign", identity, "--timestamp=none",
                "--identifier", "com.visionhub.locallecture", str(staged_app)], check=True)
subprocess.run(["codesign", "--verify", "--strict", str(staged_app)], check=True)
# File Provider/Synology cannot reliably replace an entire live .app directory:
# it renamed those bundles to Conflict.app. Keep the destination directory and
# copy the already compiled/signed bundle only after validation succeeds.
destination = app / "Contents"
for directory in [destination/"MacOS", destination/"Resources", destination/"_CodeSignature"]:
    directory.mkdir(parents=True, exist_ok=True)
# A new executable inode also avoids macOS caching the previous signature of
# an executable that is still mapped by a running app.
for relative in ["Info.plist", "Resources/even-g2.html", "Resources/even-g2-LICENSES.txt", "Resources/config.json", "Resources/SpeexDSP-LICENSE.txt", "Resources/final-document-prompt.md", "Resources/record_links.py", "Resources/content-search.js", "Resources/AppIcon.icns", "Resources/marked.umd.js", "Resources/markdown.html", "Resources/LICENSE.md", "Resources/provenance.json", "Resources/editor.html", "Resources/editor-LICENSES.txt", "Resources/editor-provenance.json", "MacOS/LectureAssistant", "_CodeSignature/CodeResources"]:
    target = destination/relative
    installing = target.with_name(target.name+".installing")
    shutil.copy2(contents/relative, installing)
    installing.replace(target)
# These generated files are materialized, never synced placeholders at runtime.
publish_vad(speech_runtime, destination/"Resources/LocalSpeech")
# Finder can add a folder view attribute to the stable File Provider bundle.
# Strip only code-signing detritus on this generated artifact, preserving TCC,
# quarantine and all source/data attributes.
for attr in ["com.apple.FinderInfo", "com.apple.ResourceFork"]:
    subprocess.run(["xattr", "-dr", attr, str(app)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
subprocess.run(["codesign", "--verify", "--strict", str(app)], check=True)
app.touch()  # Refresh this bundle's icon cache after publishing verified files.
staging.cleanup()
print(app)
# Once the user installs the app, keep the Dock's stable Applications target
# current on future builds. Never launch or restart it as part of installation.
from install_app import INSTALLED, install
if INSTALLED.exists() and "--no-install" not in sys.argv[1:]:
    install(app, INSTALLED)
