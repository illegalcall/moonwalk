"""Planner latency and first-action accuracy for the model in MOONWALK_MODEL, without touching the Mac.

    cd server && MOONWALK_MODEL=codex-cli uv run python ../bench/planner.py [rounds]

One session with a fake client: priming, then one planner call per case, each with the case's AX snapshot and a
screenshot drawn from it. Prints first token, first command and how many first actions were right.
MOONWALK_BENCH_PACE_S waits that many seconds between cases, for APIs with per-minute limits."""
import asyncio, json, os, subprocess, sys, tempfile, time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "server"))
os.environ.setdefault("MOONWALK_CLAUDE_FRAMES", "1")
import av
import claude_cli, server
from server import Frame, Session
from test_claude_cli import MAIL
from test_plan import PlanClient

SETTINGS = json.loads((ROOT / "client/Tests/Fixtures/ax_snapshot_system_settings.json").read_text())
KEYS = [["AC", "+/-", "%", "/"], ["7", "8", "9", "*"], ["4", "5", "6", "-"], ["1", "2", "3", "+"], ["0", ".", "="]]
NAMES = {"AC": "All Clear", "+/-": "Change Sign", "%": "Percent", "/": "Divide", "*": "Multiply", "-": "Subtract",
         "+": "Add", ".": "Point", "=": "Equals"}
CALC = {"type": "ax.snapshot", "app": "Calculator", "window": "Calculator", "elements": [
    {"id": f"e{r * 4 + c + 1}", "role": "AXButton", "name": NAMES.get(k, k), "enabled": True,
     "frame": [600 + c * 60, 300 + r * 55, 52, 48]} for r, row in enumerate(KEYS) for c, k in enumerate(row)]}
# snapshot, instruction, acceptable first actions as (action, element id or None)
CASES = [(SETTINGS, "Open the Bluetooth settings.", "Bluetooth"), (MAIL, "Put the cursor in the subject field.", "Subject:"),
         (CALC, "Press the 7 button.", "7"), (SETTINGS, "Show the Battery settings.", "Battery"),
         (MAIL, "Click into the body of the message.", "Message body"), (CALC, "Press the percent button.", "Percent"),
         (SETTINGS, "Go to Appearance.", "Appearance"), (MAIL, "Open the File menu.", "File")]


def shots():
    """A 1440x900 video frame per snapshot."""
    out = {}
    with tempfile.TemporaryDirectory() as d:
        subprocess.run(["swiftc", "-O", str(ROOT / "bench/render_ax.swift"), "-o", f"{d}/render"], check=True)
        for snap in (SETTINGS, MAIL, CALC):
            Path(f"{d}/s.json").write_text(json.dumps(snap))
            subprocess.run([f"{d}/render", f"{d}/s.json", f"{d}/s.png"], check=True)
            with av.open(f"{d}/s.png") as f:
                out[snap["app"]] = next(f.decode(video=0)).reformat(format="yuv420p")
    return out


async def main(rounds):
    images, seq = shots(), 0
    s = Session(None, MAKE)
    s.channel = PlanClient()
    s.channel.session = s
    s.on_message(json.dumps({"type": "state_snapshot", "screen": {"width": 1440, "height": 900, "scale": 1}}))

    def show(snap):
        nonlocal seq
        seq += 1
        s.on_message(json.dumps(snap))
        s.frame = Frame(images[snap["app"]], time.monotonic(), seq)
        s.recent.append(s.frame)
    show(MAIL)
    claude_cli.MAX_CALLS, claude_cli.SETTLE_MAX_S = 1, 0
    t0 = time.monotonic()
    s.model.start(prime=False)
    await s.model.prime()
    print(f"ready and primed in {(time.monotonic() - t0) * 1000:.0f} ms")
    primed, right, first, wrong, invalid, errors = len(s.model.calls), 0, [], [], 0, 0
    pace_s = float(os.environ.get("MOONWALK_BENCH_PACE_S", "0"))
    for idx, (snap, text, name) in enumerate(CASES * rounds):
        if idx and pace_s > 0:
            await asyncio.sleep(pace_s)
        show(snap)
        s.model.cache.clear()  # plan mode replays a plan that worked, without a model call
        n, tlog0 = len(s.channel.sent), len(s.model.task_log)
        s.instruct(text)
        await asyncio.wait_for(s.model_task, 120)
        new_msgs = s.channel.sent[n:]
        sent = [c for m in new_msgs for c in m.get("commands") or m.get("steps") or [] if "action" in c]
        target = sent[0].get("target") if sent else None
        el = next(e for e in snap["elements"] if e["name"] == name)
        x, y, w, h = el["frame"]
        ok = bool(sent) and sent[0].get("action") == "click" and (
            target == el["id"] or (isinstance(target, dict) and target.get("name", "").lower() == name.lower())
            or (target is None and x <= sent[0]["x"] <= x + w and y <= sent[0]["y"] <= y + h))
        right += ok
        if any(m.get("type") == "agent.message" and "invalid model reply" in str(m.get("text", "")) for m in new_msgs):
            invalid += 1
        elif any(m.get("type") == "error" for m in new_msgs):
            errors += 1
        wrong += [] if ok else [(text, sent[:1] or new_msgs[-1:])]
        if len(s.model.task_log) > tlog0 and s.model.task_log[-1]["first_command_ms"] is not None:
            first.append(s.model.task_log[-1]["first_command_ms"])
    warm = s.model.calls[primed:]
    await s.model.close()
    for w in wrong:
        print("wrong:", json.dumps(w))
    spread = lambda v: "p50={:.0f} p95={:.0f}".format(*server.percentiles(v)) if len(v) > 1 else str(v)
    print(f"PLANNER {s.model.name} {s.model.resolved_model}: n={len(warm)} warm first token ms {spread([c[0] for c in warm])}, "
          f"first command ms {spread(first)}, whole reply ms {spread([c[1] for c in warm])}, "
          f"right first action {right}/{len(CASES) * rounds}, invalid {invalid}, errors {errors}")


if __name__ == "__main__":
    MAKE = server.load_model()[1]  # runs its own event loop, so not inside main
    asyncio.run(main(int(sys.argv[1]) if len(sys.argv) > 1 else 2))
