"""
core/wake.py
============
Wake word detector.

Whole-word check against the list of wake words on transcribed text.
Matching is on word boundaries, NOT raw substrings: the wake word "computer"
wakes on "computer" but NOT on "computerized" (which merely embeds it).

Stdlib only (`re`) -- no PySide6, no engine deps. The module is pure
logic with a pure-logic test suite (tests/test_wake.py); keep it that way.
"""

import re

# THE shipped wake word -- what the UI copy ("Say 'computer' to wake...")
# and user muscle memory assume. It is structural, not user data: always
# active, never stored in config, and prepended to the user's custom wake
# words. Kept here beside the detector so the module stays pure stdlib and
# every detector consumer sees one source.
BAKED_IN_WAKE_WORDS = ["computer"]


def custom_wake_words(words: list[str]) -> list[str]:
    """The user's custom wake words: `words` lowercased/stripped with any
    baked-in word removed, order preserved. One source of truth for what the
    Commands-tab field shows, what a save stores, and what get_wake_words
    appends after the baked-in word."""
    baked = set(BAKED_IN_WAKE_WORDS)
    out = []
    for w in words:
        s = (w or "").strip().lower()
        if s and s not in baked:
            out.append(s)
    return out


def _phrase_pattern(phrase: str) -> re.Pattern:
    """Compile `phrase` into a whole-word regex (see the lookaround notes in
    WakeWordDetector.__init__). Shared by the detector and contains_phrase so
    wake words and the listener's built-in phrases (confirm, cancel, mic
    toggles) all use one definition of "whole word"."""
    tokens = [re.escape(tok) for tok in phrase.lower().split()]
    body = r"\s+".join(tokens)
    return re.compile(r"(?<!\w)" + body + r"(?!\w)")


def contains_phrase(text: str, phrases) -> bool:
    """True if any of `phrases` occurs in `text` as whole words.

    A plain `phrase in text` check matches inside longer words: "yes" is in
    "yesterday" and "eyes", and "open mic" is in "open microsoft teams".
    That's how a pending shutdown got confirmed by unrelated speech.
    """
    t = text.lower()
    return any(_phrase_pattern(p).search(t) for p in phrases if p.strip())


class WakeWordDetector:
    def __init__(self, wake_words: list[str]):
        # Normalize each wake word to lowercase with internal whitespace
        # collapsed, so "Hey  Computer" stores as "hey computer".
        self.wake_words = [" ".join(w.lower().split()) for w in wake_words]

        # Precompile one whole-word pattern per wake word. Matching is done
        # once per audio partial, so compiling up front avoids re-parsing the
        # regex on every call.
        #
        #   (?<!\w) ... (?!\w) -- the wake word must not be flanked by a word
        #                 character, so it stands on its own rather than sitting
        #                 inside a longer word ("computerized" does NOT trip
        #                 "computer"). We use lookarounds instead of \b because
        #                 \b needs a word char on one side: a wake word that
        #                 starts or ends in punctuation ("c++") has none there,
        #                 and \b would wrongly reject it. Lookarounds only care
        #                 that no *word* char abuts the match, so punctuation
        #                 and end-of-string both count as a clean boundary.
        #   re.escape  -- wake words come from user config; escape so a word
        #                 like "c++" is matched literally, not as a pattern.
        #   \s+ join   -- a multi-word phrase ("hey computer") tolerates any run
        #                 of whitespace between its tokens.
        self._patterns: list[re.Pattern] = []
        for w in self.wake_words:
            if not w:  # skip blank entries; an empty pattern would match all
                continue
            self._patterns.append(_phrase_pattern(w))

    def check(self, text: str) -> bool:
        """True if any wake word occurs as a whole word in text."""
        t = text.lower()
        return any(p.search(t) for p in self._patterns)

    def matched(self, text: str) -> list[str]:
        """The wake words that occur (whole-word) in `text`, in detector
        order. Lets the Celery Man wake gate ask WHICH word woke us: a wake
        carried only by the baked-in word is gateable; one carried by any
        custom word never is. Pairs words to patterns the same way __init__
        compiled them (blank entries skipped), so a blank can't shift the
        answers."""
        t = text.lower()
        words = [w for w in self.wake_words if w]
        return [w for w, p in zip(words, self._patterns) if p.search(t)]

    def strip_wake(self, text: str) -> str:
        """Drop the first whole-word wake word and everything said before it.

        "okay computer open reddit" -> "open reddit". Words before the wake
        word are pre-wake chatter that Whisper put in the same segment; they
        aren't part of the command. Uses the same whole-word patterns as
        check(), so "computerized" is never treated as a wake word.

        If nothing would be left ("shut down the computer" said while
        listening), the text is returned unchanged -- the wake word was part
        of the command, not a prefix to it.
        """
        t = text.lower().strip()
        # Earliest match across all wake words wins: that's where the
        # command starts.
        hits = [m for m in (p.search(t) for p in self._patterns) if m]
        if not hits:
            return t
        first = min(hits, key=lambda m: m.start())
        rest = t[first.end():].strip()
        return rest if rest else t

    def is_wake_only(self, text: str) -> bool:
        """True iff `text` contains a wake word and nothing else of substance.

        Used by the listener: once it has entered LISTENING early off a
        partial wake, a finalized utterance that is *just* the wake word
        ("computer", then silence) must be swallowed silently -- keep
        listening for the real command -- instead of toasting "No match".

        Requires a wake word to actually be present (so empty / wake-free
        text is never "wake-only"), then removes every whole-word wake
        occurrence and checks that only whitespace remains. Removal uses the
        same word-boundary patterns as `check`, so "computerized" -- which is
        not a whole-word match at all -- never reaches the removal step and is
        NOT wake-only.
        """
        t = text.lower().strip()
        if not self.check(t):
            return False
        for p in self._patterns:
            t = p.sub(" ", t)
        return not t.strip()
