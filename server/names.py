"""Names the user is likely to say: they stand in Moonwalk's own answers, the notes and the open windows, and are no
English words. Speech recognition writes a word it knows for such a name, so the clip is read again with the names that
sound like something in its text."""
import re
import unicodedata
from difflib import SequenceMatcher

from stt_correct import _URL_HOST_RE, COMMON_WORDS, _edit_distance, phonetic_key

DICTIONARY = "/usr/share/dict/words"  # part of macOS
WORD = re.compile(r"\b[A-Z][A-Za-z0-9]{3,}\b")
SOUNDS = 0.5  # how alike a name and heard words must be, 0 to 1, for a second reading
LIKELY = 0.6  # the same for a name that is only told to the planner
_english = {}  # word -> whether it is English


def candidates(texts, limit=300):
    """The words in `texts` that may be names, in order, each once."""
    found = {}
    for text in texts:
        for w in [*WORD.findall(text or ""), *(m[1].capitalize() for m in _URL_HOST_RE.finditer(text or ""))]:
            found.setdefault(w.lower(), w)
        if len(found) >= limit:
            break
    return list(found.values())


def _forms(w):
    return {w, w.rstrip("s"), re.sub("(ed|ing|es|er|est)$", "", w), re.sub("(ed|ing|es|er|est)$", "e", w), re.sub("ie[ds]$", "y", w)}


def known(words):
    """`words` without the English ones. Reads the dictionary when a word is new, which takes about 40 ms."""
    if new := {w.lower() for w in words} - _english.keys():
        try:
            with open(DICTIONARY) as f:
                english = {x for w in new for x in _forms(w)} & {line.strip().lower() for line in f}
        except OSError:
            return []
        _english.update((w, w in COMMON_WORDS or bool(_forms(w) & english)) for w in new)
    return [w for w in words if not _english[w.lower()]]


def _latin(text):
    """Devanagari letters by their sound: a name is often written in the script of the user's other language."""
    out = ""
    for c in text:
        name = unicodedata.name(c, "")
        if not name.startswith("DEVANAGARI"):
            out += c
        elif "LETTER" in name or "VOWEL SIGN" in name:
            sound = name.split()[-1].lower()
            out += sound.rstrip("a") or "a" if "LETTER" in name else sound[0]
        elif "ANUSVARA" in name or "CANDRABINDU" in name:
            out += "n"
    return out


def _words(text):
    text = re.sub(r"\.(?:com|io|org|net)\b", " ", re.sub(r"(?<=[a-z])(?=[A-Z])", " ", text))
    return re.findall(r"[^\W_]+", _latin(text).lower())


def spelled(words):
    return len(words) > 3 and all(len(w) == 1 for w in words)


def alone(text):
    """Whether `text` is little more than a name: at most three words, or letters said one by one."""
    words = _words(text)
    return len(words) <= 3 or spelled(words)


def sounding(text, names, at_least=SOUNDS, n=5):
    """The names that sound like one to three words in a row of `text`, the closest first. Letters said one by one are
    one word."""
    words = _words(text)
    parts = {"".join(words)} if spelled(words) else {"".join(words[i:i + k]) for k in (1, 2, 3) for i in range(len(words) - k + 1)}
    parts = [(p, phonetic_key(p)) for p in parts if len(p) > 2]
    scored = []
    for name in names:
        low, key, best = name.lower(), phonetic_key(name), 0
        if low in words:
            continue
        for p, k in parts:
            if abs(len(p) - len(low)) <= max(3, len(low) // 2):
                best = max(best, .6 * (1 - _edit_distance(k, key) / max(len(k), len(key), 1))
                           + .4 * (1 - _edit_distance(p, low) / max(len(p), len(low))))
        if best >= at_least:
            scored.append((-best, name))
    return [name for _, name in sorted(scored, key=lambda s: s[0])[:n]]


def swapped(first, second, names):
    """Whether `second` is `first` with one of `names` in the place of a few words. A recogniser that was given names can
    also write them where nobody said them, for example into murmurs."""
    a, b, names = _words(first), _words(second), {n.lower() for n in names}
    changes = [c for c in SequenceMatcher(None, a, b, autojunk=False).get_opcodes() if c[0] != "equal"]
    return bool(changes) and all(j > i and j - i <= 4 and l - k <= 3 and any(n in "".join(b[k:l]) for n in names)
                                 for _, i, j, k, l in changes)
