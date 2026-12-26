"""A second request while one runs: it starts when the first only waits, and none is lost without a word."""
import asyncio
import json
import sys
import time
import types

import pytest

import claude_cli
import judge
import server
from test_claude_cli import MAIL, FakeChannel, make_session
from test_judge import FakeJudge
from test_parallel import APPS, FAKE_JOB_CLI, calls

ASK = "Ask the garden bot when the roses bloom and read me its answer."
OSLO = "How far is it from Oslo to Bergen?"
LAMP = "Turn the desk lamp page to blue."
THEN = "Then send that answer to Ravi."
WHEN = {"action": "when", "seen": "answer", "region": [0, 0, 50, 50], "ms": 60000}
STILL = {"action": "when", "seen": "still", "region": [0, 0, 50, 50], "ms": 20000}
READ = {"action": "read_text"}
SEND = {"action": "click", "target": "e1"}
CLICK = {"action": "click", "target": "e6"}
ROSES = {"done": True, "message": "The roses bloom in June."}


class Desk(FakeChannel):
    """Runs plans like the client: a "when" lasts until bloom(), and after the stop button every step is refused until a
    transcript.final. `ran` holds (time, plan_id, action) of the steps that ran."""

    def __init__(self):
        super().__init__()
        self.ran, self.plan, self.waits, self.stopped, self.bloomed = [], {}, {}, False, False
        self.slow = 0.02  # seconds a step takes

    def tell(self, kind, **fields):
        asyncio.get_running_loop().call_soon(self.session.on_message, json.dumps({"type": kind, **fields}))

    def send(self, raw):
        msg = json.loads(raw)
        super().send(raw)
        if msg["type"] == "computer.plan":
            self.plan[msg["plan_id"]] = asyncio.ensure_future(self.run(msg))
        elif msg["type"] == "plan.cancel":
            wait = self.waits.get(msg.get("waiting"))
            if "waiting" not in msg or wait and not wait.done():
                self.plan[msg["plan_id"]].cancel()
                if "waiting" in msg:
                    self.tell("computer.input.nack", id=msg["waiting"], reason="replaced")
        elif msg["type"] == "transcript.final":
            self.stopped = False

    def stop_button(self):
        self.stopped = True
        self.tell("user.takeover")
        for p in self.plan.values():
            p.cancel()

    def bloom(self):
        self.bloomed = True
        for w in self.waits.values():
            w.done() or w.set_result(True)

    async def run(self, msg):
        for st in msg["steps"]:
            if self.stopped:
                return self.tell("computer.input.nack", id=st["id"], reason="user_takeover")
            if st["action"] == "when" and not self.bloomed:
                self.waits[st["id"]] = asyncio.get_running_loop().create_future()
                await self.waits[st["id"]]
            await asyncio.sleep(self.slow)
            self.ran.append((time.monotonic(), msg["plan_id"], st["action"]))
            self.tell("plan.step_result", plan_id=msg["plan_id"], id=st["id"], ok=True)
        self.tell("plan.completed", plan_id=msg["plan_id"])


def says(text):
    return {"replies": [{"done": True, "message": text}]}


@pytest.fixture
def desk(monkeypatch, tmp_path):
    monkeypatch.setattr(judge, "ENABLED", True)
    monkeypatch.setattr(judge, "playing", lambda: [])
    monkeypatch.setattr(claude_cli, "CLAUDE", [sys.executable, "-c", FAKE_JOB_CLI])
    monkeypatch.setattr(claude_cli, "SETTLE_MAX_S", 0)
    monkeypatch.setattr(claude_cli, "LOOK_POLL_S", 0.02)
    monkeypatch.setattr(claude_cli, "YIELD_S", 0.1)
    monkeypatch.setattr(server, "DIRECTED", False)
    monkeypatch.setenv("FAKE_LOG", str(tmp_path / "calls.jsonl"))
    monkeypatch.setenv("MOONWALK_CLAUDE_FRAMES", "0")

    def make(plan, verdicts=None):
        monkeypatch.setenv("FAKE_PLAN", json.dumps(plan))
        s = make_session(MAIL)
        s.allowed_apps = APPS
        s.channel = Desk()
        s.channel.session = s
        s.stt = types.SimpleNamespace(last_dbfs=-20.0, last_decode_ms=1.0, final_ptt=False, ptt=False, final_started=0.0)
        s.judge = FakeJudge(verdicts or {})
        return s
    return make


