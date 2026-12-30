"""The short step goes first, and the plan goes on behind it."""
import asyncio
import itertools
import json
import time
from types import SimpleNamespace

import av
import numpy as np
import pytest

import claude_cli
import server
import short
from claude_cli import CUT, View
from test_claude_cli import MAIL, make_session
from test_plan import plan_session, run, sent, turns

END = StopAsyncIteration


def button(name, y=0):
    return {"role": "AXButton", "name": name, "frame": [10, y, 20, 20]}


SCREEN = {"e1": button("Dark"), "e2": button("Night Shift", 40), "e3": button("Pause", 80), "e4": button("Send", 120)}


def click(target, **more):
    return {"action": "click", "target": target, **more}


FIELDS = {"action": "type", "fields": {"e1": "Asha", "e2": "Pune"}}
DRAG = {"action": "drag", "x": 20, "y": 30, "to_x": 300, "to_y": 30}


async def led(monkeypatch, step, plan, after=None, planner_first=False, reply='{"done":true}'):
    """What the task loop gets when the short process answers `step` and the planner writes `plan`."""
    s = SimpleNamespace(ax=dict(SCREEN))
    model = SimpleNamespace(s=s, name="t", acted_steps=0, heard_event=asyncio.Event())
    call, queue = SimpleNamespace(queue=asyncio.Queue(), overtaken=False, frame=None, still=None, task=asyncio.ensure_future(asyncio.sleep(0, reply))), asyncio.Queue()

    async def first_step(model, call):
        await asyncio.sleep(0.05 if planner_first else 0)
        if isinstance(step, Exception):
            raise step
        return step and dict(step)
    monkeypatch.setattr(short, "first_step", first_step)
    monkeypatch.setattr(short, "SETTLE_S", 0)
    task = asyncio.ensure_future(short.lead(model, call, queue))
    if not planner_first:
        for _ in range(20):  # turns of the loop, not time: a busy Mac is late
            await asyncio.sleep(0)
        s.ax, model.acted_steps = {**s.ax, **(after or {})}, 1
    for item in plan:
        queue.put_nowait(item)
    await task
    return [call.queue.get_nowait() for _ in range(call.queue.qsize())], bool(call.overtaken)


@pytest.mark.parametrize("step, plan, after, want", [
    (click("e1"), [click("e1"), click("e2"), END], None, [click("e1"), click("e2"), END]),
    # Its check is still waited for.
    (click("e1"), [click("e1", check={"appears": {}}), END], None, [click("e1"), {"action": "wait", "ms": 1, "check": {"appears": {}}}, END]),
    (click("e1"), [click("e1", once=True, check={"appears": {}}), END], None,
     [click("e1"), {"action": "wait", "ms": 1, "check": {"appears": {}}, "once": True}, END]),
    # Another first step: the plan stays, and the switch already pressed is not pressed again.
    (click("e2"), [click("e1"), click("e2"), END], None, [click("e2"), click("e1"), END]),
    # Pause has become Play, so the plan would undo it.
    ({"action": "key", "keys": ["space"]}, [click("e3"), END], {"e3": button("Play", 80)}, [{"action": "key", "keys": ["space"]}, CUT]),
    # The planner answers or asks instead of acting.
    (click("e1"), [("message", {"done": True}, "hi"), END], None, [click("e1"), CUT]),
    (None, [click("e1"), END], None, [click("e1"), END]),
    (RuntimeError("ended"), [click("e1"), END], None, [click("e1"), END]),
    # A drag to somewhere else is another step.
    ({**DRAG, "to_x": 90}, [{**DRAG, "to_x": 92}, click("e2"), END], None, [{**DRAG, "to_x": 90}, click("e2"), END]),
    ({**DRAG, "to_x": 90}, [DRAG, END], None, [{**DRAG, "to_x": 90}, DRAG, END]),
    # It clicked a field that the plan fills. Another click is compared with the screen as before.
    (click("e1"), [FIELDS, click("e3"), END], {"e9": button("Clear")}, [click("e1"), FIELDS, click("e3"), END]),
    (click("e3"), [FIELDS, END], {"e9": button("Clear")}, [click("e3"), CUT]),
    # What cannot be undone is the planner's.
    (click("e4"), [click("e1"), END], None, [click("e1"), END]),
    ({"action": "key", "keys": ["return"]}, [click("e1"), END], None, [click("e1"), END]),
])
def test_plan_behind_the_short_step(monkeypatch, step, plan, after, want):
    got, overtaken = asyncio.run(led(monkeypatch, step, plan, after))
    assert got == want and overtaken == (CUT in want)


