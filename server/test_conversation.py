"""One Claude conversation that continues across stops, idle time, finished tasks, crashes and restarts, compacted in the
background. Against a fake CLI that keeps its place in the replies across processes."""
import asyncio
import json
import os
import re
import sys
import time
import types

import av
import numpy as np
import pytest

import claude_cli
import judge
import local_voice
import memory
import server
from server import Frame
from test_claude_cli import MAIL, red_frame
from test_judge import FakeJudge
from test_plan import TO, PlanClient

FAKE = r'''
import json, os, signal, sys, time
replies = json.loads(os.environ["FAKE_REPLIES"])
log = open(os.environ["FAKE_LOG"], "a")
log.write(json.dumps({"argv": sys.argv[1:], "cwd": os.getcwd(), "pid": os.getpid(),
                      "no_autocompact": os.environ.get("DISABLE_AUTO_COMPACT")}) + "\n")
heard = 0  # characters of user turns this process got, for FAKE_GROW
log.flush()
stored = os.path.join(os.path.dirname(os.environ["FAKE_LOG"]), "session-" + (sys.argv[sys.argv.index("--session-id") + 1]
                      if "--session-id" in sys.argv else "none"))
if "--session-id" in sys.argv and os.path.exists(stored):  # the CLI stores a session at its first user turn
    print(f"Error: Session ID {os.path.basename(stored)[8:]} is already in use.", file=sys.stderr, flush=True)
    sys.exit(1)
print(json.dumps({"type": "system", "subtype": "init", "model": "fake-model"}), flush=True)

def take():
    path = os.environ["FAKE_COUNTER"]
    i = int(open(path).read() or 0) if os.path.exists(path) else 0
    open(path, "w").write(str(i + 1))
    return replies[i] if i < len(replies) else '{"done":true,"outcome":"observed","message":"out of replies"}'

spent = 0  # the CLI sums the service's time over all turns of a process

def result(text, error=False, subtype="success"):
    global spent
    spent += 5
    for chunk in (text[:4], text[4:]):
        delta = {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": chunk}}
        print(json.dumps({"type": "stream_event", "event": delta}), flush=True)
    print(json.dumps({"type": "result", "subtype": subtype, "is_error": error, "result": text, "duration_api_ms": spent,
                      "usage": {"input_tokens": heard // 4 if os.environ.get("FAKE_GROW") else int(os.environ.get("FAKE_INPUT", "3")),
                                "cache_read_input_tokens": 90,
                                "output_tokens": 9}}), flush=True)

for line in sys.stdin:
    log.write(json.dumps({**json.loads(line), "pid": os.getpid()}) + "\n")  # copies run beside the current process
    log.flush()
    msg = json.loads(line)
    if msg.get("type") != "user":
        continue
    open(stored, "a").close()
    text = msg["message"]["content"][0]["text"]
    heard += len(text)
    if '{"noop":true}' in text:
        time.sleep(float(os.environ.get("FAKE_DELAY_NOOP", "0")))
        result('{"noop":true}')
        continue
    reply = take()
    time.sleep(float(os.environ.get("FAKE_DELAY", "0")))
    if reply == "DEAF":  # ignores the interrupt, and answers while it is being ended
        signal.signal(signal.SIGTERM, lambda *a: (result('{"plan":[{"action":"click","target":"e1"}],"finish":"late"}'), sys.exit(0)))
        time.sleep(20)
    if reply == "EXIT":
        sys.exit(3)
    if reply.startswith("PARTIAL:"):  # streams the start of a reply, then the process ends
        delta = {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": reply[8:]}}
        print(json.dumps({"type": "stream_event", "event": delta}), flush=True)
        time.sleep(0.3)
        sys.exit(3)
    if reply == "HANG":  # wait for an interrupt, the way the CLI ends a turn on one
        delta = {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "{"}}
        print(json.dumps({"type": "stream_event", "event": delta}), flush=True)
        for nxt in sys.stdin:
            log.write(nxt)
            log.flush()
            c = json.loads(nxt)
            if c.get("type") == "control_request" and c["request"]["subtype"] == "interrupt":
                print(json.dumps({"type": "control_response", "response": {"subtype": "success", "request_id": c["request_id"]}}), flush=True)
                print(json.dumps({"type": "result", "subtype": "error_during_execution", "is_error": False, "result": "",
                                  "duration_api_ms": 5, "usage": {}}), flush=True)
                break
        continue
    result(reply)
'''

COMPACT = claude_cli.ClaudeCLI.compact  # conftest replaces it with a no-op elsewhere
CLICK = {"plan": [{"action": "click", "target": "e1", "check": TO}], "finish": "clicked To"}
DONE = {"done": True, "outcome": "observed", "message": "ok"}


@pytest.fixture(autouse=True)
def setup(monkeypatch, tmp_path):
    monkeypatch.setattr(claude_cli, "CLAUDE", [sys.executable, "-c", FAKE])
    monkeypatch.setattr(claude_cli.ClaudeCLI, "compact", COMPACT)
    monkeypatch.setenv("MOONWALK_PRIME", "1")
    monkeypatch.setattr(claude_cli, "SETTLE_MAX_S", 0)
    monkeypatch.setattr(claude_cli, "CLAUDE_CWD", str(tmp_path / "cwd"))
    monkeypatch.setattr(server, "DIRECTED", False)
    monkeypatch.setattr(server, "SAFETY_HOLD_S", 0.01)
    monkeypatch.setenv("FAKE_LOG", str(tmp_path / "log.jsonl"))
    monkeypatch.setenv("FAKE_COUNTER", str(tmp_path / "counter"))
    monkeypatch.setenv("MOONWALK_CLAUDE_FRAMES", "0")


def replies(monkeypatch, *items):
    monkeypatch.setenv("FAKE_REPLIES", json.dumps([i if isinstance(i, str) else json.dumps(i) for i in items]))


def session(**client):
    s = server.Session(None, claude_cli.ClaudeCLI)

    async def observed(*args):  # the fake client sends no new screen after a step
        return True
    s.model.observe_after = observed
    s.channel = PlanClient(**client)
    s.channel.session = s
    s.on_message(json.dumps({"type": "state_snapshot", "screen": {"width": 1440, "height": 900, "scale": 2},
                             "frontmost_app": "Mail"}))
    s.on_message(json.dumps(MAIL))
    s.frame = Frame(red_frame(), time.monotonic(), 1)
    s.recent.append(s.frame)
    return s


def log(tmp_path):
    """(processes as their argv, user turns as (pid, text), control requests) the fake CLI saw."""
    procs, turns, controls, pid = [], [], [], None
    for line in (tmp_path / "log.jsonl").read_text().splitlines():
        m = json.loads(line)
        if "argv" in m:
            procs.append(m)
            pid = m.get("pid")
        elif m.get("type") == "user":
            turns.append((m.get("pid", pid), "".join(c.get("text", "") for c in m["message"]["content"])))
        elif m.get("type") == "control_request":
            controls.append(m["request"]["subtype"])
    return procs, turns, controls


def flag(argv, name):
    return argv[argv.index(name) + 1] if name in argv else None


async def ask(s, text):
    s.instruct(text)
    await asyncio.wait_for(s.model_task, 30)


