"""The short process: a second warm Claude that gives the first step of a request in one line, about a second after the words.
The planner starts at the same moment, and its plan goes on behind that step. Later it names what the plan's steps are for."""
import asyncio
import json
import os
import re
import time

import numpy as np

import judge

ENABLED = os.environ.get("MOONWALK_SHORT", "1") == "1"
MODEL = os.environ.get("MOONWALK_SHORT_MODEL", "sonnet")
RENEW_AFTER = 20  # requests one process answers before a new one replaces it, so its conversation stays short
CALL_S = 8
WIDTH = 1024  # of its picture
STEP_S = 4  # longest wait for the short step to end before the plan behind it is compared with the screen
PLACE = 12  # points around a position that have to look the same
AROUND, NEARBY = 60, 320  # points around a position that show what is there, and how far away it is looked for
SETTLE_S = 0.45  # until the element list after a step is there
NAMES_S = 2  # longest wait for the names of the parts
MAX_PARTS = 6
ANYWHERE = ("open_app", "open_url", "zoom", "say")  # steps that mean the same on every screen

PROMPT = """You are the fast hands of a voice agent on a Mac. You get what the user said and what is on the screen now. Answer with ONE \
line: the single next action. Nothing else. A slower planner starts at the same moment and does the rest.
click N - N is the number of a thing in the list
click X Y - a place in the picture, in its pixels
double N, or double X Y - open with a double click
drag N > M, or drag X Y > X Y; of several things to move away, the last one first
type TEXT - into the field that has the keyboard now
key KEYS - such as key cmd+z, key space
scroll up, or scroll down
open APP - bring another app to the front, or start it
claude - leave it to the planner, which also answers, points at things, draws on the screen and opens web pages and files by \
their address, each in a new tab that it makes itself
Say claude when the words are a remark, a question or meant for somebody else, and ask for nothing on the screen; when the \
user wants to be shown, told or explained something that is on the screen already, as a click presses a thing and does not show it; when the \
request needs thinking, comparing, reading and answering, writing a text of your own, or several choices; when it is unclear \
what is meant; when several things on the screen fit the words, even if one of them is the usual one; when what the user wants \
is already so; when the thing to act on is not there yet; and before anything that cannot be undone: send, post, pay, buy, book, delete for good. The user speaks English, Hindi or both."""


NAMES = """No action this time. The user asked: {asked}
The steps for it now:
{steps}
{so_far}Say what these steps are for: the parts of the request, one line each, with the steps it covers, such as
1-3 Ask Leah for a time
4 Put it in the calendar
- Tell Tom
Every step belongs to one part, in order. A line with - is a part of the request that comes after these steps. A part is what the \
user would call it, not a single click, and only what they asked for. Write 2 to 5 words in the language of the request, mixed when \
it is mixed (for "kal ki meetings Neha ko bhejo": "Kal ki meetings dekho", "Neha ko bhejo"), as something to do, never as done. \
Only these lines."""


class Short:
    def __init__(self):
        self.proc = None  # future of the running process
        self.asked = self.owed = 0  # requests this process has had; answers it still has to give
        self.lock = asyncio.Lock()
        self.closing = set()

    def start(self):
        if self.proc is None:
            self.asked = self.owed = 0
            self.proc = asyncio.ensure_future(judge.launch(MODEL, PROMPT))

    async def ask(self, text, picture=None):
        """The answer to one request. A caller that is cancelled ends its answer; the next one skips what came of it."""
        async with self.lock:
            self.start()
            content = [{"type": "text", "text": text}]
            if picture is not None:
                content.insert(0, {"type": "image", "source": {"type": "base64", "media_type": "image/jpeg", "data": picture}})
            try:
                async with asyncio.timeout(CALL_S):
                    p = await asyncio.shield(self.proc)
                    p.stdin.write((json.dumps({"type": "user", "message": {"role": "user", "content": content}}) + "\n").encode())
                    self.owed += 1
                    await p.stdin.drain()
                    while self.owed:
                        if not (line := await p.stdout.readline()):
                            raise RuntimeError("the short process ended")
                        e = json.loads(line)
                        self.owed -= e.get("type") == "result"
            except (OSError, RuntimeError, TimeoutError, ValueError):
                self.renew()
                raise
            except asyncio.CancelledError:
                if self.owed:
                    p.stdin.write((json.dumps({"type": "control_request", "request_id": f"stop-{time.monotonic_ns()}",
                                               "request": {"subtype": "interrupt"}}) + "\n").encode())
                raise
            self.asked += picture is not None
            if self.asked >= RENEW_AFTER:
                self.renew()
            return "claude" if e.get("is_error") else str(e.get("result") or "")

    def renew(self):
        self.stop()
        self.start()

    def stop(self):
        import claude_cli  # it imports this module
        if self.proc:
            t = asyncio.ensure_future(claude_cli.stop_process(self.proc))
            self.closing.add(t)
            t.add_done_callback(self.closing.discard)
        self.proc = None

    async def close(self):
        self.stop()
        await asyncio.gather(*self.closing, return_exceptions=True)