def test_the_plan_ends_at_a_place_that_moved(monkeypatch):
    """The short step took the first of four faint rows no element describes, and the last three moved up."""
    def rows(n):
        picture = np.full((200, 400), 255, np.uint8)
        for y in range(20, 20 + 40 * n, 40):
            picture[y:y + 24, 10:60 + y] = 244
        return SimpleNamespace(image=av.VideoFrame.from_ndarray(picture, format="gray"))

    async def go():
        s = SimpleNamespace(ax={}, frame=rows(4), screen={"x": 0, "y": 0, "width": 400, "height": 200})
        model = SimpleNamespace(s=s, name="t", acted_steps=0, heard_event=asyncio.Event())
        call, plan = SimpleNamespace(queue=asyncio.Queue(), overtaken=False, frame=s.frame, still=None), asyncio.Queue()
        task = asyncio.ensure_future(short.lead(model, call, plan))
        await asyncio.sleep(0.02)
        s.frame, model.acted_steps = rows(3), 1
        for y in (66, 146):
            plan.put_nowait({**DRAG, "y": y, "to_y": 190})
        await task
        return [call.queue.get_nowait() for _ in range(call.queue.qsize())], call.overtaken

    async def first_step(model, call):
        return {**DRAG, "to_y": 190}
    monkeypatch.setattr(short, "first_step", first_step)
    monkeypatch.setattr(short, "SETTLE_S", 0)
    got, overtaken = asyncio.run(go())
    assert [st if st is CUT else st["y"] for st in got] == [30, 66, CUT] and overtaken


def test_a_place_that_moved_after_the_click_on_a_field_ends_the_plan(monkeypatch):
    def rows(n):
        picture = np.full((200, 400), 255, np.uint8)
        for y in range(20, 20 + 40 * n, 40):
            picture[y:y + 24, 10:60 + y] = 120
        return SimpleNamespace(image=av.VideoFrame.from_ndarray(picture, format="gray"))

    async def go():
        s = SimpleNamespace(ax=dict(SCREEN), frame=rows(4), screen={"x": 0, "y": 0, "width": 400, "height": 200})
        model = SimpleNamespace(s=s, name="t", acted_steps=0, heard_event=asyncio.Event())
        call, plan = SimpleNamespace(queue=asyncio.Queue(), overtaken=False, frame=s.frame, still=None), asyncio.Queue()
        task = asyncio.ensure_future(short.lead(model, call, plan))
        await asyncio.sleep(0.02)
        s.frame, model.acted_steps = rows(3), 1
        for item in (FIELDS, {"action": "click", "x": 20, "y": 70}, {"action": "click", "x": 20, "y": 150}, END):
            plan.put_nowait(item)
        await task
        return [call.queue.get_nowait() for _ in range(call.queue.qsize())]

    async def first_step(model, call):
        return click("e1")
    monkeypatch.setattr(short, "first_step", first_step)
    monkeypatch.setattr(short, "SETTLE_S", 0)
    assert asyncio.run(go()) == [click("e1"), FIELDS, {"action": "click", "x": 20, "y": 70}, CUT]


@pytest.mark.parametrize("app", ["Editor", "Nothing by that name"])
def test_an_agents_request_goes_on_behind_the_short_step(monkeypatch, tmp_path, app):
    monkeypatch.setenv("FAKE_DELAY", "0.4")
    s = plan_session(monkeypatch, tmp_path, [{"agents": {"read": "a1"}}, {"agents": {"open": "a1"}}])
    s.model.short, wants = Quick(f"open {app}"), []

    async def act(want):
        wants.append(want)
        return "It asks which roses you like" if "read" in want else {"text": "Opening Garden page."}
    s.agents = SimpleNamespace(act=act, prompt=lambda: "", take_note=lambda: [])

    async def go():
        s.model.start()
        s.instruct("open my garden agent in the editor")
        while not (s.model_task and s.model_task.done()):
            await asyncio.sleep(0.01)
        await s.model.close()
    asyncio.run(asyncio.wait_for(go(), 10))
    assert [st["app"] for m in sent(s, "computer.plan") for st in m["steps"]] == [app]
    assert wants == [{"read": "a1"}, {"open": "a1"}] and sent(s, "agent.message")[-1]["text"] == "Opening Garden page."
    told = turns(tmp_path)[1][1]
    assert app in told and "It asks which roses you like" in told