def drive(s, scenario):
    async def go():
        s.model.start()
        try:
            await asyncio.wait_for(scenario(), 15)
        finally:
            await s.model.close()
    asyncio.run(go())


def told(s):
    return [m["text"] for m in s.channel.sent if m["type"] == "agent.message"]


async def until(ok, s=3):
    end = time.monotonic() + s
    while not ok():
        assert time.monotonic() < end, "it did not happen in time"
        await asyncio.sleep(0.01)


async def quiet(s):
    await until(lambda: not s.is_busy() and not s.queue and not s.jobs, 8)


def waits(s):
    return lambda: any(not w.done() for w in s.channel.waits.values())


ROSE_PLAN = {ASK: {"replies": [{"plan": [SEND, WHEN, STILL, READ]}, ROSES]}}


@pytest.mark.parametrize("spoken", [True, False])
def test_a_request_of_its_own_starts_while_the_first_only_waits(desk, spoken):
    s = desk({**ROSE_PLAN, OSLO: says("About 460 km by road."), }, {OSLO: "own"})

    async def scenario():
        s.instruct(ASK)
        await until(waits(s))
        t0 = time.monotonic()
        s.on_final(OSLO) if spoken else s.on_message(json.dumps({"type": "input.text.append", "text": OSLO}))
        await until(lambda: "About 460 km by road." in told(s))
        assert time.monotonic() - t0 < 2 and not s.channel.bloomed
        s.channel.bloom()
        await quiet(s)
    drive(s, scenario)
    assert told(s).count("The roses bloom in June.") == 1, told(s)
    assert [a for _, _, a in s.channel.ran].count("click") == 1, "the question was sent once"


def test_a_stop_loses_no_request_without_a_word(desk):
    s = desk({**ROSE_PLAN, OSLO: says("About 460 km by road.")}, {OSLO: "own", THEN: "after"})

    async def scenario():
        s.instruct(ASK)
        await until(waits(s))
        s.on_final(THEN)
        await until(lambda: s.queue)
        s.channel.stop_button()
        await until(lambda: any("Ravi" in t for t in told(s)))
        await quiet(s)
    drive(s, scenario)
    lost = next(t for t in told(s) if "Ravi" in t)
    assert len(lost.split()) <= 12, lost


BLUE = {"replies": [{"plan": [CLICK, CLICK], "finish": "The lamp is blue."}, {"done": True, "message": "The lamp is blue."}]}


def note(tmp_path, key):
    """The turns of the request with `key`, as the planner got them."""
    return [c["text"] for c in calls(tmp_path) if c["key"] == key]


@pytest.fixture(autouse=True)
def cli_logs_the_turn(monkeypatch):
    global FAKE_JOB_CLI
    monkeypatch.setitem(globals(), "FAKE_JOB_CLI", FAKE_JOB_CLI.replace('{"key": key,', '{"key": key, "text": text,'))


def test_a_rest_that_clicks_looks_again_and_nothing_mixes_with_the_other_request(desk, tmp_path):
    post = {"action": "click", "target": "e8"}
    s = desk({ASK: {"replies": [{"plan": [SEND, WHEN, post]}, {"plan": [post], "finish": "Posted: June."}, ROSES]}, LAMP: BLUE}, {LAMP: "own"})

    async def scenario():
        s.instruct(ASK)
        await until(waits(s))
        s.on_final(LAMP)
        await until(lambda: any("lamp" in t for t in told(s)))
        assert [a for _, _, a in s.channel.ran] == ["click"] * 3, "the first one's rest did not run meanwhile"
        s.channel.bloom()
        await quiet(s)
    drive(s, scenario)
    plans = [p for _, p, _ in s.channel.ran]
    assert plans == sorted(plans, key=plans.index), "the plans ran one after the other"
    again = note(tmp_path, ASK)[1]
    assert "never do it again" in again and "The screen can have changed" in again and "Left after the wait" in again