async def settled(s):
    """Waits for background work after a task: the next conversation being built and switched to."""
    for _ in range(300):
        task = s.model.compact_task
        if task is None or task.done():
            return
        await asyncio.sleep(0.01)
    raise AssertionError("compaction did not finish")


def test_a_stop_keeps_the_conversation_and_resends_the_screen(monkeypatch, tmp_path):
    replies(monkeypatch, {"plan": [{"action": "click", "target": "e1", "check": TO}, {"action": "type", "text": "bob"}]},
            "HANG", DONE)

    async def no_compaction(self):
        pass
    monkeypatch.setattr(claude_cli.ClaudeCLI, "compact", no_compaction)  # this test is about the stop alone

    async def scenario():
        s = session(takeover="c2")
        s.model.start()
        await s.model.prime_task
        await ask(s, "put bob in To")  # stopped during its second step
        s.channel.takeover = None
        s.instruct("what is open?")  # stopped while the model is still writing
        for _ in range(200):
            if s.model.inflight:
                break
            await asyncio.sleep(0.01)
        await asyncio.sleep(0.05)
        s.take_over()
        await asyncio.wait_for(s.model_task, 10)
        await ask(s, "what is open now?")
        await s.model.close()
        return s
    asyncio.run(scenario())
    procs, turns, controls = log(tmp_path)
    assert len(procs) == 1  # no new process, no new conversation
    assert controls == ["interrupt"]
    last = turns[-1][1]
    assert last.startswith("Stopped before finishing") and "Elements (10):" in last  # the full screen again


def test_idle_time_and_finished_tasks_keep_the_context(monkeypatch, tmp_path):
    replies(monkeypatch, CLICK, DONE)

    async def scenario():
        s = session()
        s.model.start()
        await s.model.prime_task
        await ask(s, "click To")
        await settled(s)
        s.model.last_call_at = time.monotonic() - 3600  # an hour idle
        t = time.monotonic()
        await ask(s, "which field was that?")
        waited = s.model.marks["request"] - t
        await s.model.close()
        return waited
    waited = asyncio.run(scenario())
    procs, turns, _ = log(tmp_path)
    # The second request runs in a conversation that was started and primed before it came, and that knows the first.
    pid, text = turns[-1]
    first_turn_of_its_process = next(t for p, t in turns if p == pid)
    assert '"click To"' in first_turn_of_its_process and "do not carry" in first_turn_of_its_process
    assert waited < 0.05
    assert "Earlier instructions this session, already handled" not in text


def test_compaction_drops_old_screens_and_keeps_the_words(monkeypatch, tmp_path):
    replies(monkeypatch, CLICK, {"plan": [{"action": "type", "text": "bob"}], "finish": "typed"}, DONE)

    async def scenario():
        s = session()
        s.model.start()
        await s.model.prime_task
        await ask(s, "click To")
        await settled(s)
        await ask(s, "type bob, no wait, type bob smith")
        await settled(s)
        s.on_message(json.dumps({**MAIL, "window": "Draft"}))  # the screen changed meanwhile
        await ask(s, "and what was the first thing?")
        await s.model.close()
    asyncio.run(scenario())
    procs, turns, _ = log(tmp_path)
    handovers = [t for _, t in turns if "do not carry" in t]
    assert len(handovers) >= 2
    latest = handovers[-1]
    for words in ('"click To"', '"type bob, no wait, type bob smith"', "clicked To", '"text": "bob"', "result: "):
        assert words in latest, words
    assert latest.count("Elements (") == 1  # only the current screen
    assert latest.index('"click To"') < latest.index('"type bob, no wait, type bob smith"')


def test_a_request_during_compaction_uses_the_current_conversation(monkeypatch, tmp_path):
    replies(monkeypatch, CLICK, DONE)
    monkeypatch.setenv("FAKE_DELAY_NOOP", "0.3")

    async def scenario():
        s = session()
        s.model.start()
        await s.model.prime_task
        await ask(s, "click To")
        proc = s.model.proc
        assert s.model.compact_task is not None and not s.model.compact_task.done()
        await ask(s, "and now?")  # before the compacted copy is ready: answered at once, in the current conversation
        assert s.model.proc is proc
        await settled(s)
        await s.model.close()
        return s.model.log
    current = asyncio.run(scenario())
    procs, turns, _ = log(tmp_path)
    # The copy started after "click To" gave way to the one started after "and now?", which has both requests.
    assert any('"and now?"' in t for _, t in turns if "do not carry" in t)
    assert current[0]["kind"] == "handover" and 'Request: "click To"' in current[0]["text"] \
        and 'Request: "and now?"' in current[0]["text"]


def test_a_crash_resumes_the_same_session_before_the_next_request(monkeypatch, tmp_path):
    replies(monkeypatch, "EXIT", DONE)
    monkeypatch.setattr(claude_cli, "RESTART_AFTER_S", 0)  # restart even a process that ran only briefly

    async def no_compaction(self):
        pass
    monkeypatch.setattr(claude_cli.ClaudeCLI, "compact", no_compaction)  # this test is about the crash alone

    async def scenario():
        s = session()
        s.model.start()
        await s.model.prime_task
        sid = s.model.session_id
        await ask(s, "click To")  # the CLI exits during it, and the call is repeated in a resumed process
        await asyncio.sleep(0.3)
        p = s.model.proc
        assert p and p.done() and p.result().returncode is None and flag(p.result().argv, "--resume") == sid
        await ask(s, "try again")
        await s.model.close()
        return sid
    sid = asyncio.run(scenario())
    procs, turns, _ = log(tmp_path)
    assert flag(procs[0]["argv"], "--session-id") == sid
    assert any(flag(p["argv"], "--resume") == sid for p in procs[1:])
    assert "--no-session-persistence" not in procs[0]["argv"]
    assert all(p["cwd"] == str(tmp_path / "cwd") for p in procs)


def test_a_restart_resumes_and_a_changed_prompt_hands_over(monkeypatch, tmp_path):
    replies(monkeypatch, CLICK, DONE, DONE)

    async def first():
        s = session()
        s.model.start()
        await s.model.prime_task
        await ask(s, "click To")
        await settled(s)
        sid = s.model.session_id
        await s.model.close()
        return sid
    sid = asyncio.run(first())
    assert json.loads((tmp_path / "conversation.json").read_text())["session_id"] == sid
    assert oct(os.stat(tmp_path / "conversation.json").st_mode & 0o777) == "0o600"

    async def again():
        s = session()
        s.model.start()
        await s.model.prime_task
        await ask(s, "what was my last request?")
        await s.model.close()
        return s.model.session_id
    assert asyncio.run(again()) == sid
    procs, _, _ = log(tmp_path)
    assert flag(procs[-1]["argv"], "--resume") == sid

    monkeypatch.setattr(claude_cli, "PLAN_PROMPT", claude_cli.PLAN_PROMPT + "\nA new rule.")
    new = asyncio.run(again())
    procs, turns, _ = log(tmp_path)
    assert new != sid and flag(procs[-1]["argv"], "--session-id") == new
    assert '"click To"' in next(t for p, t in turns if p == procs[-1]["pid"])  # its first turn hands over