def test_planner_first(monkeypatch):
    assert asyncio.run(led(monkeypatch, click("e2"), [click("e1"), END], planner_first=True))[0] == [click("e1"), END]


@pytest.mark.parametrize("answer, want", [
    ("click 2", click("e2")), ("`double 1`", click("e1", count=2)), ("click 100 50", {"action": "click", "x": 210, "y": 100}),
    ("drag 1 > 2", {"action": "drag", "target": "e1", "to_target": "e2"}), ("key cmd+Z", {"action": "key", "keys": ["cmd", "z"]}),
    ("open Notes", {"action": "open_app", "app": "Notes"}), ("type 3 eggs", {"action": "type", "text": "3 eggs"}),
    ("claude", None), ("scroll down", None), ("click 9", None), ("click", None), ("I would click 2", None), ("", None)])
def test_answers(answer, want):
    step = short.step_of(answer, ["e1", "e2"], View(10, 0, 2, 2))
    assert step == want
    if step:  # else it does not run, and the plan waits for it
        claude_cli.parse_step(step, 1, SCREEN)


def test_the_list_says_what_is_in_a_frame_of_another_site():
    ad = {"role": "AXImage", "name": "Click Here", "frame": [300, 700, 900, 250], "foreign": True}
    s = SimpleNamespace(ax={"e1": ad, "e2": button("Reload")}, ax_app="Browser", frontmost_app="Browser", ax_window="Aim")
    assert short.listed(s)[1].splitlines()[1:] == ["1 image Click Here (in a frame of another site)", "2 button Reload"]


@pytest.mark.parametrize("quick", [{"action": "click", "x": 60, "y": 32}, {"action": "drag", "target": "e1", "to_x": 60, "to_y": 32}])
@pytest.mark.parametrize("shift", [0, 60])
def test_no_step_goes_to_a_place_on_a_page_that_shifted(monkeypatch, shift, quick):
    def picture(y):
        p = np.full((200, 400), 255, np.uint8)
        p[y:y + 24, 40:80] = 0
        return SimpleNamespace(image=av.VideoFrame.from_ndarray(p, format="gray"))

    async def go():
        s = SimpleNamespace(ax={"e1": button("Card")}, frame=picture(20), screen={"x": 0, "y": 0, "width": 400, "height": 200})
        model = SimpleNamespace(s=s, name="t", acted_steps=0, heard_event=asyncio.Event())
        call, plan = SimpleNamespace(queue=asyncio.Queue(), overtaken=False, frame=s.frame, still=None), asyncio.Queue()

        async def first_step(model, call):
            s.frame = picture(20 + shift)  # an ad came in above it while the short process answered
            return quick
        monkeypatch.setattr(short, "first_step", first_step)
        task = asyncio.ensure_future(short.lead(model, call, plan))
        for _ in range(20):
            await asyncio.sleep(0)
        model.acted_steps = 1
        plan.put_nowait(quick)  # made from the same picture
        plan.put_nowait(END)
        await task
        return [call.queue.get_nowait() for _ in range(call.queue.qsize())]
    monkeypatch.setattr(short, "SETTLE_S", 0)
    assert asyncio.run(go()) == ([CUT] if shift else [quick, END])


def test_a_password_is_not_listed():
    s = SimpleNamespace(ax_app="Safari", frontmost_app=None, ax_window="Sign in", ax={
        "e1": {"role": "AXSecureTextField", "name": "Password", "value": "hunter2"}, "e2": {"role": "AXTextField", "name": "Name", "value": "Asha"}})
    ids, text = short.listed(s)
    assert ids == ["e1", "e2"] and "hunter2" not in text and "2 textfield Name = Asha" in text