@pytest.mark.parametrize("first", [False, True])
def test_a_request_that_needs_the_result_waits_for_it(desk, first):
    """THEN needs the answer; OSLO does not and starts at once, whichever was said first."""
    s = desk({ASK: {"replies": [ROSE_PLAN[ASK]["replies"][0], {"plan": [WHEN, READ]}, ROSES]}, OSLO: says("About 460 km by road."),
              THEN: says("Sent it to Ravi.")}, {OSLO: "own", THEN: "after"})

    async def scenario():
        s.instruct(ASK)
        await until(waits(s))
        for text in (THEN, OSLO) if first else (OSLO, THEN):
            s.on_final(text)
            await asyncio.sleep(0.02)
        await until(lambda: "About 460 km by road." in told(s))
        await asyncio.sleep(0.5)
        assert "Sent it to Ravi." not in told(s) and not s.channel.bloomed
        s.channel.bloom()
        await quiet(s)
    drive(s, scenario)
    assert told(s)[-2:] == ["The roses bloom in June.", "Sent it to Ravi."]


def test_a_request_for_after_does_not_start_beside_the_first_in_another_app(desk):
    paste = "Then paste it into Notes."
    s = desk({"garden bot in Mail": {"replies": [{"plan": [SEND, WHEN, READ]}, ROSES]}, paste: says("Pasted.")}, {paste: "after"})

    async def scenario():
        s.instruct("Ask the garden bot in Mail when the roses bloom.")
        await until(waits(s))
        s.on_final(paste)
        await asyncio.sleep(0.4)
        assert not s.jobs and "Pasted." not in told(s)
        s.channel.bloom()
        await quiet(s)
    drive(s, scenario)
    assert told(s) == ["The roses bloom in June.", "Pasted."]


def test_two_waiting_requests_both_run_before_the_wait_is_over(desk):
    s = desk({**ROSE_PLAN, OSLO: says("About 460 km by road."), LAMP: BLUE}, {OSLO: "own", LAMP: "own"})

    async def scenario():
        s.instruct(ASK)
        await until(waits(s))
        s.on_final(OSLO)
        s.on_final(LAMP)
        await until(lambda: any("lamp" in t for t in told(s)))
        assert not s.channel.bloomed
        s.channel.bloom()
        await quiet(s)
    drive(s, scenario)
    assert told(s) == ["About 460 km by road.", "The lamp is blue.", "The roses bloom in June."]


def test_a_wait_that_is_over_as_the_request_comes_keeps_its_steps(desk):
    """The client ignores the end of a wait that has seen its thing: the rest runs, and the next request after it."""
    s = desk({ASK: {"replies": [{"plan": [SEND, WHEN, READ], "finish": "It says June."}, ROSES]}, OSLO: says("About 460 km by road.")}, {OSLO: "own"})

    async def scenario():
        s.instruct(ASK)
        await until(waits(s))
        s.channel.bloom()
        s.on_final(OSLO)
        await quiet(s)
    drive(s, scenario)
    assert told(s) == ["The roses bloom in June.", "About 460 km by road."] and not s.queue


def test_a_parallel_job_that_waits_makes_room_too(desk):
    """Job j1 waits in Notes; a request that names no app would wait for it."""
    s = desk({"Mail": {"replies": [{"plan": [CLICK], "finish": "Counted."}, {"done": True, "message": "Counted."}]},
              "Notes": {"replies": [{"plan": [SEND, WHEN, READ]}, {"done": True, "message": "Your note is synced."}]}, LAMP: BLUE},
             {"Tell me when my list in Notes is synced.": "own", LAMP: "own"})

    async def scenario():
        s.instruct("Count the letters in Mail.")
        s.on_final("Tell me when my list in Notes is synced.")
        await until(lambda: s.jobs and waits(s)())
        s.on_final(LAMP)
        await until(lambda: any("lamp" in t for t in told(s)))
        assert not s.channel.bloomed
        s.channel.bloom()
        await quiet(s)
    drive(s, scenario)
    assert told(s).count("Your note is synced.") == 1


