"""How steps ended: words for the planner and the user, and whether a check shows the result."""
import json
import re

import directed
from observation import UNCHANGED
from pictures import View
from quote import quote
from server import FIELD_ROLES

BESIDE_PT = 24  # a line of text: what came this close to a text belongs to it
# What to do instead, for refusals whose detail alone does not say it.
NACK_HINTS = {"key_not_allowed": "these keys lose work at once (log out, force quit, empty the Trash), or this is a test run: "
                                 "open the menu and click the item, or click the control",
              "quit_moonwalk": "that would quit moonwalk during the task; the user can quit it from the moonwalk menu"}


def nack_hint(detail):
    return f": {NACK_HINTS[detail]}" if detail in NACK_HINTS else ""


def describe_result(cmd, res):
    what = f'{res.get("id") or "-"} {cmd["action"]}'
    if res.get("type") == "computer.input.nack":
        detail = f' ({res["detail"]})' if res.get("detail") else ""
        return f'{what}: refused, {res.get("reason")}{detail}{nack_hint(res.get("detail"))}'
    if not res.get("ok"):
        return f'{what}: failed, {res.get("error")}'
    if "focused_value" in res:
        return f'{what}: ok, focused element value now ends with {quote(res["focused_value"])}'
    return f"{what}: ok" + (f', {res["detail"]}' if res.get("detail") else "")


# Reasons the client stops a plan before a step posts input (protocol: pre-action guard).
GUARD_ABORTS = {"unexpected_modal": "an unexpected dialog or sheet appeared",
                "window_changed": "the target window moved, closed or lost focus",
                "replaced": "a new plan took its place",
                "screen_away": "the display was gone or locked"}


def check_goal(c):
    """What a check expected, in a few words, or None."""
    if not isinstance(c, dict):
        return None
    for k in ("window_title_contains", "frontmost_app"):
        if isinstance(c.get(k), str) and c[k]:
            return c[k]
    if isinstance(w := c.get("window_on_display"), dict):
        return f'{w.get("app") or w.get("title") or "the window"} on {w.get("display")}'
    for k, state in {"appears": "", "disappears": " gone", "enabled": " ready to use", "disabled": " disabled"}.items():
        if isinstance(c.get(k), dict) and (n := c[k].get("name") or c[k].get("role")):
            return n + state
    if "contains" in c:
        return f'"{c["contains"]}" in {(c.get("value_of") or {}).get("name") or "the field"}'
    sub = c.get("any") or c.get("all")
    return check_goal(sub[0]) if isinstance(sub, list) and sub else None


def failure_note(end, label):
    """Why a step did not work, in plain words for agent.status: "Still on New Tab (expected YouTube)"."""
    kind, detail = end.get("type"), end.get("detail")
    if end.get("reason") in GUARD_ABORTS:
        return f"{label}: not run, {GUARD_ABORTS[end['reason']]}"
    if kind == "plan.check_failed":
        obs = end.get("observed") or {}
        where, want = obs.get("window") or obs.get("frontmost_app"), check_goal(end.get("check"))
        if where and want:
            return f"Still on {where} (expected {want})"
        return f"{label}: the expected change did not happen" + (f" ({want})" if want else "")
    if kind == "computer.input.nack":
        return f"{label}: refused ({end.get('reason') or 'refused'}" + (f", {detail})" if detail else ")") + nack_hint(detail)
    if kind == "timeout":
        return f"{label}: no reply from the Mac"
    return f"{label}: failed ({end.get('error') or detail or 'no reason given'})"


def mark(step, res):
    """Sets a status step from a command or plan result: done, or failed with why."""
    step["status"] = "done" if res.get("ok") or res.get("type") == "plan.completed" else "failed"
    if step["status"] == "failed":
        step["detail"] = failure_note(res, step["label"])


def has_settled(res):
    """Whether the client saw the screen come to rest after the step with this result. Not when nothing changed, as the
    effect can still come, and not while a page loads."""
    return bool(res.get("ok") and "settle_ms" in res and res.get("changed") is not False
                and (res.get("load") or {}).get("state") != "loading")