def test_the_answer_of_a_stopped_request_is_ended_and_skipped(monkeypatch):
    wrote = []

    async def go():
        out = asyncio.StreamReader()

        async def drain():
            pass

        async def launch(model, prompt):
            return SimpleNamespace(stdout=out, stdin=SimpleNamespace(write=lambda b: wrote.append(json.loads(b)["type"]), drain=drain))
        monkeypatch.setattr(short.judge, "launch", launch)
        p = short.Short()
        one = asyncio.ensure_future(p.ask("one", ""))
        await asyncio.sleep(0.01)
        one.cancel()
        two = asyncio.ensure_future(p.ask("two", ""))
        await asyncio.sleep(0.01)
        for answer in ("click 1", "click 2"):
            out.feed_data((json.dumps({"type": "result", "result": answer}) + "\n").encode())
        return await two
    assert asyncio.run(go()) == "click 2" and wrote == ["user", "control_request", "user"]


class Quick:
    """A short process that answers at once with `answers`."""

    def __init__(self, *answers):
        self.answers, self.asked = list(answers), 0

    def start(self):
        pass

    async def ask(self, text, picture=None):
        self.asked += 1
        return self.answers.pop(0)

    async def close(self):
        pass


def between(monkeypatch, tmp_path, replies, words, quick):
    """The session after `words` came between the short step and the planner's plan, and what the client had to do."""
    monkeypatch.setattr(claude_cli, "SETTLE_MAX_S", 0)
    monkeypatch.setenv("FAKE_DELAY", "0.4")
    s = plan_session(monkeypatch, tmp_path, replies)
    s.model.short = quick

    async def go():
        s.model.start()
        s.instruct("go to the subject line")
        while not sent(s, "computer.plan", "computer.commands"):
            await asyncio.sleep(0.01)
        await asyncio.sleep(0.1)
        assert len(turns(tmp_path)[1]) == 1 and not s.model.calls  # the plan is still being written
        words(s)
        await asyncio.sleep(0.1)
        left = [t for t in asyncio.all_tasks() if "lead" in repr(t.get_coro())]
        while s.model_task and not s.model_task.done():
            await asyncio.sleep(0.01)
        await asyncio.sleep(0.5)  # the reply of the stopped plan is over
        await s.model.close()
        return left
    left = asyncio.run(asyncio.wait_for(go(), 10))
    return s, left, [st.get("target") for m in sent(s, "computer.plan") for st in m["steps"]]


PLAN = {"plan": [{"action": "click", "target": "e3"}, {"action": "type", "text": "wrong"}]}


def test_a_correction_after_the_short_step_ends_the_plan_behind_it(monkeypatch, tmp_path):
    quick = Quick("click 3")
    s, left, targets = between(monkeypatch, tmp_path, [PLAN, {"plan": [{"action": "click", "target": "e4"}]}, {"done": True, "message": "ok"}],
                               lambda s: s.model.hear("no, the body", True), quick)
    assert targets == ["e3", "e4"] and not left and quick.asked == 1
    told = turns(tmp_path)[1][1]
    assert "no, the body" in told and "the user said more" in told and "(steps: Click Subject:)" in told


def test_the_planner_hears_of_a_short_step_it_did_not_write(monkeypatch, tmp_path):
    second = {"action": "click", "target": "e4", "check": {"appears": {"name": "To"}}}
    s, _, targets = between(monkeypatch, tmp_path, [{"plan": [second], "finish": "went to the body"}, {"done": True, "message": "ok"}],
                            lambda s: None, Quick("click 3"))
    assert len(targets) == 2 and targets[0] == "e3"
    told = turns(tmp_path)[1]
    assert len(told) == 2 and "moonwalk did c1 by itself before your reply came: Click Subject: (e3)" in told[1]