@pytest.mark.parametrize("needs", [False, True])
def test_a_question_is_answered_beside_a_task_that_works(desk, needs):
    """It gets its answer while the first task still clicks. One that needs a step after all waits for its turn."""
    s = desk({LAMP: {"replies": [{"plan": [{**CLICK, "check": {"appears": {"name": "x"}}}] * 6}, {"done": True, "message": "The lamp is blue."}]},
              OSLO: {"replies": [{"plan": [READ], "finish": "460."}, {"done": True, "message": "460 km."}]} if needs else says("460 km.")}, {OSLO: "ask"})
    s.channel.slow = 0.25

    async def scenario():
        s.instruct(LAMP)
        await until(lambda: s.channel.ran)
        s.on_final(OSLO)
        await quiet(s)
    drive(s, scenario)
    texts = [t for t in told(s) if t in ("460 km.", "The lamp is blue.")]
    assert texts == (["The lamp is blue.", "460 km."] if needs else ["460 km.", "The lamp is blue."])
    assert s.channel.ran[-1][2] == ("read_text" if needs else "click")


def test_after_the_stop_button_the_next_request_runs_and_no_late_step_of_the_stopped_one(desk):
    """The stopped request's Claude call still runs when the button is pressed, and one of its plans is on its way."""
    s = desk({LAMP: {"replies": [{"plan": [CLICK]}, {"plan": [CLICK] * 3}], "delay": 0.3},
              ASK: {"replies": [{"plan": [SEND, READ], "finish": "It says June."}, ROSES]}}, {ASK: "own"})

    async def scenario():
        s.instruct(LAMP)
        await until(lambda: s.channel.ran)
        s.on_final(ASK)
        await until(lambda: s.queue)
        s.channel.stop_button()
        stopped = s.model_task
        await until(lambda: not s.channel.stopped)
        assert stopped.done(), "the client runs steps again only once the stopped request has ended"
        await quiet(s)
        await asyncio.sleep(0.4)
    drive(s, scenario)
    opened = next(i for i, m in enumerate(s.channel.sent) if m == {"type": "transcript.final", "text": ""})
    later = [st["target"] for m in s.channel.sent[opened:] if m["type"] == "computer.plan" for st in m["steps"] if st["action"] == "click"]
    assert later == [SEND["target"]] and "The roses bloom in June." in told(s)


def test_a_second_stop_while_that_one_runs_ends_everything(desk):
    s = desk({**ROSE_PLAN, LAMP: {"replies": [{"plan": [CLICK, {**WHEN, "ms": 2900}]}]}, OSLO: says("460 km.")}, {LAMP: "own", OSLO: "own"})

    async def scenario():
        s.instruct(ASK)
        await until(waits(s))
        s.on_final(LAMP)
        await until(lambda: "aside" in str(s.queue))
        s.on_final(OSLO)
        await until(lambda: len(s.queue) == 2)
        s.stop_task()
        await until(lambda: "460 km." in told(s) or s.after_stop)
        s.stop_task()
        await quiet(s)
        await asyncio.sleep(0.3)
        assert not s.is_busy() and not s.queue
    drive(s, scenario)


