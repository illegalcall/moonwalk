"""Tests for multi-instruction queueing & memory, agent.status/transcript.dropped telemetry, STT threshold, and XML recovery."""
import asyncio
import json
import sys
import time

import numpy as np
import pytest

import claude_cli
import local_voice
import server
import stt
import voice
from claude_cli import ReplyScanner, _reply, parse_plan
from test_claude_cli import MAIL, make_session
from test_plan import PlanClient, sent

# Fake CLI that pauses FAKE_DELAY seconds on specified step indices (0-based) so mid-flight messages arrive reliably.
FAKE_PACED_CLI = r'''
import fcntl, json, os, sys, time
replies = json.loads(os.environ["FAKE_REPLIES"])
delays = json.loads(os.environ.get("FAKE_DELAYS", "{}"))
step_path, log_path = os.environ["FAKE_STEP"], os.environ["FAKE_LOG"]
def next_step():
    with open(step_path, "a+") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        f.seek(0)
        n = int(f.read() or "0")
        f.seek(0); f.truncate(); f.write(str(n + 1)); f.flush()
    return n, replies[min(n, len(replies) - 1)]
def emit(text):
    try:
        obj = json.loads(text)
        if obj.get("done"):
            text = json.dumps({"outcome": "observed", **obj})
    except ValueError:
        pass
    first, *later = text.split("\f")  # it stops for a moment at a form feed
    text = first + "".join(later)
    for chunk in (first[:8], first[8:], *later):
        if chunk in later:
            time.sleep(0.5)
        delta = {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": chunk}}
        print(json.dumps({"type": "stream_event", "event": delta}), flush=True)
    print(json.dumps({"type": "result", "subtype": "success", "is_error": False, "result": text,
                      "duration_api_ms": 5, "usage": {"input_tokens": 10, "output_tokens": 10}}), flush=True)
print(json.dumps({"type": "system", "subtype": "init", "model": "claude-sonnet-5-5"}), flush=True)
for line in sys.stdin:
    if json.loads(line).get("type") == "control_request":  # an interrupt: the CLI acknowledges it
        print(json.dumps({"type": "control_response", "response": {"subtype": "success"}}), flush=True)
        continue
    msg = json.loads(line)
    text_in = msg["message"]["content"][0]["text"]
    idx, rep = next_step()
    with open(log_path, "a") as log:
        log.write(json.dumps({"idx": idx, "pid": os.getpid(), "text": text_in}) + "\n")
    d = float(delays.get(str(idx), 0))
    if d:
        time.sleep(d)
    emit(rep)
'''


@pytest.fixture(autouse=True)
def fast(monkeypatch):
    monkeypatch.setattr(claude_cli, "SETTLE_MAX_S", 0)
    monkeypatch.setattr(server, "SAFETY_HOLD_S", 0.01)
    monkeypatch.setattr(server, "DIRECTED", False)


def paced_session(monkeypatch, tmp_path, replies, delays=None):
    monkeypatch.setattr(claude_cli, "CLAUDE", [sys.executable, "-c", FAKE_PACED_CLI])
    monkeypatch.setenv("FAKE_REPLIES", json.dumps(replies))
    monkeypatch.setenv("FAKE_DELAYS", json.dumps(delays or {}))
    monkeypatch.setenv("FAKE_STEP", str(tmp_path / "step"))
    monkeypatch.setenv("FAKE_LOG", str(tmp_path / "turns.jsonl"))
    monkeypatch.setenv("MOONWALK_CLAUDE_FRAMES", "0")
    s = make_session(MAIL)
    s.allowed_apps = ["Calculator", "TextEdit", "Mail", "Notes"]
    s.channel = PlanClient()
    s.channel.session = s
    return s, tmp_path / "turns.jsonl"


def read_turns(log_path):
    return [json.loads(line) for line in log_path.read_text().splitlines()]


async def wait_turns(log_path, n, timeout=5):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if log_path.exists() and len(log_path.read_text().splitlines()) >= n:
            return
        await asyncio.sleep(0.01)
    raise AssertionError(f"timed out waiting for {n} turns")


