"""Streaming plans against a fake CLI that pauses between reply chunks."""
import asyncio
import json
import sys
import time

import pytest

import claude_cli
import server
from claude_cli import ReplyScanner
from test_claude_cli import MAIL, make_session, run
from test_plan import PlanClient

# Each reply is a list of [chunk, seconds to pause after it]; the result event follows the last chunk.
FAKE_STREAM_CLI = r'''
import json, os, sys, time
replies = json.loads(os.environ["FAKE_CHUNKS"])
if os.environ.get("FAKE_COUNTER"):  # replies per launch: FAKE_CHUNKS holds one list per process start
    path = os.environ["FAKE_COUNTER"]
    n = int(open(path).read()) if os.path.exists(path) else 0
    open(path, "w").write(str(n + 1))
    replies = replies[n]
print(json.dumps({"type": "system", "subtype": "init", "model": "fake-model"}), flush=True)
i = -1
for line in sys.stdin:
    if json.loads(line).get("type") == "control_request":  # an interrupt: the CLI acknowledges it
        print(json.dumps({"type": "control_response", "response": {"subtype": "success"}}), flush=True)
        continue
    i += 1
    text = ""
    for chunk, pause in replies[i]:
        if chunk == "EXIT":
            print("boom", file=sys.stderr, flush=True)
            sys.exit(3)
        if chunk == "CLOSE":  # after the result, like the real CLI: the pipes close 0.5 s before the process ends
            continue
        text += chunk
        delta = {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": chunk}}
        print(json.dumps({"type": "stream_event", "event": delta}), flush=True)
        time.sleep(pause)
    try:
        obj = json.loads(text)
        if obj.get("done"):
            text = json.dumps({"outcome": "observed", **obj})
    except ValueError:
        pass
    print(json.dumps({"type": "result", "subtype": "success", "is_error": False, "result": text,
                      "duration_api_ms": 1, "usage": {"input_tokens": 1, "output_tokens": 1}}), flush=True)
    if replies[i][-1][0] == "CLOSE":
        os.close(0)
        os.close(1)
        time.sleep(0.5)
        os._exit(0)
'''

STEP1 = {"action": "click", "target": "e1", "check": None}
STEP2 = {"action": "type", "text": "bob {curly} \"quoted\" ]", "check": None}


@pytest.fixture(autouse=True)
def fast(monkeypatch):
    monkeypatch.setattr(claude_cli, "SETTLE_MAX_S", 0)
    monkeypatch.setattr(server, "SAFETY_HOLD_S", 0.01)
    monkeypatch.setattr(claude_cli, "CLAUDE", [sys.executable, "-c", FAKE_STREAM_CLI])
    monkeypatch.setenv("MOONWALK_CLAUDE_FRAMES", "0")


def chunks(monkeypatch, replies):
    monkeypatch.setenv("FAKE_CHUNKS", json.dumps(replies))


def timed(channel):
    """Record time.monotonic() of each message the session sends."""
    send = channel.send
    channel.times = []

    def wrapped(raw):
        channel.times.append((json.loads(raw)["type"], time.monotonic()))
        send(raw)
    channel.send = wrapped


def test_scanner_finds_steps_as_they_complete():
    reply = json.dumps({"plan": [STEP1, STEP2]})
    scan, found = ReplyScanner(), []
    for i, ch in enumerate(reply):
        found += [(i, kind, obj) for kind, obj in scan.feed(ch)]
    first_end = reply.index("}, {")  # closing brace of STEP1
    assert found == [(first_end, "step", STEP1), (len(reply) - 3, "step", STEP2),
                     (len(reply) - 1, "top", {"plan": [STEP1, STEP2]})]
    # One-action replies come back as "top" only, and prose before the object is skipped.
    assert ReplyScanner().feed('{"action":"wait","ms":5}') == [("top", {"action": "wait", "ms": 5})]
    noted, found = 'Now {select} all.\n\n{"action":"wait","ms":5}', []
    scan = ReplyScanner()
    for ch in noted:
        found += scan.feed(ch)
    assert found == [("top", {"action": "wait", "ms": 5})] and ReplyScanner().feed("Clicking {Send}.") == []
    assert ReplyScanner().feed('{"plan":[{"action":"wait",}]}')[0] == ("step", None)


def text_events(reply, size=1):
    scan = ReplyScanner()
    return [obj for i in range(0, len(reply), size) for kind, obj in scan.feed(reply[i:i + size]) if kind == "text"]


