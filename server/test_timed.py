"""Timed steps, a wait that belongs to the click before it, and the pictures of a watch step."""
import asyncio
import json
import time

import pytest

import execution
import server
from claude_cli import parse_plan, parse_step, spread
from test_claude_cli import MAIL
from test_plan import PlanClient, plan_session, run, sent, turns
from test_still import MONITOR, decoded, native, url, with_client

EL = {e["id"]: e for e in MAIL["elements"]}


def steps(*raw, **kw):
    return spread(parse_plan(json.dumps({"plan": list(raw)}), EL, 6)["plan"])


def test_one_step_can_run_at_many_times_and_steps_share_the_clock():
    got = steps({"action": "click", "x": 1, "y": 2, "at_ms": [0, 600, 1200]},
                {"action": "key", "keys": ["space"], "at_ms": [300, 900], "check": {"frontmost_app": "Mail"}},
                {"action": "wait", "ms": 5})
    assert [(s["action"], s.get("at_ms")) for s in got] == [
        ("click", 0), ("key", 300), ("click", 600), ("key", 900), ("click", 1200), ("wait", None)]
    # The check is for the screen after the last timed step.
    assert [bool(s["check"]) for s in got] == [False, False, False, False, True, False]


@pytest.mark.parametrize("bad", [
    {"action": "type", "text": "x", "at_ms": 0}, {"action": "click", "x": 1, "y": 1, "at_ms": "soon"},
    {"action": "click", "x": 1, "y": 1, "at_ms": -1}, {"action": "click", "x": 1, "y": 1, "at_ms": []},
    {"action": "click", "x": 1, "y": 1, "at_ms": [0] * 101}, {"action": "click", "x": 1, "y": 1, "at_ms": True},
    {"action": "watch", "ms": 50}, {"action": "watch", "ms": 500, "frames": 40}, {"action": "watch", "ms": 500, "region": [1, 2, 0, 4]}])
def test_bad_times_are_refused(bad):
    with pytest.raises(ValueError):
        parse_plan(json.dumps({"plan": [bad]}), EL, 6)


class TimedClient(PlanClient):
    """Reports a time 3 ms late for each timed step, and takes an appended wait while `settling`."""
    settling = True

    def send(self, raw):
        msg = json.loads(raw)
        if msg["type"] == "computer.plan" and self.settling and msg["steps"][-1]["action"] == "click" and "at_ms" not in msg["steps"][-1]:
            self.sent.append(msg)
            self.open = msg
            asyncio.get_running_loop().call_later(0.2, self.finish)
        elif msg["type"] == "plan.append":
            self.sent.append(msg)
            if self.settling:
                self.open["steps"] += msg["steps"]
        elif msg["type"] == "computer.plan":
            self.sent.append(msg)
            self.open = msg
            self.finish()
        else:
            super().send(raw)

    def finish(self):
        for st in self.open["steps"]:
            at = {"at_ms": st["at_ms"] + 3} if "at_ms" in st else {}
            self.reply({"type": "plan.step_result", "plan_id": self.open["plan_id"], "id": st["id"], "ok": True, "settle_ms": 0, **at})
        self.reply({"type": "plan.completed", "plan_id": self.open["plan_id"]})

    def reply(self, msg):
        asyncio.get_running_loop().call_soon(self.session.on_message, json.dumps(msg))


def timed_session(monkeypatch, tmp_path, *replies):
    s = plan_session(monkeypatch, tmp_path, list(replies))
    s.channel = TimedClient()
    s.channel.session = s
    return s


DONE = {"done": True, "outcome": "observed", "message": "ok"}


def test_timed_steps_go_out_as_one_plan_and_their_real_times_come_back(monkeypatch, tmp_path):
    s = timed_session(monkeypatch, tmp_path, {"plan": [
        {"action": "click", "x": 9, "y": 9}, {"action": "click", "x": 9, "y": 9, "at_ms": [0, 500, 1000, 1500, 2000, 2500, 3000, 3500]},
        {"action": "key", "keys": ["a"], "at_ms": 3700}, {"action": "key", "keys": ["b"]}]}, DONE)
    asyncio.run(run(s, "tap a steady beat"))
    plans = [[st.get("at_ms") for st in p["steps"]] for p in sent(s, "computer.plan")]
    assert plans == [[None], [0, 500, 1000, 1500, 2000, 2500, 3000, 3500, 3700], [None]]
    said = turns(tmp_path)[1][1]
    assert "really happened at ms 3, 503, 1003" in said and "3703" in said


