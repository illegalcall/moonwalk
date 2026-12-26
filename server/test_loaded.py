"""A wait that ends its plan after a page load that the client has already waited for."""
import asyncio
import json

import pytest

from test_claude_cli import FakeChannel
from test_plan import fast, plan_session, run, sent, turns  # noqa: F401

DONE = {"done": True, "message": "done", "outcome": "observed"}
CLICK = {"action": "click", "target": "e6"}
WAIT = {"action": "wait", "ms": 700}
LOOK = {"action": "screenshot"}


class Browser(FakeChannel):
    """A client whose clicks open a page. `moving`: how long the window still changes after that."""
    load, moving = "done", 0

    def send(self, raw):
        super().send(raw)
        msg = json.loads(raw)
        if msg["type"] == "computer.plan":
            asyncio.ensure_future(self.run(msg))

    async def run(self, msg):
        tell = lambda kind, **f: self.session.on_message(json.dumps({"type": kind, **f}))
        for st in msg["steps"]:
            await asyncio.sleep(st.get("ms", 0) / 1000)
            page = {"load": {"state": self.load, "ms": 100}} if st["action"] == "click" and self.load else {}
            tell("plan.step_result", plan_id=msg["plan_id"], id=st["id"], ok=True, settle_ms=0, **page)
        tell("plan.completed", plan_id=msg["plan_id"])
        for _ in range(self.moving if msg["steps"][0]["action"] == "click" else 0):
            tell("ax.activity")
            await asyncio.sleep(0.1)


def play(monkeypatch, tmp_path, plan, **client):
    s = plan_session(monkeypatch, tmp_path, [{"plan": plan}, DONE])
    s.channel = Browser()
    s.channel.session = s
    vars(s.channel).update(client)
    asyncio.run(run(s, "open the list"))
    return [st for p in sent(s, "computer.plan", "plan.append") for st in p["steps"]], turns(tmp_path)[1][1]


@pytest.mark.parametrize("plan", [[CLICK, WAIT], [CLICK, WAIT, LOOK]])
def test_a_wait_after_a_loaded_page_ends_at_once_and_claude_is_told(monkeypatch, tmp_path, plan):
    steps, said = play(monkeypatch, tmp_path, plan)
    assert [(st["action"], st.get("ms")) for st in steps[:2]] == [("click", None), ("wait", 0)]
    assert "this wait of 700 ms ended at once" in said


def test_it_goes_on_while_the_page_still_changes(monkeypatch, tmp_path):
    steps, said = play(monkeypatch, tmp_path, [CLICK, WAIT], moving=8)
    assert steps[1]["ms"] <= 100 and "ended at once" not in said


@pytest.mark.parametrize("plan, load", [([CLICK, WAIT], None), ([CLICK, WAIT], "loading"), ([CLICK, WAIT, CLICK], "done"),
                                        ([CLICK, {**WAIT, "check": {"frontmost_app": "Mail"}}], "done")])
def test_any_other_wait_lasts_its_time_from_the_input(monkeypatch, tmp_path, plan, load):
    steps, said = play(monkeypatch, tmp_path, plan, load=load)
    assert 500 < steps[1]["ms"] <= 700 and "ended at once" not in said