def test_scanner_gives_the_reply_text_so_far():
    said = 'Two "tabs": \u00e9, \U0001f600\nand {this}.'
    for ascii_only in (True, False):
        reply = json.dumps({"done": True, "outcome": "observed", "message": said}, ensure_ascii=ascii_only)
        events = text_events(reply)
        texts = [text for _, _, text in events]
        assert texts[-1] == said and all(said.startswith(t) for t in texts) and texts == sorted(texts, key=len)
        assert {key for key, _, _ in events} == {"message"}
        assert events[0][1] == {"done": True, "outcome": "observed"}  # the fields before it
    plan = json.dumps({"plan": [{**STEP2, "message": "no"}], "note": "finish", "finish": "Typed bob"})
    events = text_events(plan)
    assert events[-1] == ("finish", {"plan": [{**STEP2, "message": "no"}], "note": "finish"}, "Typed bob")
    assert {key for key, _, _ in events} == {"finish"}


def partials(monkeypatch, replies, text="write a reply", **client):
    """Text messages of one instruction in order, each with its type."""
    chunks(monkeypatch, replies)
    s = make_session(MAIL)
    s.channel = PlanClient(**client)
    s.channel.session = s
    timed(s.channel)
    asyncio.run(run(s, text))
    return s, [(m["type"], m["text"]) for m in s.channel.sent if m["type"].startswith("agent.message")]


def test_reply_text_is_sent_while_it_streams(monkeypatch):
    head = '{"done":true,"outcome":"observed","message":"'
    s, out = partials(monkeypatch, [[[head + "Two", 0.02], [" tabs", 0.1], [" are", 0.02], [' open."}', 0]]])
    assert out[-1] == ("agent.message", "Two tabs are open.") and s.reply["type"] == "agent.message"
    # The pauses last longer on a busy Mac, so the texts can differ, but never come closer together than PARTIAL_S.
    texts = [text for _, text in out[:-1]]
    assert len(texts) >= 2 and texts == [t for t in ("Two", "Two tabs", "Two tabs are") if t in texts]
    at = [t for kind, t in s.channel.times if kind == "agent.message.partial"]
    assert all(b - a >= 0.07 for a, b in zip(at, at[1:]))


def test_text_the_user_may_not_get_is_not_streamed(monkeypatch):
    # No action ran, so the planner is asked again before its answer counts.
    _, out = partials(monkeypatch, [[['{"done":true,"message":"Sent', 0.1], [' it.","outcome":"changed"}', 0]], DONE])
    assert out == [("agent.message", "ok")]


FINISH = [['{"plan":[' + json.dumps({**STEP1, "check": {"frontmost_app": "Mail"}}) + '],"finish":"Clicked', 0.15],
          [" the To", 0.15], [' field."}', 0]]


def test_finish_text_is_streamed_only_after_the_steps_passed(monkeypatch):
    s, out = partials(monkeypatch, [FINISH])
    assert out == [("agent.message.partial", "Clicked"), ("agent.message.partial", "Clicked the To"),
                   ("agent.message", "Clicked the To field.")]
    kinds = [m["type"] for m in s.channel.sent]
    assert kinds.index("computer.plan") < kinds.index("agent.message.partial")
    _, out = partials(monkeypatch, [FINISH, DONE], fail={"c1"})
    assert out == [("agent.message", "ok")]
    unchecked = [['{"plan":[' + json.dumps(STEP1) + '],"finish":"Clicked', 0.15], [' it."}', 0]]
    _, out = partials(monkeypatch, [unchecked, DONE])
    assert out == [("agent.message", "ok")]


def test_plan_step_dispatched_before_reply_ends(monkeypatch):
    first = '{"plan":[' + json.dumps(STEP1) + ","
    chunks(monkeypatch, [[[first, 0.8], [json.dumps(STEP2) + "]}", 0]], [['{"done":true,"message":"ok"}', 0]]])
    s = make_session(MAIL)
    s.channel = PlanClient()
    s.channel.session = s
    timed(s.channel)
    asyncio.run(run(s, "click To, type bob"))
    plans = [t for kind, t in s.channel.times if kind == "computer.plan"]
    assert len(plans) == 2
    # Step 1 went out while the model was still writing step 2.
    assert plans[1] - plans[0] >= 0.6 and s.model.calls[0][1] >= 800
    t = s.model.task_log[0]
    assert t["first_command_ms"] < 500 and t["plans"] == [2]


def instructions(monkeypatch):
    """Instruction line of every planner turn, in order."""
    seen, turn = [], claude_cli.ClaudeCLI.turn

    def recording(self, instruction, *args, **kwargs):
        seen.append(instruction)
        return turn(self, instruction, *args, **kwargs)
    monkeypatch.setattr(claude_cli.ClaudeCLI, "turn", recording)
    return seen


def test_stt_off_by_default():
    assert not server.STT and make_session(MAIL).stt is None


def test_final_transcript_drives_planner(monkeypatch):
    chunks(monkeypatch, [[['{"done":true,"message":"ok"}', 0]]])
    seen = instructions(monkeypatch)
    s = make_session(MAIL)
    s.takeover.set()

    async def scenario():
        s.on_final("open notes")
        await s.model_task
        await s.model.close()
    asyncio.run(scenario())
    assert seen == ["open notes"] and not s.takeover.is_set()
    assert [m for m in s.channel.sent if m["type"] in ("transcript.final", "agent.message")] == [
        {"type": "transcript.final", "text": "open notes"}, {"type": "agent.message", "text": "ok"}]