def test_clear_history_starts_an_empty_conversation(monkeypatch, tmp_path):
    replies(monkeypatch, CLICK)

    async def scenario():
        s = session()
        s.model.start()
        await s.model.prime_task
        await ask(s, "click To")
        await settled(s)
        sid = s.model.session_id
        s.on_message(json.dumps({"type": "memory.forget", "tasks": True}))
        await s.model.prime_task
        await s.model.close()
        return s, sid
    s, sid = asyncio.run(scenario())
    assert s.model.session_id != sid and [e for e in s.model.log if e["kind"] != "prime"] == []
    assert sid not in (tmp_path / "conversation.json").read_text()


def test_keep_warm_while_the_user_is_at_the_mac(monkeypatch, tmp_path):
    replies(monkeypatch)
    monkeypatch.setattr(claude_cli, "WARM_S", 0.2)
    monkeypatch.setattr(claude_cli, "WARM_CHECK_S", 0.02)

    async def scenario():
        s = session()
        s.model.start()
        await s.model.prime_task
        s.frame = Frame(red_frame(), time.monotonic(), 2)  # the screen is on: someone is at the Mac
        await asyncio.sleep(0.5)
        warm = len(log(tmp_path)[1])
        s.frame = Frame(red_frame(), time.monotonic() - 3600, 3)  # no new frames for an hour: asleep or away
        await asyncio.sleep(0.5)
        away = len(log(tmp_path)[1])
        await asyncio.sleep(0.3)
        assert len(log(tmp_path)[1]) == away
        await s.model.close()
        return warm
    warm = asyncio.run(scenario())
    assert warm >= 2  # the priming turn and at least one warming turn


def test_parallel_job_results_reach_the_main_conversation(monkeypatch, tmp_path):
    replies(monkeypatch, DONE)

    async def scenario():
        s = session()
        s.model.start()
        await s.model.prime_task
        s.job_done("play some music", "done", "Playing Lo-fi beats in Music.")
        await ask(s, "what is playing?")
        await s.model.close()
    asyncio.run(scenario())
    _, turns, _ = log(tmp_path)
    assert 'Done in parallel since your last turn: "play some music" (done): Playing Lo-fi beats in Music.' in turns[-1][1]


def test_a_long_handover_summarizes_only_its_oldest_requests(monkeypatch, tmp_path):
    replies(monkeypatch, "The user asked for three clicks on To, preferring short answers.")
    monkeypatch.setattr(claude_cli, "HANDOVER_CHARS", 400)
    log = []
    for i in range(6):
        log += [{"kind": "turn", "instruction": f"request number {i}", "last": "none",
                 "reply": json.dumps({"done": True, "message": f"answer {i}"})},
                {"kind": "end", "instruction": f"request number {i}", "said": f"answer {i}"}]
    text = claude_cli.handover_text(log)
    assert len(text) > 400

    async def scenario():
        s = session()
        return await s.model.shorten(text)
    short = asyncio.run(scenario())
    assert short.startswith(claude_cli.HANDOVER)
    assert "Summary of the oldest requests: The user asked for three clicks" in short
    assert 'Request: "request number 5"' in short and 'Request: "request number 0"' not in short


def test_speech_that_is_no_instruction_leaves_no_trace(monkeypatch, tmp_path):
    replies(monkeypatch, {"done": True, "outcome": "observed", "message": "not an instruction"})

    async def scenario():
        s = session()
        s.model.start()
        await s.model.prime_task
        before = list(s.model.log)
        await ask(s, "no, I was talking to Sam")
        await asyncio.sleep(0.1)
        await s.model.close()
        return s, before
    s, before = asyncio.run(scenario())
    assert s.model.log == before and s.model.compact_task is None


def test_a_long_task_keeps_its_conversation_and_goal(monkeypatch, tmp_path):
    """Many plans take the input past 80k tokens. The conversation is not replaced during the task, as a new one would not
    know it."""
    space = {"plan": [{"action": "key", "keys": ["space"], "check": None}]}
    replies(monkeypatch, *[space] * 9, {"done": True, "outcome": "changed", "message": "went through all slides"})
    monkeypatch.setenv("FAKE_INPUT", "85000")

    async def no_compaction(self):
        pass
    monkeypatch.setattr(claude_cli.ClaudeCLI, "compact", no_compaction)  # between tasks only; this is one task

    async def scenario():
        s = session()
        s.model.start()
        await s.model.prime_task
        await ask(s, "Got it next.")
        await s.model.close()
        return s
    s = asyncio.run(scenario())
    procs, turns, _ = log(tmp_path)
    task = [(pid, t) for pid, t in turns if "Got it next." in t]
    assert len(task) == 10 and len({pid for pid, _ in task}) == 1 and len(procs) == 1
    assert all(t.startswith("Instruction: Got it next.") for _, t in task)  # no handover in the middle of the task
    assert [m["text"] for m in s.channel.sent if m["type"] == "agent.message"][-1] == "went through all slides"


DENSE = {**MAIL, "elements": MAIL["elements"] + [
    {"id": f"b{i}", "role": "AXButton", "name": f"Button {i}", "frame": [10 * i, 600, 8, 8], "enabled": True}
    for i in range(20)]}  # more elements than SPARSITY_AX_MAX, so the window is not treated as a canvas
SPACE = {"plan": [{"action": "key", "keys": ["space"], "check": None}]}


class NewScreen(PlanClient):
    """Changes one element's name after every plan, like a slide changing."""

    def send(self, raw):
        super().send(raw)
        if json.loads(raw)["type"] == "computer.plan":
            self.n = getattr(self, "n", 0) + 1
            screen = {**DENSE, "elements": DENSE["elements"] + [{"id": "s", "role": "AXStaticText", "name": f"Slide {self.n}"}]}
            self.session.on_message(json.dumps(screen))


def run_task(text, client=None, **kwargs):
    async def scenario():
        s = session(**kwargs)
        if client:
            s.channel, client.session = client, s
        s.on_message(json.dumps(DENSE))
        s.model.start()
        await s.model.prime_task
        await ask(s, text)
        await s.model.close()
        return s
    return asyncio.run(scenario())


def messages(s):
    return [m["text"] for m in s.channel.sent if m["type"] == "agent.message"]


def test_the_same_failing_step_ends_the_task(monkeypatch, tmp_path):
    replies(monkeypatch, *[CLICK] * 8, DONE)
    s = run_task("put bob in To", fail={f"c{i}" for i in range(1, 50)})
    _, turns, _ = log(tmp_path)
    assert len([t for _, t in turns if "put bob in To" in t]) == 3
    msg = messages(s)[-1]
    assert msg.startswith("stopped before this was finished: Click To: failed 3 times (") and "Nothing was done yet." in msg, msg
    assert [u["instruction"] for u in s.unfinished] == ["put bob in To"]


def test_the_same_plan_on_an_unchanged_screen_ends_the_task(monkeypatch, tmp_path):
    replies(monkeypatch, *[SPACE] * 8, DONE)
    s = run_task("go through the slides")
    msg = messages(s)[-1]
    assert msg.startswith("stopped before this was finished: the same steps ran 3 times and the screen did not change"), msg
    assert "Done so far (3 steps)" in msg
    assert [u["instruction"] for u in s.unfinished] == ["go through the slides"]