def test_the_planner_hears_where_its_click_went(monkeypatch, tmp_path):
    def picture(y):
        p = np.full((720, 1280), 255, np.uint8)
        p[y - 20:y + 20, 600:680] = 60
        return server.Frame(av.VideoFrame.from_ndarray(p, format="gray"), time.monotonic(), 0)
    monkeypatch.setenv("FAKE_DELAY", "0.4")
    s = plan_session(monkeypatch, tmp_path, [{"plan": [{"action": "click", "x": 640, "y": 300}]}, {"done": True, "message": "ok"}])
    s.model.short, s.frame, s.screen = Quick("claude"), picture(300), {"x": 0, "y": 0, "width": 1280, "height": 720}

    async def go():
        s.model.start()
        s.instruct("click the dark box")
        log = tmp_path / "log.jsonl"
        while not (log.exists() and len(log.read_text().splitlines()) >= 2):
            await asyncio.sleep(0.01)
        s.frame = picture(420)
        while s.model_task and not s.model_task.done():
            await asyncio.sleep(0.01)
        await s.model.close()
    asyncio.run(asyncio.wait_for(go(), 10))
    [step] = [st for m in sent(s, "computer.plan") for st in m["steps"]]
    assert abs(step["x"] - 640) <= 3 and abs(step["y"] - 420) <= 3
    assert f"the page had moved since your picture: c1 went to ({step['x']}, {step['y']}), where the same thing was by then" in turns(tmp_path)[1][1]


def test_a_stop_after_the_short_step_ends_both(monkeypatch, tmp_path):
    s, left, targets = between(monkeypatch, tmp_path, [PLAN], lambda s: s.instruct("stop"), Quick("click 3"))
    assert targets == ["e3"] and not left
    assert sent(s, "agent.message")[-1]["text"] == "Stopped."


@pytest.mark.parametrize("answer, want", [
    ("1-2 Ask Leah\n3 Calendar\n- Tell Tom", (["Ask Leah", "Calendar", "Tell Tom"], ["Ask Leah", "Ask Leah", "Calendar"])),
    ("1-3 नेहा को भेजो", (["नेहा को भेजो"], ["नेहा को भेजो"] * 3)),
    ("1-2 Ask Leah", None),
    ("1-2 Ask Leah\n2-3 Calendar", None),
    ("1-4 Ask Leah", None),
    ("1 Ask Leah\n2-3 Ask Leah", None),
    ("- Ask Leah\n1-3 Calendar", None),
    ("Sure, here they are:\n1-3 Calendar", None),
    ("click 4", None),
    ("", None),
])
def test_names_that_do_not_fit_the_steps_are_left_out(answer, want):
    assert short.parts_of(answer, 3) == want


class Names(Quick):
    """Leaves the first step to the planner and keeps what it is asked for names."""

    async def ask(self, text, picture=None):
        if picture is not None:
            return "claude"
        self.asked += 1
        self.text = text
        answer = self.answers.pop(0)
        await asyncio.sleep(answer if isinstance(answer, float) else 0)
        return "" if isinstance(answer, float) else answer


CLICK = {"action": "click", "target": "e3"}
LEAH = {**CLICK, "check": {"window_title_contains": "Leah"}}
DONE = {"done": True, "outcome": "changed", "message": "ok"}


def parts_shown(monkeypatch, tmp_path, replies, quick, **more):
    s = plan_session(monkeypatch, tmp_path, replies, **more)
    s.model.short = quick
    asyncio.run(run(s, "Schreib Leah und trag es ein"))
    shown = [[(p["label"], p["status"]) for p in m.get("parts", [])] for m in sent(s, "agent.status") if m["phase"] != "idle"]
    return s, [v for v, _ in itertools.groupby(shown)]


@pytest.mark.parametrize("fail, second", [(set(), [("Leah schreiben", "done"), ("Kalender", "running")]), ({"c3"}, [("Kalender", "running")])])
def test_the_list_shows_the_parts_and_ticks_only_what_worked(monkeypatch, tmp_path, fail, second):
    quick = Names("1-3 Leah schreiben\n- Kalender", "1 Kalender")
    s, shown = parts_shown(monkeypatch, tmp_path, [{"plan": [CLICK, CLICK, LEAH]}, {"plan": [CLICK]}, DONE], quick, fail=fail)
    first = [("Leah schreiben", "running"), ("Kalender", "pending")]
    assert shown == [[], first, second, second[:-1] + [("Kalender", "done")]]
    assert "Leah schreiben; Kalender" in quick.text
    assert all(not {"at", "part"} & set(st) for m in sent(s, "agent.status") for st in m.get("steps", []))
    s.reset_active()
    s.emit_status("idle", "")
    assert "parts" not in sent(s, "agent.status")[-1]


