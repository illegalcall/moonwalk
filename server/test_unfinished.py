"""A task that ends before it is finished is kept on the server and offered to the next requests, with the fake CLI."""
import asyncio
import json
import time

import pytest

import claude_cli
import server
from test_plan import TO, plan_session, sent

FILL = {"plan": [{"action": "click", "target": "e1", "check": TO}, {"action": "type", "text": "bob", "check": None}]}
DONE = {"done": True, "outcome": "observed", "message": "ok"}


@pytest.fixture(autouse=True)
def planner_only(monkeypatch):
    monkeypatch.setattr(server, "DIRECTED", False)  # every instruction here goes to the planner


def turns(tmp_path):
    """Text of each instruction turn the fake CLI received."""
    lines = [json.loads(line) for line in (tmp_path / "log.jsonl").read_text().splitlines()]
    return [m["message"]["content"][0]["text"] for m in lines if "message" in m]


async def drive(s, *texts):
    s.model.start()
    try:
        for text in texts:
            s.instruct(text)
            await asyncio.wait_for(s.model_task, 60)
    finally:
        await s.model.close()


def test_a_stopped_task_is_offered_to_the_next_request(monkeypatch, tmp_path):
    s = plan_session(monkeypatch, tmp_path, [FILL, DONE], takeover="c2")
    asyncio.run(drive(s, "put bob in To", "Okay, go on with it."))
    assert sent(s, "agent.message")[0]["text"] == "stopped: user takeover"
    texts = turns(tmp_path)
    note = texts[1].split("Instruction: Okay, go on with it.")[0]
    assert note.startswith("Stopped before finishing")
    assert '"put bob in To"' in note and "stopped by the user" in note
    assert "Click To: (done)" in note  # the step that ran, with its result
    assert 'next: Type "bob"' in note  # the step that was running when it stopped
    assert "already handled" not in note
    # A reply that does not say the stopped task is finished keeps it.
    assert [u["instruction"] for u in s.unfinished] == ["put bob in To"]
    assert "put bob in To" not in s.model._summary_note()


def test_the_note_says_what_finished_after_the_stopped_task(monkeypatch, tmp_path):
    """The planner took "keep going" after a finished task back to one stopped 10 minutes earlier."""
    s = plan_session(monkeypatch, tmp_path, [FILL, DONE, DONE, DONE], takeover="c2")
    asyncio.run(drive(s, "put bob in To", "list the capitals", "what time is it?", "keep going"))
    texts = turns(tmp_path)
    assert "finished since then:" not in texts[1]
    assert 'finished since then: "list the capitals", "what time is it?"' in texts[3]


def test_finishing_or_forgetting_drops_it(monkeypatch, tmp_path):
    for flag in ("finished", "forgotten"):
        s = plan_session(monkeypatch, tmp_path, [FILL, {**DONE, "stopped_task": flag}, DONE], takeover="c2")
        asyncio.run(drive(s, "put bob in To", "resume", "what time is it?"))
        assert s.unfinished == []
        texts = turns(tmp_path)
        resume = next(t for t in texts if "Instruction: resume" in t)
        assert "Stopped before finishing" in resume and "Stopped before finishing" not in texts[-1]
        (tmp_path / "log.jsonl").unlink()


def test_it_expires_after_30_minutes(monkeypatch, tmp_path):
    s = plan_session(monkeypatch, tmp_path, [FILL, DONE], takeover="c2")
    asyncio.run(drive(s, "put bob in To"))
    assert s.unfinished_note()
    s.unfinished[0]["at"] -= 31 * 60
    assert s.unfinished_note() == "" and s.unfinished == []


def test_a_resumed_task_stopped_again_keeps_the_original(monkeypatch, tmp_path):
    s = plan_session(monkeypatch, tmp_path, [FILL, FILL, DONE], takeover="c2")

    async def scenario():
        s.model.start()
        for text, at in (("put bob in To", "c4"), ("keep going", None)):
            s.instruct(text)
            await asyncio.wait_for(s.model_task, 60)
            s.channel.takeover = at  # command ids go on counting across instructions
        await s.model.close()
    asyncio.run(scenario())
    assert [u["instruction"] for u in s.unfinished] == ["put bob in To", "keep going"]
    note = s.unfinished_note()
    assert note.index('"put bob in To"') < note.index('"keep going"')