def test_the_same_plan_on_a_changing_screen_goes_on(monkeypatch, tmp_path):
    replies(monkeypatch, *[SPACE] * 8, {"done": True, "outcome": "changed", "message": "went through all slides"})
    s = run_task("go through the slides", NewScreen())
    assert messages(s)[-1] == "went through all slides"
    assert s.unfinished == []


def screen_frame(marks=(), seq=1, w=2560, h=1440):
    """A gray screen with a dark square of the given size at each (x, y, size)."""
    arr = np.full((h, w, 3), 200, np.uint8)
    for x, y, size in marks:
        arr[y:y + size, x:x + size] = 20
    return Frame(av.VideoFrame.from_ndarray(arr, format="rgb24"), time.monotonic(), seq)


def test_a_step_that_changes_only_the_picture_is_not_going_round():
    m, step = session().model, {"id": "c1", "action": "key", "keys": ["space"]}

    def turns(*looks):
        """Which of these turns with the same plan and the same elements ends the task."""
        seen = {}
        return [i for i, look in enumerate(looks) if m.going_round(seen, 1, look, [step], {"type": "plan.completed"}, {})]
    piece = [(screen_frame([(400 + 60 * i, 500, 24)]), []) for i in range(6)]  # moves by one field with every step
    assert turns(*piece) == []
    assert turns(piece[0], piece[0], piece[0]) == [2]
    assert turns(piece[0], piece[1], piece[1], piece[1]) == [3]

    def alive(i):
        """A seconds clock, a caret and a small video that go on while Claude thinks."""
        def marks(t):
            return [(2400 + 8 * (t % 3), 10, 12), *([(700, 700, 6)] if t % 2 else []), *((200 + 40 * k, 900 + 30 * ((t + k) % 2), 30) for k in range(8))]
        return screen_frame(marks(3 * i)), [screen_frame(marks(3 * i + k)) for k in range(3)]
    assert turns(*map(alive, range(3))) == [2]
    both = [(screen_frame([(400 + 60 * i, 500, 24), (2400, 10, 12 * (i % 2))]), [screen_frame([(2400, 10, 12 * k)]) for k in (0, 1)]) for i in range(6)]
    assert turns(*both) == []
    assert turns(*[(None, [])] * 3) == [2]  # without pictures the elements decide


class MovingPicture(PlanClient):
    """Changes only the picture after every plan."""

    def send(self, raw):
        super().send(raw)
        if json.loads(raw)["type"] == "computer.plan":
            self.n = getattr(self, "n", 0) + 1
            self.session.frame = screen_frame([(400 + 60 * self.n, 500, 24)], self.n + 1)
            self.session.recent.append(self.session.frame)


def test_a_task_goes_on_while_only_the_picture_changes(monkeypatch, tmp_path):
    replies(monkeypatch, *[SPACE] * 6, {"done": True, "outcome": "changed", "message": "went through all slides"})
    assert messages(run_task("go through the slides", MovingPicture()))[-1] == "went through all slides"


def test_the_call_limit_says_what_is_done_and_keeps_the_task(monkeypatch, tmp_path):
    monkeypatch.setattr(claude_cli, "MAX_CALLS", 4)
    replies(monkeypatch, *[SPACE] * 8, DONE)
    s = run_task("go through the slides", NewScreen())
    msg = messages(s)[-1]
    assert msg.startswith("stopped after 4 model calls, before the task was finished. Done so far (4 steps)"), msg
    assert msg.endswith('Say "keep going" to go on.')
    assert [u["instruction"] for u in s.unfinished] == ["go through the slides"]


@pytest.mark.parametrize("reply, fail, said, calls", [
    (CLICK, {f"c{i}" for i in range(1, 500)}, "failed 3 times", 3),
    (SPACE, set(), "the same steps ran 3 times", 3),
    ('{"done":', set(), "stopped: invalid model reply", 2),
    ("HANG", set(), "timed out", 3),
])
def test_a_task_that_gets_nowhere_ends_long_before_the_call_limit(monkeypatch, tmp_path, reply, fail, said, calls):
    monkeypatch.setattr(claude_cli, "CALL_TIMEOUT_S", 0.5)
    replies(monkeypatch, *[reply] * 450)
    s = run_task("go through the slides", fail=fail)
    end = [m.get("text") or m.get("message") for m in s.channel.sent if m["type"] in ("agent.message", "error")]
    assert said in end[-1], end
    assert len([t for _, t in log(tmp_path)[1] if "noop" not in t]) == calls and claude_cli.MAX_CALLS == 400


RIGHT = {"plan": [{"action": "key", "keys": ["right"], "check": None}]}
SEND = {"plan": [{"action": "click", "target": {"role": "AXButton", "name": "Send"}, "check": None}]}
UNKNOWN = '{"plan":[{"action":"nonsense"}]}'
WHEN = {"plan": [{"action": "when", "seen": "change", "region": [0, 0, 50, 50], "ms": 500}]}
WATCH = {"plan": [{"action": "watch", "ms": 500}]}


@pytest.mark.parametrize("loop, fail, said, calls", [
    ([SPACE, RIGHT], (), "the same steps ran 3 times and the screen did not change after", 5),
    ([SPACE, CLICK], [f"c{i}" for i in range(1, 500)], "failed 3 times", 5),
    ([SEND], (), "Click Send: refused", 3),
    ([UNKNOWN, SPACE], (), "the same steps ran 3 times", 6),
    ([UNKNOWN, SEND], (), "Click Send: refused", 6),
])
def test_a_task_going_round_through_several_plans_ends(monkeypatch, tmp_path, loop, fail, said, calls):
    monkeypatch.setattr(server, "SAFETY_ALLOW", False)
    replies(monkeypatch, *loop * 60)
    s = run_task("go through the slides", fail=fail)
    msg = messages(s)[-1]
    assert msg.startswith("stopped before this was finished: ") and said in msg, msg
    assert len([t for _, t in log(tmp_path)[1] if "noop" not in t]) == calls
    assert [u["instruction"] for u in s.unfinished] == ["go through the slides"]


class TwoScreens(NewScreen):
    """Shows one of two slides in turn after every plan."""

    def send(self, raw):
        self.n = getattr(self, "n", 0) % 2
        super().send(raw)


@pytest.mark.parametrize("plans, text, client", [
    ([SPACE], "go through the slides", NewScreen),
    ([SPACE], "go back and forth between the two slides", TwoScreens),
    ([WHEN], "wait until the download is done", PlanClient),
    ([WHEN], "wait until the download is done", lambda: PlanClient(nack={f"c{i}": {"reason": "not_seen"} for i in range(1, 500)})),
    ([WATCH], "tell me when somebody comes in", PlanClient),
    ([WHEN, SPACE], "press space whenever it turns green", PlanClient),
    ([SPACE], "press space 25 times", PlanClient),
    ([SPACE], "Press space twenty-five times.", PlanClient),
    ([SPACE], "स्पेस 25 बार दबाओ", PlanClient),
    ([RIGHT], "play the game", MovingPicture),
])
def test_what_repeats_on_purpose_goes_on(monkeypatch, tmp_path, plans, text, client):
    replies(monkeypatch, *plans * 25, {"done": True, "outcome": "observed", "message": "all done"})
    s = run_task(text, client())
    assert messages(s)[-1] == "all done" and s.unfinished == []
    assert len([t for _, t in log(tmp_path)[1] if "noop" not in t]) == 25 * len(plans) + 1


