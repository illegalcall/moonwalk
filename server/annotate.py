"""Fast, zero-dependency built-in screen annotations for Moonwalk."""
from __future__ import annotations

import json
import math
import re

from quote import quote

DEFAULT_COLOR = "#38bdf8"
SPARKLE_COLOR = "#facc15"
LABEL_COLOR = "#ffffff"
VALID_KINDS = ("pill", "path", "label", "highlight", "ring", "arrow", "callout")
MAX_SHAPES = 20
MAX_POINTS = 256
MAX_TEXT = 300
MAX_SUBTITLE = 120
MAX_NAME = 40
SIZES = ("small", "normal", "large", "huge")  # text sizes; "larger" and "smaller" step from the one in use

ANNOTATE_PROMPT_GUIDE = (
    "Screen annotations (non-destructive, drawn over the screen without clicking):\n"
    "When the user wants to be shown an answer or where something is, words alone are not enough: go to where it can be seen, mark it there "
    "with the answer beside it in a few words, and then also say it. When what they want to see is an app, a page or a list, opening or "
    "arranging it is enough. For a plain question or a task, draw nothing they did not ask for.\n"
    '{"action":"annotate","shapes":[...]}: kinds: "pill" and "callout" (target/frame, from, text, subtitle, color), '
    '"path" (points:[[x,y],...], smooth, closed, width, glow, color), "label" (frame, or only "from" for text that points at nothing, text, color), "highlight", "ring", "arrow".\n'
    '"target" (element id) or "frame" [x,y,w,h] is the element or region pointed at; "from" [x,y] is optional and is where '
    'the card sits beside it, pointing from "from" toward the frame (omit "from" to place it beside the target automatically). '
    'Only in a picture of your own, such as a chart, a sketch or a timeline, labels have just "from", the middle of the text, '
    'and boxes have "smooth":false; a label for a thing on the screen has that thing as its "target" or "frame".\n'
    'To outline, trace or put a border around a thing seen in a picture or video, draw one closed "path" of 12 to 40 points in order '
    "along the thing's own visible edge, never a box or ring around it. A control or text area has straight edges, so highlight it.\n"
    "A drawing moves with what it is on or around while a video plays, a page scrolls or a window moves, and goes away when that "
    "does. So draw on a video while it plays and pause it only if the user asks. A drawing about nothing on the screen, such "
    'as a heart in a corner, needs "follow":false to stay in its place.\n'
    "When part of the thing is hidden, blurred or cut off, draw your best estimate and say in the reply which part is a guess. "
    "When you cannot see it at all, say so and draw nothing.\n"
    "Explain 3-5 distinct regions: text is a 2-5 word title, subtitle one short line on what the region is or shows now; "
    'no text overlaps; "#38bdf8" cyan pills, "#facc15" yellow sparkles.\n'
    'Text size: {"action":"annotate","size":"larger"} ("larger", "smaller", "small", "normal", "large" or "huge") redraws what is '
    "on screen and stays for all later drawings, so do not draw again. The user asking you for bigger text, font, labels or annotations "
    "means this, never a macOS or app setting. A shape's own \"size\" is for that shape alone.\n"
    "Drawings stay on screen until they are cleared or replaced; each turn lists the ones there now. Say a drawing is there only "
    'if it is listed. The first annotate step of a reply replaces them, so never clear first. {"action":"annotate","add":true,'
    '"shapes":[...]}, with "add" before "shapes", adds to them instead: use it when the user wants more on top of what is there. '
    'Give a drawing that is to stay a "name" of your own, such as {"name":"score","kind":"label",...}: it stays until it is changed '
    "or removed by that name, whatever else you draw or clear. To change it send its name and only the fields that differ, "
    '{"action":"annotate","shapes":[{"name":"score","text":"4 : 2"}]}; it keeps its place and all the rest. '
    '{"action":"annotate","keep":["d1"]} keeps one without a name.\n'
    '{"action":"clear_overlay"} removes the drawings that are not kept, "ids":["d1","score"] only those, "all":true every one.\n'
    "In a task of several turns, name what the user wants to keep seeing, and send only what changed: do not clear, and do not draw "
    "again what is listed and still right.\n"
    "The user waits while you write a drawing, so put the action first in a plan, then the wait or \"when\" that belongs to it, and "
    "drawings last.\n"
    "Explain on the thing itself: arrows from one place to another, outlines, rings and at most a few words each. Do not put "
    "sentences, lists or numbers in text when a drawing can show it."
)

_ADD = re.compile(r'"add"\s*:\s*true')
_HEX6 = re.compile(r"^#?([0-9a-fA-F]{6})$")
_HEX3 = re.compile(r"^#?([0-9a-fA-F]{3})$")
_POLITE = re.compile(
    r"^(?:(?:hey|hi|ok|okay|please|moonwalk|now|just|so|um|uh|uhm|can you|could you|would you|go ahead and)[, ]+)+",
    re.I,
)
_TRAILING_POLITE = re.compile(r"[, ]+(?:please|now|right now|for me)$", re.I)

# Clear overlay phrases. Only words for moonwalk's own overlay: "remove that drawing" is about a canvas app, and
# "clear calculator" or "clear search" about the app on screen.
_CLEAR_FINAL = re.compile(
    r"^(?:(?:clear|hide|remove|erase|dismiss|wipe|delete|turn off) "
    r"(?:all |the |my |this |these )?(?:screen )?"
    r"(?:annotations?|overlays?|markups?|highlights?|labels?|pills?|markings?|(?:overlay|screen) (?:drawings?|ink))"
    r"|(?:clear|wipe) (?:the |my |this )?screen"
    r"|stop annotat(?:ing|ions?))$",
    re.I,
)
_CLEAR_PARTIAL = re.compile(
    r"^(?:(?:clear|hide|remove|erase|dismiss|wipe) (?:all |the |my |this )?"
    r"(?:annot\w*|overl\w*|markup\w*|screen annot\w*)|stop annot\w*)$",
    re.I,
)

# The text size of moonwalk's own drawings: "your font", "annotation text", never the text of an app.
_OWN_TEXT = (r"(?:your (?:(?:annotation|overlay|drawing|label)s? )?(?:font size|text size|font|text|writing|labels?|annotations?|drawings?)"
             r"|(?:the |all |these |those )*(?:annotations?|annotation (?:font size|text size|font|text|labels?)))")