def shows_a_page(elements, app):
    """Whether the window can show a web page, where content can come from the network after the screen came to rest: a browser,
    links, or no known elements at all, as in some Electron apps."""
    return not elements or bool(re.fullmatch(directed.BROWSERS, app or "", re.I)) or any(e.get("role") == "AXLink" for e in elements.values())


def new_name(now, before):
    """The name of an element of `now` that `before` lacks. A button that only changed its label is not new."""
    names, places = {e.get("name") for e in before.values()}, {str((e.get("role"), e.get("frame"))) for e in before.values()}
    return next((e["name"] for e in now.values()
                 if e.get("name") and e["name"] not in names and str((e.get("role"), e.get("frame"))) not in places), None)


def carried_out(sent, results, end):
    """How many of the sent steps the client carried out, one whose check then failed included. Reading is not one."""
    ran = {r.get("id") for r in results if r.get("ok")} | ({end.get("id")} if end["type"] == "plan.check_failed" else set())
    return sum(st["id"] in ran and st["action"] != "read_text" for st in sent)


def mark_plan(steps, results, end):
    """Status steps of one plan: done up to the step that failed, that one failed, the rest skipped. A plan stopped after a
    click that changed nothing, or replaced by a new one, has no failed step."""
    for i, st in enumerate(steps):
        if end["type"] == "plan.completed" or i < len(results):
            st["status"] = "done"
        elif i == len(results) and end["type"] != "plan.stopped" and end.get("reason") != "replaced":
            mark(st, end)
        else:
            st["status"] = "skipped"


def displays_note(displays, screen, view=View()):
    """The displays in pixels of `view`, which one the screenshot shows, and how to look at another."""
    viewing = (screen or {}).get("id")
    lines = []
    for d in displays:
        tags = [t for t, on in (("main", d.get("main")), ("viewing", d.get("id") == viewing or
                                                          viewing is None and d.get("active"))) if on]
        frame = view.pixels([d.get("x") or 0, d.get("y") or 0, d.get("width") or 0, d.get("height") or 0])
        lines.append(f'- {d.get("id")} {quote(str(d.get("name") or ""))} [{",".join(map(str, frame))}]'
                     + "".join(f" {t}" for t in tags))
    return ("Displays, in the pixels of the screenshot like everything else (outside it x and y are negative or beyond its size):\n"
            + "\n".join(lines) + "\nThe screenshot shows the display marked viewing. To see another display, "
            '{"action":"switch_screen","display":"next"} ("main", "secondary", a name or an id). A question about '
            "which apps or windows are open, on any display, is answered at once from Open windows, without "
            "switching; switch only when the contents of another display matter.")


def _inside(p, box):
    """Whether global point p lies in a display or other box with x, y, width and height."""
    x, y = box.get("x") or 0, box.get("y") or 0
    return x <= p[0] < x + (box.get("width") or 0) and y <= p[1] < y + (box.get("height") or 0)


def windows_note(windows):
    """The open windows, one line each, front to back per display."""
    lines = []
    for d in dict.fromkeys(w.get("display") for w in windows):
        for w in (w for w in windows if w.get("display") == d):
            title = str(w.get("title") or "")
            lines.append(f'- {d}: {w.get("app")}' + (f" {json.dumps(title, ensure_ascii=False)}" if title else "")
                         + (" (minimized)" if w.get("minimized") else ""))
    return "Open windows, front to back per display:\n" + "\n".join(lines)


def unchecked_drag(steps):
    """True when steps drag by raw x,y with no check, other than a drawing batch (fast strokes, or 3 drags or more):
    such a drag of a thin divider can miss, so its plan must not end the task before someone looks."""
    raw = [st for st in steps if st.get("action") == "drag" and not st.get("target") and not st.get("files")
           and not st.get("points")]
    return bool(raw) and len(raw) < 3 and not any(st.get("fast") for st in raw) \
        and any(st.get("check") is None for st in raw)