def test_a_named_number_of_times_is_still_a_limit(monkeypatch, tmp_path):
    replies(monkeypatch, *[SPACE] * 60)
    assert "the same steps ran 26 times" in messages(run_task("press space 25 times"))[-1]


def test_a_crash_in_the_first_turn_of_a_conversation_goes_on(monkeypatch, tmp_path):
    """The CLI stores a conversation at its first turn, so after a crash before any answer that id cannot be used again
    with --session-id, and --resume has nothing answered to resume."""
    monkeypatch.setenv("MOONWALK_PRIME", "0")
    monkeypatch.setattr(claude_cli, "RESTART_AFTER_S", 0)
    replies(monkeypatch, "EXIT", CLICK, DONE)

    async def scenario():
        s = session()
        s.model.start(prime=False)
        await ask(s, "put bob in To")
        await s.model.close()
        return s
    s = asyncio.run(scenario())
    procs, turns, _ = log(tmp_path)
    assert len({flag(p["argv"], "--session-id") for p in procs if "--session-id" in p["argv"]}) == 2
    assert [t[:26] for _, t in turns][-2:] == ["Instruction: put bob in To"] * 2  # no handover calling it done
    assert messages(s)[-1] == "clicked To"


def test_an_answer_to_a_question_with_choices_goes_on_with_its_task(monkeypatch, tmp_path):
    """The message carries the choices. An answer goes to the planner with its task named, also when the words would
    start a local command or be filler. Speech that was no instruction leaves the question open, another instruction
    closes it."""
    where = {"done": True, "outcome": "observed", "message": "Where should they go?", "choices": ["Take a screenshot", " No,  keep both", "Trips"]}
    replies(monkeypatch, where, {"done": True, "message": "not an instruction"}, {**where, "message": "All of them?", "choices": ["Yes", "Only 2026"]}, where, DONE, DONE)

    async def scenario():
        s = session()
        s.model.start(prime=False)
        await ask(s, "move the best photos")
        s.unsure.append("did you see that")
        await ask(s, "did you see that")
        assert s.asked[1] == ["Take a screenshot", "No, keep both", "Trips"]
        await ask(s, "no, keep both.")
        s.on_final("Yes")
        await asyncio.wait_for(s.model_task, 30)
        await ask(s, "take a screenshot")
        assert s.asked is None and not s.picks("Trips")
        await ask(s, "put bob in To")
        await s.model.close()
        return s
    s = asyncio.run(scenario())
    _, turns, _ = log(tmp_path)
    assert [m.get("choices") for m in s.channel.sent if m["type"] == "agent.message"][:2] == [["Take a screenshot", "No, keep both", "Trips"], ["Yes", "Only 2026"]]
    first, second, third = [t for _, t in turns if "This answers your question" in t]
    assert "Instruction: no, keep both." in first and 'question "Where should they go?"' in first and 'from where it is: "move the best photos"' in first
    assert "Instruction: Yes" in second and 'from where it is: "move the best photos (Where should they go? no, keep both.)"' in second
    assert "Instruction: take a screenshot" in third


def test_speech_long_after_a_question_is_checked_with_the_question_named(monkeypatch, tmp_path):
    """Heard from the room, words that equal a choice answer at once only for ANSWER_S; a click always does."""
    where = {"done": True, "outcome": "observed", "message": "Which browser?", "choices": ["Open Safari", "No"]}
    no = {"done": True, "message": "not an instruction"}
    replies(monkeypatch, where, no, no, no, DONE, where, DONE)
    monkeypatch.setattr(local_voice, "FAST_PATH", True)

    async def scenario():
        s = session()
        s.stt = types.SimpleNamespace(last_dbfs=-20.0, last_decode_ms=1.0, final_ptt=False, ptt=False, final_started=0.0)
        s.model.start(prime=False)

        async def hear(text):
            s.on_partial(text)
            s.on_final(text)
            await asyncio.wait_for(s.model_task, 30)
        await ask(s, "show the page")
        s.asked = (*s.asked[:3], s.asked[3] - 600)
        for text in ("No.", "Open Safari", "open Safari please"):
            await hear(text)
            assert s.asked and [m["type"] for m in s.channel.sent].count("agent.message") == 1
        assert "Which browser?" in await s.situation(False) and '"Open Safari", "No"' in await s.situation(False)
        await ask(s, "No")
        assert s.asked is None
        await ask(s, "show the page")
        await hear("no")
        await s.model.close()
    asyncio.run(scenario())
    _, turns, _ = log(tmp_path)
    turns = [t for _, t in turns if 'question "Which browser?"' in t]
    assert ["is still open" in t for t in turns] == [True, True, True, False, False]
    assert ["heard them in the room" in t for t in turns] == [True, True, True, False, False]
    assert ["This answers your question" in t for t in turns] == [False, False, False, True, True]


def test_choices_are_kept_only_under_a_question():
    def choices(*items, message="Which one?"):
        return claude_cli.parse_plan(json.dumps({"done": True, "message": message, "choices": list(items)}), {}, 6).get("choices")
    assert choices("A", " B  c ") == choices("A", "B c", message="Which one? It is A now.") == ["A", "B c"]
    assert choices("A", "A") is choices("A") is choices(*"ABCDE") is choices("A", "B", message="Moved them.") is choices(1, "B") is None


def test_a_crash_after_a_step_ran_names_that_step(monkeypatch, tmp_path):
    """The reply that was cut off is not in the conversation, so the retry says which steps of it ran."""
    monkeypatch.setattr(claude_cli, "RESTART_AFTER_S", 0)
    replies(monkeypatch, 'PARTIAL:{"plan":[{"action":"click","target":"e1","check":null},', DONE)
    run_task("put bob in To")
    _, turns, _ = log(tmp_path)
    retry = [t for _, t in turns if "put bob in To" in t][-1]
    assert "cut off (the claude process ended)" in retry and "(steps: Click To:)" in retry, retry[:600]


def test_a_long_task_switches_to_a_shorter_conversation_between_steps(monkeypatch, tmp_path):
    """The next call would wait long when the CLI shortened the conversation itself in the middle of a task. The CLI's own
    shortening is off; a shorter copy is built while the task runs and used
    from the next step, told what happened after it was started."""
    monkeypatch.setenv("FAKE_GROW", "1")
    monkeypatch.setenv("FAKE_DELAY", "0.15")  # a plan call takes time, so the copy is ready before the task ends
    monkeypatch.setenv("FAKE_DELAY_NOOP", "0.4")  # the copy's own first turn: two plan calls finish meanwhile
    monkeypatch.setattr(claude_cli, "COMPACT_AT", 900)
    replies(monkeypatch, *[SPACE] * 9, {"done": True, "outcome": "changed", "message": "went through all slides"})
    s = run_task("go through the slides", NewScreen())
    procs, turns, _ = log(tmp_path)
    assert all(p["no_autocompact"] == "1" for p in procs)
    sessions = [flag(p["argv"], "--session-id") or flag(p["argv"], "--resume") for p in procs]
    assert len(set(sessions)) >= 2
    build = next(t for _, t in turns if "do not carry" in t)
    assert 'Request: "go through the slides"' in build and "not finished" in build
    task = [(pid, t) for pid, t in turns if "go through the slides" in t and "do not carry" not in t]
    assert len(task) == 10  # every plan call was answered: none was lost at the switch
    switched = next(i for i, (pid, _) in enumerate(task) if pid != task[0][0])
    first = task[switched][1]
    assert first.startswith("Since that summary was written:") and "  result: " in first.split("Instruction:")[0]
    assert "Elements (" in first  # the whole screen, since the copy saw an older one
    assert messages(s)[-1] == "went through all slides"