@pytest.mark.parametrize("text, want", [
    ("Okay, forget this. Go to the music player.", "Go to the music player."),
    ("Never mind, open Mail.", "open Mail."),
    ("Scratch that, type hello world", "type hello world"),
    ("Stop that and open Notes", "open Notes"),
    ("Cancel that, click Send", "click Send"),
    ("Forget that, the other one", "the other one"),
    ("forget that I am vegetarian", None),
    ("Never mind.", None),
    ("Stop that.", None),
    ("Open Mail.", None),
])
def test_voice_pivot(text, want):
    assert voice.pivot(text) == want


@pytest.mark.parametrize("text, expected", [
    ("Okay.", True), ("Okay, um...", True), ("Um.", True), ("Hmm.", True), ("Good.", True), ("Hold on.", True),
    ("Open Notes.", False), ("Wait 5 seconds", False), ("No, 5.", False),
])
def test_voice_filler(text, expected):
    assert voice.is_filler(text) is expected


@pytest.mark.parametrize("text, expected", [
    ("What are you doing?", True), ("Okay, what are you doing now?", True), ("Did you finish it?", True),
    ("Are you still working?", True), ("Status?", True), ("I can't see it.", True),
    ("Open Notes.", False), ("Draw the rest of the body.", False),
])
def test_voice_status_check(text, expected):
    assert voice.is_status_check(text) is expected


@pytest.mark.parametrize("text, expected", [
    ("No, not 4, 5.", True), ("Not alpha, beta.", True), ("No, beta.", True), ("Actually make it 8.", True),
    ("Wait, make it 5.", True), ("I meant 5.", True), ("Blue instead.", True),
    ("Also draw the rest of the body.", False), ("Open TextEdit and write hello.", False),
])
def test_voice_correction(text, expected):
    assert voice.is_correction(text) is expected


@pytest.mark.parametrize("text, expected", [
    ("Also make it the complete cat.", True),
    ("And also draw the rest of the body.", True),
    ("And open TextEdit and write hello.", True),
    ("Draw the rest of the body and color it as well.", True),
    ("Open Notes.", True),
    ("Okay, go to Notes.", True),
    ("No, not 4, 5.", False),
    ("Actually make it 8.", False),
    ("Okay, 3 multiplied by", False),
    ("two.", False),
])
def test_voice_followup_task(text, expected):
    assert voice.is_followup_task(text) is expected


def test_typed_plus_typed_queueing_and_memory(monkeypatch, tmp_path):
    """Typed Task 2 submitted while typed Task 1 runs is queued, not cancelled, and gets Task 1's completion context."""
    s, log = paced_session(monkeypatch, tmp_path, [
        '{"plan":[{"action":"click","target":"e1","check":{"contains":"completed"}}],"finish":"colored the cat"}',
        '{"plan":[{"action":"type","text":"body","check":{"contains":"completed"}}],"finish":"drew and colored the body"}',
    ], delays={"0": 0.35})

    async def scenario():
        s.model.start()
        s.instruct("Color this cat")
        await wait_turns(log, 1)
        await asyncio.sleep(0.05)
        s.instruct("Draw the rest of the body and color it")
        assert s.pending_queue() == ["Draw the rest of the body and color it"]
        await asyncio.wait_for(s.model_task, 10)
        await s.model.close()

    asyncio.run(scenario())
    turns = read_turns(log)
    assert len(turns) == 2
    assert "Instruction: Color this cat\n" in turns[0]["text"]
    assert "Instruction: Draw the rest of the body and color it\n" in turns[1]["text"]
    assert 'Earlier queued task(s) just completed: "Color this cat" -> colored the cat' in turns[1]["text"]
    assert [m["text"] for m in sent(s, "agent.message")] == ["colored the cat", "drew and colored the body"]
    statuses = sent(s, "agent.status")
    assert any(st.get("queue") == ["Draw the rest of the body and color it"] and st.get("goal") == "Color this cat"
               for st in statuses)
    assert statuses[-1]["phase"] == "done" and statuses[-1]["queue"] == []


