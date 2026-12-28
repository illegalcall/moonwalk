"""A second look at a wait that takes long."""
import asyncio
import json
import time

import pytest

import claude_cli
from test_claude_cli import FakeChannel
from test_plan import fast, plan_session, sent, turns  # noqa: F401

DONE = {"done": True, "message": "done", "outcome": "observed"}
KEEP = {"keep_waiting": True}
CLICK = {"action": "click", "target": "e6"}
WAIT = {"action": "when", "seen": {"color": "#00ff00"}, "region": [0, 0, 50, 50], "ms": 60000}
GREEN = {"plan": [WAIT, CLICK]}
SAVE = {"action": "click", "target": "e6", "check": {"appears": {"name": "Saved"}}, "timeout_ms": 5000}
OTHER = {"action": "click", "target": "e8"}


class WaitingClient(FakeChannel):
    """Runs plans like the client. A wait lasts until fire(), or `lasts` seconds, and then fails at its limit."""

    def __init__(self, lasts=None, deaf=False):
        super().__init__()
        self.lasts, self.deaf, self.plan, self.over = lasts, deaf, None, None

    def send(self, raw):
        msg = json.loads(raw)
        super().send(raw)
        if msg["type"] == "computer.plan":
            self.plan = asyncio.ensure_future(self.run(msg))
        elif msg["type"] == "plan.cancel":
            if "waiting" not in msg:
                self.plan.cancel()
            elif self.deaf:  # the wait has ended when the message comes
                self.over.set_result(True)
            elif self.over and not self.over.done():
                self.plan.cancel()
                self.tell("computer.input.nack", id=msg["waiting"], reason="replaced")

    def tell(self, kind, **fields):
        asyncio.get_running_loop().call_soon(self.session.on_message, json.dumps({"type": kind, **fields}))

    def fire(self):
        self.over.set_result(True)

    async def run(self, msg):
        for st in msg["steps"]:
            ok = True
            if st["action"] in ("when", "wait") or st.get("check"):
                self.over = asyncio.get_running_loop().create_future()
                limit = st.get("ms", st["timeout_ms"]) / 1000
                done, _ = await asyncio.wait({self.over}, timeout=min(limit, self.lasts or limit))
                ok = bool(done) or self.lasts is not None and self.lasts < limit
            if not ok and st.get("check"):
                return self.tell("plan.check_failed", plan_id=msg["plan_id"], id=st["id"], check=st["check"], observed={})
            self.tell("plan.step_result", plan_id=msg["plan_id"], id=st["id"], ok=ok, **({} if ok else {"error": "not seen"}))
            if not ok:
                return
        self.tell("plan.completed", plan_id=msg["plan_id"])


@pytest.fixture(autouse=True)
def soon(monkeypatch):
    monkeypatch.setattr(claude_cli, "LOOKS_S", tuple(t / 10 for t in claude_cli.LOOKS_S))
    monkeypatch.setattr(claude_cli, "LOOK_LEFT_S", 0.1)
    monkeypatch.setattr(claude_cli, "LOOK_POLL_S", 0.02)


def play(monkeypatch, tmp_path, *replies, during=None, **client):
    s = plan_session(monkeypatch, tmp_path, replies)
    s.channel = WaitingClient(**client)
    s.channel.session = s

    async def go():
        s.model.start()
        s.model_task = task = asyncio.ensure_future(s.model.on_text("press the button when the light is green"))
        try:
            if during:
                await during(s)
            await asyncio.wait_for(asyncio.wait({task}), 20)
        finally:
            await s.model.close()
    asyncio.run(go())
    return s


def turn_texts(tmp_path):
    return [t for t in turns(tmp_path)[1] if t.startswith("Instruction") or "\nInstruction" in t]


def steps(s):
    return [[st["action"] for st in m["steps"]] for m in sent(s, "computer.plan")]


async def reached(ok, s=5):
    end = time.monotonic() + s
    while not ok():
        assert time.monotonic() < end
        await asyncio.sleep(0.01)


def test_a_wait_that_still_fits_goes_on_and_its_click_follows(monkeypatch, tmp_path):
    s = play(monkeypatch, tmp_path, GREEN, KEEP, DONE, lasts=0.7)
    first, look, after = turn_texts(tmp_path)
    assert "c1 (Wait to see a colour) has waited 0 s of at most 60 s" in look and "the 1 steps after it" in look
    assert steps(s) == [["when", "click"]] and not sent(s, "plan.cancel")
    assert "p1 (2 steps): all steps ran" in after and "looked at it again" not in after