@pytest.mark.parametrize("said", ["Stop everything.", "सब बंद कर दो।"])
def test_stop_everything_starts_nothing(desk, said):
    s = desk({**ROSE_PLAN, THEN: says("Sent."), LAMP: BLUE}, {THEN: "after", LAMP: "own", said: "quit"})

    async def scenario():
        s.instruct(ASK)
        await until(waits(s))
        s.on_final(THEN)
        await until(lambda: s.queue)
        s.on_final(said)
        await until(lambda: any(t.startswith("Stopped.") for t in told(s)))
        await quiet(s)
    drive(s, scenario)
    assert told(s)[0].startswith("Stopped. Not done:") and len(told(s)[0].split()) <= 12
    assert "Sent." not in told(s)


def test_a_replaced_task_names_what_needed_it(desk):
    s = desk({**ROSE_PLAN, THEN: says("Sent."), LAMP: BLUE}, {THEN: "after", LAMP: "instead"})

    async def scenario():
        s.instruct(ASK)
        await until(waits(s))
        s.on_final(THEN)
        await until(lambda: s.queue)
        s.on_final(LAMP)
        await quiet(s)
    drive(s, scenario)
    assert any("Ravi" in t and len(t.split()) <= 12 for t in told(s)) and "The lamp is blue." in told(s) and "Sent." not in told(s)


NEVER = "Never mind the roses, " + LAMP


@pytest.mark.parametrize("runs", [True, False])
def test_the_planner_reads_what_is_no_longer_wanted(desk, tmp_path, runs):
    s = desk({**ROSE_PLAN, NEVER: BLUE}, {NEVER: "instead"})

    async def scenario():
        if runs:
            s.instruct(ASK)
            await until(waits(s))
        else:
            s.later[("p9", "c9")] = {"task": ASK}
        s.on_final(NEVER)
        await until(lambda: "The lamp is blue." in told(s))
    drive(s, scenario)
    assert note(tmp_path, NEVER), "not without its first words"


def test_a_typed_request_shows_at_once_and_is_judged_only_beside_a_task(desk):
    s = desk({**ROSE_PLAN, OSLO: says("460 km."), LAMP: BLUE}, {OSLO: "own"})
    s.judge.delay = 0.3

    async def scenario():
        s.on_message(json.dumps({"type": "input.text.append", "text": ASK}))
        await until(waits(s))
        assert not s.judge.asked, "nothing ran, so nothing was judged"
        s.on_message(json.dumps({"type": "input.text.append", "text": OSLO}))
        await asyncio.sleep(0.05)
        assert [m for m in s.channel.sent if m["type"] == "agent.status"][-1]["queue"] == [OSLO]
        await until(lambda: "460 km." in told(s))
        s.channel.bloom()
        await quiet(s)
        s.on_final(LAMP)
        await quiet(s)
    drive(s, scenario)
    assert [h for h, _ in s.judge.asked] == [OSLO]


def test_a_background_wait_that_saw_nothing_looks_before_it_says_so(desk, tmp_path):
    s = desk({ASK: ROSE_PLAN[ASK] | {"replies": [ROSES]}})

    async def scenario():
        s.later[("p1", "c1")] = {"task": ASK, "until": time.monotonic()}
        s.on_message(json.dumps({"type": "when.ended", "plan_id": "p1", "id": "c1", "reason": "timeout"}))
        await quiet(s)
    drive(s, scenario)
    assert told(s) == ["The roses bloom in June."] and "Bring it back and look" in note(tmp_path, ASK)[0]


@pytest.mark.parametrize("lost", [["one two three four five six seven eight nine ten eleven twelve thirteen"] * 12, ["मुझे कल का मौसम बताओ"], ["go"]])
def test_what_was_not_started_is_named_in_twelve_words(lost):
    assert len(f"Stopped. {server.not_done(lost)}".split()) <= 12


HALF = "And make the evening walk, uh"
REST = "longer by a mile."
HALF_REPLY = {"replies": [{"done": True, "unfinished": True, "message": "How long should it be?"}]}


@pytest.fixture
def overlap(monkeypatch):
    """The requests that ran at the same time in the session's own planner."""
    running, met, handle = [], [], server.Session.handle

    async def counted(self, text, **k):
        if self.job_id == "main":
            met.extend((other, text) for other in running)
            running.append(text)
        try:
            return await handle(self, text, **k)
        finally:
            if self.job_id == "main":
                running.remove(text)
    monkeypatch.setattr(server.Session, "handle", counted)
    return met