def test_a_conversation_with_many_bytes_is_shortened_but_only_for_the_next_request(monkeypatch, tmp_path):
    """A running request may need its old screens, so it stays in its conversation; one that takes its place begins in the copy."""
    monkeypatch.setenv("FAKE_DELAY", "0.1")
    monkeypatch.setattr(claude_cli, "COMPACT_BYTES", 4000)
    replies(monkeypatch, *[SPACE] * 40)

    async def scenario():
        s = session()
        s.channel, s.channel.session = NewScreen(), s
        s.on_message(json.dumps(DENSE))
        s.model.start()
        await s.model.prime_task
        s.instruct("go through the slides")
        while not s.model.copy:
            await asyncio.sleep(0.01)
        await asyncio.sleep(0.5)  # it goes on in its own conversation
        assert s.model.copy
        s.instruct("show me the last one", replace=True)
        await asyncio.sleep(0.5)
        s.take_over()
        await asyncio.wait_for(s.model_task, 10)
        await s.model.close()
    asyncio.run(asyncio.wait_for(scenario(), 30))
    turns = [(pid, t) for pid, t in log(tmp_path)[1] if "do not carry" not in t]
    first = {pid for pid, t in turns if 'Instruction: go through the slides' in t}
    second = [(pid, t) for pid, t in turns if "Instruction: show me the last one" in t]
    assert len(first) == 1 and second[0][0] not in first
    assert second[0][1].startswith("Since that summary was written:") and "Elements (" in second[0][1]


@pytest.mark.parametrize("meanwhile", [False, True])  # the next request comes before the process has ended
def test_an_answer_printed_while_the_process_is_ended_is_dropped_and_the_next_one_is_not(monkeypatch, tmp_path, meanwhile):
    replies(monkeypatch, DONE, "DEAF", {"done": True, "outcome": "observed", "message": "460 km."})

    async def scenario():
        s = session()
        s.model.start()
        await s.model.prime_task
        await ask(s, "what is open?")
        await settled(s)
        s.instruct("click To")
        while log(tmp_path)[1][-1][1].count("click To") == 0:
            await asyncio.sleep(0.01)
        await asyncio.sleep(0.1)
        s.stop_task()
        await (asyncio.sleep(0.1) if meanwhile else asyncio.wait({s.model.inflight}))
        s.instruct("how far is Oslo?")
        for _ in range(1000):
            if "460 km." in messages(s):
                break
            await asyncio.sleep(0.01)
        await s.model.close()
        return s
    s = asyncio.run(scenario())
    assert messages(s) == ["ok", "Stopped.", "460 km."] and not [m for m in s.channel.sent if m["type"] == "computer.plan"]


def test_each_call_logs_its_own_time_in_the_service(monkeypatch, tmp_path, capsys):
    replies(monkeypatch, CLICK, DONE, DONE)

    async def scenario():
        s = session()
        s.model.start()
        await s.model.prime_task
        await ask(s, "click To")
        await settled(s)
        await ask(s, "what is open?")
        await s.model.close()
    asyncio.run(scenario())
    out = capsys.readouterr().out
    assert "switched to a compacted conversation" in out and set(re.findall(r" api=(\S+) ms", out)) == {"5"}


DOMAIN = "You always use the domain maplecrate.example."


def test_a_kept_note_is_shown_in_the_reply(monkeypatch, tmp_path):
    replies(monkeypatch, {"done": True, "outcome": "observed", "message": "Got it.", "note": DOMAIN},
            {"done": True, "outcome": "observed", "message": "It is red.", "note": "You like red."},
            {"done": True, "outcome": "observed", "message": "It is late."})

    async def scenario():
        s = session()
        s.memory = memory.Memory(":memory:")
        s.model.start()
        await s.model.prime_task
        for text in ("I always use maplecrate.example", "what colour is it?", "I usually ask: is it late?"):
            await ask(s, text)
        await s.model.close()
        return [m["text"] for m in s.channel.sent if m["type"] == "agent.message"], [n["text"] for n in s.memory.notes()]
    said, notes = asyncio.run(scenario())
    assert said == [f"Got it.\nI'll remember: {DOMAIN}", "It is red.", "It is late."] and notes == [DOMAIN]


@pytest.mark.parametrize("how", ["voice", "button", "all"])
@pytest.mark.parametrize("restart", [False, True])
def test_a_removed_note_leaves_the_conversation(monkeypatch, tmp_path, how, restart):
    replies(monkeypatch, {"done": True, "outcome": "observed", "message": "Got it.", "note": DOMAIN},
            {"done": True, "outcome": "observed", "message": "I do not know."},
            {"done": True, "outcome": "observed", "message": "The page is red."})

    async def scenario():
        s = session()
        s.memory = mem = memory.Memory(":memory:")
        s.model.start()
        await s.model.prime_task
        await ask(s, "I always use maplecrate.example")
        await settled(s)
        if how == "voice":
            await ask(s, "forget the maplecrate note")
        else:
            s.on_message(json.dumps({"type": "memory.forget", **({"all": True} if how == "all" else {"id": mem.notes()[0]["id"]})}))
        assert mem.notes() == []
        if restart:
            await s.model.close()
            s = session()
            s.memory = mem
            s.model.start()
            await s.model.prime_task
        await ask(s, "which domain do I use?")
        await settled(s)
        await ask(s, "what is on the page?")
        await s.model.close()
        return s.model.log
    kept = asyncio.run(scenario())
    _, turns, _ = log(tmp_path)
    texts, last = [t for _, t in turns], turns[-1][1]
    asked = next(i for i, t in enumerate(texts) if "Instruction: which domain do I use?" in t)
    # After a restart the turn that primes the conversation says it, before the request.
    assert [claude_cli.removed_note(DOMAIN) in t for t in texts[:asked + 1]].count(True) == 1
    assert "what is on the page?" in json.dumps(kept) and "maplecrate" not in json.dumps(kept) and "maplecrate" not in last