_LARGER = r"(?:(?:a (?:lot|bit|little) |much |even )?(?P<up>bigger|larger))"
_SMALLER = r"(?:(?:a (?:lot|bit|little) |much |even )?(?P<down>smaller))"
_SIZE_FORMS = [re.compile(p, re.I) for p in (
    rf"^(?:make|draw|use) {_OWN_TEXT} (?:{_LARGER}|{_SMALLER})$",
    rf"^(?:{_LARGER}|{_SMALLER}) {_OWN_TEXT}$",
    rf"^(?:(?P<up>increase|enlarge|raise)|(?P<down>decrease|reduce|shrink|lower)) {_OWN_TEXT}$",
)]

# Screen overview phrases (triggered early even on partials like "annotate the" / "annotate my" / "annotate screen").
_OVERVIEW_NOUNS = (
    "screen", "my screen", "the screen", "this screen", "whole screen", "entire screen",
    "page", "the page", "this page", "window", "the window", "this window",
    "app", "the app", "this app", "ui", "the ui", "interface", "the interface",
    "everything", "everything on screen", "everything on the screen", "everything on my screen",
    "everything on this screen", "all of it", "it all",
    "what's on screen", "whats on screen", "what is on screen",
    "what's on the screen", "whats on the screen", "what is on the screen",
    "what's on my screen", "whats on my screen", "what is on my screen",
    "what's on this screen", "whats on this screen", "what is on this screen",
)
_OVERVIEW_FINAL = re.compile(
    r"^(?:(?:annotate|label) (?:the |my |this )?(?:whole |entire )?"
    r"(?:screen|page|window|app|ui|interface|everything(?: on (?:the |my |this )?(?:screen|page|window))?|what(?:'s|s| is) on (?:the |my |this )?screen)"
    r"|(?:show(?: me)?|explain|walk me through) what(?:'s|s| is) on (?:the |my |this )?screen"
    r"|(?:highlight|point out) everything(?: on (?:the |my |this )?(?:screen|page|window))?)$",
    re.I,
)
_OVERVIEW_PARTIAL = re.compile(
    r"^(?:annotate(?: (?:the|my|this|all|every\w*|scr\w*|pag\w*|win\w*|ui|what\w*))?"
    r"|annotate (?:the|my|this) (?:whole |entire )?(?:scr\w*|pag\w*|win\w*|ui|inter\w*)"
    r"|label (?:the|my|this) (?:whole |entire )?(?:scr\w*|pag\w*|win\w*|ui|inter\w*)"
    r"|label (?:the|my|this|every\w*|scr\w*)"
    r"|show(?: me)? what(?:'s|s| is) on(?: (?:the|my|this))?(?: scr\w*)?)$",
    re.I,
)

# Direct screen-ink shape requests: require explicit screen/overlay cue so canvas apps ("draw a cat") never false-trigger.
_SHAPE_ALIASES = {
    "star": "star", "stars": "star", "sparkle": "star", "sparkles": "star",
    "arrow": "arrow",
    "circle": "circle", "ring": "circle",
    "box": "box", "rectangle": "box", "square": "box", "frame": "box",
    "check": "check", "checkmark": "check", "check mark": "check", "tick": "check",
}
_SHAPE_WORDS = "|".join(sorted(_SHAPE_ALIASES, key=len, reverse=True))
_SCREEN_CUE = r"(?:on (?:my |the |this )?screen|on the overlay|as an? annotation|with (?:screen )?annotations?)"
_ADJS = r"(?:(?:a|an|some|the|big|small|glowing|bright|cyan|yellow|blue|red|green|white|hand-drawn|hand drawn) )*"
_DRAW_SHAPE_RE = re.compile(
    rf"^(?:(?:draw|sketch|put|add|make|annotate with) {_ADJS}"
    rf"(?P<shape>{_SHAPE_WORDS})(?: (?:shape|mark|icon))?"
    rf"(?: (?P<pre_cue>{_SCREEN_CUE}))?"
    rf"(?: (?:with (?:the )?(?:label|text|caption)|labeled|labelled|saying|titled) (?P<label>.+?))?"
    rf"(?: (?P<post_cue>{_SCREEN_CUE}))?)$",
    re.I,
)
_SCREEN_PREFIX_DRAW_RE = re.compile(
    rf"^(?:{_SCREEN_CUE})[, ]+(?:draw|sketch|put|add) {_ADJS}(?P<shape>{_SHAPE_WORDS})"
    rf"(?: (?:with (?:the )?(?:label|text|caption)|labeled|labelled|saying|titled) (?P<label>.+?))?$",
    re.I,
)

# Targeted non-destructive annotations ("highlight X", "circle X", "point to X", "show me where X is", "annotate X").
_TARGETED_FORMS = [
    (re.compile(r"^highlight (?P<q>.+)$", re.I), "highlight"),
    (re.compile(r"^(?:circle|put a (?:circle|ring) around|ring) (?P<q>.+)$", re.I), "ring"),
    (re.compile(r"^(?:point(?: an arrow)? (?:to|at)|point out|arrow (?:to|at)) (?P<q>.+)$", re.I), "pill"),
    (re.compile(r"^show(?: me)? where (?P<q>.+?)(?: is| are)?$", re.I), "pill"),
    (re.compile(r"^(?:annotate|label) (?P<q>.+)$", re.I), "pill"),
]
_STOP_ONLY = {"the", "a", "an", "my", "this", "that", "to", "at", "in", "on", "of", "for", "out", "me", "where", "is"}