def listed(s):
    """The ids of the things on screen in the order of their numbers, and the list as text."""
    ids = [i for i, e in s.ax.items() if e.get("name") or e.get("role") not in ("AXGroup", "AXStaticText")]
    out = [f"App: {s.ax_app or s.frontmost_app}, window: {s.ax_window}"]
    for n, i in enumerate(ids, 1):
        e = s.ax[i]
        value = "" if e.get("value") in (None, "") or e.get("role") == "AXSecureTextField" else f" = {str(e['value'])[:80]}"
        out.append(f"{n} {e.get('role', '')[2:].lower()} {e.get('name') or ''}".rstrip() + value
                   + (" (keyboard here)" if e.get("focused") else "") + ("" if e.get("enabled", True) else " (off)")
                   + (" (in a frame of another site)" if e.get("foreign") else ""))
    return ids, "\n".join(out)


def step_of(answer, ids, view):
    """The answer as a step with global points, or None when it is left to the planner. So is a scroll: it names no place, and only
    the planner knows how far. A step that cannot run would hold up the plan behind it for STEP_S."""
    line = next((l for l in answer.splitlines() if l.strip()), "").strip().strip("`* ")
    verb, _, arg = line.partition(" ")
    verb, arg = verb.lower(), arg.strip()

    def place(text, x="x", y="y", target="target"):
        n = [float(v) for v in re.findall(r"-?\d+(?:\.\d+)?", text)]
        if len(n) == 1 and 1 <= n[0] <= len(ids):
            return {target: ids[int(n[0]) - 1]}
        if len(n) == 2:
            return {x: view.x + n[0] * view.sx, y: view.y + n[1] * view.sy}
        raise ValueError(line)
    try:
        if verb in ("click", "double"):
            return {"action": "click", **place(arg), **({"count": 2} if verb == "double" else {})}
        if verb == "drag":
            a, _, b = arg.partition(">")
            return {"action": "drag", **place(a), **place(b, "to_x", "to_y", "to_target")}
    except ValueError:
        return None
    if not arg:
        return None
    return {"type": {"action": "type", "text": arg},
            "key": {"action": "key", "keys": [k.strip().lower() for k in arg.split("+")]},
            "open": {"action": "open_app", "app": arg}}.get(verb)


def can_be_undone(step, ax):
    import server  # it imports claude_cli, which imports this module
    return not (server.needs_review(step, ax) or step["action"] == "key" and {"return", "enter"} & set(step["keys"]))