NOOP, DONE = [['{"noop":true}', 0]], [['{"done":true,"message":"ok"}', 0]]


def contents(monkeypatch):
    """Content of every planner turn, in order."""
    seen, call = [], claude_cli.ClaudeCLI.call

    async def recording(self, content, on_delta=None):
        seen.append(content)
        return await call(self, content, on_delta)
    monkeypatch.setattr(claude_cli.ClaudeCLI, "call", recording)
    return seen


def test_priming_turn_before_first_instruction(monkeypatch):
    monkeypatch.setenv("MOONWALK_PRIME", "1")
    chunks(monkeypatch, [NOOP, DONE])
    seen = contents(monkeypatch)
    s = make_session(MAIL)

    async def scenario():
        s.model.start()
        while len(s.model.calls) < 1:
            await asyncio.sleep(0.02)
        await s.model.on_text("click To")
        await s.model.close()
    asyncio.run(scenario())
    prime, first = seen[0][0]["text"], seen[1][0]["text"]
    assert prime.startswith("Instruction: " + claude_cli.PRIME) and 'e5 AXButton "Send"' in prime
    assert first.startswith("Instruction: click To") and "Elements: unchanged since your last turn." in first
    assert s.model.task_log[0]["planner_calls"] == 1  # the priming call is not the instruction's


def launches(monkeypatch, tmp_path, *replies):
    """One list of replies for each process the server starts."""
    monkeypatch.setenv("FAKE_COUNTER", str(tmp_path / "launches"))
    chunks(monkeypatch, replies)
    s = make_session(MAIL)
    s.channel = PlanClient()
    s.channel.session = s
    return s


def test_call_is_repeated_when_the_cli_has_closed_its_pipe(monkeypatch, tmp_path):
    click = [[json.dumps({"plan": [STEP1]}), 0], ["CLOSE", 0]]
    s = launches(monkeypatch, tmp_path, [DONE, click], [DONE])
    seen = contents(monkeypatch)

    async def scenario():
        s.model.start()
        first = s.model.proc
        for text in ("what is this", "write a reply"):
            s.instruct(text)
            await asyncio.wait_for(s.model_task, 10)
        await s.model.close()
        await (await first).wait()  # it ends 0.5 s after its pipes, else in a later test
    asyncio.run(scenario())
    assert len([m for m in s.channel.sent if m["type"] == "computer.plan"]) == 1  # the click did not run again
    assert not [m for m in s.channel.sent if m["type"] == "error"]
    assert [m["text"] for m in s.channel.sent if m["type"] == "agent.message"] == ["ok", "ok"]
    again = seen[-1][0]["text"]
    assert "Instruction: write a reply" in again and "p1 (1 steps): all steps ran" in again
    assert "what is this" in again and 'e5 AXButton "Send"' in again  # the conversation so far and the whole screen


def test_call_is_repeated_when_the_cli_ends_during_it(monkeypatch, tmp_path, capfd):
    s = launches(monkeypatch, tmp_path, [[["EXIT", 0]]], [DONE])
    s.unfinished_note = lambda: "Stopped before finishing: x"
    seen = contents(monkeypatch)
    out = asyncio.run(run(s, "a"))
    assert out == [{"type": "agent.message", "text": "ok"}]
    assert all("Stopped before finishing: x" in c[0]["text"] for c in seen) and len(seen) == 2
    log = capfd.readouterr().out
    assert "ended at" in log and "exit code 3" in log and "boom" in log


def test_gives_up_after_two_restarts(monkeypatch, tmp_path):
    s = launches(monkeypatch, tmp_path, *[[[["EXIT", 0]]]] * 3, [DONE])
    out = asyncio.run(run(s, "a", "b"))
    assert out == [{"type": "error", "message": claude_cli.GAVE_UP}, {"type": "agent.message", "text": "ok"}]


def test_a_cli_that_ends_while_idle_is_replaced(monkeypatch, tmp_path, capfd):
    monkeypatch.setattr(claude_cli, "RESTART_AFTER_S", 0)
    s = launches(monkeypatch, tmp_path, [DONE], [DONE])

    async def scenario():
        s.model.start()
        await s.model.on_text("a")
        first = await s.model.proc
        first.kill()
        while s.model.proc.done() and s.model.proc.result() is first:
            await asyncio.sleep(0.01)
        assert (await s.model.proc).returncode is None
        await s.model.on_text("b")
        await s.model.close()
    asyncio.run(asyncio.wait_for(scenario(), 10))
    assert [m["text"] for m in s.channel.sent if m["type"] == "agent.message"] == ["ok", "ok"]
    log = capfd.readouterr().out
    assert log.count("ended at") == 1 and "SIGKILL" in log  # stopping it on purpose is not logged


