"""
Tests for core/recognizer.py -- the recognizer seam.

The seam decouples the listener state machine from any concrete speech
engine. Contract: a recognizer's feed(bytes) returns a RecognizerEvent
("partial" or "final") whose text is stripped and lowercase, so any
backend presents identical text downstream. WhisperRecognizer's behavior
is pinned in tests/test_whisper_recognizer.py; this file keeps the
seam-wide constants honest.
"""

import array
import math

from core.recognizer import SAMPLE_RATE, looks_byte_swapped


def test_sample_rate_is_hoisted_to_one_place():
    # listener.py and the pw-record invocation both hardcoded 16000 once;
    # the seam owns the number now.
    assert SAMPLE_RATE == 16000


def _tone(amplitude):
    samples = array.array(
        "h", (int(amplitude * math.sin(i / 8)) for i in range(2000)))
    return samples


def test_correct_audio_is_not_flagged_at_any_level():
    # Quiet room through loud speech: byte order never gets a false alarm.
    for amplitude in (5, 40, 1000, 20000):
        assert looks_byte_swapped(_tone(amplitude).tobytes()) is False


def test_swapped_audio_is_flagged_at_any_level():
    for amplitude in (5, 40, 1000, 20000):
        samples = _tone(amplitude)
        samples.byteswap()
        assert looks_byte_swapped(samples.tobytes()) is True


def test_silence_and_scraps_give_no_verdict():
    # None, not False: there is no evidence either way, so the caller must
    # keep looking instead of treating the stream as checked.
    assert looks_byte_swapped(bytes(4000)) is None
    assert looks_byte_swapped(b"") is None
    assert looks_byte_swapped(b"chunk0") is None
    assert looks_byte_swapped(b"oddly sized") is None
