"""One utterance the model cannot finish must not end the worker. Run: python3 -m unittest test_live_asr"""
import base64
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

import numpy as np

ROOT = Path(__file__).resolve().parent
# Stands in for the library: a loud sample means "loop until the token limit".
FAKE = '''
class OutputTruncated(Exception): pass
class Result: text = "hello"
class Session:
    def run(self, samples, language):
        if len(samples) and abs(samples).max() > .9: raise OutputTruncated("status 18")
        if len(samples) and abs(samples).max() > .4: raise RuntimeError("backend")
        return Result()
class Model:
    def __init__(self, path): pass
    def session(self): return Session()
'''


class WorkerTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory(); self.addCleanup(folder.cleanup)
        (Path(folder.name)/"transcribe_cpp.py").write_text(FAKE)
        code = "import sys, runpy; sys.path.insert(0, %r); sys.argv = ['live_asr.py', 'model']; runpy.run_path(%r, run_name='__main__')" % (folder.name, str(ROOT/"live_asr.py"))
        self.worker = subprocess.Popen([sys.executable, "-B", "-c", code], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        self.addCleanup(self.worker.stdout.close); self.addCleanup(self.worker.wait); self.addCleanup(self.worker.kill); self.addCleanup(self.worker.stdin.close)
        self.assertEqual(self.read(), {"type": "ready"})

    def read(self):
        return json.loads(self.worker.stdout.readline() or "null")

    def send(self, key, op, level=None):
        pcm = b"" if level is None else np.full(8000, int(level*32767), dtype="<i2").tobytes()
        self.worker.stdin.write(json.dumps({"id": key, "op": op, "pcm": base64.b64encode(pcm).decode()}) + "\n"); self.worker.stdin.flush()

    def test_truncated_final_fails_only_that_utterance(self):
        self.send("a", "end", 1)
        self.assertEqual(self.read(), {"type": "failed", "id": "a"})
        self.send("b", "end", .1)
        self.assertEqual(self.read(), {"type": "final", "id": "b", "text": "hello"})

    def test_truncated_preview_is_skipped(self):
        self.send("a", "audio", 1)
        self.assertEqual(self.read(), {"type": "skipped", "id": "a"})
        self.send("b", "audio", .1)
        self.assertEqual(self.read(), {"type": "partial", "id": "b", "text": "hello"})

    def test_other_errors_still_stop_the_worker(self):
        self.send("a", "end", .5)
        self.assertEqual(self.read()["type"], "error")
        self.assertEqual(self.worker.wait(10), 1)


if __name__ == "__main__":
    unittest.main()
