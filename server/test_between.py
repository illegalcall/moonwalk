"""A request slipped into a task that has no end of its own: it is done in between, and the task always goes on."""
import asyncio
import json
import time

import pytest

from test_live import ON
from test_queue import (BLUE, CLICK, LAMP, OSLO, SEND, WHEN, Desk, cli_logs_the_turn, desk, drive, note, quiet, says, told,  # noqa: F401
                        until, waits)

GAME = "Press the bell each time it rings, until I say stop."
DROP = "No, forget the bell. " + LAMP
AGAIN = {"plan": [SEND, WHEN]}  # SEND is a press of the bell; the wait lasts until bloom()
PAGE = {"action": "page", "title": "Bell", "how": "", "uses": ["screen"], "steps": ["click"], "html": "<script>ring</script>"}
RUNS = {"done": True, "message": "I press the bell now."}
RESUME = {"plan": [{"action": "open_app", "app": "Mail"}, {"action": "resume"}], "finish": "Pressing the bell again."}


@pytest.fixture(autouse=True)
def page_state(monkeypatch):
    """The client tells when a page starts and ends. `pages` holds (time, html), "" for an end."""
    old_send, old_init = Desk.send, Desk.__init__

    def send(self, raw):
        msg = json.loads(raw)
        starts = [st["html"] for st in msg["steps"] if st["action"] == "live"] if msg["type"] == "computer.plan" else []
        for html in [""] if msg["type"] == "live.stop" else starts:
            self.pages.append((time.monotonic(), html))
            self.tell("live.state", **{k: v for k, v in ON.items() if k != "type"} | {"on": bool(html)})
        old_send(self, raw)

    def init(self):
        old_init(self)
        self.pages = []
    monkeypatch.setattr(Desk, "send", send)
    monkeypatch.setattr(Desk, "__init__", init)


def happened(s):
    """What was clicked and told, in order: "bell", "lamp" or the words."""
    return [x for m in s.channel.sent for x in (
        ["lamp" if st["target"] == "e6" or "Attach" in str(st["target"]) else "bell" for st in m["steps"] if st["action"] == "click"]
        if m["type"] == "computer.plan" else [m["text"]] if m["type"] == "agent.message" else [])]


def blue(s):
    return lambda: "The lamp is blue." in told(s)


def presses(s):
    return happened(s).count("bell")


async def end(s):
    s.stop_task(everything=True)
    await until(lambda: not s.is_busy())


@pytest.mark.parametrize("typed", [False, True])
@pytest.mark.parametrize("busy", ["waits", "thinks", "clicks"])
def test_the_task_goes_on_after_the_request_in_between(desk, tmp_path, busy, typed):
    first = {"waits": AGAIN, "thinks": AGAIN, "clicks": {"plan": [SEND] * 6}}[busy]
    s = desk({GAME: {"replies": [first, AGAIN], "delay": 0.3 if busy == "thinks" else 0}, LAMP: BLUE}, {LAMP: "between"})
    s.channel.slow = 0.1 if busy == "clicks" else 0.02

    async def scenario():
        s.instruct(GAME)
        await until(waits(s) if busy == "waits" else s.is_busy if busy == "thinks" else lambda: s.channel.ran)
        s.on_message(json.dumps({"type": "input.text.append", "text": LAMP})) if typed else s.on_final(LAMP)
        await until(blue(s))
        before = presses(s)
        await until(lambda: presses(s) > before)
        await end(s)
    drive(s, scenario)
    order = happened(s)
    at = order.index("lamp")
    assert order[at:at + 4] == ["lamp", "lamp", "The lamp is blue.", "bell"], order
    assert "goes on" not in " ".join(told(s)) and any("It has no end of its own" in n for n in note(tmp_path, GAME))


@pytest.mark.parametrize("runs_on", [True, False])
def test_a_page_stops_for_the_request_in_between_and_comes_back_as_it_was(desk, tmp_path, runs_on):
    """`runs_on`: the task is over and only its page runs."""
    after = RUNS if runs_on else {"plan": [WHEN]}
    s = desk({GAME: {"replies": [{"plan": [PAGE]}, after, RESUME, RUNS]}, LAMP: BLUE}, {LAMP: "between"})

    async def scenario():
        s.instruct(GAME)
        await until((lambda: s.channel.pages and not s.is_busy()) if runs_on else waits(s))
        s.on_final(LAMP)
        await until(blue(s))
        await until(lambda: len(s.channel.pages) == 3)
        await quiet(s)
        assert s.live_page["html"] == PAGE["html"] and s.live.get("on")
        await end(s)
    drive(s, scenario)
    (_, start), (off, stop), (on, again) = s.channel.pages[:3]
    assert (start, stop, again) == (PAGE["html"], "", PAGE["html"])
    acted = [t for t, _, a in s.channel.ran if a == "click"]
    assert len(acted) == 2 and all(off < t < on for t in acted), "the page could not click while the other request worked"
    assert '{"action":"resume"}' in next(n for n in note(tmp_path, GAME) if "Go on with" in n)