def test_the_rest_of_a_sentence_starts_no_second_run_beside_a_task_put_aside(desk, overlap):
    """Two runs in one planner hear each other's words, so every step runs twice."""
    s = desk({ASK: {"replies": [ROSE_PLAN[ASK]["replies"][0], {"plan": [WHEN, READ]}, ROSES]},
              f"{HALF} {REST}": {"replies": [{"plan": [CLICK], "finish": "It is longer now."}, {"done": True, "message": "It is longer now."}]},
              HALF: HALF_REPLY}, {HALF: "own", REST: "more"})

    async def scenario():
        s.instruct(ASK)
        await until(waits(s))
        s.on_final(HALF)
        await until(lambda: s.parts)
        await asyncio.sleep(0.3)
        s.on_final(REST)
        await until(lambda: "It is longer now." in told(s))
        s.channel.bloom()
        await quiet(s)
    drive(s, scenario)
    assert not overlap
    assert told(s) == ["It is longer now.", "The roses bloom in June."]
    assert [a for _, _, a in s.channel.ran].count("click") == 2, "one for each request"


def test_a_task_put_aside_goes_on_when_nothing_follows_the_words_that_broke_off(desk, monkeypatch, overlap):
    monkeypatch.setattr(server, "MORE_S", 0.3)
    s = desk({ASK: {"replies": [ROSE_PLAN[ASK]["replies"][0], {"plan": [WHEN, READ]}, ROSES]}, HALF: HALF_REPLY}, {HALF: "own"})

    async def scenario():
        s.instruct(ASK)
        await until(waits(s))
        s.on_final(HALF)
        await until(lambda: "How long should it be?" in told(s))
        s.channel.bloom()
        await until(lambda: "The roses bloom in June." in told(s))
        await quiet(s)
    drive(s, scenario)
    assert not overlap


def test_a_request_that_needs_the_result_still_waits_when_more_is_said_to_it(desk):
    more = "And to his mother."
    s = desk({**ROSE_PLAN, THEN: says("Sent.")}, {THEN: "after", more: "more"})

    async def scenario():
        s.instruct(ASK)
        await until(waits(s))
        s.on_final(THEN)
        await until(lambda: s.queue)
        s.on_final(more)
        await until(lambda: s.queue[0][0] == f"{THEN} {more}")
        await asyncio.sleep(0.4)
        assert "Sent." not in told(s) and not s.channel.bloomed
        s.channel.bloom()
        await quiet(s)
    drive(s, scenario)
    assert told(s) == ["The roses bloom in June.", "Sent."]


@pytest.mark.parametrize("delay", [0, 0.4])
def test_a_replaced_task_says_nothing_of_a_stop_and_leaves_the_queue_to_the_new_one(desk, overlap, delay):
    """Nobody pressed stop. With a delay the planner is still writing when the new request comes."""
    s = desk({LAMP: {"replies": [{"plan": [CLICK]}, {"plan": [CLICK] * 3}], "delay": delay}, OSLO: says("460 km."), ASK: says("In June.")},
             {OSLO: "own", ASK: "instead"})
    s.channel.slow = 0.1

    async def scenario():
        s.instruct(LAMP)
        await until(lambda: s.channel.ran)
        s.on_final(OSLO)
        await until(lambda: s.queue)
        await asyncio.sleep(0.05)
        s.on_final(ASK)
        await quiet(s)
    drive(s, scenario)
    assert told(s) == ["In June.", "460 km."] and not overlap
    assert not any(m.get("phase") == "takeover" for m in s.channel.sent if m["type"] == "agent.status")