def test_a_better_plan_takes_the_place_of_the_rest(monkeypatch, tmp_path):
    s = play(monkeypatch, tmp_path, GREEN, {"plan": [CLICK]}, DONE)
    assert [m.get("waiting") for m in sent(s, "plan.cancel")] == ["c1"]
    assert steps(s) == [["when", "click"], ["click"]]
    assert len(turn_texts(tmp_path)) == 3  # the plan came with the look, without another call
    shown = [m for m in sent(s, "agent.status") if "steps" in m]
    assert [[st["status"] for st in m["steps"]] for m in shown if m["step_count"]][-1] == ["done"]  # the new click alone
    assert not any(st["status"] in ("failed", "skipped") for m in shown for st in m["steps"])
    assert not any("refused" in m.get("detail", "") for m in shown)
    assert s.model.said == "done"


def test_a_done_ends_the_wait_and_the_task(monkeypatch, tmp_path):
    s = play(monkeypatch, tmp_path, GREEN, {**DONE, "message": "it was green already"})
    assert sent(s, "agent.message")[-1]["text"] == "it was green already" and len(sent(s, "plan.cancel")) == 1


@pytest.mark.parametrize("wrong", [True, False])
def test_words_that_change_the_plan_are_looked_at_during_a_wait(monkeypatch, tmp_path, wrong):
    """Others wait for the next call."""
    monkeypatch.setattr(claude_cli, "LOOKS_S", (30, 30))

    async def said(s):
        await reached(lambda: s.at_step)
        s.model.hear("when it is red", wrong)
        if not wrong:
            await asyncio.sleep(0.3)
            assert not sent(s, "plan.cancel") and len(turn_texts(tmp_path)) == 1
            s.channel.fire()
    s = play(monkeypatch, tmp_path, GREEN, {"plan": [CLICK]} if wrong else DONE, DONE, during=said)
    assert "when the light is green when it is red\n" in turn_texts(tmp_path)[1]
    assert steps(s) == ([["when", "click"], ["click"]] if wrong else [["when", "click"]])


def test_a_plan_that_still_fits_after_a_change_is_not_cut(monkeypatch, tmp_path):
    monkeypatch.setattr(claude_cli, "LOOKS_S", (30, 30))

    async def said(s):
        await reached(lambda: s.at_step)
        s.model.hear("when it is red", True)
        await reached(lambda: len(turn_texts(tmp_path)) == 2)
        await asyncio.sleep(0.5)
        s.channel.fire()
    s = play(monkeypatch, tmp_path, {"plan": [{"action": "wait", "ms": 60000}, CLICK]}, KEEP, DONE, during=said)
    assert steps(s) == [["wait"], ["click"]]


def test_a_wait_that_ends_during_the_look_counts_and_the_answer_does_not(monkeypatch, tmp_path):
    monkeypatch.setenv("FAKE_DELAY", "0.5")
    s = play(monkeypatch, tmp_path, GREEN, {"plan": [CLICK] * 3}, DONE, lasts=0.5)
    assert steps(s) == [["when", "click"]] and not sent(s, "plan.cancel")
    after = turn_texts(tmp_path)[-1]
    assert "p1 (2 steps): all steps ran" in after and "nothing of your last reply ran" in after
    assert "Elements (" in after  # the stopped turn may be missing in the conversation


@pytest.mark.parametrize("gone", [False, True])
def test_the_answer_with_new_words_counts_when_the_wait_ends_first(monkeypatch, tmp_path, gone):
    """Unless what it wants to click has gone from the screen."""
    monkeypatch.setenv("FAKE_DELAY", "0.5")
    monkeypatch.setattr(claude_cli, "LOOKS_S", (30, 30))

    async def said(s):
        await reached(lambda: s.at_step)
        s.model.hear("when it is red", True)
        await reached(lambda: len(turn_texts(tmp_path)) == 2)
        if gone:
            s.ax = {k: v for k, v in s.ax.items() if k != "e6"}
        s.channel.fire()
    s = play(monkeypatch, tmp_path, {"plan": [{"action": "wait", "ms": 60000}, OTHER]}, {"plan": [CLICK]}, DONE, DONE, during=said)
    assert steps(s) == ([["wait"]] if gone else [["wait"], ["click"]])
    assert ("nothing of your last reply ran" in turn_texts(tmp_path)[2]) is gone


def test_what_followed_the_wait_is_not_done_again_by_that_answer(monkeypatch, tmp_path):
    monkeypatch.setenv("FAKE_DELAY", "0.5")
    monkeypatch.setattr(claude_cli, "LOOKS_S", (30, 30))

    async def said(s):
        await reached(lambda: s.at_step)
        s.model.hear("and then the other one", True)
        await reached(lambda: len(turn_texts(tmp_path)) == 2)
        s.channel.fire()
    s = play(monkeypatch, tmp_path, GREEN, {"plan": [CLICK, OTHER]}, {"plan": [OTHER]}, DONE, during=said)
    assert steps(s) == [["when", "click"], ["click"]] and sent(s, "computer.plan")[1]["steps"][0]["target"] == "e8"