def test_voice_plus_voice_queueing(monkeypatch, tmp_path):
    """Spoken Task 2 ('also draw...') during spoken Task 1 queues cleanly without cancelling or concatenating heard."""
    s, log = paced_session(monkeypatch, tmp_path, [
        '{"plan":[{"action":"click","target":"e1","check":{"contains":"completed"}}],"finish":"colored the cat"}',
        '{"plan":[{"action":"type","text":"body","check":{"contains":"completed"}}],"finish":"drew the rest of the body"}',
    ], delays={"0": 0.35})

    async def scenario():
        s.model.start()
        s.on_final("Can you color this cat?")
        await wait_turns(log, 1)
        await asyncio.sleep(0.05)
        s.on_final("And also draw the rest of the body and color it.")
        assert s.pending_queue() == ["And also draw the rest of the body and color it."]
        await asyncio.wait_for(s.model_task, 10)
        await s.model.close()

    asyncio.run(scenario())
    turns = read_turns(log)
    assert len(turns) == 2
    assert "Instruction: Can you color this cat?\n" in turns[0]["text"]
    assert "Instruction: And also draw the rest of the body and color it.\n" in turns[1]["text"]
    assert "Can you color this cat? And also" not in turns[1]["text"]  # no stale heard concatenation
    assert [m["text"] for m in sent(s, "agent.message")] == ["colored the cat", "drew the rest of the body"]


def test_mixed_typed_plus_voice_queueing(monkeypatch, tmp_path):
    """Spoken Task 2 (even one fastpath recognizes) during typed Task 1 queues cleanly without fastpath hijacking."""
    s, log = paced_session(monkeypatch, tmp_path, [
        '{"plan":[{"action":"click","target":"e1","check":{"contains":"completed"}}],"finish":"done task 1"}',
        '{"plan":[{"action":"open_app","app":"TextEdit"},{"action":"type","text":"hello","check":{"contains":"completed"}}],"finish":"opened TextEdit and typed hello"}',
    ], delays={"0": 0.35})

    async def scenario():
        s.model.start()
        s.instruct("Color this cat")
        await wait_turns(log, 1)
        await asyncio.sleep(0.05)
        # Partials while typed Task 1 runs must not fire fastpath concurrently.
        s.on_partial("Open TextEdit")
        s.on_final("Open TextEdit and write hello.")
        assert s.pending_queue() == ["Open TextEdit and write hello."]
        assert not sent(s, "computer.commands")  # fastpath did not hijack Task 1
        await asyncio.wait_for(s.model_task, 10)
        await s.model.close()

    asyncio.run(scenario())
    assert [m["text"] for m in sent(s, "agent.message")] == ["done task 1", "opened TextEdit and typed hello"]
    turns = read_turns(log)
    assert len(turns) == 2 and "Instruction: Open TextEdit and write hello.\n" in turns[1]["text"]


def test_mixed_voice_plus_typed_queueing(monkeypatch, tmp_path):
    """Typed Task 2 submitted during spoken Task 1 queues cleanly and runs after Task 1 with clean heard."""
    s, log = paced_session(monkeypatch, tmp_path, [
        '{"plan":[{"action":"click","target":"e1","check":{"contains":"completed"}}],"finish":"voice task done"}',
        '{"plan":[{"action":"type","text":"hi","check":{"contains":"completed"}}],"finish":"typed task done"}',
    ], delays={"0": 0.35})

    async def scenario():
        s.model.start()
        s.on_final("Can you color this cat?")
        await wait_turns(log, 1)
        await asyncio.sleep(0.05)
        s.instruct("Type hi in Mail")
        assert s.pending_queue() == ["Type hi in Mail"]
        await asyncio.wait_for(s.model_task, 10)
        await s.model.close()

    asyncio.run(scenario())
    turns = read_turns(log)
    assert len(turns) == 2
    assert "Instruction: Type hi in Mail\n" in turns[1]["text"]
    assert "Can you color this cat? Type hi" not in turns[1]["text"]
    assert [m["text"] for m in sent(s, "agent.message")] == ["voice task done", "typed task done"]