@pytest.mark.parametrize("settling", [True, False])
def test_a_wait_after_a_click_joins_it_while_it_settles(monkeypatch, tmp_path, settling):
    s = timed_session(monkeypatch, tmp_path, {"plan": [
        {"action": "click", "x": 9, "y": 9}, {"action": "wait", "ms": 500}, {"action": "click", "x": 9, "y": 9, "check": {"frontmost_app": "Mail"}},
        {"action": "wait", "ms": 5}]}, DONE)
    s.channel.settling = settling
    asyncio.run(run(s, "click twice"))
    if settling:
        assert [m["type"] for m in s.channel.sent if any(st.get("ms") == 500 for st in m.get("steps", []))][-1] == "plan.append"
    # Each step ran once, in order, also when the click had ended before the wait came.
    done = [st["label"] for st in s.active_steps]
    assert done == ["Click", "Wait 500 ms", "Click", "Wait 5 ms"]
    assert all(st["status"] == "done" for st in s.active_steps)


def test_a_late_append_runs_the_wait_as_its_own_plan(monkeypatch, tmp_path):
    s = timed_session(monkeypatch, tmp_path, {"plan": [{"action": "click", "x": 9, "y": 9}, {"action": "wait", "ms": 500}]}, DONE)

    class Late(TimedClient):
        def send(self, raw):
            if json.loads(raw)["type"] == "plan.append":  # the client had ended the plan, so it ignores the steps
                self.sent.append(json.loads(raw))
            else:
                super().send(raw)
    s.channel = Late()
    s.channel.session = s
    asyncio.run(run(s, "click and wait"))
    assert [st["action"] for p in sent(s, "computer.plan") for st in p["steps"]] == ["click", "wait"]


