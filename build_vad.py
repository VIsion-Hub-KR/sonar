"""Stage the CPU speech gate in the app, outside Synology at runtime."""
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
from pathlib import Path
import shutil
import struct
import subprocess
import time


def build_vad(root, destination, bundled_python=None):
    root, destination = Path(root), Path(destination)
    site = root / ".venv/lib/python3.12/site-packages"
    python = root / ".venv/bin/python"
    # Leave the package manager's stable opt link intact. Resolving it all the
    # way to Cellar would break the installed app after brew upgrade/cleanup.
    while python.is_relative_to(root) and python.is_symlink():
        link = python.readlink()
        python = link if link.is_absolute() else python.parent / link
    if not python.is_file() or python.is_relative_to(root):
        raise RuntimeError("클라우드 프로젝트 밖의 기본 Python 실행 파일이 필요합니다.")
    # Only the CPU gate is used. Do not ship Torch or the other ASR experiments.
    # transcribe_cpp runs the optional local Cohere model (weights stay outside).
    sources = [site / name for name in ("numpy", "onnxruntime", "packaging", "transcribe_cpp", "transcribe_cpp_native")]
    for name in ("numpy", "onnxruntime", "packaging", "silero_vad", "transcribe_cpp", "transcribe_cpp_native"):
        sources.extend(site.glob(name + "-*.dist-info"))
    sources += [p for name in ("flatbuffers", "google/protobuf", "google/_upb") if (p := site / name).exists()]
    jobs = []
    for source in sources:
        if not source.exists():
            raise FileNotFoundError(source)
        for file in source.rglob("*"):
            if file.is_file() and not any(part in ("__pycache__", "tests", "test") for part in file.relative_to(source).parts):
                jobs.append((file, destination / file.relative_to(site)))
    jobs += [(root / name, destination / name) for name in ("live_vad.py", "live_asr.py", "speech_gate.py")]
    jobs.append((site / "silero_vad/data/silero_vad.onnx", destination / "silero_vad.onnx"))
    destination.mkdir(parents=True, exist_ok=True)

    def copy(job):
        source, target = job
        target.parent.mkdir(parents=True, exist_ok=True)
        # copyfile materializes File Provider data; xattrs/placeholders are not
        # propagated to the runtime or installed app.
        shutil.copyfile(source, target)
        return {"path": str(target.relative_to(destination)), "sha256": hashlib.sha256(target.read_bytes()).hexdigest()}

    with ThreadPoolExecutor(max_workers=16) as pool:
        files = list(pool.map(copy, jobs))
    (destination / "bootstrap.py").write_text('''import json
from pathlib import Path
import runpy
import sys
import traceback

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))

def loading(stage):
    print(json.dumps({"type": "loading", "stage": stage}), flush=True)

if sys.argv[1:2] == ["live_asr.py"]:
    script = str(Path(__file__).with_name(sys.argv.pop(1)))
    runpy.run_path(script, run_name="__main__")
    sys.exit(0)

try:
    loading("NumPy")
    import numpy
    loading("ONNX Runtime")
    import onnxruntime
    loading("Silero 모델")
    runpy.run_path(str(Path(__file__).with_name("live_vad.py")), run_name="__main__")
except Exception as error:
    print(json.dumps({"type": "error", "message": str(error)}, ensure_ascii=False), flush=True)
    traceback.print_exc()
    sys.exit(1)
''')
    files.append({"path": "bootstrap.py", "sha256": hashlib.sha256((destination / "bootstrap.py").read_bytes()).hexdigest()})
    manifest = {"schema_version": 1, "python_executable": bundled_python or str(python), "files": sorted(files, key=lambda x: x["path"])}
    (destination / "runtime.json").write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n")
    return manifest


def verify_vad(runtime):
    runtime = Path(runtime)
    manifest = json.loads((runtime / "runtime.json").read_text())
    started = time.monotonic()
    silence = b"\0" * 3200
    packet = struct.pack("<Id", len(silence), 0.0) + silence
    result = subprocess.run([str(runtime / manifest["python_executable"]), "-I", "-S", "-u", str(runtime / "bootstrap.py")],
                            input=packet, capture_output=True, timeout=10, cwd="/tmp")
    events = [json.loads(line) for line in result.stdout.splitlines()]
    if result.returncode or not any(event.get("type") == "ready" for event in events) or any(event.get("type") == "error" for event in events):
        raise RuntimeError("앱 내 말소리 감지 검증 실패: " + result.stderr.decode(errors="replace")[-2000:])
    return {"ready_seconds": round(time.monotonic() - started, 3), "silence_accepted": any(event.get("type") == "start" for event in events)}


def publish_vad(source, destination):
    source, destination = Path(source), Path(destination)
    destination.mkdir(parents=True, exist_ok=True)
    current = set()
    for file in sorted(source.rglob("*")):
        if not file.is_file():
            continue
        relative = file.relative_to(source)
        current.add(relative)
        target = destination / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        staged = target.with_name(target.name + ".installing")
        shutil.copyfile(file, staged)
        staged.replace(target)
    # Only this generated app resource tree is owned here. Unlinking an old
    # library preserves an already mapped inode; truncating it would not.
    for file in destination.rglob("*"):
        if file.is_file() and file.relative_to(destination) not in current:
            file.unlink()