@pytest.mark.parametrize("then", ["other words", "stop"])
def test_what_is_said_while_that_answer_is_written_counts_at_once(monkeypatch, tmp_path, then):
    monkeypatch.setenv("FAKE_DELAY", "1.5")
    monkeypatch.setattr(claude_cli, "LOOKS_S", (30, 30))
    took, dropped = [], []

    async def said(s):
        drop = s.model.drop_look
        s.model.drop_look = lambda look: (dropped.append(look), drop(look))[1]
        await reached(lambda: s.at_step)
        s.model.hear("when it is red", True)
        await reached(lambda: len(turn_texts(tmp_path)) == 2)
        s.channel.fire()
        await asyncio.sleep(0.2)
        t = time.monotonic()
        if then == "stop":
            s.stop_task()
            await asyncio.wait({s.model_task})
        else:
            s.model.hear("no, when it is blue", True)
            await reached(lambda: dropped)
        took.append(time.monotonic() - t)
    s = play(monkeypatch, tmp_path, {"plan": [{"action": "wait", "ms": 60000}, OTHER]}, {"plan": [CLICK]}, DONE, DONE, during=said)
    assert took[0] < 0.8 and steps(s) == [["wait"]]
    if then == "other words":
        assert "when it is red no, when it is blue" in turn_texts(tmp_path)[2]


def test_a_wait_that_ends_as_the_new_plan_comes_keeps_its_click(monkeypatch, tmp_path):
    s = play(monkeypatch, tmp_path, GREEN, {"plan": [CLICK] * 3}, DONE, deaf=True)
    assert steps(s) == [["when", "click"]] and "p1 (2 steps): all steps ran" in turn_texts(tmp_path)[-1]


def test_the_same_plan_again_does_not_start_the_wait_again(monkeypatch, tmp_path):
    s = play(monkeypatch, tmp_path, GREEN, {"plan": [{**WAIT, "ms": 30000}, CLICK]}, DONE, lasts=0.7)
    assert steps(s) == [["when", "click"]]


@pytest.mark.parametrize("region", [WAIT["region"], [60, 60, 50, 50]])
def test_looks_come_as_long_as_a_wait_lasts_and_the_next_wait_has_its_own(monkeypatch, tmp_path, region):
    s = play(monkeypatch, tmp_path, {"plan": [{**WAIT, "ms": 2400}]}, KEEP, KEEP, KEEP,
             {"plan": [{**WAIT, "ms": 2400, "region": region}]}, KEEP, KEEP, KEEP, DONE)
    assert len(steps(s)) == 2 and not any("waiting" in m for m in sent(s, "plan.cancel"))
    assert ["has waited" in t for t in turn_texts(tmp_path)] == [False, True, True, True, False, True, True, True, False]
    assert "c1" in turn_texts(tmp_path)[4] and "not seen" in turn_texts(tmp_path)[4]


@pytest.mark.parametrize("wait", [{"action": "wait", "ms": 9000}, {"action": "when", "seen": "change", "region": [0, 0, 50, 50], "ms": 9000},
                                  {"action": "when", "seen": {"text": "Finished"}, "region": [0, 0, 50, 50], "ms": 60000}])
def test_a_wait_that_is_still_right_lasts_through_all_looks(monkeypatch, tmp_path, wait):
    async def ends(s):
        await reached(lambda: len(s.model.calls) == 4, 15)  # the plan and three looks
        s.channel.fire()
    s = play(monkeypatch, tmp_path, {"plan": [wait, CLICK]}, KEEP, KEEP, KEEP, DONE, during=ends)
    assert [a for p in steps(s) for a in p] == [wait["action"], "click"] and not sent(s, "plan.cancel")
    assert ["has waited" in t for t in turn_texts(tmp_path)] == [False, True, True, True, False]


@pytest.mark.parametrize("wait", [{**WAIT, "ms": 450}, {"action": "wait", "ms": 200}])
def test_a_short_wait_is_left_alone(monkeypatch, tmp_path, wait):
    play(monkeypatch, tmp_path, {"plan": [wait]}, DONE)
    assert len(turn_texts(tmp_path)) == 2