def same(a, b, ax):
    """Whether two steps do the same on the screen with the elements `ax`."""
    if a["action"] != b.get("action"):
        return False
    if a["action"] not in ("click", "drag"):
        key = {"type": "text", "key": "keys", "open_app": "app", "scroll": "dy"}.get(a["action"])
        return bool(key) and a.get(key) is not None and str(a[key]).lower() == str(b.get(key)).lower()
    if (a.get("count") or 1) != (b.get("count") or 1) or (a.get("button") or "left") != (b.get("button") or "left"):
        return False

    def at(step, to):  # its middle and its frame
        if isinstance(step.get(to + "target"), str):
            f = (ax.get(step[to + "target"]) or {}).get("frame")
            return f and ((f[0] + f[2] / 2, f[1] + f[3] / 2), f)
        x, y = step.get(to + "x"), step.get(to + "y")
        return x is not None and ((x, y), [x - 6, y - 6, 12, 12])

    def inside(point, f):
        return f[0] <= point[0] <= f[0] + f[2] and f[1] <= point[1] <= f[1] + f[3]

    def meet(to=""):
        p, q = at(a, to), at(b, to)
        return a.get(to + "target") == b.get(to + "target") is not None or bool(p and q and (inside(p[0], q[1]) or inside(q[0], p[1])))
    return meet() and (a["action"] == "click" or meet("to_"))


def look_of(e):
    return e and (e.get("role"), e.get("name"), e.get("value"), e.get("enabled", True), [round(v / 4) for v in e.get("frame") or ()])


def grey(frame, screen):
    """The picture of a video frame with one pixel per point."""
    return frame.image.reformat(width=round(screen["width"]), height=round(screen["height"]), format="gray").to_ndarray().astype(np.int16)


def places_kept(step, old, new, screen):
    """Whether the places the step names by position look in the picture `new` as they did in `old`."""
    for x, y in [(step.get("x"), step.get("y")), (step.get("to_x"), step.get("to_y")), *step.get("points", ())]:
        if x is not None and y is not None:
            u, v = max(0, round(x - screen.get("x", 0)) - PLACE), max(0, round(y - screen.get("y", 0)) - PLACE)
            area = slice(v, v + 2 * PLACE), slice(u, u + 2 * PLACE)
            if old[area].size and np.abs(old[area] - new[area]).mean() > 4:
                return False
    return True


