"""Simple spoken instructions handled without a model call: open/switch apps, dictated typing, Calculator arithmetic,
and instant browser/tab, editing/scrolling, and window commands. parse() turns the transcript so far into the input it
asks for; the caller applies the difference from what it already entered, so later words ("not 4, 5") correct earlier ones."""
import re

UNITS = ("zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen "
         "seventeen eighteen nineteen").split()
TENS = {w: 10 * i for i, w in enumerate("_ _ twenty thirty forty fifty sixty seventy eighty ninety".split()) if i > 1}
FILLER = {"okay", "ok", "um", "uhm", "uh", "so", "please", "hey", "bro", "now", "just", "lets", "see", "and", "then",
          "can", "you", "the", "a", "me", "for", "it", "in", "on"}
NEGATION_OR_COND = {"dont", "never", "until", "when", "if", "unless"}
OPS = [("multiplied by", "*"), ("times", "*"), ("x", "*"), ("divided by", "/"), ("over", "/"), ("plus", "+"),
       ("minus", "-")]
COMMANDS = {
    "undo": ["cmd", "z"],
    "redo": ["cmd", "shift", "z"],
    "select all": ["cmd", "a"],
    "new document": ["cmd", "n"],
    "make it bold": ["cmd", "b"],
    "bold": ["cmd", "b"],
    "make it italic": ["cmd", "i"],
    "italic": ["cmd", "i"],
    "italicize": ["cmd", "i"],
    "scroll to the top": ["cmd", "up"],
    "scroll to top": ["cmd", "up"],
    "scroll to the bottom": ["cmd", "down"],
    "scroll to bottom": ["cmd", "down"],
    "paste that": ["cmd", "v"],
    "paste it": ["cmd", "v"],
    "paste": ["cmd", "v"],
    "cut that": ["cmd", "x"],
    "cut it": ["cmd", "x"],
    "cut": ["cmd", "x"],
    "minimize this window": ["cmd", "m"],
    "minimize the window": ["cmd", "m"],
    "minimize window": ["cmd", "m"],
    "minimize": ["cmd", "m"],
}
ACTION_COMMANDS = {
    "open a new tab": {"action": "shortcut", "name": "new_tab"},
    "open new tab": {"action": "shortcut", "name": "new_tab"},
    "new tab": {"action": "shortcut", "name": "new_tab"},
    "close this tab": {"action": "shortcut", "name": "close_tab"},
    "close the tab": {"action": "shortcut", "name": "close_tab"},
    "close tab": {"action": "shortcut", "name": "close_tab"},
    "reopen the closed tab": {"action": "shortcut", "name": "reopen_tab"},
    "reopen closed tab": {"action": "shortcut", "name": "reopen_tab"},
    "reopen the last tab": {"action": "shortcut", "name": "reopen_tab"},
    "reopen last tab": {"action": "shortcut", "name": "reopen_tab"},
    "reopen tab": {"action": "shortcut", "name": "reopen_tab"},
    "next tab": {"action": "shortcut", "name": "next_tab"},
    "previous tab": {"action": "shortcut", "name": "previous_tab"},
    "reload the page": {"action": "shortcut", "name": "reload"},
    "reload this page": {"action": "shortcut", "name": "reload"},
    "refresh the page": {"action": "shortcut", "name": "reload"},
    "refresh this page": {"action": "shortcut", "name": "reload"},
    "reload page": {"action": "shortcut", "name": "reload"},
    "refresh page": {"action": "shortcut", "name": "reload"},
    "reload": {"action": "shortcut", "name": "reload"},
    "refresh": {"action": "shortcut", "name": "reload"},
    "go back": {"action": "shortcut", "name": "back"},
    "back": {"action": "shortcut", "name": "back"},
    "go forward": {"action": "shortcut", "name": "forward"},
    "forward": {"action": "shortcut", "name": "forward"},
    "zoom in": {"action": "zoom", "dir": "in"},
    "zoom out": {"action": "zoom", "dir": "out"},
    "reset the zoom": {"action": "zoom", "dir": "reset"},
    "reset zoom": {"action": "zoom", "dir": "reset"},
    "actual size": {"action": "zoom", "dir": "reset"},
    "scroll down a little": {"action": "scroll", "dx": 0, "dy": 600},
    "scroll down a bit": {"action": "scroll", "dx": 0, "dy": 600},
    "scroll down": {"action": "scroll", "dx": 0, "dy": 600},
    "scroll up a little": {"action": "scroll", "dx": 0, "dy": -600},
    "scroll up a bit": {"action": "scroll", "dx": 0, "dy": -600},
    "scroll up": {"action": "scroll", "dx": 0, "dy": -600},
    "copy that": {"action": "shortcut", "name": "copy"},
    "copy it": {"action": "shortcut", "name": "copy"},
    "copy this": {"action": "shortcut", "name": "copy"},
    "copy": {"action": "shortcut", "name": "copy"},
    "save the document": {"action": "shortcut", "name": "save"},
    "save the file": {"action": "shortcut", "name": "save"},
    "save this": {"action": "shortcut", "name": "save"},
    "save it": {"action": "shortcut", "name": "save"},
    "save": {"action": "shortcut", "name": "save"},
}
_CMD_LIST = sorted(COMMANDS, key=lambda c: -len(c.split()))
_ACT_LIST = sorted(ACTION_COMMANDS, key=lambda c: -len(c.split()))
# "type the answer to question 3", "type my name": words that say what to type, not the text itself.
DESCRIBES = set("a an the my your his her our their this that these those it what whatever something some".split())
_FIND_VAGUE = {"it", "that", "this", "something", "me", "out", "a", "an", "some", "where", "how", "why", "what"}
# "multiply 6 by 7" and the like, rewritten as "6 * 7"; subtract swaps the numbers.
VERBS = [(r"multiply (\S+) (?:by|and|with) (\S+)", r"\1 * \2"), (r"divide (\S+) by (\S+)", r"\1 / \2"),
         (r"add (\S+) (?:and|to) (\S+)", r"\1 + \2"), (r"subtract (\S+) from (\S+)", r"\2 - \1")]
