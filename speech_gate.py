"""CPU-only Silero speech gate; no ASR or language model runs on rejected audio."""
import importlib.util
from pathlib import Path
import wave
import numpy as np


class SpeechGate:
    def __init__(self):
        import onnxruntime as ort
        model = Path(__file__).with_name("silero_vad.onnx")
        if not model.is_file():
            package = importlib.util.find_spec("silero_vad")
            if package is None:
                raise RuntimeError("말소리 감지 모델이 설치되지 않았습니다.")
            model = Path(package.origin).parent / "data/silero_vad.onnx"
        options = ort.SessionOptions()
        options.intra_op_num_threads = 1
        options.inter_op_num_threads = 1
        self.session = ort.InferenceSession(str(model), providers=["CPUExecutionProvider"], sess_options=options)

    def inspect(self, path):
        with wave.open(str(path), "rb") as audio:
            if (audio.getframerate(), audio.getnchannels(), audio.getsampwidth()) != (16000, 1, 2):
                raise ValueError("말소리 감지는 16kHz 모노 PCM 입력이 필요합니다.")
            samples = np.frombuffer(audio.readframes(audio.getnframes()), dtype="<i2").astype(np.float32) / 32768
        state = np.zeros((2, 1, 128), dtype=np.float32)
        context = np.zeros((1, 64), dtype=np.float32)
        scores = []
        # The official model requires the 64 samples preceding each 512-sample frame.
        for start in range(0, len(samples), 512):
            frame = samples[start:start + 512]
            if len(frame) < 512:
                frame = np.pad(frame, (0, 512 - len(frame)))
            frame = frame.reshape(1, -1)
            probability, state = self.session.run(None, {"input": np.concatenate([context, frame], axis=1),
                                                        "state": state, "sr": np.array(16000, dtype=np.int64)})
            context = frame[:, -64:]
            scores.append(float(probability.reshape(-1)[0]))
        # Isolated impulses do not count as speech: require at least 0.32s of
        # consecutive high-confidence speech, plus 0.48s total in the whole chunk.
        longest = current = speech = 0
        for score in scores:
            current = current + 1 if score >= 0.7 else 0
            longest = max(longest, current)
            speech += score >= 0.7
        return {"accepted": longest >= 10 and speech >= 15, "speech_seconds": round(speech * .032, 3),
                "longest_speech_seconds": round(longest * .032, 3), "max_probability": max(scores, default=0),
                "provider": "CPUExecutionProvider"}