# AX roles and landmark heuristics.
_TEXT_INPUT_ROLES = {"AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"}
_NAV_ROLES = {"AXOutline", "AXTable", "AXList", "AXTabGroup"}
_HEADING_ROLES = {"AXHeading"}
_BUTTON_ROLES = {"AXButton", "AXMenuButton", "AXPopUpButton", "AXTab", "AXRadioButton", "AXLink"}
_CONTROL_ROLES = {"AXCheckBox", "AXSwitch", "AXSlider", "AXSegmentedControl", "AXDisclosureTriangle"}
_SKIP_ROLES = {"AXScrollBar", "AXSplitter", "AXGrowArea", "AXMenuBar", "AXMenuBarItem"}
_GENERIC_WINDOW_BUTTONS = {
    "close", "minimize", "zoom", "full screen", "enter full screen", "exit full screen",
    "close button", "minimize button", "zoom button",
}
_ROLE_HINTS = {
    "button": {"AXButton", "AXMenuButton", "AXPopUpButton"},
    "btn": {"AXButton", "AXMenuButton", "AXPopUpButton"},
    "link": {"AXLink"},
    "field": {"AXTextField", "AXSearchField", "AXTextArea", "AXComboBox"},
    "input": {"AXTextField", "AXSearchField", "AXTextArea", "AXComboBox"},
    "box": {"AXTextField", "AXSearchField", "AXTextArea", "AXComboBox", "AXCheckBox"},
    "bar": {"AXTextField", "AXSearchField", "AXComboBox", "AXToolbar"},
    "tab": {"AXTab", "AXRadioButton", "AXButton"},
    "checkbox": {"AXCheckBox", "AXSwitch"},
    "switch": {"AXSwitch", "AXCheckBox"},
    "toggle": {"AXSwitch", "AXCheckBox"},
    "slider": {"AXSlider"},
    "dropdown": {"AXPopUpButton", "AXMenuButton", "AXComboBox"},
    "menu": {"AXPopUpButton", "AXMenuButton", "AXMenuItem"},
    "heading": {"AXHeading", "AXStaticText"},
    "title": {"AXHeading", "AXStaticText"},
    "icon": {"AXImage", "AXButton"},
}
_INTERACTIVE_ROLES = _TEXT_INPUT_ROLES | _BUTTON_ROLES | _CONTROL_ROLES | {"AXMenuItem"}


def make_overlay_message(shapes: list[dict], *, append: bool = False, still: str | None = None) -> dict:
    """Builds a wire-contract `overlay.annotate` message. Without `append` the shapes replace the drawings not kept.
    `still` is the id of the picture the coordinates were read from."""
    return {"type": "overlay.annotate", "append": bool(append), "shapes": shapes, **({"still": still} if still else {})}


def drawings_note(drawings: list[dict]) -> str:
    """The drawings on screen, as each planner turn lists them."""
    if not drawings:
        return "Your drawings on screen now: none."
    return "Your drawings on screen now (the screenshot leaves them out): " + "; ".join(
        f"{d['id']} {d.get('kind')}" + (f" {quote(d['text'])}" if d.get("text") else "")
        + f" [{','.join(str(v) for v in d.get('frame') or [])}]" + (" kept" if d.get("keep") else "") for d in drawings) + "."


def make_size_message(size: str) -> dict:
    """Sets the text size of what is drawn and of all later drawings; the client keeps it."""
    return {"type": "overlay.size", "size": size}


def make_clear_message(*, ids: list[str] | None = None, all: bool = False) -> dict:
    """Builds a wire-contract `overlay.clear` message: the drawings `ids`, every one, or those not kept."""
    return {"type": "overlay.clear", **({"ids": ids} if ids else {"all": True} if all else {})}


def _clean_utterance(text: str) -> str:
    s = " ".join(str(text or "").replace("\u2019", "'").replace("\u2018", "'").split()).strip(" .!?,;:")
    while True:
        n = _POLITE.sub("", s).strip(" ,")
        n = _TRAILING_POLITE.sub("", n).strip(" ,")
        if n == s:
            break
        s = n
    return s


def detect_annotate_intent(text: str, partial: bool = False) -> dict | None:
    """Classifies whether a partial or final utterance asks for built-in screen annotations.

    Returns one of:
    - `{"mode": "clear"}`
    - `{"mode": "size", "size": "larger|smaller"}` (the text of moonwalk's own drawings)
    - `{"mode": "screen_overview"}`
    - `{"mode": "draw_shape", "shape": "star|arrow|circle|box|check", "text": ...[, "label": ...]}`
    - `{"mode": "targeted", "text": ..., "query": ..., "style": "highlight|ring|pill"}`
    - `None` (not a screen-annotation request; canvas drawing like "draw a cat" returns `None`).
    """
    raw = str(text or "").strip()
    clean = _clean_utterance(raw)
    if not clean:
        return None
    low = clean.lower()

    # 1. Clear overlay.
    if _CLEAR_FINAL.fullmatch(clean) or (partial and _CLEAR_PARTIAL.fullmatch(clean)):
        return {"mode": "clear"}

    for pattern in _SIZE_FORMS:
        if m := pattern.fullmatch(clean):
            return {"mode": "size", "size": "larger" if m["up"] else "smaller"}

    # 2. Screen overview (also fires early on partials like "annotate the" / "annotate my" / "annotate screen").
    if _OVERVIEW_FINAL.fullmatch(clean):
        return {"mode": "screen_overview"}
    if partial and _OVERVIEW_PARTIAL.fullmatch(clean):
        return {"mode": "screen_overview"}

    # 3. Direct ink shape on screen (explicit screen/overlay cue prevents false triggers in drawing apps).
    for pattern in (_DRAW_SHAPE_RE, _SCREEN_PREFIX_DRAW_RE):
        m = pattern.fullmatch(clean)
        if m:
            has_cue = (pattern is _SCREEN_PREFIX_DRAW_RE) or bool(m.group("pre_cue") or m.group("post_cue")) \
                or low.startswith("annotate with ")
            if not has_cue:
                return None
            shape = _SHAPE_ALIASES[m.group("shape").lower()]
            res = {"mode": "draw_shape", "shape": shape, "text": raw}
            label = (m.group("label") or "").strip(" \"'\u201c\u201d.")
            if label:
                res["label"] = label
            return res

    # 4. Targeted non-destructive annotation ("highlight X", "circle X", "point to X", "show me where X is", "annotate X").
    for pattern, style in _TARGETED_FORMS:
        m = pattern.fullmatch(clean)
        if not m:
            continue
        q = m.group("q").strip(" .!?\"'\u201c\u201d")
        # Ignore bare screen/overlay cues ("circle on my screen" -> draw_shape).
        if style == "ring" and re.fullmatch(rf"{_SCREEN_CUE}", q, re.I):
            return {"mode": "draw_shape", "shape": "circle", "text": raw}
        # Strip trailing screen location boilerplate ("on the screen", "on my screen").
        q = re.sub(r" on (?:the |my |this )?screen$", "", q, flags=re.I).strip()
        q_clean = re.sub(r"^(?:the|a|an|my|this|that)\s+", "", q, flags=re.I).strip()
        toks = re.findall(r"[a-z0-9]+", q_clean.lower())
        meaningful = [t for t in toks if t not in _STOP_ONLY]
        if not meaningful or (partial and not any(len(t) >= 2 for t in meaningful)):
            return None
        # Do not misclassify "annotate the ..." while it's still an overview noun.
        if q.lower() in _OVERVIEW_NOUNS or q_clean.lower() in _OVERVIEW_NOUNS:
            return {"mode": "screen_overview"}
        # Avoid canvas-only phrasing like "circle in red" with no UI target.
        if style == "ring" and re.fullmatch(r"(?:in|with) [a-z]+", q_clean, re.I):
            return None
        return {"mode": "targeted", "text": raw, "query": q_clean, "style": style}

    return None