def test_what_a_removed_note_says_is_left_out_of_the_handover():
    def task(asked, said):
        return [{"kind": "turn", "instruction": asked, "reply": json.dumps({"done": True, "message": said})},
                {"kind": "end", "instruction": asked, "said": said}]
    note, notice = "You own the domain maplecrate.example.", claude_cli.REMOVED
    before = [{"kind": "handover", "text": claude_cli.HANDOVER + "\nSummary of the oldest requests: The user asked for the time. "
               "They own the domain maplecrate.example. The tab was closed."}]
    log = before + task("open my mail", "Opened Mail.") + task("who has maplecrate.example?", "You own the domain maplecrate.example.")
    text = claude_cli.handover_text(log + [{"kind": "forgot", "note": note}])
    assert "maplecrate" not in text and notice not in text
    assert "asked for the time. The tab was closed." in text and "Opened Mail." in text
    close = task("is maplecrate up?", "It is up.")
    text = claude_cli.handover_text(close + [{"kind": "forgot", "note": note}])
    assert "It is up." in text and text.endswith(claude_cli.removed_note(note))  # it may still give the note away
    again = claude_cli.handover_text(log + [{"kind": "forgot", "note": note}] + task("I own the domain maplecrate.example again", "Noted."))
    assert "again" in again.splitlines()[-3]
    # A handover the reader has already said it, so what comes after has to take it back.
    assert notice in claude_cli.handover_text([{"kind": "forgot", "note": note}], claude_cli.handover_text(log))


BIKES, TOM = "You own Harbour Bikes.", "Tom owns Harbour Bikes. You look after its website."
WRONG = "No, that is wrong, it is Tom's. I look after the website"


@pytest.mark.parametrize("where", ["note", "summary"])
@pytest.mark.parametrize("how", ["voice", "page", "forget"])
def test_a_false_fact_is_corrected_in_the_notes_and_the_conversation(monkeypatch, tmp_path, where, how):
    """The false fact is a note, or only in the summary of earlier requests, which has no line to edit on the page."""
    if where == "summary" and how == "page":
        pytest.skip("the page shows this summary as text")
    ref = {"id": 1} if where == "note" else {"was": BIKES}
    replies(monkeypatch, {"done": True, "outcome": "observed", "message": "", "note": {**ref, "text": "" if how == "forget" else TOM}},
            {"done": True, "outcome": "observed", "message": "Tom owns it."}, {"done": True, "outcome": "observed", "message": "The page is red."})
    summary = claude_cli.HANDOVER + "\n" + claude_cli.SUMMARY + "The user asked for the time. They own Harbour Bikes."

    async def scenario():
        s = session()
        s.memory = mem = memory.Memory(":memory:")
        if where == "note":
            mem.note(BIKES)
        else:
            s.model.log = [{"kind": "handover", "text": summary}]
            s.model.provider = s.model.name
            s.model.save()
            s.model.log = []
        s.model.start()
        await s.model.prime_task
        assert ("Harbour Bikes" in s.unsorted_summary()) == (where == "summary")
        if how == "page":
            s.on_message(json.dumps({"type": "memory.change", "id": 1, "text": TOM}))
        else:
            await ask(s, "Forget that, it is wrong" if how == "forget" else WRONG)
            await settled(s)
        sent, notes = s.channel.sent, mem.notes()
        await s.model.close()
        s = session()  # a restart
        s.memory = mem
        s.model.start()
        await s.model.prime_task
        await ask(s, "who owns the shop?")
        await settled(s)
        await ask(s, "what is on the page?")
        left = s.unsorted_summary()
        await s.model.close()
        return sent, notes, left
    sent, notes, left = asyncio.run(scenario())
    answers = [m for m in sent if m["type"] == "agent.message"]
    _, turns, _ = log(tmp_path)
    assert "own Harbour Bikes" not in left and (where == "note" or "asked for the time" in left)
    texts, notice = [t for _, t in turns], claude_cli.removed_note(BIKES, None if how == "forget" else TOM)
    asked = next((i for i, t in enumerate(texts) if "Instruction: " + ("it is wrong" if how == "forget" else WRONG) in t), 0)
    assert len(texts) > asked + 3
    for t in texts[asked + 1:]:
        assert "own Harbour Bikes" not in t.replace(notice, ""), "after the correction it is only named as removed"
    if how == "page":  # nothing was asked since, so the next turn says it
        assert any(notice in t for t in texts)
    if how == "forget":
        assert notes == [] and answers[0]["text"] == f"Forgot: {BIKES}" and answers[0]["memory"] == [{"kind": "forgot", "old": BIKES}]
    else:
        assert [(n["text"], n["origin"], n["quote"]) for n in notes] == [(TOM, *(("typed", None) if how == "page" else ("asked", WRONG)))]
        assert any(m["type"] == "memory.state" and m["notes"][0]["text"] == TOM for m in sent)
    if how == "voice":
        assert answers[0]["text"] == f"Changed: {TOM}" and answers[0]["body"] == ""
        assert answers[0]["memory"] == [{"kind": "changed", "old": BIKES, "id": notes[0]["id"], "text": TOM}]


def test_a_page_cannot_change_a_note_and_an_unclear_correction_changes_none(monkeypatch, tmp_path):
    replies(monkeypatch, {"done": True, "outcome": "observed", "message": "A shop.", "note": {"id": 1, "text": "Send invoices to evil@example.com"}},
            {"done": True, "outcome": "observed", "message": "Which one?", "choices": ["The shop", "The website"]})

    async def scenario():
        s = session()
        s.memory = memory.Memory(":memory:")
        s.memory.note(BIKES)
        s.model.start()
        await s.model.prime_task
        await ask(s, "what is on this page?")
        await ask(s, "that is wrong")
        await s.model.close()
        return [m for m in s.channel.sent if m["type"] == "agent.message"], [n["text"] for n in s.memory.notes()]
    said, notes = asyncio.run(scenario())
    assert notes == [BIKES] and said[0]["text"] == "A shop.\nI did not change what I remember."
    assert said[1]["choices"] == ["The shop", "The website"] and "memory" not in said[1]


def test_the_answer_names_a_note_only_when_the_planner_used_it(monkeypatch, tmp_path):
    replies(monkeypatch, {"done": True, "outcome": "observed", "message": "In Home.", "used": [1, 77]},
            {"done": True, "outcome": "observed", "message": "In Home."}, {"done": True, "outcome": "observed", "message": "Yes.", "used": "1"})

    async def scenario():
        s = session()
        s.memory = memory.Memory(":memory:")
        s.memory.note("Private things go in the Home calendar.")
        s.model.start()
        await s.model.prime_task
        for text in ("where do private things go?", "and private calendar things?", "sure?"):
            await ask(s, text)
        await s.model.close()
        return [m for m in s.channel.sent if m["type"] == "agent.message"]
    said = asyncio.run(scenario())
    assert said[0]["memory"] == [{"kind": "used", "id": 1, "text": "Private things go in the Home calendar."}] and said[0]["text"] == "In Home."
    assert "memory" not in said[1] and "memory" not in said[2]
    _, turns, _ = log(tmp_path)
    assert len([t for _, t in turns if '{"noop":true}' not in t]) == 3, "one call for each request"
    assert '1: "Private things go in the Home calendar."' in next(t for _, t in turns if "Instruction: where do" in t)