def test_three_chained_tasks_mid_flight(monkeypatch, tmp_path):
    """Task 2 and Task 3 submitted while Task 1 runs execute sequentially in FIFO order with cumulative memory."""
    s, log = paced_session(monkeypatch, tmp_path, [
        '{"plan":[{"action":"click","target":"e1","check":{"contains":"completed"}}],"finish":"task 1 done"}',
        '{"plan":[{"action":"type","text":"two","check":{"contains":"completed"}}],"finish":"task 2 done"}',
        '{"plan":[{"action":"click","target":"e3","check":{"contains":"completed"}}],"finish":"task 3 done"}',
    ], delays={"0": 0.35, "1": 0.1})

    async def scenario():
        s.model.start()
        s.instruct("First task")
        await wait_turns(log, 1)
        await asyncio.sleep(0.05)
        s.instruct("Second task")
        s.on_final("And also do the third task.")
        assert s.pending_queue() == ["Second task", "And also do the third task."]
        await asyncio.wait_for(s.model_task, 10)
        await s.model.close()

    asyncio.run(scenario())
    turns = read_turns(log)
    assert len(turns) == 3
    assert [m["text"] for m in sent(s, "agent.message")] == ["task 1 done", "task 2 done", "task 3 done"]
    assert '"First task" -> task 1 done' in turns[2]["text"]
    assert '"Second task" -> task 2 done' in turns[2]["text"]
    queues_seen = [st["queue"] for st in sent(s, "agent.status")]
    assert ["Second task"] in queues_seen
    assert ["Second task", "And also do the third task."] in queues_seen
    assert ["And also do the third task."] in queues_seen
    assert queues_seen[-1] == []


def test_compound_single_instruction_and_prompt_discipline(monkeypatch, tmp_path):
    """PLAN_PROMPT enforces finishing all parts of compound requests and forbids XML; multi-turn compound task runs all parts."""
    assert "multiple things" in claude_cli.PLAN_PROMPT
    assert "never write XML tags" in claude_cli.PLAN_PROMPT
    s, log = paced_session(monkeypatch, tmp_path, [
        '{"plan":[{"action":"click","target":"e1"}]}',  # part 1 only (no finish!)
        '{"plan":[{"action":"type","text":"rest of body","check":{"contains":"completed"}}],"finish":"colored the cat and drew the rest of the body"}',
    ])
    s.channel.shows = True

    async def scenario():
        s.model.start()
        s.instruct("Color this cat and also draw the rest of the body")
        await asyncio.wait_for(s.model_task, 10)
        await s.model.close()

    asyncio.run(scenario())
    assert len(read_turns(log)) == 2
    assert len(sent(s, "computer.plan")) == 2
    assert [m["text"] for m in sent(s, "agent.message")] == ["colored the cat and drew the rest of the body"]


def test_short_self_correction_cuts_in_flight_call(monkeypatch, tmp_path):
    """Short spoken self-correction before any step ran ('no, not 4, 5' / 'actually make it 8') still cuts and joins."""
    s, log = paced_session(monkeypatch, tmp_path, [
        '{"done":true,"message":"stale"}',
        '{"done":true,"message":"computed 3 times 5"}',
    ], delays={"0": 0.4})

    async def scenario():
        s.model.start()
        s.on_final("3 multiplied by 4.")
        await wait_turns(log, 1)
        await asyncio.sleep(0.05)
        s.on_final("No, not 4, 5.")
        await asyncio.wait_for(s.model_task, 10)
        await s.model.close()

    asyncio.run(scenario())
    turns = read_turns(log)
    assert len(turns) == 2
    assert "Instruction: 3 multiplied by 4. No, not 4, 5.\n" in turns[1]["text"]
    assert [m["text"] for m in sent(s, "agent.message")] == ["computed 3 times 5"]


