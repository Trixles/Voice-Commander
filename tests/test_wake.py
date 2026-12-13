"""
tests/test_wake.py
==================
Pure-logic tests for core/wake.py (WakeWordDetector). No Qt, no engine,
no subprocess.

`is_wake_only()` exists so the listener can tell, once it has entered
LISTENING early (off a partial wake), whether a finalized utterance was
*nothing but* the wake word -- in which case it must be swallowed
silently (keep listening) rather than toasting "No match". See the
2026-06-23 wake-feedback design.

Run from the repo root:  pytest -q
"""

import os
import sys

# Allow `pytest` to be invoked from the repo root without installing the
# package (same shim as tests/test_matcher.py).
sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..")))

from core.wake import WakeWordDetector, contains_phrase  # noqa: E402


# -- check: whole-word wake match (NOT substring) -----------------------------
#
# The wake fires on the wake word as a *word*, never as a substring buried in
# a longer word. "computer" wakes; "computerized" does not. This is the whole
# point of word-boundary matching -- a bare substring check trips the wake on
# any longer word that happens to embed it.

def test_check_exact_wake_word_matches():
    d = WakeWordDetector(["computer"])
    assert d.check("computer") is True


def test_check_embedded_substring_does_not_match():
    """'computerized' embeds 'computer' but is a different word -> must NOT
    wake. Regression guard for the substring-matching bug."""
    d = WakeWordDetector(["computer"])
    assert d.check("computerized") is False


def test_check_wake_word_mid_sentence_matches():
    """The wake word as a whole word anywhere in the utterance still wakes."""
    d = WakeWordDetector(["computer"])
    assert d.check("please computer open reddit") is True


def test_check_multiword_wake_phrase_matches():
    d = WakeWordDetector(["hey computer"])
    assert d.check("hey computer open reddit") is True


def test_check_multiword_phrase_embedded_does_not_match():
    """The last token of a multi-word phrase must also respect word
    boundaries: 'hey computerized' is not 'hey computer'."""
    d = WakeWordDetector(["hey computer"])
    assert d.check("hey computerized") is False


def test_check_is_case_insensitive():
    """The seam emits lowercase, but the detector must not depend on that."""
    d = WakeWordDetector(["Computer"])
    assert d.check("COMPUTER") is True


def test_check_tolerates_adjacent_punctuation():
    """Word boundaries fall at punctuation too, so a stray trailing mark
    (defensive -- the seam normally emits none) doesn't hide the wake word."""
    d = WakeWordDetector(["computer"])
    assert d.check("computer.") is True


def test_check_regex_metacharacter_wake_word_is_literal():
    """A user-supplied wake word containing regex metacharacters must be
    matched literally, not interpreted as a pattern."""
    d = WakeWordDetector(["c++"])
    assert d.check("c++") is True
    assert d.check("computer") is False


# -- is_wake_only: True only when the text is the wake word and nothing else --

def test_bare_wake_word_is_wake_only():
    """The whole point: 'computer' alone, said then silence, must read as
    wake-only so the listener keeps listening instead of toasting No match."""
    d = WakeWordDetector(["computer"])
    assert d.is_wake_only("computer") is True


def test_wake_plus_command_is_not_wake_only():
    """A real command rides in with the wake word -> not wake-only; it must
    fall through to matching."""
    d = WakeWordDetector(["computer"])
    assert d.is_wake_only("computer open reddit") is False


def test_empty_text_is_not_wake_only():
    """No wake word present at all -> not wake-only (nothing to swallow)."""
    d = WakeWordDetector(["computer"])
    assert d.is_wake_only("") is False


def test_command_without_wake_word_is_not_wake_only():
    """Plain command text in LISTENING is a normal utterance, not a bare
    wake -> not wake-only, so existing match/no-match behaviour is unchanged."""
    d = WakeWordDetector(["computer"])
    assert d.is_wake_only("open reddit") is False


def test_wake_word_embedded_in_longer_word_is_not_wake_only():
    """'computerized' is not a whole-word wake match at all, so it is NOT
    wake-only -> falls through to a normal No match rather than being
    silently swallowed."""
    d = WakeWordDetector(["computer"])
    assert d.is_wake_only("computerized") is False


def test_multiword_wake_phrase_is_wake_only():
    """A multi-word wake phrase said alone is still wake-only."""
    d = WakeWordDetector(["hey computer"])
    assert d.is_wake_only("hey computer") is True



# -- matched: WHICH wake words hit --------------------------------------------
#
# The Celery Man wake gate needs to know whether a wake was triggered ONLY by
# the baked-in "computer" (the word the video says) or also by a custom wake
# word (which must keep waking VC while the video plays). matched() reports
# the hit words; check() stays the cheap boolean.


def test_matched_lists_hit_wake_words_in_detector_order():
    d = WakeWordDetector(["computer", "hey dude"])
    assert d.matched("computer open reddit") == ["computer"]
    assert d.matched("hey dude ask the computer") == ["computer", "hey dude"]
    assert d.matched("nothing to see here") == []


def test_matched_is_whole_word_like_check():
    d = WakeWordDetector(["computer"])
    assert d.matched("computerized age") == []


def test_matched_skips_blank_entries_without_misalignment():
    """Blank wake words are skipped at pattern-compile time; matched() must
    pair words to patterns the same way or a blank entry shifts every
    answer by one."""
    d = WakeWordDetector(["", "computer"])
    assert d.matched("computer") == ["computer"]


# -- strip_wake: remove the wake word (and anything before it) ---------------
#
# try_match must strip the wake word the same whole-word way the detector
# found it. The old startswith() strip turned "computerized" into "ized" and
# left "okay computer open reddit" unstripped (scored 0.61 -> no match).


def test_strip_wake_removes_leading_wake_word():
    d = WakeWordDetector(["computer"])
    assert d.strip_wake("computer open reddit") == "open reddit"


def test_strip_wake_drops_words_spoken_before_the_wake_word():
    d = WakeWordDetector(["computer"])
    assert d.strip_wake("okay computer open reddit") == "open reddit"


def test_strip_wake_leaves_embedded_wake_word_alone():
    d = WakeWordDetector(["computer"])
    assert d.strip_wake("computerized") == "computerized"


def test_strip_wake_keeps_text_when_wake_word_is_last():
    """'shut down the computer' said in LISTENING: stripping would leave
    nothing to match, so the text stays whole."""
    d = WakeWordDetector(["computer"])
    assert d.strip_wake("shut down the computer") == "shut down the computer"


def test_strip_wake_multiword_custom_wake():
    d = WakeWordDetector(["computer", "hey dude"])
    assert d.strip_wake("hey dude volume up") == "volume up"


# -- contains_phrase: whole-word phrase check (confirm, cancel, mic toggles) --


def test_contains_phrase_requires_whole_words():
    assert contains_phrase("yes", {"yes"}) is True
    assert contains_phrase("yes do it", {"yes"}) is True
    assert contains_phrase("yesterday i went", {"yes"}) is False
    assert contains_phrase("close my eyes", {"yes"}) is False


def test_contains_phrase_multiword_phrase_is_not_a_prefix_match():
    assert contains_phrase("computer open mic", {"open mic"}) is True
    assert contains_phrase("open microsoft teams", {"open mic"}) is False