def test_a_third_request_waits_for_a_run_that_is_slow_to_end(desk, overlap, monkeypatch):
    """A cancelled run can take longer to end than the one that replaced it."""
    handle, s = server.Session.handle, desk({LAMP: BLUE, OSLO: says("460 km."), ASK: says("In June.")})

    async def slow(self, text, **k):
        try:
            await handle(self, text, **k)
            await asyncio.sleep(5)
        except asyncio.CancelledError:
            await asyncio.sleep(1.3)
            raise
    monkeypatch.setattr(server.Session, "handle", slow)

    async def scenario():
        s.instruct(LAMP)
        await until(lambda: told(s))
        s.instruct(OSLO, replace=True)
        await asyncio.sleep(0.05)
        s.instruct(ASK, replace=True)
        await until(lambda: "In June." in told(s), 5)
    ends = []

    async def seen(self, text, **k):
        ends.append(("start", text))
        try:
            return await slow(self, text, **k)
        finally:
            ends.append(("end", text))
    monkeypatch.setattr(server.Session, "handle", seen)
    drive(s, scenario)
    assert ends[:3] == [("start", LAMP), ("end", LAMP), ("start", ASK)]


@pytest.mark.parametrize("again", [False, True])
def test_an_error_inside_is_told_in_plain_words_and_the_task_goes_on_once(desk, monkeypatch, tmp_path, again):
    s = desk({LAMP: {"replies": [{"plan": [CLICK]}, {"done": True, "message": "The lamp is blue."}]}, OSLO: says("460 km.")}, {OSLO: "own"})
    begin, failed = claude_cli.ClaudeCLI.begin, []

    async def breaks(self, last, spoken, purpose):
        if self.heard[0] == LAMP and (failed and again or self.acted_steps and not failed):
            failed.append(1)
            raise IndexError("list index out of range")
        return await begin(self, last, spoken, purpose)
    monkeypatch.setattr(claude_cli.ClaudeCLI, "begin", breaks)

    async def scenario():
        s.instruct(LAMP)
        s.on_final(OSLO)
        await quiet(s)
    drive(s, scenario)
    texts = told(s)
    assert not any("Error" in m.get(k, "") for m in s.channel.sent if m["type"] in ("agent.message", "agent.status") for k in ("text", "detail"))
    assert [m["message"] for m in s.channel.sent if m["type"] == "error"] == ["IndexError: list index out of range"] * again, "for the chat"
    assert len(failed) == 1 + again and texts[-1] == "460 km."
    assert texts[-2] == ("Something went wrong on my side, so I stopped." if again else "The lamp is blue.")
    assert again or "Click" in note(tmp_path, LAMP)[1], "it is told what ran before"
    assert [a for _, _, a in s.channel.ran].count("click") == 1


@pytest.mark.parametrize("stop", ["escape", "words"])
@pytest.mark.parametrize("wait, nth", [("still", 1), ("still", 2), ("still", 3), ("start_call", 1), ("next_raw", 1), ("run_plan", 1),
                                       ("run_plan", 2), ("observe_after", 1), ("parse_or_correct", 1), ("second_look", 1)])
def test_a_stop_as_a_wait_ends_is_followed_by_nothing(desk, monkeypatch, wait, nth, stop):
    monkeypatch.setattr(claude_cli, "LOOKS_S", (0.1, 0.1))
    monkeypatch.setattr(claude_cli, "LOOK_LEFT_S", 0.1)
    s = desk({ASK: {"replies": [{"plan": [CLICK]}, {"plan": [WHEN, READ]}, {"keep_waiting": True}, ROSES]}, OSLO: says("460 km.")})
    s.model.frames, s.sends_stills = 1, False
    s.model.observe_after = lambda *a: asyncio.sleep(0, True)
    if wait == "parse_or_correct":
        s = desk({ASK: says("In June."), OSLO: says("460 km.")})
    owner, seen = s if wait in ("still", "run_plan") else s.model, []
    waited = getattr(owner, wait)

    async def ends(*a, **k):
        seen.append(1)
        got = await waited(*a, **k)
        if len(seen) == nth:
            at.append(len(s.channel.sent))
            s.on_message(json.dumps({"type": "user.takeover"})) if stop == "escape" else s.stop_task()
        return got
    at = []
    monkeypatch.setattr(owner, wait, ends)

    async def scenario():
        s.instruct(ASK)
        await until(lambda: at)
        await until(lambda: not s.is_busy())
        await asyncio.sleep(0.1)
        after = s.channel.sent[at[0]:]
        assert {m["text"] for m in after if m["type"] == "agent.message"} == {"stopped: user takeover" if stop == "escape" else "Stopped."}
        assert not [m for m in after if m["type"] in ("error", "computer.plan") or m.get("phase") in ("error", "planning")]
        assert not s.queue and not s.parts
        s.instruct(OSLO)
        await until(lambda: "460 km." in told(s))
    drive(s, scenario)