def test_explicit_pivot_cancels_active_and_clears_heard(monkeypatch, tmp_path):
    """'Okay, forget this. Open Mail.' cancels Task 1, clears stale heard, and runs only the new instruction."""
    s, log = paced_session(monkeypatch, tmp_path, [
        '{"done":true,"message":"stale dog"}',
        '{"plan":[{"action":"open_app","app":"Mail"}]}',
        '{"done":true,"message":"opened Mail"}',
    ], delays={"0": 0.5})

    async def scenario():
        s.model.start()
        s.on_final("Draw a dog in Notes.")
        await wait_turns(log, 1)
        await asyncio.sleep(0.05)
        s.on_final("Okay, forget this. Open Mail.")
        await asyncio.wait_for(s.model_task, 10)
        await s.model.close()

    asyncio.run(scenario())
    turns = read_turns(log)
    assert len(turns) == 3
    assert "Instruction: Open Mail.\n" in turns[1]["text"]
    assert "Draw a dog" not in turns[1]["text"].split("Instruction:")[-1]
    assert [m["text"] for m in sent(s, "agent.message")] == ["opened Mail"]


@pytest.mark.parametrize("how", ["spoken_stop", "typed_stop", "takeover"])
def test_a_stop_starts_the_next_request_and_a_second_one_ends_all(monkeypatch, tmp_path, how):
    """A stop ends the running task; a second one, while the next request runs, also drops what still waits, by name."""
    s, log = paced_session(monkeypatch, tmp_path, ['{"done":true,"message":"done"}'] * 3, delays={"0": 0.5, "1": 0.5})
    stop = {"spoken_stop": lambda: s.on_final("Stop."), "typed_stop": lambda: s.instruct("stop"),
            "takeover": lambda: s.on_message('{"type":"user.takeover"}')}[how]

    async def scenario():
        s.model.start()
        s.instruct("Task one")
        await wait_turns(log, 1)
        s.instruct("Task two")
        s.instruct("Task three")
        assert len(s.queue) == 2
        stop()
        await wait_turns(log, 2)
        assert [item[0] for item in s.queue] == ["Task three"]
        stop()
        while s.is_busy():
            await asyncio.sleep(0.02)
        await asyncio.sleep(0.1)
        assert not s.is_busy() and not s.queue
        await s.model.close()

    asyncio.run(asyncio.wait_for(scenario(), 10))
    turns = [t["text"] for t in read_turns(log)]
    assert len(turns) == 2 and "Task two" in turns[1], turns
    assert any('Not done: "Task three"' in m["text"] for m in sent(s, "agent.message"))
    assert any(st["phase"] == "takeover" and st["queue"] == [] for st in sent(s, "agent.status"))


def test_mid_task_status_checkin_and_filler_do_not_interrupt(monkeypatch, tmp_path):
    """'What are you doing?' replies with current status and 'Okay.' is ignored — neither cuts nor corrupts Task 1."""
    s, log = paced_session(monkeypatch, tmp_path, [
        '{"plan":[{"action":"click","target":"e1","check":{"contains":"completed"}}],"finish":"colored the cat"}',
    ], delays={"0": 0.35})

    async def scenario():
        s.model.start()
        s.on_final("Color this cat.")
        await wait_turns(log, 1)
        await asyncio.sleep(0.05)
        s.on_final("Okay, um...")
        s.on_final("What are you doing?")
        await asyncio.wait_for(s.model_task, 10)
        await s.model.close()

    asyncio.run(scenario())
    turns = read_turns(log)
    assert len(turns) == 1  # call was NOT cut or retried
    msgs = [m["text"] for m in sent(s, "agent.message")]
    assert len(msgs) == 2
    assert 'Working on "Color this cat."' in msgs[0]
    assert msgs[1] == "colored the cat"