def _is_num(v) -> bool:
    return isinstance(v, (int, float)) and not isinstance(v, bool) and math.isfinite(v)


def _normalize_color(color, default: str = DEFAULT_COLOR) -> str:
    if not isinstance(color, str):
        return default
    c = color.strip()
    if m := _HEX6.fullmatch(c):
        return "#" + m.group(1).lower()
    if m := _HEX3.fullmatch(c):
        return "#" + "".join(ch * 2 for ch in m.group(1).lower())
    return default


def _parse_frame(frame) -> list[float] | None:
    if not isinstance(frame, (list, tuple)) or len(frame) != 4:
        return None
    if not all(_is_num(v) for v in frame):
        return None
    x, y, w, h = (float(v) for v in frame)
    if w < 0 or h < 0:
        return None
    return [round(x, 1), round(y, 1), round(w, 1), round(h, 1)]


def _parse_point(pt) -> list[float] | None:
    if not isinstance(pt, (list, tuple)) or len(pt) != 2:
        return None
    if not (_is_num(pt[0]) and _is_num(pt[1])):
        return None
    return [round(float(pt[0]), 1), round(float(pt[1]), 1)]


def _iter_elements(ax_elements) -> list[tuple[str | None, dict]]:
    if not ax_elements:
        return []
    if isinstance(ax_elements, dict):
        return [(str(k), v) for k, v in ax_elements.items() if isinstance(v, dict)]
    if isinstance(ax_elements, (list, tuple)):
        out = []
        for v in ax_elements:
            if isinstance(v, dict):
                eid = v.get("id")
                out.append((str(eid) if eid is not None else None, v))
        return out
    return []


def _trim_label(text: str, max_len: int = 30) -> str:
    s = " ".join(str(text or "").replace("\n", " ").split()).strip(" :•-—|·")
    if not s:
        return ""
    if len(s) <= max_len:
        return s
    cut = s[: max_len - 1].rsplit(" ", 1)[0]
    return (cut if len(cut) >= 10 else s[: max_len - 1]).rstrip(" ,;:-") + "…"


def _is_noise_label(s: str) -> bool:
    if not s:
        return True
    alnum = re.findall(r"[A-Za-z0-9]", s)
    if len(alnum) < 2:
        return True
    # Skip pure timestamps/numbers like "9:41 AM" or "42".
    if re.fullmatch(r"[\d:.,/%$+\-\s]+(?:am|pm)?", s, re.I):
        return True
    return False


def _infer_label(role: str, name: str, cx: float, cy: float, w: float, h: float,
                 wx0: float, wy0: float, ww: float, wh: float) -> str:
    clean = _trim_label(name, 30)
    low = clean.lower()
    in_left = cx < wx0 + ww * 0.28
    in_bottom = cy > wy0 + wh * 0.72
    if role in _TEXT_INPUT_ROLES:
        if "search" in low or role == "AXSearchField":
            return clean if (clean and len(clean) <= 22) else "Search"
        if "address" in low or "url" in low:
            return "Address bar"
        if in_bottom and (not clean or any(k in low for k in ("message", "ask", "type", "prompt", "composer", "reply", "chat"))):
            return clean if ("composer" in low or "message" in low) and len(clean) <= 24 else "Message composer"
        if not clean:
            return "Document editor" if (w > ww * 0.35 and h > wh * 0.30) else "Text input"
        return clean
    if role in _NAV_ROLES:
        if clean and not _is_noise_label(clean):
            return "Navigation & sidebar" if low == "sidebar" else clean
        return "Navigation & sidebar" if in_left else "List view"
    if not clean or _is_noise_label(clean):
        return ""
    return clean