def test_the_time_of_a_part_counts_from_its_first_step(monkeypatch, tmp_path):
    s = plan_session(monkeypatch, tmp_path, [])
    s.show_steps(["Open", "Click", "Type"])
    s.active_steps[0]["at"] -= 60
    s.step_done()
    s.active_steps[1]["at"] -= 20
    s.name_steps(["Leah", "Kalender"], ["Leah", "Leah", "Kalender"], ["Open", "Click", "Type"])
    leah, calendar = s.parts_now()
    assert 60000 <= leah["elapsed_ms"] < 61000 and "elapsed_ms" not in calendar
    s.step_done()
    leah, calendar = s.parts_now()
    assert calendar["elapsed_ms"] < 1000 and "elapsed_ms" not in leah
    del s.active_steps[2]["at"]
    assert "elapsed_ms" not in s.parts_now()[1]


@pytest.mark.parametrize("plan, answers, asked", [
    ([CLICK, CLICK], ["1-2 Leah\n- Kalender"], 0),
    ([CLICK, CLICK, CLICK], ["1-3 Leah"], 1),
    ([CLICK, CLICK, CLICK], ["1-5 Leah\n- Kalender"], 1),
    ([CLICK, CLICK, CLICK], [5.0], 1),
    (([CLICK] * 5 + [LEAH], "Done."), ["1-3 Leah\n4-6 Kalender"], 0),
])
def test_the_list_keeps_the_steps(monkeypatch, tmp_path, plan, answers, asked):
    monkeypatch.setattr(short, "NAMES_S", 0.05)
    quick = Names(*answers)
    plan = dict(zip(("plan", "finish"), plan)) if isinstance(plan, tuple) else {"plan": plan}
    _, shown = parts_shown(monkeypatch, tmp_path, [plan, DONE], quick)
    assert shown == [[]] and quick.asked == asked


@pytest.mark.parametrize("answer, changes", [("1-2 Leah\n3 Kalender", False), ("1-2 Leah\n3 Kalender\n- Tom", True)])
def test_names_that_come_with_the_last_known_step_need_a_part_after_it(monkeypatch, tmp_path, answer, changes):
    class Late(Names):
        async def ask(self, text, picture=None):
            while picture is None and len(self.s.active_steps) < 3:
                await asyncio.sleep(0)
            return await super().ask(text, picture)
    quick = Late(answer)
    s = plan_session(monkeypatch, tmp_path, [{"plan": [CLICK, CLICK, LEAH]}, DONE])
    s.model.short, quick.s = quick, s
    asyncio.run(run(s, "Schreib Leah und trag es ein"))
    assert quick.asked == 1 and any("parts" in m for m in sent(s, "agent.status")) == changes


def test_only_claude_gets_the_short_process(monkeypatch):
    import acp_cli
    import api
    import codex_cli
    monkeypatch.setattr(short, "ENABLED", True)
    s = make_session(MAIL)
    others = (acp_cli.AcpCLI(s, "agy", {}), codex_cli.CodexCLI(s), api.APIModel(s, "openai", api.APIS["openai"], "m", "k"))
    assert claude_cli.ClaudeCLI(s).short and not any(p.short for p in others)


@pytest.mark.parametrize("quick", [None, ValueError("no answer"), {"action": "click", "x": 300, "y": 150}])
@pytest.mark.parametrize("after, want", [
    ((), (200, 100)),  # as it was
    (((0, 120),), (200, 220)),  # something came in above it
    ((), CUT),  # it is gone
    (((-60, 0), (60, 120)), CUT),  # two that look like it
])
def test_the_first_click_follows_what_was_at_its_place(monkeypatch, quick, after, want):
    def picture(places):
        p = np.full((400, 400), 255, np.uint8)
        for dx, dy in places:
            p[85 + dy:115 + dy, 175 + dx:225 + dx] = 60
            p[95 + dy:105 + dy, 190 + dx:225 + dx] = 160
        return SimpleNamespace(image=av.VideoFrame.from_ndarray(p, format="gray"))

    async def go():
        s = SimpleNamespace(ax={}, frame=picture([(0, 0)]), screen={"x": 100, "y": 50, "width": 400, "height": 400})
        model = SimpleNamespace(s=s, name="t", acted_steps=0, heard_event=asyncio.Event())
        call, plan = SimpleNamespace(queue=asyncio.Queue(), overtaken="", frame=s.frame, still=None), asyncio.Queue()

        async def first_step(model, call):
            if isinstance(quick, Exception):
                raise quick
            return quick
        monkeypatch.setattr(short, "first_step", first_step)
        s.frame = picture(after or ([(0, 0)] if want != CUT else []))
        step, later = {"action": "click", "x": 300, "y": 150}, {"action": "click", "x": 310, "y": 150}
        task = asyncio.ensure_future(short.lead(model, call, plan))
        for _ in range(20 if quick else 0):
            await asyncio.sleep(0)
        for item in (step, later, END):
            plan.put_nowait(item)
        await task
        got = [call.queue.get_nowait() for _ in range(call.queue.qsize())]
        if want == CUT:
            assert got == [CUT] and "looked different" in call.overtaken
        else:
            x, y = got[0]["x"], got[0]["y"]
            assert abs(x - want[0] - 100) <= 3 and abs(y - want[1] - 50) <= 3  # its points are 6 apart
            assert got[1:] == ([CUT] if after else [later, END])  # the later place was on the old page as well
    asyncio.run(go())