def test_agent_status_fields_across_plan_mode(monkeypatch, tmp_path):
    """agent.status emits planning -> acting -> done with goal, queue and steps."""
    s, _ = paced_session(monkeypatch, tmp_path, [
        '{"plan":[{"action":"click","target":"e1"},{"action":"type","text":"bob","check":{"contains":"completed"}}],"finish":"filled To"}',
    ])

    async def scenario():
        s.model.start()
        s.instruct("Put bob in To")
        await asyncio.wait_for(s.model_task, 10)
        await s.model.close()

    asyncio.run(scenario())
    statuses = sent(s, "agent.status")
    phases = [st["phase"] for st in statuses]
    assert "planning" in phases and "acting" in phases and phases[-1] == "done"
    planning = next(st for st in statuses if st["phase"] == "planning")
    assert planning["goal"] == "Put bob in To" and planning["queue"] == []
    acting = [st for st in statuses if st["phase"] == "acting"]
    assert acting[0]["steps"][0]["label"] == "Click To:" and acting[0]["steps"][0]["status"] == "running"
    done = statuses[-1]
    assert done["step_count"] == 2
    assert all(st["status"] == "done" for st in done["steps"])


def test_agent_status_on_directed_and_fast_path(monkeypatch, tmp_path):
    """Both directed.py and fastpath emit agent.status with their steps."""
    monkeypatch.setattr(server, "DIRECTED", True)
    s, _ = paced_session(monkeypatch, tmp_path, [])
    s.frontmost_app = "Mail"

    # Run directed on Attach (non-risky button in MAIL)
    async def run_directed():
        s.instruct("Click Attach")
        await asyncio.wait_for(s.model_task, 5)
    asyncio.run(run_directed())
    d_statuses = sent(s, "agent.status")
    assert s.active_mode == "directed"
    assert any(st["phase"] == "acting" for st in d_statuses)
    assert d_statuses[-1]["phase"] == "done"

    # Now verify fast_path emits status and drains a queued task afterwards.
    monkeypatch.setattr(server, "DIRECTED", False)
    fp_dir = tmp_path / "fp"
    fp_dir.mkdir()
    s2, log2 = paced_session(monkeypatch, fp_dir, ['{"done":true,"message":"after fastpath"}'])
    s2.allowed_apps, s2.frontmost_app = ["Calculator", "TextEdit"], "Finder"
    monkeypatch.setattr(local_voice, "CALC_WAIT_S", 0.05)

    async def run_fast():
        s2.model.start()
        s2.on_final("Open calculator.")
        await asyncio.sleep(0.05)
        # Queue a typed task while fastpath is waiting for Calculator to come forward.
        s2.instruct("Check the window")
        assert s2.pending_queue() == ["Check the window"]
        s2.ax_app = "Calculator"
        await asyncio.wait_for(s2.model.local_task, 5)
        await asyncio.wait_for(s2.model_task, 5)
        await s2.model.close()
    asyncio.run(run_fast())
    fp_statuses = [st for st in sent(s2, "agent.status") if st.get("goal") == "Open calculator."]
    assert any(st["phase"] == "acting" for st in fp_statuses)
    assert fp_statuses[-1]["phase"] == "done"
    assert [m["text"] for m in sent(s2, "agent.message")] == ["Done: opened Calculator.", "after fastpath"]
    assert '"Open calculator." -> Done: opened Calculator.' in read_turns(log2)[0]["text"]


