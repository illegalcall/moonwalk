"""Runs server.py with MOONWALK_MODEL=replay: each instruction is JSON {"plans": [[step, ...], ...], "pause_ms": N,
"pause_before": I}, and the plans are sent to the client one after another with no planner, waiting pause_ms before
plan I. Prints "replay plan I: END ms" per plan. Run from server/: uv run python ../bench/replay.py"""
import asyncio, json, os, sys, time

sys.path.insert(0, os.getcwd())
import server  # noqa: E402


class Replay:
    name = "replay"
    text_requested, local_req_id, _ax_cache = False, None, None

    def __init__(self, session):
        self.s = session

    def start(self):
        pass

    async def close(self):
        pass

    async def on_text(self, text):
        s, job = self.s, json.loads(text)
        for _ in range(500):
            if s.frame:
                break
            await asyncio.sleep(0.01)
        for i, steps in enumerate(job["plans"]):
            if i == job.get("pause_before"):
                await asyncio.sleep(job.get("pause_ms", 0) / 1000)
            t = time.monotonic()
            _, _, _, end = await s.run_plan(steps, s.frame, via="replay")
            print(f"replay plan {i}: {end.get('type')} {round((time.monotonic() - t) * 1000)} ms {json.dumps(end)[:160]}", flush=True)
            if end.get("type") != "plan.completed":
                return s.send({"type": "agent.message", "text": f"stopped at plan {i}: {end.get('type')}"})
        s.send({"type": "agent.message", "text": "done"})


load = server.load_model
server.load_model = lambda: ("replay", Replay) if os.environ.get("MOONWALK_MODEL") == "replay" else load()
server.run()