def test_a_question_does_not_stop_the_page(desk):
    s = desk({GAME: {"replies": [{"plan": [PAGE]}, RUNS]}, OSLO: says("460 km.")}, {OSLO: "ask"})

    async def scenario():
        s.instruct(GAME)
        await until(lambda: s.channel.pages and not s.is_busy())
        s.on_final(OSLO)
        await until(lambda: "460 km." in told(s))
        await quiet(s)
        assert len(s.channel.pages) == 1 and s.live.get("on")
    drive(s, scenario)


@pytest.mark.parametrize("third", ["own", "after"])
def test_a_third_request_comes_before_the_task_goes_on(desk, third):
    s = desk({GAME: {"replies": [AGAIN]}, LAMP: {**BLUE, "delay": 0.3}, OSLO: {**says("460 km."), "delay": 0.2}}, {LAMP: "between", OSLO: third})

    async def scenario():
        s.instruct(GAME)
        await until(waits(s))
        s.on_final(LAMP)
        await until(lambda: s.active_goal == LAMP)
        s.on_final(OSLO)
        await until(lambda: "460 km." in told(s))
        await until(lambda: presses(s) == 2)
        order = happened(s)
        assert order.index("The lamp is blue.") < (at := order.index("bell", 1))
        assert third == "own" or order.index("460 km.") < at, order
        await until(waits(s))
        s.on_final(LAMP)  # and once more: a task that went on is known to have no end
        await until(lambda: told(s).count("The lamp is blue.") == 2)
        await until(lambda: presses(s) == 3)
        await end(s)
    drive(s, scenario)


@pytest.mark.parametrize("page", [False, True])
@pytest.mark.parametrize("how", ["words", "button", "everything"])
def test_a_stop_ends_the_request_in_between_and_a_second_one_the_task_too(desk, how, page):
    replies = [{"plan": [PAGE]}, {"plan": [WHEN]}, RESUME, {"plan": [WHEN]}] if page else [AGAIN]
    s = desk({GAME: {"replies": replies}, LAMP: {"replies": [{"plan": [CLICK, {**WHEN, "ms": 2900}]}]}}, {LAMP: "between"})

    def goes_on():
        return sum(bool(html) for _, html in s.channel.pages) == 2 if page else presses(s) == 2

    async def scenario():
        s.instruct(GAME)
        await until(waits(s))
        s.on_final(LAMP)
        await until(lambda: "lamp" in happened(s))
        s.channel.stop_button() if how == "button" else s.stop_task(everything=how == "everything")
        if how == "everything":
            await asyncio.sleep(0.6)
            assert not goes_on() and not s.is_busy() and not s.queue
            return
        await until(goes_on)
        s.stop_task()
        await until(lambda: not s.is_busy())
        await asyncio.sleep(0.3)
        assert not s.is_busy() and not s.queue and not s.live.get("on")
    drive(s, scenario)


@pytest.mark.parametrize("moment", ["it is written", "it was sent", "it runs"])
def test_a_stop_ends_a_page_the_mac_has_not_told_of(desk, moment):
    s = desk({GAME: {"replies": [{"plan": [PAGE]}, {"plan": [WHEN]}], "delay": 0.3 if moment == "it is written" else 0}})
    tell = s.channel.tell

    def late(kind, **fields):
        asyncio.get_running_loop().call_later(0.1 if kind == "live.state" else 0, lambda: tell(kind, **fields))
    s.channel.tell = late

    async def scenario():
        s.instruct(GAME)
        if moment == "it is written":
            await asyncio.sleep(0.1)
            assert s.is_busy()
        else:
            await until(lambda: s.live.get("on") if moment == "it runs" else s.channel.pages)
        assert bool(s.live.get("on")) == (moment == "it runs")
        s.stop_task()
        await asyncio.sleep(0.6)
        assert not s.is_busy() and not s.live.get("on")
    drive(s, scenario)
    assert [html for _, html in s.channel.pages if html] == ([] if moment == "it is written" else [PAGE["html"]])