def state_of(el):
    return el.get("role"), el.get("name"), str(el.get("value"))


def words_of(*texts):
    return set(re.findall(r"\w+", " ".join(str(x or "") for x in texts).casefold()))


def texts_of(els):
    return [el.get(k) for el in els for k in ("name", "value")]


def asked(part):
    """The selector of a part of a check, and the text that its value has to contain."""
    if "contains" in part:
        return part.get("value_of") or {"focused": True}, part["contains"].casefold()
    return next(iter(part.values())), ""


def met_by(part, els):
    """The elements that a part of a check selects."""
    sel, want = asked(part)
    return [el for el in els.values() if (not sel.get("focused") or el.get("focused") is True)
            and str(sel.get("role") or el.get("role")).casefold() == str(el.get("role")).casefold()
            and str(sel.get("name") or "").casefold() in str(el.get("name") or "").casefold()
            and want in f'{el.get("value") or ""}\n{el.get("name") or ""}'.casefold()]


def beside(a, b):
    """Whether two elements are so close that their texts belong together."""
    if not a.get("frame") or not b.get("frame"):
        return False
    (x, y, w, h), (x2, y2, w2, h2) = a["frame"], b["frame"]
    return max(x2 - x - w, x - x2 - w2, y2 - y - h, y - y2 - h2) <= BESIDE_PT


def says_more(step, before, after, typed=()):
    """Whether the passed check of `step` was met by a text that says more than it asked for, as "Not sent, press Send
    again" does for "sent". "late" when `after` does not show what met it."""
    was, now = set(map(state_of, before.values())), set(map(state_of, after.values()))
    known = words_of(*texts_of(el for el in before.values() if state_of(el) not in now), *typed)
    named, message = [], words_of(next((t for t in reversed(typed) if t), ""))  # what was typed last
    seen = [words_of(*texts_of([el])) for el in before.values()]
    came = [el for el in after.values() if state_of(el) not in was]

    def told(words):
        """Whether these are only numbers, as a time, and words of one older text, as the name of the user."""
        return any({w for w in words if not w[0].isdigit()} <= old for old in seen)

    def judge(c):
        """How a part is met: "text" by a new one that says no more, "more" by one that does, "met" otherwise, or None."""
        if "any" in c or "all" in c:
            got = {judge(x) for x in c.get("any") or c["all"]}
            if "all" in c and None in got:
                return "more" if "more" in got else None
            order = ("more", "text", "met") if "all" in c else ("text", "more", "met")
            return next((k for k in order if k in got), None)
        if {"frontmost_app", "window_title_contains", "window_on_display"} & set(c):
            return "met"
        hits = met_by(c, after)
        if "disappears" in c:
            return None if hits else "met"
        if "enabled" in c or "disabled" in c:
            return "met" if any(el.get("enabled", True) is ("enabled" in c) for el in hits) else None
        sel, want = asked(c)
        named.extend([sel.get("name"), want])
        new = [el for el in hits if state_of(el) not in was]
        words = words_of(sel.get("name"), want)
        for el in new:
            says = words_of(*texts_of([el]))
            if says <= known | words or words and words <= message <= says and told(says - message):
                # Beside the sent message another new text can say that it did not arrive.
                near = [o for o in came if beside(el, o) and o.get("role") not in FIELD_ROLES] if message and message <= says else []
                return "text" if all(told(words_of(*texts_of([o])) - message - known) for o in near) else "more"
        return "more" if new else "met" if hits or "contains" in c else None  # the client reads values that are not sent
    how = judge(step["check"]) if step.get("check") else "met"
    if how is None and words_of(*named) and words_of(*named) <= words_of(*typed):
        return False  # the user's own words, in a window with too many elements to list them
    return "late" if how is None else how == "more"


