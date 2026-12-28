"""A wait that ends its plan ends once something new with a name is there and nothing moves."""
import asyncio
import json

import pytest

import claude_cli
from test_claude_cli import FakeChannel
from test_plan import fast, plan_session, run, sent, turns  # noqa: F401

DONE = {"done": True, "message": "done", "outcome": "observed"}
CLICK = {"action": "click", "target": "e6"}
WAIT = {"action": "wait", "ms": 1500}


class Page(FakeChannel):
    """A client whose click changes the window: `then` holds the ax.diff messages and the seconds before each."""
    then = ()

    def send(self, raw):
        super().send(raw)
        msg = json.loads(raw)
        if msg["type"] == "computer.plan":
            self.plan = asyncio.ensure_future(self.run(msg))
        elif msg["type"] == "plan.cancel" and "waiting" in msg:
            self.plan.cancel()
            asyncio.get_running_loop().call_soon(lambda: self.tell("computer.input.nack", id=msg["waiting"], reason="replaced"))

    def tell(self, kind, **f):
        self.session.on_message(json.dumps({"type": kind, **f}))

    async def change(self):
        for after, diff in self.then:
            await asyncio.sleep(after)
            self.tell("ax.diff", **diff)

    async def run(self, msg):
        await asyncio.sleep(0)
        for st in msg["steps"]:
            if st["action"] == "click":
                self.changes = asyncio.ensure_future(self.change())
            await asyncio.sleep(st.get("ms", 0) / 1000)
            self.tell("plan.step_result", plan_id=msg["plan_id"], id=st["id"], ok=True, settle_ms=0)
        self.tell("plan.completed", plan_id=msg["plan_id"])


def new(name, i="e90", frame=(5, 500, 80, 20)):
    return {"added": [{"id": i, "role": "AXButton", "name": name, "frame": list(frame)}]}


def play(monkeypatch, tmp_path, plan, *then):
    s = plan_session(monkeypatch, tmp_path, [{"plan": plan}, DONE])
    s.channel = Page()
    s.channel.session, s.channel.then = s, then
    asyncio.run(run(s, "open the list"))
    return sent(s, "plan.cancel"), turns(tmp_path)[1][1]


@pytest.mark.parametrize("plan", [[CLICK, WAIT], [CLICK, WAIT, {"action": "screenshot"}]])
def test_the_wait_ends_with_the_new_element_and_claude_is_told(monkeypatch, tmp_path, plan):
    cancels, said = play(monkeypatch, tmp_path, plan, (0.1, new("Anna")))
    assert len(cancels) == 1 and '"Anna" came and nothing moved, so this wait of' in said and "all steps ran" in said


def test_an_empty_page_that_stands_still_does_not_end_it(monkeypatch, tmp_path):
    cancels, said = play(monkeypatch, tmp_path, [CLICK, WAIT], (0.1, {"removed": ["e8"]}))
    assert not cancels and "came and nothing moved" not in said


def test_a_button_with_a_new_label_does_not_end_it(monkeypatch, tmp_path):
    s = plan_session(monkeypatch, tmp_path, [])
    old = next(e for e in s.ax.values() if e.get("name") and e.get("frame"))
    assert not play(monkeypatch, tmp_path, [CLICK, WAIT], (0.1, {"changed": [{**old, "name": "Saving"}]}))[0]


def test_it_goes_on_while_the_page_still_changes(monkeypatch, tmp_path):
    monkeypatch.setattr(claude_cli, "LOADED_STILL_S", 1)
    more = [(0.2, new(f"Row {i}", f"e{91 + i}", (5, 520 + 20 * i, 80, 20))) for i in range(8)]
    assert not play(monkeypatch, tmp_path, [CLICK, WAIT], (0.1, new("Anna")), *more)[0]


@pytest.mark.parametrize("plan", [[CLICK, WAIT, CLICK], [CLICK, {**WAIT, "check": {"frontmost_app": "Mail"}}]])
def test_a_wait_before_another_step_or_with_a_check_lasts(monkeypatch, tmp_path, plan):
    assert not [c for c in play(monkeypatch, tmp_path, plan, (0.1, new("Anna")))[0] if "waiting" in c]


def test_a_long_wait_is_meant_as_it_is(monkeypatch, tmp_path):
    monkeypatch.setattr(claude_cli, "PAGE_WAIT_MS", 1000)
    assert not play(monkeypatch, tmp_path, [CLICK, WAIT], (0.1, new("Anna")))[0]