def test_watch_pictures_reach_the_planner_with_their_times(monkeypatch):
    w, h, _ = native(MONITOR)
    spot = (MONITOR["x"] + 1000, MONITOR["y"] + 500)

    async def use(c, s):
        step = {"action": "watch", "ms": 1000, "frames": 2, "region": [spot[0] - 200, spot[1] - 100, 400, 200], "check": None, "timeout_ms": 2000}
        plan = asyncio.ensure_future(s.run_plan([step]))
        while not (p := [m for m in s.channel.sent if m["type"] == "computer.plan"]):
            await asyncio.sleep(0)
        st = p[0]["steps"][0]
        for at in (1000, 0):  # they may arrive in any order
            data = native(MONITOR, [(spot[0] + at // 10, spot[1])])[2]
            assert (await c.post(url(st["watch_id"], w, h, MONITOR) + f"&at_ms={at}", data=data)).status == 200
        for m in ({"type": "plan.step_result", "id": st["id"], "ok": True}, {"type": "plan.completed"}):
            s.on_message(json.dumps({**m, "plan_id": p[0]["plan_id"]}))
        await plan
        late = await c.post(url(st["watch_id"], w, h, MONITOR) + "&at_ms=5", data=data)
        first, second = s.model.turn("go", "none"), s.model.turn("go", "none")
        return late.status, first, second

    monkeypatch.setenv("MOONWALK_CLAUDE_FRAMES", "0")
    late, first, second = with_client(use)
    assert late == 404
    pictures = [p for p in first if p["type"] == "image"]
    assert "at ms 0, 1000" in "".join(p.get("text", "") for p in first) and len(pictures) == 2
    assert [p["type"] for p in second] == ["text"]
    for p, x in zip(pictures, (200, 300)):  # the white square, in the region's own points
        img = decoded(p["source"]["data"])
        k = img.shape[1] / 400
        assert img[int(100 * k), int(x * k)].min() > 200


def test_a_plan_that_ends_with_a_watch_never_ends_the_task(monkeypatch, tmp_path):
    s = timed_session(monkeypatch, tmp_path, {"plan": [{"action": "click", "x": 9, "y": 9, "at_ms": 0}, {"action": "watch", "ms": 500, "at_ms": 100}],
                                              "finish": "saw it"}, DONE)
    asyncio.run(run(s, "watch it"))
    assert len(turns(tmp_path)[1]) == 2


def test_a_repeat_is_a_start_an_interval_and_a_count():
    step = parse_step({"action": "click", "x": 5, "y": 5, "at_ms": {"from": 100, "every": 428.6, "count": 4}}, 1, {})
    assert step["at_ms"] == [100, 529, 957, 1386]
    for bad in ({"every": 500}, {"every": 0, "count": 3}, {"every": 500, "count": 0}, {"every": 500, "count": 101},
                {"every": 50000, "count": 3}, {"every": 500, "count": True}):
        with pytest.raises(ValueError):
            parse_step({"action": "click", "x": 5, "y": 5, "at_ms": bad}, 1, {})


def test_timed_steps_do_not_count_toward_the_step_limit(monkeypatch, tmp_path):
    clicks = [{"action": "click", "x": 5, "y": 5, "at_ms": i * 10} for i in range(20)]
    s = timed_session(monkeypatch, tmp_path, {"plan": clicks}, DONE)
    asyncio.run(run(s, "tap"))
    assert [len(p["steps"]) for p in sent(s, "computer.plan")] == [20]
    assert len(parse_plan(json.dumps({"plan": clicks}), {}, 6)["plan"]) == 20


@pytest.mark.parametrize("ok", [
    {}, {"seen": "answer", "ms": 30000}, {"seen": "still", "quiet_ms": 300}, {"seen": "repeat", "times": 3}, {"seen": {"color": "#Ff0010"}, "region": [1, 2, 30, 40]},
    {"seen": {"text": "10"}, "ms": 60000}, {"seen": {"appears": {"name": "Ready"}}}, {"target": "e2"}])
def test_when_waits_for_anything_that_can_be_seen(ok):
    step = parse_step({"action": "when", **ok}, 1, EL)
    assert step["seen"] == ok.get("seen", "change") and step["ms"] == ok.get("ms", 10000)
    assert {k: step[k] for k in ok} == ok


@pytest.mark.parametrize("target, others, name", [
    ("e1", [], "Skip"), ({"role": "AXButton", "name": "Skip in 9"}, [], "Skip"),
    ("e1", ["Skip intro"], "Skip in 9"), ("e2", [], "Close")])
def test_a_click_after_enabled_finds_the_button_under_its_new_name(target, others, name):
    el = {f"e{i}": {"id": f"e{i}", "role": "AXButton", "name": n} for i, n in enumerate(["Skip in 9", "Close", *others], 1)}
    plan = parse_plan(json.dumps({"plan": [
        {"action": "when", "seen": {"enabled": {"name": "Skip"}}}, {"action": "click", "target": target}]}), el, 6)["plan"]
    assert plan[1]["target"] == {"role": "AXButton", "name": name}


@pytest.mark.parametrize("bad", [
    [{"action": "when", "seen": "soon"}], [{"action": "when", "seen": {"color": "red"}}], [{"action": "when", "seen": {"text": " "}}],
    [{"action": "when", "ms": 90000}], [{"action": "when", "seen": "repeat", "times": 1}], [{"action": "when", "region": [1, 2, 3]}],
    [{"action": "when", "seen": {"happens": 1}}], [{"action": "click", "x": 1, "y": 1, "at_interval": 1}],
    [{"action": "when"}, {"action": "click", "x": 1, "y": 1, "at_interval": 1}],
    [{"action": "when", "seen": "repeat"}, {"action": "click", "x": 1, "y": 1, "at_interval": 1}, {"action": "click", "x": 1, "y": 1, "at_ms": 1}],
    [{"action": "when", "seen": "repeat"}, {"action": "click", "x": 1, "y": 1, "at_interval": 1, "at_ms": 1}],
    [{"action": "drag", "target": "seen", "to_x": 1, "to_y": 1}]])
def test_a_when_that_cannot_work_is_refused(bad):
    with pytest.raises(ValueError):
        parse_plan(json.dumps({"plan": bad}), EL, 6)


def test_a_when_step_is_sent_with_all_that_follows_it(monkeypatch, tmp_path):
    s = timed_session(monkeypatch, tmp_path, {"plan": [
        {"action": "key", "keys": ["a"]}, {"action": "click", "x": 9, "y": 9, "at_ms": 0},
        {"action": "when", "region": [0, 0, 50, 50], "seen": "repeat"}, {"action": "click", "target": "seen", "at_interval": {"from": 1, "every": 0.5, "count": 3}},
        {"action": "type", "text": "x"}, {"action": "shortcut", "name": "copy"}]}, DONE)
    asyncio.run(run(s, "follow it"))
    plans = [[(st["action"], st.get("at_interval")) for st in p["steps"]] for p in sent(s, "computer.plan")]
    assert plans == [[("key", None)], [("click", None), ("when", None), ("click", 1), ("click", 1.5), ("click", 2), ("type", None), ("shortcut", None)]]
    assert [st["label"] for st in s.active_steps][2] == "Wait to see regular changes"
    shown = [m for m in sent(s, "agent.status") if m.get("steps")]
    assert all(sum(st["status"] == "running" for st in m["steps"]) <= 1 for m in shown)
    acting = [(m["step_index"], m["step_count"]) for m in shown if any(st["status"] == "running" for st in m["steps"])]
    assert list(dict.fromkeys(acting)) == [(1, 1)] + [(i, 8) for i in range(2, 9)]


@pytest.mark.parametrize("seen, waits", [("answer", 0), ("change", 1)])
def test_the_next_picture_comes_as_soon_as_the_answer_has_settled(monkeypatch, tmp_path, seen, waits):
    s = timed_session(monkeypatch, tmp_path, {"plan": [{"action": "when", "seen": seen}]}, DONE)
    waited = []

    async def observed(*args):
        waited.append(args)
        return True
    s.model.observe_after = observed
    asyncio.run(run(s, "see what comes back"))
    assert len(waited) == waits and len(turns(tmp_path)) == 2


def test_keys_and_a_click_can_be_held_while_timed_steps_run():
    got = steps({"action": "key", "keys": ["Right", "up"], "hold_ms": 1500, "at_ms": 0},
                {"action": "key", "keys": ["space"], "at_ms": [400, 900]}, {"action": "click", "x": 1, "y": 2, "hold_ms": 800})
    assert [(s["action"], s.get("at_ms"), s.get("hold_ms")) for s in got] == [
        ("key", 0, 1500), ("key", 400, None), ("key", 900, None), ("click", None, 800)]
    assert got[0]["keys"] == ["right", "up"]


@pytest.mark.parametrize("bad", [
    {"action": "key", "keys": ["a"], "hold_ms": 10001}, {"action": "key", "keys": ["a"], "hold_ms": 0},
    {"action": "key", "keys": ["a"], "hold_ms": "long"}, {"action": "click", "x": 1, "y": 1, "hold_ms": True},
    {"action": "click", "x": 1, "y": 1, "count": 2, "hold_ms": 100}])
def test_a_hold_that_cannot_work_is_refused(bad):
    with pytest.raises(ValueError):
        parse_plan(json.dumps({"plan": [bad]}), EL, 6)


def test_the_server_waits_for_the_end_of_a_hold(monkeypatch, tmp_path):
    monkeypatch.setattr(execution, "RESULT_TIMEOUT_S", 0.05)
    took = []
    for hold in ({}, {"hold_ms": 600}):
        s = plan_session(monkeypatch, tmp_path, [], silent=True)
        t = time.monotonic()
        asyncio.run(s.run_plan([{"action": "key", "keys": ["a"], "check": None, "timeout_ms": 1, **hold}]))
        took.append(time.monotonic() - t)
        assert sent(s, "plan.cancel")
    assert took[1] - took[0] > 0.5


def test_a_held_key_is_reviewed_like_a_press():
    assert server.needs_review({"action": "key", "keys": ["cmd", "right", "q"], "hold_ms": 500})
    assert not server.needs_review({"action": "key", "keys": ["right", "up"], "hold_ms": 500})
