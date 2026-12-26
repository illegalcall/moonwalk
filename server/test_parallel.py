"""Parallel jobs beside the session's own task, the hands lock between them, and voice.ptt."""
import asyncio
import json
import sys
import time
from types import SimpleNamespace

import pytest

import claude_cli
import parallel
import server
from test_claude_cli import MAIL, make_session
from test_plan import PlanClient, sent

# A fake claude CLI that answers each turn by the instruction it carries (FAKE_PLAN: {instruction words: {"replies":
# [...], "delay": s}}) and logs when each call started and ended.
FAKE_JOB_CLI = r'''
import json, os, sys, time
plan = json.loads(os.environ["FAKE_PLAN"])
log = open(os.environ["FAKE_LOG"], "a")
print(json.dumps({"type": "system", "subtype": "init", "model": "fake"}), flush=True)
counts = {}
for line in sys.stdin:
    if json.loads(line).get("type") == "control_request":  # an interrupt: the CLI acknowledges it
        print(json.dumps({"type": "control_response", "response": {"subtype": "success"}}), flush=True)
        continue
    text = json.loads(line)["message"]["content"][0]["text"]
    said = next((l[13:] for l in text.splitlines() if l.startswith("Instruction: ")), "")
    key = next(k for k in plan if k in said)
    i = counts[key] = counts.get(key, -1) + 1
    obj = plan[key]["replies"][min(i, len(plan[key]["replies"]) - 1)]
    reply = json.dumps({"outcome": "observed", **obj} if obj.get("done") else obj)
    start = time.time()
    time.sleep(plan[key].get("delay", 0))
    log.write(json.dumps({"key": key, "start": start, "end": time.time()}) + "\n")
    log.flush()
    delta = {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": reply}}
    print(json.dumps({"type": "stream_event", "event": delta}), flush=True)
    print(json.dumps({"type": "result", "subtype": "success", "is_error": False, "result": reply,
                      "usage": {"input_tokens": 3, "output_tokens": 9}}), flush=True)
'''
APPS = ["Calculator", "Notes", "TextEdit", "Mail"]


def click(target, finish):
    return {"replies": [{"plan": [{"action": "click", "target": target, "check": {"contains": "completed"}}], "finish": finish}]}


class Client(PlanClient):
    """Runs plans and commands; open_app brings that app to the front, as the client reports in state_snapshot."""

    def send(self, raw):
        msg = json.loads(raw)
        for c in msg.get("commands") or msg.get("steps") or [] if msg["type"] in ("computer.plan", "computer.commands") else []:
            if c["action"] == "open_app":
                asyncio.get_running_loop().call_soon(self.session.on_message, json.dumps(
                    {"type": "state_snapshot", "screen": {"width": 1440, "height": 900}, "frontmost_app": c["app"]}))
        super().send(raw)


@pytest.fixture
def jobs_session(monkeypatch, tmp_path):
    async def observed(*args):
        return True
    monkeypatch.setattr(claude_cli.ClaudeCLI, "observe_after", observed)
    def make(plan):
        monkeypatch.setattr(claude_cli, "CLAUDE", [sys.executable, "-c", FAKE_JOB_CLI])
        monkeypatch.setattr(claude_cli, "SETTLE_MAX_S", 0)
        monkeypatch.setattr(server, "DIRECTED", False)
        monkeypatch.setenv("FAKE_PLAN", json.dumps(plan))
        monkeypatch.setenv("FAKE_LOG", str(tmp_path / "calls.jsonl"))
        monkeypatch.setenv("MOONWALK_CLAUDE_FRAMES", "0")
        s = make_session(MAIL)
        s.allowed_apps = APPS
        s.channel = Client()
        s.channel.session = s
        return s
    return make


def calls(tmp_path):
    return [json.loads(line) for line in (tmp_path / "calls.jsonl").read_text().splitlines()]