def test_words_that_drop_the_task_end_it_and_its_page(desk):
    s = desk({GAME: {"replies": [{"plan": [PAGE]}, {"plan": [WHEN]}]}, DROP: BLUE}, {DROP: "instead"})

    async def scenario():
        s.instruct(GAME)
        await until(waits(s))
        s.on_final(DROP)
        await until(blue(s))
        await quiet(s)
        await asyncio.sleep(0.3)
        assert not s.is_busy() and not s.live.get("on")
    drive(s, scenario)
    assert [html for _, html in s.channel.pages] == [PAGE["html"], ""]


@pytest.mark.parametrize("judged", ["instead", "between"])
@pytest.mark.parametrize("steps_first", [False, True])
def test_words_that_drop_a_page_that_runs_alone_end_it(desk, tmp_path, steps_first, judged):
    lamp = {"plan": [CLICK, CLICK], "finish": "The lamp is blue."}
    replies = [lamp, {**BLUE["replies"][1], "stop_waiting": [1]}] if steps_first else [{"stop_waiting": [1], **lamp}, BLUE["replies"][1]]
    s = desk({DROP: {"replies": replies}, GAME: {"replies": [{"plan": [PAGE]}, RUNS]}}, {DROP: judged})

    async def scenario():
        s.instruct(GAME)
        await until(lambda: s.channel.pages and not s.is_busy())
        s.on_final(DROP)
        await until(blue(s))
        await quiet(s)
        assert not s.live.get("on") and not s.queue
    drive(s, scenario)
    assert (f'1. "{GAME}" (moonwalk stops it' in note(tmp_path, DROP)[0]) == (judged == "between")
    assert [html for _, html in s.channel.pages] == [PAGE["html"], ""]


def test_a_change_of_the_page_keeps_its_task(desk, tmp_path):
    faster = "Press it faster."
    s = desk({faster: {"replies": [{"plan": [{"action": "page", "change": [["ring", "ring()"]]}]}, says("Faster now.")["replies"][0]]}, LAMP: BLUE,
              GAME: {"replies": [{"plan": [PAGE]}, RUNS, RESUME, RUNS]}}, {faster: "change", LAMP: "own"})

    async def scenario():
        s.instruct(GAME)
        await until(lambda: s.channel.pages and not s.is_busy())
        s.on_final(faster)
        await until(lambda: "Faster now." in told(s))
        await quiet(s)
        s.on_final(LAMP)
        await until(lambda: len(s.channel.pages) == 4)
        await quiet(s)
        assert "ring()" in s.live_page["html"]
    drive(s, scenario)
    turn = next(n for n in note(tmp_path, GAME) if "Go on with" in n)
    assert json.dumps(GAME) in turn and faster in turn


@pytest.mark.parametrize("stopped", [True, False])
def test_two_tasks_without_an_end_do_not_take_the_mouse_from_each_other(desk, stopped):
    """The later one runs; the first goes on when that one is stopped, or its loop ends."""
    s = desk({GAME: {"replies": [AGAIN]}, LAMP: {"replies": [{"plan": [PAGE]}, RUNS]}}, {LAMP: "between"})

    async def scenario():
        s.instruct(GAME)
        await until(waits(s))
        s.on_final(LAMP)
        await until(lambda: s.channel.pages and not s.is_busy())
        await asyncio.sleep(0.3)
        assert not s.is_busy() and s.live.get("on") and presses(s) == 1
        if stopped:
            s.on_message(json.dumps({"type": "input.text.append", "text": "stop"}))
        else:
            s.channel.tell("live.state", **{k: v for k, v in ON.items() if k != "type"} | {"on": False})
        await until(lambda: presses(s) == 2)
        await until(waits(s))
        s.on_message(json.dumps({"type": "input.text.append", "text": "stop"}))
        await until(lambda: not s.is_busy())
        await asyncio.sleep(0.3)
        assert not s.is_busy() and not s.queue
    drive(s, scenario)


def test_a_request_before_the_page_is_back_does_not_lose_it(desk):
    s = desk({GAME: {"replies": [{"plan": [PAGE]}, RUNS, {"plan": [WHEN]}, RESUME, RUNS]}, LAMP: BLUE}, {LAMP: "between"})

    async def scenario():
        s.instruct(GAME)
        await until(lambda: s.channel.pages and not s.is_busy())
        s.on_final(LAMP)
        await until(waits(s))  # it goes on, but its page does not run yet
        s.on_final(LAMP)
        await until(lambda: len(s.channel.pages) == 3)
        await quiet(s)
        assert s.live_page["html"] == PAGE["html"] and told(s).count("The lamp is blue.") == 2
    drive(s, scenario)