def test_a_fixed_wait_is_looked_at_too(monkeypatch, tmp_path):
    play(monkeypatch, tmp_path, {"plan": [{"action": "wait", "ms": 1000}]}, KEEP, DONE)
    assert "Wait 1000 ms) has waited" in turn_texts(tmp_path)[1]


def test_an_answer_that_is_no_plan_lets_the_wait_go_on(monkeypatch, tmp_path):
    s = play(monkeypatch, tmp_path, GREEN, {"plan": [{"action": "click", "target": "e99"}]}, DONE, lasts=0.7)
    assert steps(s) == [["when", "click"]] and not sent(s, "plan.cancel")
    assert "your last reply could not be used" in turn_texts(tmp_path)[-1]


def test_a_stop_by_the_user_ends_the_wait_and_the_look(monkeypatch, tmp_path):
    monkeypatch.setenv("FAKE_DELAY", "0.3")

    async def stop(s):
        await reached(lambda: s.at_step)
        await reached(lambda: len(turns(tmp_path)[1]) == 2)
        s.stop_task()
        await asyncio.sleep(0.6)
    s = play(monkeypatch, tmp_path, GREEN, {"plan": [CLICK]}, DONE, during=stop)
    assert steps(s) == [["when", "click"]] and "waiting" not in sent(s, "plan.cancel")[-1]
    assert sent(s, "agent.message")[-1]["text"] == "Stopped." and s.at_step is None


def test_a_check_that_takes_long_is_looked_at_and_goes_on(monkeypatch, tmp_path):
    s = play(monkeypatch, tmp_path, {"plan": [SAVE, OTHER]}, KEEP, DONE, lasts=0.7)
    look = turn_texts(tmp_path)[1]
    assert 'its check {"appears": {"name": "Saved"}} has not passed after 0 s of at most 5 s' in look
    assert [st for p in steps(s) for st in p] == ["click", "click"] and not sent(s, "plan.cancel")


def test_a_better_plan_takes_the_place_of_a_check(monkeypatch, tmp_path):
    s = play(monkeypatch, tmp_path, {"plan": [SAVE, CLICK]}, {"plan": [OTHER]}, DONE)
    assert [m["waiting"] for m in sent(s, "plan.cancel")] == ["c1"]
    assert [st["target"] for m in sent(s, "computer.plan") for st in m["steps"]] == ["e6", "e8"]


def test_a_look_never_repeats_the_step_that_is_being_checked(monkeypatch, tmp_path):
    s = play(monkeypatch, tmp_path, {"plan": [SAVE]}, {"plan": [{**SAVE, "timeout_ms": 9000}, OTHER]}, DONE, lasts=0.7)
    assert steps(s) == [["click"]] and not sent(s, "plan.cancel")


@pytest.mark.parametrize("step", [{**SAVE, "timeout_ms": 600}, {**WAIT, "ms": 600}])
def test_a_look_still_being_written_when_the_step_runs_out_is_used(monkeypatch, tmp_path, step):
    monkeypatch.setenv("FAKE_DELAY", "0.5")
    s = play(monkeypatch, tmp_path, {"plan": [step]}, {"plan": [OTHER]}, DONE)
    assert [st["target"] for m in sent(s, "computer.plan")[1:] for st in m["steps"]] == ["e8"]
    assert len(turn_texts(tmp_path)) == 3 and not any("waiting" in m for m in sent(s, "plan.cancel"))


def test_a_step_that_ran_out_after_keep_waiting_is_told(monkeypatch, tmp_path):
    monkeypatch.setenv("FAKE_DELAY", "0.5")
    play(monkeypatch, tmp_path, {"plan": [{**SAVE, "timeout_ms": 600}]}, KEEP, DONE)
    assert "failed, observed" in turn_texts(tmp_path)[-1]


def test_the_new_plan_after_a_change_is_not_stopped_by_that_change(monkeypatch, tmp_path):
    """Nobody pressed stop."""
    from test_multitask import paced_session
    monkeypatch.setattr(claude_cli, "LOOKS_S", (30, 30))
    new = '{"plan":[{"action":"key","keys":["return"]},\f{"action":"click","target":"e8"}]}'
    s, _ = paced_session(monkeypatch, tmp_path, [json.dumps({"plan": [SAVE]}), new, json.dumps(DONE)])
    s.channel = WaitingClient()
    s.channel.session = s

    async def go():
        s.model.start()
        task = asyncio.ensure_future(s.model.on_text("save it"))
        await reached(lambda: s.at_step)
        s.model.hear("no, press both now", True)
        await asyncio.wait_for(task, 20)
        await s.model.close()
    asyncio.run(go())
    assert steps(s) == [["click"], ["key"], ["click"]]
    assert [m["text"] for m in sent(s, "agent.message")] == ["done"]
