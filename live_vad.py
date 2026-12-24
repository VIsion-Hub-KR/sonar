"""Bounded, CPU-only streaming VAD. Binary float32 PCM in; JSON events out."""
import base64
from collections import deque
import json
import struct
import sys
import uuid
import numpy as np
from speech_gate import SpeechGate

# Frames of 32 ms without speech before the model forgets what it heard (5 s).
IDLE_RESET = 156


class StreamVAD:
    def __init__(self, emit):
        self.model = SpeechGate().session
        self.state = np.zeros((2, 1, 128), dtype=np.float32)
        self.context = np.zeros((1, 64), dtype=np.float32)
        self.emit = emit
        self.pre = deque(maxlen=20)
        self.pending = np.zeros(0, dtype=np.float32)
        self.pending_at = 0.0
        self.consecutive = self.voiced = self.silent = self.idle = 0
        self.active = None
        self.last_time = 0.0

    def event(self, kind, samples=None, **fields):
        if samples is not None:
            fields["pcm"] = base64.b64encode(np.clip(samples*32767, -32768, 32767).astype("<i2").tobytes()).decode()
        self.emit({"type": kind, "id": self.active, **fields})

    def push(self, samples, at):
        if not len(self.pending):
            self.pending_at = at
        self.pending = np.concatenate([self.pending, samples])
        while len(self.pending) >= 512:
            frame = self.pending[:512]
            self.pending = self.pending[512:]
            stamp = self.pending_at
            self.pending_at += .032
            self.step(frame, stamp)

    def step(self, frame, stamp):
        frame2 = frame.reshape(1, -1)
        p, self.state = self.model.run(None, {"input": np.concatenate([self.context, frame2], axis=1),
                                             "state": self.state, "sr": np.array(16000, dtype=np.int64)})
        self.context = frame2[:, -64:]
        probability = float(p.reshape(-1)[0])
        self.last_time = stamp + .032
        self.pre.append(frame.copy())
        self.consecutive = self.consecutive + 1 if probability >= .7 else 0
        if self.active is None:
            if self.consecutive >= 5:
                self.active = str(uuid.uuid4())
                self.started = max(0, self.last_time-len(self.pre)*.032)
                self.voiced = 5
                self.silent = 0
                self.event("start", np.concatenate(list(self.pre)), start=self.started)
            # Steady noise builds up in the model until clear speech scores near
            # zero. Start afresh while nobody speaks, never during a first word.
            self.idle = self.idle + 1 if self.consecutive == 0 else 0
            if self.idle >= IDLE_RESET:
                self.state = np.zeros_like(self.state)
                self.context = np.zeros_like(self.context)
                self.idle = 0
            return
        self.voiced += probability >= .7
        self.silent = self.silent + 1 if probability < .35 else 0
        self.event("audio", frame, time=stamp)
        if self.silent >= 24 or self.last_time-self.started >= 24:
            self.finish()

    def finish(self):
        if self.active is None:
            return
        self.event("end", end=self.last_time, valid=bool(self.voiced >= 6), speech_seconds=round(self.voiced*.032, 3))
        self.active = None
        self.consecutive = self.voiced = self.silent = 0
        self.pre.clear()


def read_exact(size):
    data = bytearray()
    while len(data) < size:
        chunk = sys.stdin.buffer.read(size-len(data))
        if not chunk:
            return bytes(data)
        data.extend(chunk)
    return bytes(data)


def main():
    def emit(value):
        print(json.dumps(value, ensure_ascii=False), flush=True)
    vad = StreamVAD(emit)
    emit({"type": "ready"})
    while True:
        header = read_exact(12)
        if not header:
            break
        if len(header) != 12:
            raise ValueError("음성 프레임 헤더가 잘렸습니다.")
        size, stamp = struct.unpack("<Id", header)
        if not 0 < size <= 12800 or size % 4:
            raise ValueError("잘못된 PCM 프레임 길이입니다.")
        data = read_exact(size)
        if len(data) != size:
            raise ValueError("PCM 데이터가 잘렸습니다.")
        vad.push(np.frombuffer(data, dtype="<f4"), stamp)
    vad.finish()


if __name__ == "__main__":
    main()