PAGE = {"x": 0, "y": 0, "width": 1280, "height": 720}


def cards(*places, off=()):
    """A page with a picture on the left and the same button on the right for each card (number, y)."""
    p = np.full((720, 1280), 250, np.uint8)
    for n, y in places:
        p[y:y + 60, 200:320] = np.random.default_rng(n).integers(0, 200, (60, 120))
        p[y + 12:y + 48, 860:940] = 200 if n in off else 70
        p[y + 24:y + 36, 885:915] = 230
    return SimpleNamespace(image=av.VideoFrame.from_ndarray(p, format="gray"))


@pytest.mark.parametrize("after", [cards((1, 200), (2, 400), off=[1]), cards((2, 250)), cards((2, 170))])
def test_a_click_does_not_go_to_the_same_button_of_another_card(after):
    old, new = short.grey(cards((1, 200), (2, 400)), PAGE), short.grey(after, PAGE)
    assert short.follow({"action": "click", "x": 900, "y": 230}, old, new, PAGE) is None


def led_with(monkeypatch, frame, still, now, *steps, quick=None):
    """What reaches the planner's queue when the screen shows `now` by the time the steps come."""
    async def go():
        s = SimpleNamespace(ax={}, frame=now, screen=PAGE)
        model = SimpleNamespace(s=s, name="t", acted_steps=0, heard_event=asyncio.Event())
        call, plan = SimpleNamespace(queue=asyncio.Queue(), overtaken="", frame=frame, still=still), asyncio.Queue()

        async def first_step(model, call):
            return quick or await asyncio.sleep(9)
        monkeypatch.setattr(short, "first_step", first_step)
        monkeypatch.setattr(short, "STEP_S", 0)
        task = asyncio.ensure_future(short.lead(model, call, plan))
        for _ in range(20 if quick else 0):
            await asyncio.sleep(0)
        for item in (*steps, END):
            plan.put_nowait(item)
        await asyncio.wait_for(task, 5)
        return [call.queue.get_nowait() for _ in range(call.queue.qsize())]
    return asyncio.run(go())


def test_a_place_from_a_picture_newer_than_the_video_is_not_moved(monkeypatch):
    old, new, click = cards((1, 200)), cards((1, 320)), {"action": "click", "x": 900, "y": 350}
    assert led_with(monkeypatch, old, cards((1, 320)), new, click) == [click, END]
    assert led_with(monkeypatch, old, cards((1, 320)), cards((1, 440), (2, 320), off=[2]), click) == [CUT]  # it moved again


def test_a_scroll_goes_out_where_the_page_changed(monkeypatch):
    scroll = {"action": "scroll", "x": 900, "y": 230, "dy": 300}
    assert led_with(monkeypatch, cards((1, 200)), None, cards((2, 320)), scroll) == [scroll, END]


@pytest.mark.parametrize("quick", [None, {"action": "click", "x": 900, "y": 230}])
def test_a_step_that_cannot_be_used_does_not_hang_the_request(monkeypatch, quick):
    bad, page = {"action": "click", "x": "900", "y": 230}, cards((1, 200))
    now = page if quick else cards((1, 320))
    assert led_with(monkeypatch, page, None, now, bad, quick=quick) == ([quick] if quick else []) + [CUT]