def follow(step, old, new, screen):
    """A click whose place looks different in the picture `new`, where the thing at its place has moved to, or None."""
    if "x" not in step or "to_x" in step or "points" in step:
        return None
    x, y = (round(step[k] - screen.get(k, 0)) for k in ("x", "y"))
    if min(x, y) < AROUND or x + AROUND > old.shape[1] or y + AROUND > old.shape[0]:
        return None
    dots = [(j, i) for j in range(0, 2 * AROUND, 6) for i in range(0, 2 * AROUND, 6)]
    here = np.array([old[y - AROUND + j, x - AROUND + i] for j, i in dots])
    if here.std() < 4:
        return None

    def nearest(picture, reach):
        """The place most like it, how far off that is, and how far off the next one is."""
        top, left = max(0, y - AROUND - reach), max(0, x - AROUND - reach)
        area = picture[top:y + AROUND + reach:2, left:x + AROUND + reach:2]  # every second point: enough, and four times faster
        h, w = area.shape[0] - AROUND, area.shape[1] - AROUND
        off = sum(np.abs(area[j // 2:j // 2 + h, i // 2:i // 2 + w] - v).astype(np.int32) for (j, i), v in zip(dots, here)) / len(dots)
        v, u = np.unravel_index(off.argmin(), off.shape)
        best = off[v, u]
        off[max(0, v - PLACE):v + PLACE, max(0, u - PLACE):u + PLACE] = np.inf
        return left + 2 * int(u) + AROUND - x, top + 2 * int(v) + AROUND - y, best, off.min()
    dx, dy, best, second = nearest(new, NEARBY)
    # One like it in each picture: with two in the old one, the other can be all that is left.
    if best > 4 or second < 8 or nearest(old, 2 * NEARBY)[3] < 8:
        return None
    return {**step, "x": step["x"] + dx, "y": step["y"] + dy}


async def settled(model, before):
    """Returns when the short step has run and the screen after it is here."""
    t = time.monotonic()
    while model.acted_steps <= before and time.monotonic() - t < STEP_S:
        await asyncio.sleep(0.03)
    await asyncio.sleep(SETTLE_S)


async def still_fits(model, step, ax, before):
    """Whether the plan's first step still means what it did for the planner, now that the short step has run."""
    s = model.s
    await settled(model, before)
    if isinstance(step.get("target"), str):
        return look_of(ax.get(step["target"])) == look_of(s.ax.get(step["target"])) is not None
    return step["action"] in ANYWHERE or [look_of(e) for e in ax.values()] == [look_of(e) for e in s.ax.values()]


async def first_step(model, call):
    """The short process's step for the request, or None."""
    import claude_cli
    s, t = model.s, time.monotonic()
    ids, text = listed(s)
    picture, sx, sy, x, y, _ = claude_cli.encode_frame(call.still or call.frame, s.screen, None, WIDTH)
    answer = await model.short.ask(f"{text}\nThe user: {' '.join(model.heard)}", picture)
    ms = (time.monotonic() - t) * 1000
    s.record_model_call(provider="claude-cli", model=MODEL, purpose="short", ttft_ms=ms, total_ms=ms, status="ok",
                        reply_preview=answer, request_id=s.active_request_id)
    return step_of(answer, ids, claude_cli.View(x, y, sx, sy))


async def lead(model, call, plan):
    """Fills call.queue from the queue `plan` of the planner's reply, with the short step in front when it is there first.

    The plan goes on behind that step without the same step, so nothing is pressed twice. When its first step no longer
    means what it did, or it has none, the reply is cut and the planner looks again."""
    import claude_cli
    out, ax, before, t = call.queue, dict(model.s.ax), model.acted_steps, time.monotonic()
    short, first, step = asyncio.ensure_future(first_step(model, call)), asyncio.ensure_future(plan.get()), None
    old = new = None  # the pictures the plan was made from and after a step it does not know of or a move of its place

    def log(what):
        print(f"{model.name} short {time.monotonic() - t:.2f} s: {what}", flush=True)

    def here(step):
        """The step for the screen as it is now, or None."""
        nonlocal old, new
        if not call.frame or model.s.frame is call.frame or step.get("action") not in ("click", "drag"):
            return step
        was, now, seen = (grey(f, model.s.screen) for f in (call.frame, model.s.frame, call.still or call.frame))
        if places_kept(step, was, now, model.s.screen) or places_kept(step, seen, now, model.s.screen):
            return step
        # Where the video was behind the picture that the planner saw, nothing shows what moved.
        there = follow(step, was, now, model.s.screen) if places_kept(step, seen, was, model.s.screen) else None
        log("the place moved" if there else "the place looks different")
        if there:
            old, new, call.moved = was, now, [there["x"], there["y"]]  # the places after it may have moved as well
        return there
    try:
        await asyncio.wait({short, first}, return_when=asyncio.FIRST_COMPLETED)
        if not first.done():
            try:
                step = short.result()
            except (OSError, RuntimeError, TimeoutError, ValueError) as e:
                log(f"no answer ({e!r})")
            if step and (not can_be_undone(step, ax) or model.heard_event.is_set()):
                step = None
            now = step and here(step)
            step = step if now else None
            log("goes first" if step else "left to the planner")
            if step:
                await out.put(dict(now))
        item, seen = await first, False  # seen: the plan's first step has come
        unseen = False  # it clicked a field of the plan, and no picture after it was compared yet
        alone, why = step is None, "another step was done at the same moment"
        while True:
            if alone and isinstance(item, dict):  # the plan's first step, with no short one before it
                alone, why = False, "the place it named looked different by then"
                if (now := here(item)) and now is not item:
                    await out.put(now)
                    item = await plan.get()
                    continue
                item = now or claude_cli.CUT
            if step and isinstance(item, dict) and same(step, item, ax):
                log("same step in the plan")
                step, seen = None, True
                if item.get("check"):
                    await out.put({"action": "wait", "ms": 1, **{k: item[k] for k in ("check", "timeout_ms", "once") if k in item}})
                item = await plan.get()
                continue
            if step and isinstance(item, dict) and isinstance(item.get("fields"), dict) and any(
                    same(step, {"action": "click", "target": t}, ax) for t in item["fields"]):
                log("it clicked a field that the plan fills")  # by its id, and the client checks each field
                step, seen, unseen = None, True, True
            if unseen and isinstance(item, dict) and ("x" in item or "points" in item):
                unseen = False
                await settled(model, before)
                if call.frame and model.s.frame is not call.frame:
                    old, new = grey(call.frame, model.s.screen), grey(model.s.frame, model.s.screen)
            if step and not seen and not isinstance(item, tuple):  # the text of an answer is not shown yet
                seen, call.extra = True, step
                if item is StopAsyncIteration and claude_cli.for_agents(call.task):
                    return await out.put(item)  # it means the same on every screen
                fits = isinstance(item, dict) and await still_fits(model, item, ax, before)
                if fits and call.frame and model.s.frame is not call.frame:
                    old, new = grey(call.frame, model.s.screen), grey(model.s.frame, model.s.screen)
                item = item if fits else claude_cli.CUT
            if new is not None and isinstance(item, dict) and not places_kept(item, old, new, model.s.screen):
                item = claude_cli.CUT
            if item is claude_cli.CUT:
                log("the plan no longer fits")
                call.overtaken = why
                return await out.put(item)
            if seen or not step:
                await out.put(item)
            if item is StopAsyncIteration:
                return
            item = await plan.get()
    except Exception as e:  # such as a coordinate that is a text; the next reply does not come through here
        log(f"failed ({e!r})")
        call.overtaken = "a step in it could not be used"
        await out.put(claude_cli.CUT)
    finally:
        short.cancel()
        first.cancel()


def parts_of(answer, count):
    """The names in `answer` and the one of each of the `count` steps, or None when they do not fit the steps."""
    names, of = [], []
    for line in filter(None, map(str.strip, answer.splitlines())):
        m = re.fullmatch(r"(?:(\d+)(?:-(\d+))?|-)\s+(\S.{0,59})", line)
        if not m or m[1] and int(m[1]) != len(of) + 1 or not m[1] and not of:
            return None
        if m[1]:
            of += [m[3]] * (int(m[2] or m[1]) - len(of))
        names.append(m[3])
    return (names, of) if len(of) == count and len(set(names)) == len(names) <= MAX_PARTS else None


async def name_parts(model, call, before):
    """Asks what the steps of the reply `call` are for and shows it in the step list. `before`: the steps listed before them."""
    import claude_cli
    import server
    s = model.s
    await asyncio.wait({call.task})
    if call.task.cancelled() or call.task.exception():
        return
    try:
        reply = claude_cli._reply(call.task.result())
        steps = [claude_cli.parse_step(st, i, call.elements) for i, st in enumerate(reply.get("plan") or [], 1)]
        s.hide_typed(steps, planned=True)
        labels = ([st["label"] for st in before if "part" not in st and st["status"] == "done"]
                  + [server.step_label(st, call.elements) for st in steps])
    except ValueError:
        return
    if not steps or not s.active_parts and (len(labels) < 3 or "finish" in reply):
        return
    if model.naming:
        model.naming.cancel()
    model.naming = asyncio.current_task()
    listed = "\n".join(f"{i} {label}" for i, label in enumerate(labels, 1))
    so_far = "The parts so far; keep their words: " + "; ".join(s.active_parts) + "\n" if s.active_parts else ""
    t, answer = time.monotonic(), ""
    try:
        async with asyncio.timeout(NAMES_S):
            answer = await model.short.ask(NAMES.format(asked=" ".join(model.heard), steps=listed, so_far=so_far))
    except (OSError, RuntimeError, TimeoutError, ValueError) as e:
        print(f"{model.name} no names for the steps ({e!r})", flush=True)
    ms = (time.monotonic() - t) * 1000
    s.record_model_call(provider="claude-cli", model=MODEL, purpose="names", ttft_ms=ms, total_ms=ms,
                        status="ok" if answer else "cut", reply_preview=answer, request_id=s.active_request_id)
    if not (found := parts_of(answer, len(labels))):
        return
    names, of = found
    begun = sum(st["status"] != "pending" and all(st is not b for b in before) for st in s.active_steps)
    if s.active_parts or begun < len(steps) or names[-1] not in of:  # else nothing more is known to come, and the list stays
        s.name_steps(names, of, labels)