def quick_ax_annotations(
    ax_elements: dict | list,
    screen: dict | None = None,
    window_title: str | None = None,
    frontmost_app: str | None = None,
    max_items: int = 8,
) -> list[dict]:
    """Selects spatially distributed, clean UI landmarks from `ax_elements` in < 5 ms (0 LLM calls).

    Returns `pill` shapes ready for `overlay.annotate`.
    """
    max_items = max(1, min(int(max_items), MAX_SHAPES))
    items = _iter_elements(ax_elements)
    if not items:
        return []

    sw = float(screen["width"]) if isinstance(screen, dict) and _is_num(screen.get("width")) else None
    sh = float(screen["height"]) if isinstance(screen, dict) and _is_num(screen.get("height")) else None

    # Pass 1: filter valid visible elements and compute window bounds.
    valid = []
    wx0 = wy0 = float("inf")
    wx1 = wy1 = float("-inf")
    for eid, el in items:
        f = _parse_frame(el.get("frame"))
        if not f or f[2] <= 2 or f[3] <= 2:
            continue
        x, y, w, h = f
        if sw is not None and (x + w <= 0 or x >= sw):
            continue
        if sh is not None and (y + h <= 0 or y >= sh):
            continue
        role = str(el.get("role") or "")
        if role in _SKIP_ROLES:
            continue
        valid.append((eid, el, role, x, y, w, h))
        if x < wx0:
            wx0 = x
        if y < wy0:
            wy0 = y
        if x + w > wx1:
            wx1 = x + w
        if y + h > wy1:
            wy1 = y + h

    if not valid:
        return []

    ww = max(wx1 - wx0, 1.0)
    wh = max(wy1 - wy0, 1.0)

    # Pass 2: score semantic landmarks.
    candidates = []
    for eid, el, role, x, y, w, h in valid:
        name = str(el.get("name") or "")
        enabled = el.get("enabled", True) is not False
        cx, cy = x + w * 0.5, y + h * 0.5
        label = _infer_label(role, name, cx, cy, w, h, wx0, wy0, ww, wh)
        if not label:
            continue
        low = label.lower()
        if role == "AXButton" and low in _GENERIC_WINDOW_BUTTONS:
            continue
        # Skip huge full-window background containers unless they are a text editor or nav list.
        area_ratio = (w * h) / (ww * wh)
        if area_ratio > 0.72 and role not in (_TEXT_INPUT_ROLES | _NAV_ROLES):
            continue

        score = 0.0
        cat = "other"
        if role in _TEXT_INPUT_ROLES:
            score += 95.0 if ("search" in low or "address" in low or "composer" in low or role == "AXTextArea") else 82.0
            cat = "input"
        elif role in _NAV_ROLES:
            score += 90.0
            cat = "nav"
        elif role in _HEADING_ROLES:
            score += 86.0
            cat = "heading"
        elif role in _BUTTON_ROLES:
            score += 72.0 if enabled else 48.0
            cat = "button"
            # Primary CTA or meaningful navigation buttons get a lift.
            if any(k in low for k in ("send", "new", "create", "settings", "project", "session", "account",
                                      "search", "run", "save", "submit", "open", "updates", "diff", "changes")):
                score += 14.0
        elif role in _CONTROL_ROLES:
            score += 64.0
            cat = "control"
        elif role == "AXStaticText":
            # Concise section headers / panel titles / status badges are great landmarks; long prose is not.
            wc = len(label.split())
            if len(name.strip()) > 70 or wc > 6:
                score += 36.0
            else:
                score += 66.0 if wc <= 4 else 52.0
            cat = "text"
        else:
            score += 42.0

        # Spatial bucket (3 cols x 3 rows) for balanced screen coverage.
        col = min(2, max(0, int((cx - wx0) / ww * 3)))
        row = min(2, max(0, int((cy - wy0) / wh * 3)))
        bucket = (row, col)

        # Slight preference for concise 1-4 word labels and reasonably sized targets.
        word_count = len(label.split())
        if 1 <= word_count <= 4:
            score += 6.0
        if w >= 28 and h >= 18:
            score += 4.0
        if window_title and low == window_title.strip().lower():
            score -= 10.0  # avoid repeating the window title when richer landmarks exist
        if frontmost_app and low == frontmost_app.strip().lower():
            score -= 8.0

        candidates.append((score, bucket, cat, label, eid, [round(x, 1), round(y, 1), round(w, 1), round(h, 1)], cx, cy))

    if not candidates:
        return []

    candidates.sort(key=lambda c: c[0], reverse=True)

    min_dist = max(96.0, min(ww, wh) * 0.16)
    selected: list[tuple] = []
    seen_labels: set[str] = set()
    used_buckets: set[tuple[int, int]] = set()
    cat_counts: dict[str, int] = {}

    def far_enough(cx: float, cy: float, dist: float) -> bool:
        d2 = dist * dist
        return all((cx - s[6]) ** 2 + (cy - s[7]) ** 2 >= d2 for s in selected)

    # Round 1: pick top landmark from distinct spatial buckets (diverse coverage across the whole window).
    for cand in candidates:
        if len(selected) >= max_items:
            break
        _, bucket, cat, label, _, _, cx, cy = cand
        norm_l = label.lower()
        if norm_l in seen_labels or bucket in used_buckets:
            continue
        if not far_enough(cx, cy, min_dist * 0.75):
            continue
        selected.append(cand)
        seen_labels.add(norm_l)
        used_buckets.add(bucket)
        cat_counts[cat] = cat_counts.get(cat, 0) + 1

    # Round 2: fill remaining slots with spatially separated high-scoring landmarks.
    for factor in (1.0, 0.65):
        if len(selected) >= max_items:
            break
        for cand in candidates:
            if len(selected) >= max_items:
                break
            _, _, cat, label, _, _, cx, cy = cand
            norm_l = label.lower()
            if norm_l in seen_labels:
                continue
            if cat == "text" and cat_counts.get("text", 0) >= max(2, max_items // 2):
                continue
            if not far_enough(cx, cy, min_dist * factor):
                continue
            selected.append(cand)
            seen_labels.add(norm_l)
            cat_counts[cat] = cat_counts.get(cat, 0) + 1

    # Order cleanly top-to-bottom, left-to-right (quantized bands) so streaming pills feel deliberate.
    band = max(wh / 6.0, 60.0)
    selected.sort(key=lambda s: (int((s[7] - wy0) / band), s[6]))

    out = []
    for _, _, _, label, eid, frame, cx, cy in selected:
        shape = {
            "kind": "pill",
            "frame": frame,
            "from": [round(cx, 1), round(cy, 1)],
            "text": label,
            "color": DEFAULT_COLOR,
        }
        if eid is not None:
            shape["target"] = eid
        out.append(shape)
    return out


def _tokens(s: str) -> list[str]:
    return re.findall(r"[a-z0-9]+", s.lower())


def _one_edit_away(a: str, b: str) -> bool:
    if a == b:
        return True
    la, lb = len(a), len(b)
    if abs(la - lb) > 1 or min(la, lb) < 4:
        return False
    if la == lb:
        return sum(ca != cb for ca, cb in zip(a, b)) <= 1
    short, long = (a, b) if la < lb else (b, a)
    i = j = diffs = 0
    while i < len(short) and j < len(long):
        if short[i] == long[j]:
            i += 1
            j += 1
        else:
            diffs += 1
            if diffs > 1:
                return False
            j += 1
    return True


def _strip_target_query(query: str) -> tuple[str, set[str] | None, str | None]:
    """Extracts (cleaned_name, role_hint_set, style_hint) from a user query or full targeted command."""
    s = _clean_utterance(query)
    style = None
    for pattern, st in _TARGETED_FORMS:
        if m := pattern.fullmatch(s):
            s, style = m.group("q").strip(" .!?\"'\u201c\u201d"), st
            break
    s = re.sub(r"^(?:the|a|an|my|this|that)\s+", "", s, flags=re.I)
    s = re.sub(r"\s+(?:on (?:the |my |this )?(?:screen|page|window))$", "", s, flags=re.I).strip()
    parts = s.rsplit(" ", 1)
    role_hint = None
    if len(parts) == 2 and parts[1].lower() in _ROLE_HINTS:
        role_hint = _ROLE_HINTS[parts[1].lower()]
    return s, role_hint, style


def quick_target_annotation(query: str, ax_elements: dict | list, *, style: str | None = None) -> list[dict]:
    """Resolves a target phrase against `ax_elements` in < 2 ms without an LLM call.

    Returns `[ring_or_highlight, pill]` when a confident match is found, else `[]`.
    """
    items = _iter_elements(ax_elements)
    if not items or not str(query or "").strip():
        return []

    cleaned, role_hint, inferred_style = _strip_target_query(query)
    if not cleaned:
        return []
    use_style = style or inferred_style or "highlight"

    full_toks = _tokens(cleaned)
    if not full_toks:
        return []
    stripped_toks = full_toks[:-1] if (role_hint and len(full_toks) > 1) else full_toks
    variants = [stripped_toks] if stripped_toks == full_toks else [full_toks, stripped_toks]

    best = None
    best_score = 0.0
    for eid, el in items:
        f = _parse_frame(el.get("frame"))
        if not f or f[2] <= 1 or f[3] <= 1:
            continue
        name = str(el.get("name") or "").strip()
        if not name:
            continue
        role = str(el.get("role") or "")
        enabled = el.get("enabled", True) is not False
        etoks = _tokens(name)
        if not etoks:
            continue
        ename_low = " ".join(etoks)

        score = 0.0
        for qtoks in variants:
            qstr = " ".join(qtoks)
            if ename_low == qstr:
                score = max(score, 100.0)
            elif len(qtoks) <= len(etoks) and any(
                etoks[i : i + len(qtoks)] == qtoks for i in range(len(etoks) - len(qtoks) + 1)
            ):
                extra = len(etoks) - len(qtoks)
                score = max(score, max(72.0, 90.0 - extra * 3.0))
            elif len(qstr) >= 3 and qstr in ename_low:
                score = max(score, 78.0)
            else:
                matched = sum(
                    1 for qt in qtoks
                    if any(et == qt or (min(len(qt), len(et)) >= 4 and (et.startswith(qt) or qt.startswith(et) or _one_edit_away(qt, et)))
                           for et in etoks)
                )
                ratio = matched / len(qtoks)
                if ratio >= 0.75 and (matched >= 1 if len(qtoks) == 1 else matched >= 2):
                    extra = max(0, len(etoks) - matched)
                    score = max(score, 66.0 * ratio - extra * 2.0)

        if score < 55.0:
            continue
        if role_hint:
            score += 12.0 if role in role_hint else -6.0
        if role in _INTERACTIVE_ROLES:
            score += 4.0
        if enabled:
            score += 2.0

        if score > best_score:
            best_score = score
            best = (eid, el, f, _trim_label(name, 30))

    if best is None or best_score < 58.0:
        return []

    eid, _, frame, label = best
    cx, cy = round(frame[0] + frame[2] * 0.5, 1), round(frame[1] + frame[3] * 0.5, 1)
    primary_kind = "ring" if use_style == "ring" else "highlight"

    s1 = {"kind": primary_kind, "frame": frame, "color": DEFAULT_COLOR}
    s2 = {"kind": "pill", "frame": frame, "from": [cx, cy], "text": label, "color": DEFAULT_COLOR}
    if eid is not None:
        s1["target"] = eid
        s2["target"] = eid
    return [s1, s2]


def _sparkle_paths(cx: float, cy: float, arm: float) -> list[dict]:
    """Two crossed strokes forming a crisp `+` sparkle mark."""
    return [
        {
            "kind": "path",
            "points": [[round(cx, 1), round(cy - arm, 1)], [round(cx, 1), round(cy + arm, 1)]],
            "smooth": False,
            "closed": False,
            "width": 3.0,
            "glow": True,
            "color": SPARKLE_COLOR,
        },
        {
            "kind": "path",
            "points": [[round(cx - arm, 1), round(cy, 1)], [round(cx + arm, 1), round(cy, 1)]],
            "smooth": False,
            "closed": False,
            "width": 3.0,
            "glow": True,
            "color": SPARKLE_COLOR,
        },
    ]


def quick_ink_shapes(kind: str, screen: dict | None = None, label: str = "") -> list[dict]:
    """Generates glowing freehand `path` + optional `label` shapes in < 1 ms."""
    norm = _SHAPE_ALIASES.get(str(kind or "").strip().lower())
    if not norm:
        return []

    sw = float(screen["width"]) if isinstance(screen, dict) and _is_num(screen.get("width")) else 1440.0
    sh = float(screen["height"]) if isinstance(screen, dict) and _is_num(screen.get("height")) else 900.0
    cx, cy = sw * 0.5, sh * 0.46
    r = max(72.0, min(170.0, min(sw, sh) * 0.14))
    shapes: list[dict] = []

    if norm == "star":
        # 5-pointed hand-drawn star with slight organic wobble + 3 yellow `+` sparkles.
        pts = []
        r_in = r * 0.42
        wobble = (1.00, 0.96, 1.03, 0.98, 0.97, 1.04, 1.01, 0.95, 0.99, 1.02)
        for i in range(10):
            angle = -math.pi / 2 + i * (math.pi / 5)
            rad = (r if i % 2 == 0 else r_in) * wobble[i]
            pts.append([round(cx + math.cos(angle) * rad, 1), round(cy + math.sin(angle) * rad, 1)])
        shapes.append({
            "kind": "path",
            "points": pts,
            "smooth": True,
            "closed": True,
            "width": 4.0,
            "glow": True,
            "color": DEFAULT_COLOR,
        })
        shapes.extend(_sparkle_paths(cx - r * 1.15, cy - r * 0.55, max(8.0, r * 0.11)))
        shapes.extend(_sparkle_paths(cx + r * 1.18, cy - r * 0.42, max(10.0, r * 0.14)))
        shapes.extend(_sparkle_paths(cx + r * 0.92, cy + r * 0.72, max(7.0, r * 0.09)))
    elif norm == "circle":
        pts = []
        n = 16
        for i in range(n):
            angle = 2 * math.pi * i / n
            rad = r * (1.0 + 0.03 * math.sin(3 * angle))
            pts.append([round(cx + math.cos(angle) * rad, 1), round(cy + math.sin(angle) * rad, 1)])
        shapes.append({
            "kind": "path",
            "points": pts,
            "smooth": True,
            "closed": True,
            "width": 3.5,
            "glow": True,
            "color": DEFAULT_COLOR,
        })
    elif norm == "box":
        hw, hh = r * 1.25, r * 0.85
        pts = [
            [round(cx - hw, 1), round(cy - hh, 1)],
            [round(cx + hw, 1), round(cy - hh, 1)],
            [round(cx + hw, 1), round(cy + hh, 1)],
            [round(cx - hw, 1), round(cy + hh, 1)],
        ]
        shapes.append({
            "kind": "path",
            "points": pts,
            "smooth": False,
            "closed": True,
            "width": 3.5,
            "glow": True,
            "color": DEFAULT_COLOR,
        })
    elif norm == "arrow":
        x0, y0 = cx - r * 1.2, cy + r * 0.55
        x1, y1 = cx + r * 0.9, cy - r * 0.45
        shaft = [
            [round(x0, 1), round(y0, 1)],
            [round(cx - r * 0.45, 1), round(cy + r * 0.05, 1)],
            [round(cx + r * 0.25, 1), round(cy - r * 0.30, 1)],
            [round(x1, 1), round(y1, 1)],
        ]
        head_len = max(18.0, r * 0.22)
        head = [
            [round(x1 - head_len * 0.95, 1), round(y1 - head_len * 0.15, 1)],
            [round(x1, 1), round(y1, 1)],
            [round(x1 - head_len * 0.35, 1), round(y1 + head_len * 0.85, 1)],
        ]
        shapes.append({"kind": "path", "points": shaft, "smooth": True, "closed": False, "width": 3.8, "glow": True, "color": DEFAULT_COLOR})
        shapes.append({"kind": "path", "points": head, "smooth": False, "closed": False, "width": 3.8, "glow": True, "color": DEFAULT_COLOR})
    elif norm == "check":
        pts = [
            [round(cx - r * 0.65, 1), round(cy + r * 0.05, 1)],
            [round(cx - r * 0.15, 1), round(cy + r * 0.55, 1)],
            [round(cx + r * 0.78, 1), round(cy - r * 0.52, 1)],
        ]
        shapes.append({
            "kind": "path",
            "points": pts,
            "smooth": False,
            "closed": False,
            "width": 4.5,
            "glow": True,
            "color": DEFAULT_COLOR,
        })

    clean_label = str(label or "").strip()[:MAX_TEXT]
    if clean_label:
        xs, ys = zip(*(p for s in shapes for p in s["points"]))
        shapes.append({
            "kind": "label",
            "frame": [min(xs), min(ys), round(max(xs) - min(xs), 1), round(max(ys) - min(ys), 1)],
            "from": [round(cx, 1), round(cy + r + 49.0, 1)],
            "text": clean_label,
            "color": LABEL_COLOR,
        })
    return [{**s, "follow": False} for s in shapes]


def _resolve_target(target, elements: dict | None) -> tuple[str | dict | None, list[float] | None]:
    """Validates a `target` (element id or `{role, name}` selector) and resolves its frame when `elements` is given."""
    if isinstance(target, str):
        t = target.strip()
        if not t:
            return None, None
        if elements is None:
            return t, None
        el = elements.get(t) if isinstance(elements, dict) else None
        if not isinstance(el, dict):
            return None, None
        return t, _parse_frame(el.get("frame"))

    if isinstance(target, dict) and target and set(target) <= {"role", "name"}:
        if not all(isinstance(v, str) and v.strip() for v in target.values()):
            return None, None
        sel = {k: v.strip() for k, v in target.items()}
        if elements is None:
            return sel, None
        want_role = sel.get("role")
        want_name = sel.get("name", "").lower()
        hits = []
        for eid, el in _iter_elements(elements):
            if want_role and el.get("role") != want_role:
                continue
            ename = str(el.get("name") or "")
            if want_name and want_name not in ename.lower():
                continue
            hits.append((eid, el))
        if want_name:
            exact = [h for h in hits if str(h[1].get("name") or "").lower() == want_name]
            if exact:
                hits = exact
        if len(hits) == 1:
            return (hits[0][0] or sel), _parse_frame(hits[0][1].get("frame"))
        return None, None

    return None, None


def _name(obj: dict) -> str | None:
    name = obj.get("name")
    return name.strip()[:MAX_NAME] or None if isinstance(name, str) else None


def _options(obj: dict) -> dict:
    name = _name(obj)
    return {**({"name": name} if name else {}), **({"size": obj["size"]} if obj.get("size") in SIZES else {}),
            **({"keep": True} if name or obj.get("keep") is True else {}),
            **({"follow": False} if obj.get("follow") is False else {})}


def validate_shape(obj: dict, elements: dict | None = None) -> dict | None:
    """Strictly validates and normalizes one annotation shape against the shared wire contract.

    Returns a clean normalized dict, or `None` if invalid.
    """
    if not isinstance(obj, dict):
        return None
    kind = obj.get("kind")
    if not isinstance(kind, str) or kind not in VALID_KINDS:
        return None

    default_color = LABEL_COLOR if kind == "label" else DEFAULT_COLOR
    color = _normalize_color(obj.get("color"), default_color)

    if kind == "path":
        raw_pts = obj.get("points")
        if not isinstance(raw_pts, (list, tuple)) or len(raw_pts) < 2:
            return None
        pts = []
        for p in raw_pts:
            parsed = _parse_point(p)
            if parsed is None:
                return None
            pts.append(parsed)
        if len(pts) > MAX_POINTS:
            # Uniformly downsample while preserving first and last points.
            step = (len(pts) - 1) / (MAX_POINTS - 1)
            pts = [pts[round(i * step)] for i in range(MAX_POINTS)]
        width = obj.get("width", 3.0)
        if not _is_num(width):
            return None
        width = round(max(0.5, min(float(width), 24.0)), 2)
        out = {
            "kind": "path",
            "points": pts,
            "smooth": bool(obj.get("smooth", True)),
            "closed": bool(obj.get("closed", False)),
            "width": width,
            "glow": bool(obj.get("glow", True)),
            "color": color,
        }
        if isinstance(obj.get("text"), str) and obj["text"].strip():
            out["text"] = obj["text"].strip()[:MAX_TEXT]
        return {**out, **_options(obj)}

    # Non-path shapes require a valid `frame` and/or resolvable `target`.
    explicit_frame = _parse_frame(obj.get("frame")) if "frame" in obj and obj["frame"] is not None else None
    if "frame" in obj and obj["frame"] is not None and explicit_frame is None:
        return None

    target_val = None
    resolved_frame = None
    if "target" in obj and obj["target"] is not None:
        target_val, resolved_frame = _resolve_target(obj["target"], elements)
        if target_val is None and explicit_frame is None:
            return None

    frame = explicit_frame or resolved_frame
    if target_val is None and frame is None and not (kind == "label" and obj.get("from")):  # a label may only have a spot
        return None

    raw_text = obj.get("text", "")
    if raw_text is None:
        raw_text = ""
    if not isinstance(raw_text, str):
        return None
    text = raw_text.strip()[:MAX_TEXT]
    if kind in ("pill", "label", "callout") and not text:
        return None

    from_pt = None
    if "from" in obj and obj["from"] is not None:
        from_pt = _parse_point(obj["from"])
        if from_pt is None:
            return None

    out = {"kind": kind, "color": color}
    if target_val is not None:
        out["target"] = target_val
    if frame is not None:
        out["frame"] = frame
    if from_pt is not None:
        out["from"] = from_pt
    if text:
        out["text"] = text
    subtitle = obj.get("subtitle")
    if kind in ("pill", "callout") and isinstance(subtitle, str) and " ".join(subtitle.split()):
        out["subtitle"] = " ".join(subtitle.split())[:MAX_SUBTITLE]
    return {**out, **_options(obj)}


def named_shape(obj: dict, elements: dict | None, named: dict) -> dict | None:
    """validate_shape for a shape that may have a name. One with a name and no `kind` gives only what changes in the
    drawing of that name; the result is the whole shape, with `changed`. `named` holds the last shape of each name."""
    name = _name(obj)
    if not name:
        return validate_shape(obj, elements)
    if "kind" in obj:
        shape = validate_shape(obj, elements)
    elif name in named:
        place = ("frame", "target", "points")
        # An unchanged place is the client's to know: the element may be gone and the drawing may have moved.
        old = ("target",) if not any(k in obj for k in place) else (*place, "from")
        shape = validate_shape({**{k: v for k, v in named[name].items() if k not in old}, **obj}, elements)
        if shape:
            shape["changed"] = [k for k in obj if k != "name"]
    else:
        return None
    if shape:
        named[name] = {k: v for k, v in shape.items() if k != "changed"}
    return shape


def validate_shapes(objs, elements: dict | None = None, max_shapes: int = MAX_SHAPES) -> list[dict]:
    """Validates a sequence of raw shape dicts, dropping invalid ones and capping at `max_shapes`. A change to a named
    drawing stays as it is; named_shape checks it."""
    if not isinstance(objs, (list, tuple)):
        return []
    out = []
    for obj in objs:
        if len(out) >= max_shapes:
            break
        v = obj if isinstance(obj, dict) and _name(obj) and "kind" not in obj else validate_shape(obj, elements)
        if v is not None:
            out.append(v)
    return out


class AnnotationStreamParser:
    """Incremental JSON stream parser yielding validated annotation shapes the instant each object completes.

    Supports:
    - `{"action":"annotate","shapes":[{...},{...}]}`
    - `{"annotate":[{...},{...}]}`
    - `{"plan":[{"action":"annotate","shapes":[{...},{...}]}]}`
    - Arbitrary chunk splits (down to 1 byte/char) and leading prose/code fences before JSON.
    """

    def __init__(self, elements: dict | None = None, *, max_shapes: int = MAX_SHAPES, named: dict | None = None,
                 place=lambda shape: shape):
        self.elements = elements
        self.place = place  # turns the positions of a raw shape into global points
        self.named = {} if named is None else named
        self.max_shapes = max_shapes
        self.reset()

    def reset(self) -> None:
        self._buf = ""
        self._i = 0
        self._in_str = False
        self._esc = False
        self._str_start = 0
        # Stack entries: ["obj", last_key, expect_val, start] or ["arr", is_shapes_arr, elem_start]
        self._stack: list[list] = []
        self.emitted = 0
        self.add = False  # the step whose shapes came last has "add":true before them

    def feed(self, chunk: str) -> list[dict]:
        """Feeds a raw text delta from an LLM stream and returns any newly completed valid shapes."""
        if not chunk:
            return []
        self._buf += chunk
        out: list[dict] = []
        buf = self._buf
        n = len(buf)

        while self._i < n:
            c = buf[self._i]
            i = self._i
            self._i += 1

            if not self._stack:
                if c == "{":
                    self._stack.append(["obj", None, False, i])
                continue

            if self._in_str:
                if self._esc:
                    self._esc = False
                elif c == "\\":
                    self._esc = True
                elif c == '"':
                    self._in_str = False
                    top = self._stack[-1]
                    if top[0] == "obj" and not top[2]:
                        # Object key just closed (before `:`).
                        top[1] = buf[self._str_start + 1 : i]
                continue

            if c == '"':
                self._in_str = True
                self._str_start = i
                continue

            top = self._stack[-1]
            if c == ":" and top[0] == "obj":
                top[2] = True
            elif c == "," and top[0] == "obj":
                top[1] = None
                top[2] = False
            elif c == "{":
                if top[0] == "arr" and top[1] and top[2] is None:
                    top[2] = i
                self._stack.append(["obj", None, False, i])
            elif c == "[":
                in_shapes = any(f[0] == "arr" and f[1] for f in self._stack)
                is_shapes = (not in_shapes) and top[0] == "obj" and top[2] and top[1] in ("shapes", "annotate")
                if is_shapes:
                    self.add = bool(_ADD.search(buf, top[3], i))
                self._stack.append(["arr", is_shapes, None])
            elif c == "}":
                if top[0] != "obj":
                    self._stack.clear()
                    continue
                self._stack.pop()
                if self._stack:
                    parent = self._stack[-1]
                    if parent[0] == "arr" and parent[1] and parent[2] is not None:
                        start = parent[2]
                        parent[2] = None
                        if self.emitted < self.max_shapes:
                            try:
                                raw = json.loads(buf[start : i + 1])
                            except ValueError:
                                raw = None
                            shape = named_shape(self.place(raw), self.elements, self.named) if isinstance(raw, dict) else None
                            if shape is not None:
                                self.emitted += 1
                                out.append(shape)
                    elif parent[0] == "obj":
                        parent[2] = False
            elif c == "]":
                if top[0] != "arr":
                    self._stack.clear()
                    continue
                self._stack.pop()
                if self._stack and self._stack[-1][0] == "obj":
                    self._stack[-1][2] = False

        return out