async def finish(s):
    while s.jobs or (s.model_task and not s.model_task.done()):
        await asyncio.sleep(0.02)


def test_two_apps_plan_at_once_and_take_turns_with_input(jobs_session, tmp_path, monkeypatch):
    s = jobs_session({"Calculator": {**click("e1", "computed"), "delay": 0.5},
                      "Notes": {**click("e2", "typed hello"), "delay": 0.5}})
    holding, most = [0], [0]
    run_plan = server.Session._run_plan

    async def counted(self, *args, **kwargs):
        holding[0] += 1
        most[0] = max(most[0], holding[0])
        try:
            return await run_plan(self, *args, **kwargs)
        finally:
            holding[0] -= 1
    monkeypatch.setattr(server.Session, "_run_plan", counted)

    async def go():
        s.model.start(prime=False)
        try:
            s.instruct("Open Calculator and compute 3 times 4")
            await asyncio.sleep(0.15)
            s.instruct("In Notes, type hello")
            assert [j.home_app for j in s.jobs] == ["Notes"] and s.queue == collections_empty()
            await finish(s)
        finally:
            await s.model.close()
    asyncio.run(go())
    main, job = sorted(calls(tmp_path), key=lambda c: c["key"])  # Calculator, Notes
    assert job["start"] < main["end"] and main["start"] < job["end"]  # the two plans were made at the same time
    assert most[0] == 1  # but only one plan held the client at a time
    replies = sorted(m["text"] for m in sent(s, "agent.message"))
    assert replies == ["computed", "typed hello"]
    # The job's input went to Notes: the main task sent input first, so Notes was brought to the front.
    order = [(c["action"], c.get("app") or c.get("target")) for m in sent(s, "computer.plan", "computer.commands")
             for c in m.get("steps") or m.get("commands")]
    assert order == [("click", "e1"), ("open_app", "Notes"), ("click", "e2")]
    both = [m["jobs"] for m in sent(s, "agent.status") if "jobs" in m]
    assert both and {j["app"] for j in both[0]} == {"Calculator", "Notes"}
    assert {j["id"] for j in both[0]} == {"main", "j" + str(parallel.ParallelJob.count)}
    assert "jobs" not in sent(s, "agent.status")[-1]  # one task or none: no jobs list
    assert s.jobs == [] and s.last_hands is not None


def collections_empty():
    import collections
    return collections.deque()


def test_same_app_or_no_app_follow_ups_wait_in_the_queue(jobs_session):
    s = jobs_session({"clear": click("e1", "cleared"), "Do the next": click("e1", "next done"),  # matched first
                      "Calculator": {**click("e1", "computed"), "delay": 0.4}})

    async def go():
        s.model.start(prime=False)
        try:
            s.instruct("Open Calculator and compute 3 times 4")
            await asyncio.sleep(0.1)
            s.instruct("In Calculator, clear it")  # the same app as the running task
            s.instruct("Do the next thing")  # no app named: it could act on any window
            assert s.jobs == [] and s.pending_queue() == ["In Calculator, clear it", "Do the next thing"]
            await finish(s)
        finally:
            await s.model.close()
    asyncio.run(go())
    assert [m["text"] for m in sent(s, "agent.message")] == ["computed", "cleared", "next done"]


def test_at_most_three_tasks_and_documents_run_beside(jobs_session):
    plan = {k: {**click("e1", f"{k} done"), "delay": 0.4} for k in ("Calculator", "Notes", "TextEdit", "Mail")}
    plan["report"] = {"replies": [{"done": True, "message": "report done"}], "delay": 0.4}
    s = jobs_session(plan)

    async def go():
        s.model.start(prime=False)
        try:
            s.instruct("Open Calculator and compute 3 times 4")
            await asyncio.sleep(0.1)
            s.instruct("In Notes, type hello")
            s.instruct("Write a report on Q4 sales")  # makes a document, touches no app
            s.instruct("In TextEdit, type bye")  # a fourth task waits
            assert [j.text for j in s.jobs] == ["In Notes, type hello", "Write a report on Q4 sales"]
            assert s.pending_queue() == ["In TextEdit, type bye"]
            await finish(s)
        finally:
            await s.model.close()
    asyncio.run(go())
    assert sorted(m["text"] for m in sent(s, "agent.message")) == [
        "Calculator done", "Notes done", "TextEdit done", "report done"]


