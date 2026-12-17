"""Package Sonar for other Macs: bundled Python, Developer ID, notarized .dmg.

Run from the exported public copy, never from the original project (its source
carries personal context). `python3 build.py --release` needs:
- a "Developer ID Application" certificate in the keychain
- a notarytool keychain profile (default name: sonar-notary)
`python3 build.py --release --test` signs ad hoc and skips notarization. Use it
only to check the package; Gatekeeper blocks it on other Macs.
"""
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile

PYTHON_FROM_SPEECH = "../Python/bin/python3.12"
PROFILE = os.environ.get("SONAR_NOTARY_PROFILE", "sonar-notary")
# The standard library parts that no bundled script uses.
PYTHON_SKIP = {"site-packages", "idlelib", "ensurepip", "lib2to3", "tkinter", "turtledemo", "pydoc_data", "unittest",
               "test", "__pycache__", "_tkinter.cpython-312-darwin.so",
               # Compiler settings; they contain paths of the build Mac.
               "_sysconfigdata__darwin_darwin.py"}


def developer_id():
    found = subprocess.check_output(["security", "find-identity", "-v", "-p", "codesigning"], text=True)
    match = re.search(r'([0-9A-F]{40}) "Developer ID Application: ', found)
    return match.group(1) if match else None


def preflight(root, test):
    if (root/"export_public.py").exists():
        raise SystemExit("배포본은 공개용 사본에서만 만듭니다. export_public.py로 내보낸 폴더에서 실행하세요.")
    if test:
        return
    if not developer_id():
        raise SystemExit("Developer ID Application 인증서가 키체인에 없습니다. 포장 시험만 하려면 --test를 붙이세요.")
    if subprocess.run(["xcrun", "notarytool", "history", "--keychain-profile", PROFILE], capture_output=True).returncode:
        raise SystemExit(f"공증 프로필 {PROFILE}을 쓸 수 없습니다. xcrun notarytool store-credentials {PROFILE} 로 먼저 등록하세요.")


def bundle_python(root, resources):
    # uv's standalone Python does not depend on Homebrew or its install path.
    found = subprocess.check_output(["uv", "python", "find", "--no-project", "--managed-python", "3.12"], text=True).strip()
    source = Path(found).resolve().parent.parent
    target = resources/"Python"
    (target/"bin").mkdir(parents=True)
    shutil.copy2(source/"bin/python3.12", target/"bin/python3.12")
    shutil.copytree(source/"lib/python3.12", target/"lib/python3.12", ignore=lambda _, names: PYTHON_SKIP & set(names))
    # Ship compiled modules: the app runs Python with -B inside a sealed bundle.
    subprocess.run([str(target/"bin/python3.12"), "-I", "-S", "-m", "compileall", "-q", "--invalidation-mode", "unchecked-hash",
                    "-s", str(target), str(target/"lib/python3.12")], check=True)
    bridge = resources/"AIBridge"; bridge.mkdir()
    for name in ["ai_bridge.py", "connection_bridge.py", "question_runtime.py"]:
        shutil.copy2(root/name, bridge/name)


def mach_o(path):
    if path.is_symlink() or not path.is_file():
        return False
    with path.open("rb") as file:
        return file.read(4) in (b"\xcf\xfa\xed\xfe", b"\xca\xfe\xba\xbe")


def sign(app, identity, test):
    def codesign(path, *options, entitlements=None):
        command = ["codesign", "--force", "--sign", identity, "--options", "runtime",
                   "--timestamp=none" if test else "--timestamp", *options]
        if entitlements:
            with tempfile.NamedTemporaryFile(suffix=".plist") as file:
                file.write(plistlib.dumps(entitlements)); file.flush()
                subprocess.run([*command, "--entitlements", file.name, str(path)], check=True, capture_output=True)
        else:
            subprocess.run([*command, str(path)], check=True, capture_output=True)
    python = app/"Contents/Resources/Python/bin/python3.12"
    for path in sorted((app/"Contents/Resources").rglob("*")):
        if path != python and mach_o(path):
            codesign(path)
    # Ad-hoc files have no team, so only the test build needs this exception.
    codesign(python, entitlements={"com.apple.security.cs.disable-library-validation": True} if test else None)
    codesign(app, "--identifier", "com.visionhub.locallecture", entitlements={"com.apple.security.device.audio-input": True})
    subprocess.run(["codesign", "--verify", "--deep", "--strict", str(app)], check=True)


def check_contents(app):
    """No path or account name of the build Mac may reach other people."""
    words = [str(Path.home()).encode(), Path.home().name.encode()]
    bad = [str(path.relative_to(app)) for path in app.rglob("*") if path.is_file() and any(word in path.read_bytes() for word in words)]
    if bad:
        raise SystemExit("빌드한 Mac의 경로가 배포본에 남았습니다:\n  " + "\n  ".join(bad))
    if json.loads((app/"Contents/Resources/config.json").read_text())["projectRoot"]:
        raise SystemExit("projectRoot가 비어 있어야 합니다.")


def notarize(dmg):
    result = subprocess.run(["xcrun", "notarytool", "submit", str(dmg), "--keychain-profile", PROFILE, "--wait", "--output-format", "json"],
                            capture_output=True, text=True)
    answer = json.loads(result.stdout or "{}")
    if answer.get("status") != "Accepted":
        raise SystemExit(f"공증 실패: {answer or result.stderr}\n자세한 이유: xcrun notarytool log {answer.get('id', '<id>')} --keychain-profile {PROFILE}")
    subprocess.run(["xcrun", "stapler", "staple", str(dmg)], check=True)
    subprocess.run(["spctl", "--assess", "--type", "open", "--context", "context:primary-signature", str(dmg)], check=True)


def package(root, app, test):
    from build_vad import verify_vad
    check_contents(app)
    # Some sources are owner-only; every account on the Mac must read the app.
    subprocess.run(["chmod", "-R", "u+rwX,go+rX", str(app)], check=True)
    identity = "-" if test else developer_id()
    sign(app, identity, test)
    print("Signed speech runtime:", verify_vad(app/"Contents/Resources/LocalSpeech"))
    # Running the bundled Python must not change the signed bundle.
    subprocess.run(["codesign", "--verify", "--deep", "--strict", str(app)], check=True)
    version = plistlib.loads((app/"Contents/Info.plist").read_bytes())["CFBundleShortVersionString"]
    dmg = root/"300 Outputs"/f"Sonar-{version}{'-test' if test else ''}.dmg"
    with tempfile.TemporaryDirectory(prefix="sonar-dmg-") as folder:
        Path(folder).chmod(0o755)
        subprocess.run(["ditto", str(app), str(Path(folder)/app.name)], check=True)
        (Path(folder)/"Applications").symlink_to("/Applications")
        subprocess.run(["hdiutil", "create", "-quiet", "-ov", "-volname", "Sonar", "-srcfolder", folder, "-format", "UDZO", str(dmg)], check=True)
    if not test:
        subprocess.run(["codesign", "--sign", identity, "--timestamp", str(dmg)], check=True)
        notarize(dmg)
    print(dmg)
