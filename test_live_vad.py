"""Long noise must not make the speech gate deaf. Run: python3 -m unittest test_live_vad"""
import unittest
from unittest import mock

import numpy as np

import live_vad


class FakeModel:
    """Like the real model: noise piles up in its state until speech scores near zero."""
    def run(self, _, inputs):
        loud = abs(inputs["input"][0, 64:]).max() > .5
        state = inputs["state"] if loud else inputs["state"] + 1
        self.heard = float(state.max())
        return np.array([[.95 if loud and self.heard < 400 else .01]], dtype=np.float32), state


class IdleResetTests(unittest.TestCase):
    def setUp(self):
        self.events, self.model = [], FakeModel()
        with mock.patch.object(live_vad, "SpeechGate") as gate:
            gate.return_value.session = self.model
            self.vad = live_vad.StreamVAD(self.events.append)
        self.at = 0.0

    def play(self, level, frames):
        for _ in range(frames):
            self.vad.push(np.full(512, level, dtype=np.float32), self.at); self.at += .032

    def kinds(self):
        return [e["type"] for e in self.events if e["type"] != "audio"]

    def test_speech_after_long_noise_is_heard(self):
        self.play(.1, 1000); self.play(.9, 20); self.play(.1, 30)
        self.assertEqual(self.kinds(), ["start", "end"])

    def test_state_is_kept_while_someone_speaks_and_through_short_pauses(self):
        self.play(.1, 100); self.play(.9, 300)
        self.assertEqual(self.model.heard, 100)
        self.play(.1, 10); self.play(.9, 5)
        self.assertEqual(self.model.heard, 110)
        self.assertEqual(self.kinds(), ["start"])

    def test_reset_never_cuts_a_starting_word(self):
        self.play(.1, live_vad.IDLE_RESET - 1); self.play(.9, 6)
        self.assertEqual(self.model.heard, live_vad.IDLE_RESET - 1)
        self.assertEqual(self.kinds(), ["start"])


if __name__ == "__main__":
    unittest.main()