# "4, but no, not 4, 5" and "not alpha, beta": replace the last X said before it with Y.
CORRECTION = re.compile(r"\b(?:but )?(?:no )?not (\S+) (\S+)")


def numbers(ws):
    """Number words as digits: "twenty seven" -> "27"."""
    out, tens = [], False
    for w in ws:
        if tens and w in UNITS[1:10]:
            out[-1] = str(int(out[-1]) + UNITS.index(w))
            tens = False
            continue
        tens = w in TENS
        out.append(str(TENS[w]) if tens else str(UNITS.index(w)) if w in UNITS else w)
    return out


def normalize(text):
    s = " ".join(numbers(re.sub(r"[^a-z0-9*+/ -]", " ", text.lower().replace("'", "")).split()))
    for pattern, repl in VERBS:
        s = re.sub(rf"\b{pattern}", repl, s)
    for w, op in OPS:
        s = re.sub(rf"\b{w}\b", op, s)
    s = " ".join(s.split())
    while m := CORRECTION.search(s):
        before, after = s[:m.start()].rstrip(), s[m.end():].strip()
        i = before.rfind(m[1])
        if i >= 0:
            before = before[:i] + m[2] + before[i + len(m[1]):]
        s = f"{before} {after}".strip()
    return s


def _match_app(toks, j, names):
    while j < len(toks) and toks[j] in FILLER:
        j += 1
    return next(((names["".join(toks[j:k])], k) for k in range(min(j + 3, len(toks)), j, -1)
                 if "".join(toks[j:k]) in names), None)


def parse(text, apps, front, final):
    """The ops the transcript asks for, or None when it asks for anything else, which the planner then handles.
    Before the final transcript, words after the last understood clause are ignored, since they may be half heard.

    Ops: ("open", app), ("keys", [keys]), ("cmd", {protocol cmd}), ("type", text), ("calc", n1, op, n2, complete)."""
    toks = normalize(text).split()
    if any(t in NEGATION_OR_COND for t in toks):
        return None
    names = {re.sub(r"[^a-z]", "", a.lower()): a for a in apps}
    ops, i, app = [], 0, front
    while i < len(toks):
        t = toks[i]
        if act := next((c for c in _ACT_LIST if toks[i:i + len(c.split())] == c.split()), None):
            ops.append(("cmd", dict(ACTION_COMMANDS[act])))
            i += len(act.split())
        elif cmd := next((c for c in _CMD_LIST if toks[i:i + len(c.split())] == c.split()), None):
            ops.append(("keys", COMMANDS[cmd]))
            i += len(cmd.split())
        elif t in FILLER:
            i += 1
        elif t == "open" or (t == "switch" and i + 1 < len(toks) and toks[i + 1] == "to"):
            start = i + 2 if t == "switch" else i + 1
            hit = _match_app(toks, start, names)
            if not hit:
                break
            ops.append(("open", hit[0]))
            app, i = hit
        elif t == "hide":
            if not final:
                break
            rest = toks[i + 1:]
            if not rest or rest in (["this", "app"], ["the", "app"], ["app"], ["it"]):
                ops.append(("keys", ["cmd", "h"]))
                i = len(toks)
            elif hit := _match_app(toks, i + 1, names):
                if hit[0] != app:
                    ops.append(("open", hit[0]))
                ops.append(("keys", ["cmd", "h"]))
                app, i = hit
            else:
                break
        elif t == "find":
            if not final:
                break
            rest_str = " ".join(toks[i + 1:])
            rest_str = re.sub(r"^(?:the (?:words?|text|phrase) |on (?:this|the) page |in (?:this|the) page )", "", rest_str)
            rest_str = re.sub(r" (?:on|in) (?:this|the) page$", "", rest_str).strip()
            rwords = rest_str.split()
            if not rest_str or len(rest_str) > 80 or rwords[0] in _FIND_VAGUE or len(rwords) > 6:
                return None
            ops.append(("cmd", {"action": "find", "text": rest_str}))
            return ops
        elif t == "type":  # "write" is left to the planner: "write Sam that ...", "write an email"
            rest = " ".join(toks[i + 1:])
            if toks[i + 1:i + 2] and toks[i + 1] in DESCRIBES:
                return None
            if rest or not final:
                ops.append(("type", rest))
            return ops or None
        elif app == "Calculator":
            m = re.fullmatch(r"(?:(?:compute|calculate|what is|whats) )?(\d+)(?: ([*+/-])(?: (\d+))?)?( .*)?",
                             " ".join(toks[i:]))
            if not m or (final and (m[4] or "").strip()):
                return None
            ops.append(("calc", m[1], m[2], m[3], final and bool(m[3])))
            return ops
        else:
            break
    return ops if ops and (i == len(toks) or not final) else None


def calc_keys(n1, op, n2, complete, rpn):
    """Keys for Calculator: RPN enters 3 Return 5 *, the basic layout 3 * 5 =."""
    keys = list(n1)
    if op:
        keys += (["return"] if rpn else [op]) + list(n2 or "")
        if complete:
            keys.append(op if rpn else "=")
    return keys


def diff(done, want):
    """(how many entered items to remove from the end, items to enter) to turn `done` into `want`."""
    n = 0
    while n < len(done) and n < len(want) and done[n] == want[n]:
        n += 1
    return len(done) - n, list(want[n:])
