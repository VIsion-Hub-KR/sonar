"""Local Cohere Transcribe 2 worker. JSON lines in, JSON lines out; no network.

The model has no native streaming, so the growing utterance is transcribed again
about every half second. Finished utterances always go before live previews.
"""
import base64
import json
import os
import sys
import threading

import numpy as np

STEP = 8000  # 0.5 s of new audio before the next preview


def main():
    # Library logs must never mix with the JSON protocol.
    out = os.fdopen(os.dup(1), "w", encoding="utf-8")
    os.dup2(2, 1)

    def emit(value):
        out.write(json.dumps(value, ensure_ascii=False) + "\n")
        out.flush()

    try:
        import transcribe_cpp
        session = transcribe_cpp.Model(sys.argv[1]).session()
        session.run(np.zeros(16000, dtype=np.float32), language="ko")  # compile kernels now
    except Exception as error:
        emit({"type": "error", "message": str(error)[:500]})
        return 1
    emit({"type": "ready"})

    items, changed = {}, threading.Condition()

    def read():
        try:
            for line in sys.stdin.buffer:
                event = json.loads(line)
                key = event["id"]
                with changed:
                    if event["op"] == "cancel":
                        items.pop(key, None)
                    else:
                        item = items.setdefault(key, {"pcm": bytearray(), "done": 0, "ended": False})
                        item["pcm"] += base64.b64decode(event.get("pcm", ""))
                        item["ended"] = item["ended"] or event["op"] == "end"
                    changed.notify()
        finally:
            os._exit(0)  # the app closed the pipe or exited

    threading.Thread(target=read, daemon=True).start()

    def next_job():
        for key, item in items.items():
            if item["ended"]:
                return key, bytes(item["pcm"]), True
        for key, item in items.items():
            if len(item["pcm"]) // 2 - item["done"] >= STEP:
                item["done"] = len(item["pcm"]) // 2
                return key, bytes(item["pcm"]), False
        return None

    while True:
        with changed:
            while (job := next_job()) is None:
                changed.wait()
            key, pcm, final = job
            if final:
                items.pop(key)
        samples = np.frombuffer(pcm, dtype="<i2").astype(np.float32) / 32768
        try:
            text = session.run(samples, language="ko").text.strip() if len(samples) else ""
        except transcribe_cpp.OutputTruncated:
            # The model repeated itself up to its token limit. That spoils this
            # one text, not the model: skip a preview, hand a final to Apple.
            emit({"type": "failed" if final else "skipped", "id": key})
            continue
        except Exception as error:
            emit({"type": "error", "message": str(error)[:500]})
            return 1
        emit({"type": "final" if final else "partial", "id": key, "text": text})


if __name__ == "__main__":
    code = main()
    os._exit(code)