def shows_result(step, before, after, typed=()):
    """True when the passed check of `step` shows text or an element that was not in `before`, the elements just before
    it ran, and nothing the planner does not know came with it. A closed dialog, a window title or the frontmost app only
    shows that the screen moved on. A check names a part of a text: the rest of it, or a new text right beside it, can say
    that it did not work ("Subtitles: Danish (automatic)", "0 lines"), unless those words were in what it replaced or in
    `typed`."""
    hits, named = [], []

    def new(c):
        if "all" in c:
            return any([new(x) for x in c["all"]])
        if "any" in c:
            return all([new(x) for x in c["any"]])
        # Typed text may not be committed yet.
        if not ("contains" in c or "appears" in c and step["action"] not in ("type", "clipboard_paste")) or met_by(c, before):
            return False
        hits.extend(met_by(c, after))
        named.extend([asked(c)[0].get("name"), asked(c)[1]])
        return bool(met_by(c, after))  # none: what the check saw has not arrived yet
    if not step.get("check") or not new(step["check"]):
        return False

    was, now = set(map(state_of, before.values())), set(map(state_of, after.values()))
    came = [el for el in after.values() if state_of(el) not in was]
    near = [el for el in came if any(beside(h, el) for h in hits)]
    return words_of(*texts_of(hits + near)) <= words_of(*texts_of(el for el in before.values() if state_of(el) not in now), *named, *typed)


def look_limit(step):
    """The most seconds a wait, or the check of another step, takes."""
    return (step["ms"] if step["action"] in ("when", "wait") else step.get("timeout_ms", 2000)) / 1000


def still_there(call, now):
    """Whether the first step of the reply to `call` can be done on a screen with the elements `now`."""
    step = call.first or {}
    target = step.get("target")
    if isinstance(target, str):
        seen, here = call.elements.get(target), now.get(target)
        return bool(seen and here and (seen.get("role"), seen.get("name")) == (here.get("role"), here.get("name")))
    return step.get("action") in ("open_app", "open_url")


def _same(step):
    """What makes two planned steps the same, however long they may take."""
    return {k: v for k, v in step.items() if k not in ("id", "ms", "timeout_ms", "watch_id")}


def describe_plan(plan_id, sent, results, end):
    """One line for the planner on how a plan ended. `end` is the message run_plan returned."""
    head = f"{plan_id} ({len(sent)} steps)"
    if times := [str(r["at_ms"]) for r in results if r.get("at_ms") is not None]:
        head += f", timed steps really happened at ms {', '.join(times)}"
    load = end.get("load") or (results[-1].get("load") if results else None) or {}
    loading = f'; the page was still loading after {load.get("ms")} ms' if load.get("state") == "loading" else \
        "; the page had finished loading" if end.get("early") else ""
    if end["type"] == "plan.completed":
        said = "; ".join(f'{r["id"]}: {r["detail"]}' for r in results if r.get("detail"))
        return f"{head}: all steps ran and passed their checks" + (f" ({said})" if said else "") + loading
    head += f", passed: {' '.join(r['id'] for r in results) or 'none'}"
    step = next((st for st in sent if st["id"] == end.get("id")), None)
    if end.get("reason") in GUARD_ABORTS:
        what = step["action"] if step else "step"
        if end["reason"] == "replaced" and end.get("detail"):
            return f'{head}; {end["id"]} {what}: {end["detail"]}; later steps did not run'
        return (f'{head}; {end.get("id") or "-"} {what}: not run, {GUARD_ABORTS[end["reason"]]}'
                + (f' ({end["detail"]})' if end.get("detail") else "") + "; later steps did not run")
    if end["type"] == "plan.check_failed":
        return (f'{head}; {end["id"]} {step["action"] if step else "step"}: check {quote(end.get("check"))} '
                f'failed, observed {quote(end.get("observed"))}' + (f' ({end["detail"]})' if end.get("detail") else "")
                + f"; later steps did not run{loading}")
    if end["type"] == "plan.stopped":
        said = next((r["detail"] for r in results if r.get("id") == end.get("id") and r.get("detail")), UNCHANGED)
        return f'{head}; {end.get("id")} {step["action"] if step else "click"}: {said}; later steps did not run'
    if step:
        return f"{head}; {describe_result(step, end)}; later steps did not run"
    return f"{head}; no reply from the client, plan cancelled"
