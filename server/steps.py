"""Rules for the steps of a plan: their fields, checks, times, and which ones belong together."""
import itertools
import math

import short
from quote import quote
from results import _inside
from server import FIELD_ROLES

TIMED = ("click", "key", "drag", "move", "scroll", "watch")  # actions that can carry at_ms
MAX_TIMES, MAX_AT_MS, MAX_HOLD_MS = 100, 60000, 10000
ROWS_PT = 200  # an element with a repeated name is told from the others by what is this close above or below it


def _num(obj, k):
    v = obj.get(k)
    if isinstance(v, bool) or not isinstance(v, (int, float)):
        raise ValueError(f"{k} must be a number")
    return round(v)


def _hold(obj):
    if obj.get("hold_ms") is None:
        return {}
    ms = _num(obj, "hold_ms")
    if not 1 <= ms <= MAX_HOLD_MS:
        raise ValueError(f"hold_ms must be 1 to {MAX_HOLD_MS}")
    return {"hold_ms": ms}


def _selector(t):
    return isinstance(t, dict) and t and set(t) <= {"role", "name"} and all(isinstance(v, str) for v in t.values())


def _region(region, smallest):
    if not isinstance(region, list) or len(region) != 4:
        raise ValueError("region must be [x, y, w, h]")
    region = [_num({"region": v}, "region") for v in region]
    if min(region[2:]) < smallest:
        raise ValueError("region is too small, make it larger")
    return region


def drop_empty_contains(c):
    """An empty contains only says the field is there: with value_of it becomes appears, on the focused element no check."""
    if not isinstance(c, dict):
        return c
    if set(c) in ({"contains"}, {"value_of", "contains"}) and c["contains"] == "":
        return {"appears": c["value_of"]} if c.get("value_of") else None
    if len(c) == 1 and next(iter(c)) in ("any", "all") and isinstance(next(iter(c.values())), list):
        (k, v), = c.items()
        empty = [isinstance(x, dict) and x.get("contains") == "" and set(x) <= {"value_of", "contains"} for x in v]
        if any(empty):
            subs = [x for x in (drop_empty_contains(x) if e else x for x, e in zip(v, empty)) if x is not None]
            return {k: subs} if subs else None
        return {k: [drop_empty_contains(x) if isinstance(x, dict) else x for x in v]}
    return c


def check_check(c):
    """Raise ValueError unless c is a non-null check from protocol.md v2."""
    bad = ValueError(f"invalid check {quote(c)}")
    if not isinstance(c, dict):
        raise bad
    if set(c) in ({"contains"}, {"value_of", "contains"}):
        if not isinstance(c["contains"], str) or not c["contains"] \
                or not (c.get("value_of") is None or _selector(c["value_of"])):
            raise bad
        return
    if len(c) != 1:
        raise bad
    (k, v), = c.items()
    if k in ("appears", "disappears", "enabled", "disabled"):
        ok = _selector(v)
    elif k in ("frontmost_app", "window_title_contains"):
        ok = isinstance(v, str) and v
    elif k == "window_on_display":
        d = v.get("display") if isinstance(v, dict) else None
        ok = (isinstance(v, dict) and set(v) <= {"app", "title", "display"}
              and not isinstance(d, bool) and (isinstance(d, int) or isinstance(d, str) and d.strip())
              and all(isinstance(v.get(x), str) and v[x] for x in ("app", "title") if x in v))
    elif k in ("any", "all"):
        ok = isinstance(v, list) and v
        for sub in v if ok else []:
            check_check(sub)
    else:
        ok = False
    if not ok:
        raise bad


def seen_points(step, screen):
    """The step, unless it acts by coordinates on a display the screenshot does not show. Raises ValueError."""
    if not (screen or {}).get("width") or step.get("action") == "when":
        return step
    places = [(step.get(kx), step.get(ky)) for kx, ky in (("x", "y"), ("to_x", "to_y"))] + [tuple(p) for p in step.get("points") or []]
    for p in places:
        if len(p) == 2 and all(isinstance(v, (int, float)) for v in p) and not _inside(p, screen):
            raise ValueError(f"{step['action']} at a point on a display the screenshot does not show: "
                             "switch_screen to it first, or use an element")
    return step


def named_once(t, elements):
    """Whether element t has a name that no other element of its role has."""
    key = lambda e: (e.get("role"), str(e.get("name") or "").lower())
    return bool(elements[t].get("name")) and sum(key(e) == key(elements[t]) for e in elements.values()) == 1


def rows_kept(t, was, now):
    """Whether element t and all that is up to ROWS_PT above or below it are the same in `now` as in `was`."""
    if not (f := was[t].get("frame")):
        return False
    near = lambda els: {i: short.look_of(e) for i, e in els.items() if (g := e.get("frame"))
                        and max(g[1] - f[1] - f[3], f[1] - g[1] - g[3]) <= ROWS_PT}
    return near(was) == near(now)


