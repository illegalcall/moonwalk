"""SIMULATED: does the turn after a step still know of a change that comes late, and how long after the step is the next one sent?

The planner loop of SERVERDIR is the real one. The client and Claude are made up. The client part follows Session.swift: a click redraws
the window for a while, the result goes out after 0.15 s of quiet, an announced change of the elements arrives 0.1 s after its notice,
and a still screen sends its last video frame again (a look every 0.5 s, when the last is 0.5 s old). Claude writes its step 1 s after
a turn. A late change is one of the elements, of the picture alone, or none. The seed sets all times and the clock is a virtual one: it
jumps to the next event, and computing takes no time. So a run is quick and repeats exactly, and two versions see the same times.

    python bench/latency/late_changes.py SERVERDIR NAME >> results.jsonl"""
import asyncio, concurrent.futures, contextlib, io, json, os, random, selectors, sys, tempfile, time
from types import SimpleNamespace as NS

own = tempfile.mkdtemp()
os.environ.update(MOONWALK_HOME=own, MOONWALK_SUPPORT_DIR=own, MOONWALK_MODEL="claude-cli", MOONWALK_SHORT="0", MOONWALK_MEMORY=own + "/memory.db",
                  MOONWALK_TELEMETRY=own + "/telemetry.db", MOONWALK_CLAUDE_CWD=own + "/claude", MOONWALK_DIRECTED="0", MOONWALK_CLAUDE_FRAMES="1")
sys.path.insert(0, sys.argv[1])
import av  # noqa: E402
import claude_cli  # noqa: E402
import server  # noqa: E402

CLAUDE_S, TRIALS = 1.0, 200
FIRST, SECOND = {"plan": [{"action": "click", "target": "e1"}]}, {"plan": [{"action": "click", "target": "e2"}]}
PAGE = os.environ.get("PAGE") == "1"  # a window with a link in it


def picture(shade):
    image = av.VideoFrame(320, 192, "yuv420p")
    for plane, value in zip(image.planes, (shade, 128, 128)):
        plane.update(bytes([value]) * plane.buffer_size)
    return image


class Clock(selectors.DefaultSelector):
    """Does not wait: moves the time on by the wait."""
    now = 1000.0

    def select(self, timeout=None):
        if timeout:
            Clock.now += timeout
        return super().select(0)


class Inline(concurrent.futures.ThreadPoolExecutor):
    """Runs work for a thread at once: a thread would take real time."""
    def submit(self, fn, /, *args, **kwargs):
        future = concurrent.futures.Future()
        try:
            future.set_result(fn(*args, **kwargs))
        except BaseException as e:
            future.set_exception(e)
        return future


time.monotonic = lambda: Clock.now


async def trial(seed, kind, at):
    rnd, loop = random.Random(seed), asyncio.get_running_loop()
    s = server.Session(None, claude_cli.ClaudeCLI)
    m, screen, out = s.model, {"picture": picture(100), "sent": 0.0, "late": False}, {"turns": 0}
    done, plans = asyncio.Event(), 0
    say = lambda msg: s.on_message(json.dumps(msg))

    def frame():
        shown, screen["sent"] = screen["picture"], time.monotonic()
        loop.call_later(0.06, lambda: setattr(s, "frame", server.Frame(shown, time.monotonic(), 1)))  # encoded, sent and decoded

    async def repeat():
        await asyncio.sleep(rnd.random() * 0.5)
        while True:
            if time.monotonic() - screen["sent"] >= 0.5:
                frame()
            await asyncio.sleep(0.5)

    async def still(look=False):
        await asyncio.sleep(0.03)
        return server.Frame(screen["picture"], time.monotonic(), 1)

    def late():
        if kind == "picture":
            screen["picture"], screen["late"] = picture(180), True
            frame()
        else:
            say({"type": "ax.activity"})
            loop.call_later(0.1, lambda: say({"type": "ax.diff", "added": [{"id": "late", "role": "AXStaticText", "name": "late"}]}))

    async def run_step(msg):
        moving, t = rnd.uniform(0.05, 0.3), time.monotonic()
        while time.monotonic() - t < moving:
            frame()
            await asyncio.sleep(0.1)
        say({"type": "ax.activity"})
        loop.call_later(0.03 + rnd.random() * 0.1, lambda: say({"type": "ax.diff", "added": [{"id": "seen", "role": "AXButton", "name": "seen"}]}))
        await asyncio.sleep(0.15)
        if kind:
            loop.call_later(at, late)
        out["t0"] = time.monotonic()
        say({"type": "plan.step_result", "plan_id": msg["plan_id"], "id": msg["steps"][0]["id"], "ok": True, "settle_ms": 300})
        say({"type": "plan.completed", "plan_id": msg["plan_id"]})

    def send(raw):
        nonlocal plans
        msg = json.loads(raw)
        if msg["type"] == "computer.plan":
            plans += 1
            if plans == 1:
                s.spawn(run_step(msg))
            else:
                out["ms"] = round((time.monotonic() - out["t0"]) * 1000)
                done.set()

    async def start_call(content, on):
        """Takes a turn and notes what it knew; that of the last one counts, as its step runs."""
        out["turns"] += 1
        out["knew"] = "late" in s.ax if kind != "picture" else screen["late"]
        reply = SECOND if plans else FIRST

        async def write():
            await asyncio.sleep(CLAUDE_S if plans else 0)
            on("step", reply["plan"][0])
            return json.dumps(reply)
        return asyncio.ensure_future(write())
    s.channel, s.sends_stills, s.still, m.start_call, m.stop_reply = NS(readyState="open", send=send), True, still, start_call, lambda: None
    say({"type": "state_snapshot", "screen": {"id": 1, "x": 0, "y": 0, "width": 320, "height": 192, "scale": 1}, "frontmost_app": "App", "window_title": ""})
    say({"type": "ax.snapshot", "app": "App", "window": "", "elements": [
        {"id": "e1", "role": "AXButton", "name": "One", "frame": [10, 10, 40, 20]}, {"id": "e2", "role": "AXLink" if PAGE else "AXButton", "name": "Two", "frame": [10, 40, 40, 20]}]})
    s.frame = server.Frame(screen["picture"], time.monotonic(), 1)
    again = asyncio.ensure_future(repeat())
    s.instruct("open the second one")
    await asyncio.wait_for(done.wait(), 15)
    again.cancel()
    s.model_task.cancel()
    await asyncio.wait({s.model_task})
    return {"step_after_ms": out["ms"], "turns": out["turns"], "knew": int(bool(kind) and out["knew"])}


async def main():
    asyncio.get_running_loop().set_default_executor(Inline())
    for kind, at in [("", 0), *((k, i / 10) for k in ("elements", "picture") for i in range(11))]:
        with contextlib.redirect_stdout(io.StringIO()):
            rows = await asyncio.gather(*(trial(i, kind, at) for i in range(TRIALS)))
        # One line for a case; the lists hold a value for each seed from 0 on.
        print(json.dumps({"version": sys.argv[2], "page": PAGE, "late": kind or "nothing", "at_s": at, **{k: [r[k] for r in rows] for k in rows[0]}}), flush=True)
asyncio.run(main(), loop_factory=lambda: asyncio.SelectorEventLoop(Clock()))