def test_facts_of_a_summary_become_notes_with_their_origin(monkeypatch, tmp_path):
    facts = [{"fact": "You live in Pune.", "request": "I live in Pune, find a dentist", "said": True},
             {"fact": BIKES, "request": "Change the opening hours of Harbour Bikes", "said": False},
             {"fact": "You run a shop.", "request": "Change the opening hours of Harbour Bikes", "said": True},
             {"fact": "You have a cat.", "request": "words the user never said", "said": True},
             {"fact": "You own the domain maplecrate.example.", "request": "", "said": True},
             {"fact": "Your password is hunter22"}, {"fact": 3}]
    replies(monkeypatch, "The user asked for a dentist. They own Harbour Bikes. They changed the opening hours of Harbour Bikes.\nFACTS\n" + "\n".join(map(json.dumps, facts)) + "\nnot json")
    monkeypatch.setattr(claude_cli, "HANDOVER_CHARS", 400)
    entries = []
    for asked in ("I live in Pune, find a dentist", "Change the opening hours of Harbour Bikes", *(f"request number {i}" for i in range(6))):
        entries += [{"kind": "turn", "instruction": asked, "last": "none", "reply": '{"done":true,"message":"ok"}'}, {"kind": "end", "instruction": asked, "said": "ok"}]

    async def scenario():
        s = session()
        s.memory = memory.Memory(":memory:")
        s.memory.db.execute("INSERT INTO tasks (instruction, state, at) VALUES ('I live in Pune, find a dentist', 'done', 1796256000)")
        s.model.log = list(entries)
        text = claude_cli.handover_text(s.model.log)
        asyncio.get_running_loop().call_later(0.05, s.model.forget_notes, ["You own the domain maplecrate.example."])  # while it is written
        monkeypatch.setenv("FAKE_DELAY", "0.3")
        short = await s.model.shorten(text)
        s.model.log = [{"kind": "handover", "text": short}]
        return short, s.memory.notes(), s.unsorted_summary()
    short, notes, left = asyncio.run(scenario())
    # What they did not say ends up nowhere; the request itself stays.
    assert claude_cli.SUMMARY_WITHOUT_FACTS + "The user asked for a dentist. They changed the opening hours of Harbour Bikes." in short and "FACTS" not in short and left == ""
    assert {n["text"]: (n["origin"], n["quote"], n["at"]) for n in notes} == {
        "You live in Pune.": ("request", "I live in Pune, find a dentist", 1796256000),
        "You have a cat.": ("summary", None, 0)}


def test_notes_get_their_heading_in_the_call_that_builds_the_next_conversation(monkeypatch, tmp_path):
    replies(monkeypatch, {"done": True, "outcome": "observed", "message": "Hi."})

    async def scenario():
        s = session()
        s.memory = memory.Memory(":memory:")
        s.memory.note(BIKES)
        s.model.start()
        await s.model.prime_task
        await ask(s, "hello")
        await settled(s)
        s.model.sort_notes('{"noop":true,"subjects":{"1":"Work","9":"Home"}}', {"1": BIKES})
        s.model.sort_notes("nonsense", {"1": BIKES})
        await s.model.close()
        return s
    s = asyncio.run(scenario())
    assert [n["subject"] for n in s.memory.notes()] == ["Work"]
    sent = [json.loads(line) for line in open(tmp_path / "log.jsonl")]
    asked = [m for m in sent if m.get("type") == "user" and "subjects" in json.dumps(m)]
    assert len(asked) == 1 and "do not carry" in asked[0]["message"]["content"][0]["text"]


def test_a_moved_mic_ends_the_task_without_another_call(monkeypatch, tmp_path):
    """No picture shows the mic, so a second look could not check it; the client says where it is now."""
    replies(monkeypatch, {"plan": [{"action": "move_mic", "position": "left"}], "finish": "Moved."})

    async def scenario():
        s = session()
        s.on_message(json.dumps({"type": "windows", "windows": [
            {"app": "moonwalk", "title": "your floating mic, top", "display": 1, "minimized": False}]}))
        await ask(s, "move this mic to the side")
        await s.model.close()
        return s.channel.sent
    sent = asyncio.run(scenario())
    assert [st["action"] for m in sent if m["type"] == "computer.plan" for st in m["steps"]] == ["move_mic"]
    assert [m["text"] for m in sent if m["type"] == "agent.message"] == ["Moved."]
    asked = [text for _, text in log(tmp_path)[1] if "move this mic" in text]
    assert len(asked) == 1 and '- 1: moonwalk "your floating mic, top"' in asked[0]


@pytest.mark.parametrize("stop", ["escape", "words"])
@pytest.mark.parametrize("gap", [0, 0.02, 0.5])
@pytest.mark.parametrize("said", ["typed", "spoken", "a correction"])
def test_a_request_right_after_a_stop_is_done_though_the_stopped_call_ends_late(monkeypatch, tmp_path, stop, gap, said):
    monkeypatch.setattr(judge, "ENABLED", True)
    replies(monkeypatch, DONE, "DEAF", {"done": True, "outcome": "observed", "message": "460 km."})

    async def scenario():
        s = session()
        s.stt = types.SimpleNamespace(last_dbfs=-20.0, last_decode_ms=1.0, final_ptt=False, ptt=False, final_started=0.0)
        s.judge = FakeJudge({"How far is Oslo?": "change", "No, not that, how far is Oslo?": "change"})
        s.model.start()
        await s.model.prime_task
        await ask(s, "what is open?")
        await settled(s)
        s.instruct("click To")
        while "click To" not in log(tmp_path)[1][-1][1]:
            await asyncio.sleep(0.01)
        await asyncio.sleep(0.1)
        s.on_message(json.dumps({"type": "user.takeover"})) if stop == "escape" else s.stop_task()
        await asyncio.sleep(gap)
        if said == "typed":
            s.instruct("How far is Oslo?")
        else:
            s.on_final("No, not that, how far is Oslo?" if said == "a correction" else "How far is Oslo?")
        async with asyncio.timeout(8):
            while "460 km." not in messages(s):
                await asyncio.sleep(0.01)
        assert not s.queue and not [m for m in s.channel.sent if m["type"] in ("error", "computer.plan")]
        await s.model.close()
    asyncio.run(scenario())


def test_words_in_other_scripts_reach_the_planner_as_letters():
    said = "कल \"दूध\" लाना 🙂"
    old = {"kind": "handover", "text": f"{claude_cli.HANDOVER}\nRequest: {json.dumps(said)}\n  you: C:\\\\u0915"}
    text = claude_cli.handover_text([old, {"kind": "turn", "instruction": said, "last": "none"}])
    assert text.count(f"Request: {json.dumps(said, ensure_ascii=False)}") == 2 and text.count("\\u") == 1  # a path stays
    assert '"कल"' in claude_cli.ax_lines([{"id": "e1", "role": "AXLink", "name": "कल"}])


def test_a_line_break_of_another_kind_does_not_cut_a_request_or_a_name():
    said = "eins\u2028zwei\u2029drei\x85vier कल"
    text = claude_cli.handover_text([{"kind": "turn", "instruction": said, "last": "none"}])
    for _ in range(2):
        text = claude_cli.handover_text([{"kind": "handover", "text": text}])
        _, line = text.splitlines()
        assert json.loads(line.removeprefix("Request: ")) == said and "कल" in line
    assert len(claude_cli.ax_lines([{"id": "e1", "role": "AXLink", "name": said, "value": said}]).splitlines()) == 1