def _times(at, key):
    """The times an at_ms or at_interval value stands for: one, a list, or {"from","every","count"}."""
    most = MAX_AT_MS if key == "at_ms" else 200
    if isinstance(at, dict):
        first, every, count = at.get("from", 0), at.get("every"), at.get("count")
        _num({"from": first}, "from"), _num(at, "every")
        if every <= 0 or type(count) is not int or not 1 <= count <= MAX_TIMES:
            raise ValueError(f"{key} needs every above 0 and a count from 1 to {MAX_TIMES}")
        at = [first + i * every for i in range(count)]
    at = at if isinstance(at, list) else [at]
    if not 1 <= len(at) <= MAX_TIMES or not all(0 <= _num({key: t}, key) <= most for t in at):
        raise ValueError(f"{key} must be from 0 to {most}, a list of 1 to {MAX_TIMES} of them, or from, every and count")
    return [round(t) if key == "at_ms" else round(t, 3) for t in at]


def time_key(step):
    """"at_ms" or "at_interval" for a step, raw or parsed, that has one, else None."""
    return next((k for k in ("at_ms", "at_interval") if isinstance(step, dict) and step.get(k) is not None), None)


# A click on one of these fills in or chooses. The client's editableRoles, choosingRoles and listRoles.
FORM_ROLES = {"AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXSecureTextField", "AXPopUpButton", "AXMenuButton", "AXCheckBox",
              "AXRadioButton", "AXSwitch", "AXMenuItem", "AXMenu", "AXList", "AXStaticText", "AXRow", "AXCell", "AXOutline", "AXTable"}


def can_send(step, elements):
    """Whether a raw step can send the fields filled in before it: a click on anything else, Return or a line break."""
    if step.get("action") == "click":
        target = step.get("target")
        return (target if isinstance(target, dict) else elements.get(str(target), {})).get("role") not in FORM_ROLES
    if step.get("action") == "type":
        return "\n" in str(step.get("text"))
    return step.get("action") == "key" and any(k in str(step.get("keys")).lower() for k in ("return", "enter"))


def written_in(step, click, moved, elements):
    """The id of the listed text field that a raw step writes in: the one it names or the last click went to, else the focused
    one. `moved`: steps since that click can have moved the focus, so the focused one comes first."""
    focused = [i for i, e in elements.items() if e.get("focused") and e.get("role") in FIELD_ROLES]
    t = step.get("target") or (click or {}).get("target")
    if isinstance(t, dict):
        hits = [i for i, e in elements.items() if t.get("role") in (None, e.get("role")) and str(t.get("name")).lower() == str(e.get("name")).lower()]
    elif t or not click:
        hits = [str(t)]
    else:
        x, y = click.get("x"), click.get("y")
        hits = [i for i, e in elements.items() if len(f := e.get("frame") or ()) == 4 and all(isinstance(v, (int, float)) for v in (x, y))
                and f[0] <= x <= f[0] + f[2] and f[1] <= y <= f[1] + f[3]]
    hits = [i for i in hits if elements.get(i, {}).get("role") in FIELD_ROLES]
    hits = focused or hits if moved and not step.get("target") else hits or focused
    return min(hits, key=lambda i: math.prod((elements[i].get("frame") or ())[2:]), default=None)


def once_enabled(step, group, elements):
    """Lets a click on the element that the "when" step before it sees enabled find it by that check: a button can be
    "Skip in 9" until it can be pressed and "Skip" then."""
    seen, t = group[-1].get("seen") if group else None, step.get("target")
    sel = seen.get("enabled") if isinstance(seen, dict) else None
    if not (sel and sel.get("name") and step["action"] == "click" and isinstance(t, dict)):
        return
    hits = [e for e in elements.values() if sel["name"].lower() in str(e.get("name") or "").lower()
            and str(sel.get("role") or e.get("role")).lower() == str(e.get("role")).lower()]
    if len(hits) == 1 and t == {"role": hits[0].get("role"), "name": hits[0]["name"]}:
        step["target"] = {**t, "name": sel["name"]}


def goes_with(step, group):
    """Whether a step is sent together with the steps in `group`: it has a time, or it is or follows a "when" step.
    Raises ValueError when its time has no clock."""
    key, whens = time_key(step), [st for st in group if st["action"] == "when"]
    if key == "at_interval" and not (whens and whens[-1]["seen"] == "repeat"):
        raise ValueError('at_interval needs a "when" step before it that sees "repeat"')
    if key and group and time_key(group[-1]) not in (key, None):
        raise ValueError("steps next to each other need the same kind of time, at_ms or at_interval")
    return bool(key or whens or step["action"] == "when")


def by_field(step):
    """The steps for one that fills several fields: a click by id and the text for each. The id on the text makes the client
    type only while that field has the focus, and read all these fields again before the first press after them."""
    if "fields" not in step:
        return [step]
    out = []
    for t, text in step["fields"].items():
        out += [{"action": "click", "target": t, "button": "left", "count": 1, "hit_test": True, "check": None, "timeout_ms": step["timeout_ms"]},
                {"action": "type", "target": t, "text": text, "check": None, "timeout_ms": step["timeout_ms"]}]
    out[-1]["check"] = step["check"]
    return out


def spread(steps):
    """The steps with timed neighbours merged by time, one step for each time, and a step for several fields taken apart.
    Only the last of them keeps a check."""
    out = []
    for key, group in itertools.groupby(steps, time_key):
        group = list(group)
        if key:
            group = sorted(({**st, key: t} for st in group for t in st[key]), key=lambda st: st[key])
            check = next((st["check"] for st in reversed(group) if st["check"]), None)
            group = [{**st, "check": check if st is group[-1] else None} for st in group]
        out += [part for st in group for part in by_field(st)]
    return out