def test_stt_threshold_and_transcript_dropped(monkeypatch):
    """Default MIN_DBFS is -55 dBFS: -45 dBFS speech passes, -62 dBFS is dropped and emits transcript.dropped."""
    assert stt.MIN_DBFS == -55.0

    class ScriptVAD:
        def process_samples(self, samples):
            return 0.9 if abs(samples[0]) > 0 else 0.0

        def reset(self):
            pass

    monkeypatch.setattr(stt, "_decode", lambda pcm: "hello")
    monkeypatch.setattr(stt, "_engine", object())
    monkeypatch.setattr(stt, "SileroVoiceActivityDetector", ScriptVAD)

    async def run_level(dbfs):
        amp = float(10 ** (dbfs / 20))
        s = make_session(MAIL)
        tr = stt.Transcriber(s.on_partial, s.on_final, on_drop=s.on_dropped)
        tr.loop = asyncio.get_running_loop()
        for c in "." * 6 + "s" * 6 + "." * 10:
            chunk = np.full(stt.CHUNK, amp if c == "s" else 0.0, np.float32)
            tr._chunk(chunk)
            await asyncio.sleep(0.002)
        await tr.close()
        return s.channel.sent

    loud_msgs = asyncio.run(run_level(-45.0))
    assert any(m["type"] == "transcript.final" and m["text"] == "hello" for m in loud_msgs)
    assert not any(m["type"] == "transcript.dropped" for m in loud_msgs)

    quiet_msgs = asyncio.run(run_level(-62.0))
    assert not any(m["type"] == "transcript.final" for m in quiet_msgs)
    dropped = [m for m in quiet_msgs if m["type"] == "transcript.dropped"]
    assert len(dropped) == 1
    assert dropped[0]["reason"] == "too_quiet" and dropped[0]["threshold_dbfs"] == -55.0
    assert -63.0 <= dropped[0]["dbfs"] <= -61.0


def test_xml_reply_and_scanner_recovery(monkeypatch, tmp_path):
    """_reply(), parse_plan(), ReplyScanner, and plan_loop all recover XML-wrapped plans, finish, and done replies."""
    # Plan and finish as XML parameters:
    as_xml = ('\n<invoke>\n'
              '<parameter name="plan">[{"action":"click","target":"e1"}]</parameter>\n'
              '<parameter name="finish">The body is drawn below the head.</parameter>\n'
              '</invoke>')
    assert _reply(as_xml) == {"plan": [{"action": "click", "target": "e1"}],
                              "finish": "The body is drawn below the head."}
    els = {e["id"]: e for e in MAIL["elements"]}
    assert parse_plan(as_xml, els, 6)["plan"][0]["action"] == "click"

    # A JSON object inside <parameter name="action">...
    in_xml = '\n<parameter name="action">{"plan":[{"action":"click","target":"e1"},{"action":"type","text":"hi"}]}</parameter>'
    assert len(_reply(in_xml)["plan"]) == 2

    # Done wrapped in XML parameters:
    xml_done = '<invoke><parameter name="done">true</parameter><parameter name="message">All done</parameter></invoke>'
    assert _reply(xml_done) == {"done": True, "message": "All done"}

    # Streaming ReplyScanner emits steps from both formats (and does not double-emit):
    scan_xml = ReplyScanner()
    got_xml = [ev for ch in as_xml for ev in scan_xml.feed(ch)]
    assert got_xml == [("step", {"action": "click", "target": "e1"})]

    scan_in = ReplyScanner()
    got_in = [ev for ch in in_xml for ev in scan_in.feed(ch)]
    assert [k for k, _ in got_in] == ["step", "step", "top"]

    dup = as_xml + '\n\n{"plan":[{"action":"click","target":"e3"}]}'
    scan_dup = ReplyScanner()
    got_dup = [ev for ch in dup for ev in scan_dup.feed(ch)]
    assert len(got_dup) == 1  # did not double-dispatch

    # The unchecked XML plan needs a later verification reply.
    s, log = paced_session(monkeypatch, tmp_path, [as_xml, '{"done":true,"message":"The body is drawn below the head."}'])

    async def scenario():
        s.model.start()
        s.instruct("Click To")
        await asyncio.wait_for(s.model_task, 10)
        await s.model.close()

    asyncio.run(scenario())
    assert len(read_turns(log)) == 2
    assert len(sent(s, "computer.plan")) == 1
    assert [m["text"] for m in sent(s, "agent.message")] == ["The body is drawn below the head."]