@pytest.mark.parametrize("stop", ["escape", "words"])
@pytest.mark.parametrize("before", [0.2, 0.8, 2])
@pytest.mark.parametrize("how", ["judged", "typed", "decoded late"])
def test_words_said_before_a_stop_start_nothing_after_it(desk, before, stop, how):
    fix = "No, the red one."
    s = desk({ASK: ROSE_PLAN[ASK], OSLO: says("460 km."), fix: says("The red one.")}, {fix: "change" if how == "judged" else "own"})
    s.judge.delay = before + 0.3

    async def scenario():
        s.instruct(ASK)
        await until(waits(s))
        s.stt.final_until = time.monotonic() - 0.3
        if how == "typed":
            s.on_message(json.dumps({"type": "input.text.append", "text": fix}))
        elif how == "judged":
            s.on_final(fix)
        await asyncio.sleep(before)
        ran, until_ = len(s.channel.ran), s.stt.final_until
        if stop == "escape":
            s.on_message(json.dumps({"type": "user.takeover"}))
        else:
            s.stt.final_until = time.monotonic()
            s.on_final("Stop.")
        if how == "decoded late":
            s.stt.final_until = until_
            s.on_final(fix)
        s.judge.replies[OSLO], n = "own", len(s.channel.sent)
        await asyncio.sleep(0.6)
        assert not s.is_busy() and not s.queue and len(s.channel.ran) == ran and "The red one." not in told(s)
        assert not [m for m in s.channel.sent[n:] if m["type"] in ("error", "computer.plan") or m.get("phase") == "planning"]
        finals = [m["text"] for m in s.channel.sent[n:] if m["type"] == "transcript.final" and not m.get("late")]
        assert finals in ([], ["Stop."]), "the app runs steps again after one"
        assert any("Not done" in t for t in told(s)) == (how == "typed"), "what was typed is named"
        s.stt.final_until = time.monotonic() - 0.3
        s.on_final(OSLO)
        await until(lambda: "460 km." in told(s))
    drive(s, scenario)


@pytest.mark.parametrize("key", [False, True])
@pytest.mark.parametrize("how", ["one sentence", "two", "escape in the middle"])
def test_what_is_said_on_or_after_a_stop_is_done(desk, how, key):
    text = "No, tell me how far Oslo is." if how == "escape in the middle" else "Stop, tell me how far Oslo is instead."
    s = desk({ASK: ROSE_PLAN[ASK], "Oslo": says("460 km.")}, {text: "instead"})

    def say(words):
        s.stt.final_ptt, s.stt.final_until = key, time.monotonic() - (0 if key else 0.3)
        s.on_final(words)

    async def scenario():
        s.instruct(ASK)
        await until(waits(s))
        if how == "two":
            say("Stop.")
            await asyncio.sleep(0.4)
        elif how == "escape in the middle":
            s.stt.ptt = key
            s.on_partial("No, tell me")
            s.on_message(json.dumps({"type": "user.takeover"}))
            await asyncio.sleep(0.1 if key else 0.4)
            s.stt.ptt = False
        say("Tell me how far Oslo is." if how == "two" else text)
        await until(lambda: "460 km." in told(s))
    drive(s, scenario)