def test_errors_and_the_call_limit_are_recorded(monkeypatch, tmp_path):
    # The fake CLI has one answer, so the second call finds the process gone.
    s = plan_session(monkeypatch, tmp_path, [{"plan": [{"action": "click", "target": "e1", "check": TO}]}])
    asyncio.run(drive(s, "put bob in To"))
    assert len(s.unfinished) == 1 and s.unfinished[0]["reason"].startswith("failed")
    assert "Click To: (done)" in s.unfinished_note()

    s = plan_session(monkeypatch, tmp_path, [{"plan": [{"action": "click", "target": "e1", "check": TO}]}] * 3)
    monkeypatch.setattr(claude_cli, "MAX_CALLS", 1)
    asyncio.run(drive(s, "put bob in To"))
    assert len(s.unfinished) == 1 and s.unfinished[0]["reason"].startswith("stopped after 1 model calls, before the task was finished")


def test_a_finished_task_leaves_no_record(monkeypatch, tmp_path):
    s = plan_session(monkeypatch, tmp_path, [{"plan": [{"action": "click", "target": "e1", "check": TO}], "finish": "clicked"}])
    asyncio.run(drive(s, "click To"))
    assert s.unfinished == [] and s.unfinished_note() == ""


def test_the_note_lists_steps_reason_and_age():
    s = server.Session(None, claude_cli.ClaudeCLI)
    s.active_steps = [{"label": "Click (400,300)", "status": "failed", "detail": "New Window did not appear"},
                      {"label": "Press cmd+n", "status": "done"}, {"label": "switch_screen", "status": "running"}]
    s.ax_app = "Google Chrome"
    s.record_unfinished("Put another Chrome window on the monitor", "interrupted", "stopped: user takeover")
    s.unfinished[0]["at"] = time.time() - 125
    note = s.unfinished_note()
    assert note.startswith("Stopped before finishing")
    assert '2 min ago, stopped by the user, in Google Chrome: "Put another Chrome window on the monitor"' in note
    assert "Click (400,300) (failed: New Window did not appear); Press cmd+n (done)" in note
    assert "next: switch_screen" in note
    for rule in ("only if the user's words ask", "look at the screen", "do not repeat", '"stopped_task":"finished"',
                 '"forgotten" if they drop it', "make just that change"):
        assert rule in note, rule
    assert json.dumps(s.unfinished[0]["steps"])  # plain data


GAME = {"plan": [{"action": "click", "target": "e1", "check": TO}]}
WAITING = {"plan": [{"action": "click", "target": "e1", "check": TO}]}


SEEN = {"plan": [{"action": "when", "seen": {"appears": {"name": "Won"}}, "ms": 20000}]}


def replaced(monkeypatch, tmp_path, then, waiting=WAITING):
    """A game task is replaced by "Check the oven." while its second plan runs; `then` comes after."""
    s = plan_session(monkeypatch, tmp_path, [GAME, waiting, DONE, DONE])
    answer = s.channel.send

    def send(raw):
        if json.loads(raw)["type"] == "computer.plan" and len(sent(s, "computer.plan")) == 1:
            s.channel.silent = True  # the second plan gets no answer, so the task is still running
        answer(raw)
    s.channel.send = send

    async def scenario():
        s.model.start()
        try:
            s.instruct("play the game and win")
            for _ in range(400):
                if len(sent(s, "computer.plan")) == 2:
                    break
                await asyncio.sleep(0.01)
            s.instruct("Check the oven.", replace=True)
            await asyncio.wait_for(s.model_task, 30)
            s.channel.silent = False
            s.instruct(then)
            await asyncio.wait_for(s.model_task, 30)
        finally:
            await s.model.close()
    asyncio.run(scenario())
    return s, turns(tmp_path)


@pytest.mark.parametrize("waiting", [WAITING, SEEN])
def test_a_replaced_task_is_offered_to_continue(monkeypatch, tmp_path, waiting):
    s, texts = replaced(monkeypatch, tmp_path, "Continue playing.", waiting)
    note = next(t for t in texts if "Instruction: Continue playing." in t).split("Instruction: Continue playing.")[0]
    assert '"play the game and win"' in note and "replaced by a newer request" in note
    assert "Click To: (done)" in note


def test_a_replaced_task_does_not_resume_on_an_unrelated_request(monkeypatch, tmp_path):
    s, texts = replaced(monkeypatch, tmp_path, "what time is it?")
    # The planner is told, and continues only if the words ask for it: here it answers and runs nothing.
    assert len(sent(s, "computer.plan")) == 2
    assert [u["instruction"] for u in s.unfinished] == ["play the game and win"]