def test_fastpath_calc_wait_not_aborted_by_followup_partial_and_final(monkeypatch, tmp_path):
    """A follow-up voice partial+final during CALC_WAIT_S does not abort pressing '*'/'=' and drains via queue."""
    s, log = paced_session(monkeypatch, tmp_path, [
        '{"done":true,"message":"opened TextEdit next"}',
    ])
    s.allowed_apps, s.frontmost_app, s.ax_app = ["Calculator", "TextEdit"], "Calculator", "Calculator"
    s.on_message(json.dumps({"type": "ax.snapshot", "app": "Calculator", "window": "Calculator", "elements": [
        {"id": "e1", "role": "AXButton", "name": "Swap", "frame": [0, 0, 9, 9], "enabled": True}]}))
    monkeypatch.setattr(local_voice, "CALC_WAIT_S", 0.25)

    async def scenario():
        s.model.start()
        s.on_final("Open Calculator and multiply 3 by 4.")
        await asyncio.sleep(0.08)  # now inside CALC_WAIT_S
        s.on_partial("Also open TextEdit and write hello")
        await asyncio.sleep(0.05)
        s.on_final("Also open TextEdit and write hello.")
        await asyncio.sleep(0.35)
        if s.model_task:
            await asyncio.wait_for(s.model_task, 10)
        await s.model.close()

    asyncio.run(scenario())
    cmds = [m["commands"][0] for m in sent(s, "computer.commands")]
    got = [c.get("app") or c.get("text") or "+".join(c.get("keys", [])) for c in cmds]
    assert got == ["Calculator", "escape", "3", "return", "4", "*"], got
    msgs = [m["text"] for m in sent(s, "agent.message")]
    assert msgs == ["Done: opened Calculator, entered 3 * 4 in Calculator.", "opened TextEdit next"]
    turns = read_turns(log)
    assert len(turns) == 1 and "Also open TextEdit and write hello." in turns[0]["text"]


def test_typed_filler_reconciles_queue_via_agent_status(monkeypatch, tmp_path):
    """Typing filler ('okay') while busy emits agent.status with queue=[] so optimistic client queue clears."""
    s, log = paced_session(monkeypatch, tmp_path, [
        '{"done":true,"message":"finished main task"}',
    ], delays={"0": 0.3})

    async def scenario():
        s.model.start()
        s.instruct("Main task")
        await wait_turns(log, 1)
        await asyncio.sleep(0.05)
        before = len(sent(s, "agent.status"))
        s.instruct("okay", source="typed")
        after = sent(s, "agent.status")[before:]
        assert after and after[-1]["queue"] == []
        await asyncio.wait_for(s.model_task, 10)
        await s.model.close()

    asyncio.run(scenario())
    assert len(read_turns(log)) == 1
    assert [m["text"] for m in sent(s, "agent.message")] == ["finished main task"]


def test_completed_voice_task_does_not_concatenate_into_next_voice_task(monkeypatch, tmp_path):
    """A new spoken follow-up task arriving < DICTATION_GAP_S after Task 1 finishes must NOT concatenate Task 1."""
    s, log = paced_session(monkeypatch, tmp_path, [
        '{"done":true,"message":"typed in TextEdit"}',
        '{"done":true,"message":"computed 72"}',
    ])

    async def scenario():
        s.model.start()
        s.on_final("In TextEdit, type moonwalk plan beta.")
        await asyncio.wait_for(s.model_task, 10)
        # Only 0.1 s later (< DICTATION_GAP_S = 5 s), user speaks a new follow-up task:
        await asyncio.sleep(0.1)
        s.on_final("Also open Calculator and multiply 8 by 9.")
        await asyncio.wait_for(s.model_task, 10)
        await s.model.close()

    asyncio.run(scenario())
    turns = read_turns(log)
    assert len(turns) == 2
    assert "Instruction: Also open Calculator and multiply 8 by 9.\n" in turns[1]["text"]
    assert "moonwalk plan beta. Also open" not in turns[1]["text"]
    statuses = sent(s, "agent.status")
    assert any(st.get("goal") == "Also open Calculator and multiply 8 by 9." for st in statuses)
    assert not any("moonwalk plan beta. Also" in (st.get("goal") or "") for st in statuses)