def test_takeover_stops_every_job(jobs_session):
    s = jobs_session({k: {**click("e1", f"{k} done"), "delay": 3} for k in ("Calculator", "Notes")})

    async def go():
        s.model.start(prime=False)
        try:
            s.instruct("Open Calculator and compute 3 times 4")
            await asyncio.sleep(0.1)
            s.instruct("In Notes, type hello")
            job = s.jobs[0]
            await asyncio.sleep(0.2)
            s.take_over()
            await asyncio.wait_for(asyncio.gather(job.task, return_exceptions=True), 5)
            return job
        finally:
            await s.model.close()
    job = asyncio.run(go())
    assert job.task.cancelled() and s.jobs == [] and not s.queue
    assert job.view.model.proc is None or job.view.model.proc.result().returncode is not None  # its CLI stopped


def test_push_to_talk():
    s = server.Session(None, server.ScriptedModel)
    s.channel = SimpleNamespace(readyState="open", sent=[], send=lambda raw: s.channel.sent.append(json.loads(raw)))
    pressed = []
    s.stt = SimpleNamespace(set_ptt=pressed.append)
    s.listening = False
    s.on_message(json.dumps({"type": "voice.ptt", "active": True}))
    assert pressed == [True] and s.listening
    assert s.channel.sent[-1]["type"] == "agent.status" and s.channel.sent[-1]["phase"] == "listening"
    s.on_message(json.dumps({"type": "voice.ptt", "active": False}))
    assert pressed == [True, False]
    s.stt = None
    s.on_message(json.dumps({"type": "voice.ptt", "active": True}))  # no speech-to-text: still fine


@pytest.mark.parametrize("text,app", [("open Calculator and compute 3 times 4", "Calculator"),
                                      ("in Notes, type hello", "Notes"), ("in Finder, open Downloads", "Finder"),
                                      ("in Chrome, open a new tab", "Google Chrome"), ("color this cat", None),
                                      ("copy from Notes into TextEdit", None)])
def test_target_app_hint(text, app):
    assert parallel.target_app_hint(text, ["Google Chrome", "Notes", "TextEdit"]) == app


def test_words_for_a_parallel_task_that_still_runs(jobs_session, monkeypatch):
    s = jobs_session({"Calculator": {**click("e1", "computed"), "delay": 0.3},
                      "Notes": {**click("e2", "typed hello"), "delay": 2.5},
                      "Mail": {**click("e1", "opened"), "delay": 0.6}})
    monkeypatch.setattr(server.judge, "playing", lambda: [])
    got = []

    async def go():
        s.model.start(prime=False)
        try:
            s.instruct("Open Calculator and compute 3 times 4")
            await asyncio.sleep(0.15)
            s.instruct("In Notes, type hello")
            while s.model_task and not s.model_task.done():
                await asyncio.sleep(0.02)
            assert [j.home_app for j in s.jobs] == ["Notes"]
            s.heard_lately.append((time.monotonic(), "No, type good morning.", "change"))  # said about the Notes task
            await asyncio.sleep(0.05)
            s.instruct("Open Mail and click the first one")
            await asyncio.sleep(0.2)
            assert [j.home_app for j in s.jobs] == ["Notes"] and s.is_busy()
            got.append(await s.situation(False))
            await finish(s)
        finally:
            await s.model.close()
    asyncio.run(go())
    assert "Notes" in got[0].splitlines()[1]
    assert "during an earlier task" not in got[0]
