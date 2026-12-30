"""What the user and moonwalk agreed to do at a time."""
import asyncio
import types

import pytest

import memory
from test_clock import DONE, at, now, say  # noqa: F401
from test_plan import plan_session, turns

SAY = {"done": True, "outcome": "observed"}
KEEP = {**SAY, "remind": {"about": "take the bread out", "in_min": 30}, "message": "I'll tell you at {time}."}
TOLD = {**SAY, "message": "Take the bread out."}


def session(monkeypatch, tmp_path, replies):
    s = plan_session(monkeypatch, tmp_path, replies)
    s.memory = memory.Memory(tmp_path / "memory.db")
    return s


def told(s):
    return [m["text"] for m in s.channel.sent if m["type"] == "agent.message"]


def run(s, *steps):
    """Does the steps in turn: words the user types, or functions, whose turns are waited for."""
    async def scenario():
        s.model.start()
        for step in steps:
            if isinstance(step, str):
                await say(s, step)
            else:
                step()
                if s.model_task:
                    await asyncio.wait({s.model_task})
        await s.model.close()
    asyncio.run(scenario())


def test_an_agreed_time_is_told_once_when_it_comes(monkeypatch, tmp_path, now):
    s = session(monkeypatch, tmp_path, [KEEP, TOLD])
    run(s, "tell me in half an hour to take the bread out", lambda: now("2026-03-05 13:54"), s.tell_agreed,
        lambda: now("2026-03-05 13:55"), s.tell_agreed, lambda: now("2026-03-05 14:55"), s.tell_agreed)
    assert told(s) == ["I'll tell you at 13:55.", "Take the bread out."]
    _, (first, second) = turns(tmp_path)
    assert "\nAgreed," not in first and "That time has come" in second and "tell me in half an hour" in second
    assert '\nAgreed, still to come: id 1, 13:55, 0 s ago: "take the bread out"\n' in second
    assert not s.memory.agreed()


def test_after_a_restart_it_is_told_late(monkeypatch, tmp_path, now):
    s = session(monkeypatch, tmp_path, [KEEP])
    run(s, "tell me in half an hour to take the bread out")
    (tmp_path / "log.jsonl").unlink()
    again = session(monkeypatch, tmp_path, [TOLD])
    now("2026-03-06 09:00")
    run(again, again.tell_agreed)
    assert 'id 1, Thu 5 Mar 2026 13:55, 19 h 5 min ago: "take the bread out"' in turns(tmp_path)[1][0]
    assert told(again) == ["Take the bread out."]


@pytest.mark.parametrize("remind, want", [
    ({"about": "a", "in_min": 20}, "2026-03-05 13:45"), ({"about": "a", "in_min": 45, "from": "2026-03-05 13:05"}, "2026-03-05 13:50"),
    ({"about": "a", "at": "2026-03-06 09:00"}, "2026-03-06 09:00")])
def test_the_server_works_the_time_out(monkeypatch, tmp_path, now, remind, want):
    s = session(monkeypatch, tmp_path, [])
    s.agree(remind, "ok")
    assert [r["at"] for r in s.memory.agreed()] == [at(want)]


def test_the_time_counts_from_when_the_words_were_said(monkeypatch, tmp_path, now):
    s = session(monkeypatch, tmp_path, [])
    s.said_at = at("2026-03-05 13:20")
    assert s.agree({"about": "a", "in_min": 20}, "At {time}.") == "At 13:40."


@pytest.mark.parametrize("remind", [
    {"about": "a", "at": "2026-03-05 13:00"}, {"about": "a", "in_min": 10, "from": "2026-03-05 13:00"}, {"about": "a"}, {"in_min": 5},
    {"about": "a", "in_min": "soon"}, {"about": "a", "in_min": float("nan")}, {"about": "a", "in_min": 1e300}, {"about": "a", "at": "5 pm"},
    {"about": "a", "at": 5}, {"about": "a", "at": "2026-03-06"}, {"id": 7, "in_min": 5}, {"drop": True}, {"about": "a", "every_min": 0.1}, {"about": "a", "every_min": float("nan")}, "in 5 minutes"])
def test_what_cannot_be_kept_is_said(monkeypatch, tmp_path, now, remind):
    s = session(monkeypatch, tmp_path, [])
    assert s.agree(remind, "I'll tell you at {time}.").startswith("I could not keep that time: ")
    assert not s.memory.agreed()


def test_the_planner_hears_first_what_is_wrong_with_a_time(monkeypatch, tmp_path, now):
    over = {**KEEP, "remind": {"about": "a", "at": "2026-03-05 13:00"}}
    s = session(monkeypatch, tmp_path, [over, {**SAY, "message": "That was 25 minutes ago."}, over, over])
    run(s, "tell me at one", "tell me at one, please")
    assert "that time is over: 13:00, 25 min ago" in turns(tmp_path)[1][1]
    assert told(s) == ["That was 25 minutes ago.", "I could not keep that time: that time is over: 13:00, 25 min ago."]


def test_it_is_changed_and_dropped(monkeypatch, tmp_path, now):
    s = session(monkeypatch, tmp_path, [KEEP, {**SAY, "remind": {"id": 1, "in_min": 20}, "message": "Now at {time}."},
                                        {**SAY, "remind": [{"id": 1, "drop": True}], "message": "Dropped."}])
    kept = []
    run(s, "tell me in half an hour to take the bread out", "make it 20 minutes", lambda: kept.extend(s.memory.agreed()), "cancel that")
    assert [(r["at"], r["about"]) for r in kept] == [(at("2026-03-05 13:45"), "take the bread out")]
    assert told(s) == ["I'll tell you at 13:55.", "Now at 13:45.", "Dropped."] and not s.memory.agreed()


def test_a_reply_without_the_place_for_the_time_shows_it_below(monkeypatch, tmp_path, now):
    s = session(monkeypatch, tmp_path, [])
    assert s.agree(KEEP["remind"], "done") == "13:55: take the bread out"
    assert s.agree([KEEP["remind"], {"about": "eat it", "at": "2026-03-06 09:00"}], "At {time} and {time}.") == "At 13:55 and Fri 6 Mar 09:00."


def test_it_waits_for_a_quiet_moment(monkeypatch, tmp_path, now):
    s = session(monkeypatch, tmp_path, [TOLD])
    s.memory.agree(at("2026-03-05 13:20"), "take the bread out", "")
    started = []
    monkeypatch.setattr(s, "kick_queue", lambda: started.append(len(s.queue)))
    running = types.SimpleNamespace(done=lambda: False, cancelled=lambda: False)
    for name, value in (("judged", {"words"}), ("parts", ["and then"]), ("model_task", running), ("jobs", [1]), ("replied_at", at("2026-03-05 13:25") - 3)):
        with monkeypatch.context() as m:
            m.setattr(s, name, value)
            s.tell_agreed()
            assert not started and not s.queue, name
    s.queue.append(("open Notes", "typed", None))
    s.tell_agreed()
    assert not started
    s.queue.clear()
    s.tell_agreed()
    assert started == [1]


def test_a_stop_of_a_task_keeps_it(monkeypatch, tmp_path, now):
    s = session(monkeypatch, tmp_path, [TOLD])
    s.memory.agree(at("2026-03-05 13:20"), "take the bread out", "")
    run(s, lambda: s.stop_task(everything=True), lambda: now("2026-03-05 13:26"), s.tell_agreed)
    assert told(s) == ["Stopped. Still to come: 13:20, take the bread out.", "Take the bread out."]


def due(s, about="take the bread out", said="tell me", **more):
    s.memory.agree(at("2026-03-05 13:20"), about, said, **more)


def looks(s, now, n=4):
    """Looks n times, a minute apart, and waits for each turn."""
    def look(i):
        now(f"2026-03-05 13:{26 + i}")
        s.tell_agreed()
    run(s, *(lambda i=i: look(i) for i in range(n)))


REMINDER = "This was due at 13:20, 6 min ago: take the bread out. This is only a reminder, I did nothing."
CUT = "press Send. I had begun and was interrupted, so I do not know whether it was finished."


@pytest.mark.parametrize("how", ["stop", "stop all", "replaced"])
def test_a_turn_that_never_began_comes_again(monkeypatch, tmp_path, now, how):
    s = session(monkeypatch, tmp_path, [DONE, TOLD] if how == "replaced" else [TOLD])
    due(s)

    async def scenario():
        s.model.start()
        s.tell_agreed()
        if how == "replaced":
            s.instruct("open Notes", replace=True)
        else:
            s.stop_task(everything=how == "stop all")
        await asyncio.wait({s.model_task})
        assert s.memory.agreed()
        now("2026-03-05 13:26")
        s.tell_agreed()
        await s.model_task
        await s.model.close()
    asyncio.run(scenario())
    assert told(s)[-1] == "Take the bread out." and not s.memory.agreed()


def test_a_stop_that_empties_the_queue_does_not_lose_it(monkeypatch, tmp_path, now):
    s = session(monkeypatch, tmp_path, [TOLD])
    due(s)
    with monkeypatch.context() as m:
        m.setattr(s, "page_first", lambda: True)
        s.tell_agreed()
        s.tell_agreed()
    assert len(s.queue) == 1
    s.end_later()
    looks(s, now, 2)
    assert told(s) == ["Take the bread out."]


@pytest.mark.parametrize("kind, turns_", [("error", 2), ("stopped", 1), ("problem", 1), ("nothing", 1)])
def test_a_turn_that_fails_before_a_step_is_told_once(monkeypatch, tmp_path, now, kind, turns_):
    s, n = session(monkeypatch, tmp_path, []), []
    due(s)

    async def plan(text):
        n.append(1)
        if kind == "error":
            raise ValueError("own fault")
        if kind != "nothing":
            s.send({"type": "agent.message", "text": f"{kind}: no way on", **({"problem": "limit"} if kind == "problem" else {})})
    monkeypatch.setattr(s, "plan_text", plan)
    looks(s, now)
    assert len(n) == turns_ and told(s).count(REMINDER) == 1 and told(s)[-1] == REMINDER
    assert not s.memory.agreed() and not s.kept


@pytest.mark.parametrize("how", ["replaced", "stop", "error", "stopped", "restart"])
def test_an_action_that_was_begun_is_never_started_again(monkeypatch, tmp_path, now, how):
    s, pressed = session(monkeypatch, tmp_path, []), []
    due(s, "press Send", "send it at 13:20")

    async def plan(text):
        if text.startswith("It is time"):
            s.send({"type": "live.plan"})
            pressed.append(memory.Memory(tmp_path / "memory.db").agreed()[0]["begun"])  # on disk before the step
            if how == "error":
                raise ValueError("own fault")
            if how != "stopped":
                await asyncio.sleep(5)
        s.send({"type": "agent.message", "text": "stopped: no way on" if text.startswith("It is time") else "ok"})

    async def scenario(s):
        monkeypatch.setattr(s, "plan_text", plan)
        s.tell_agreed()
        for _ in range(5):
            await asyncio.sleep(0)
        if how == "replaced":
            s.instruct("open Notes", replace=True)
        elif how == "stop":
            s.stop_task()
        elif how == "restart":
            s.closed = True
            s.model_task.cancel()
        await asyncio.wait({s.model_task})
        if how == "restart":
            s = session(monkeypatch, tmp_path, [])
            monkeypatch.setattr(s, "plan_text", plan)
        for minute in (30, 40, 50):
            now(f"2026-03-05 13:{minute}")
            s.tell_agreed()
            if s.model_task:
                await asyncio.wait({s.model_task})
        return s
    s = asyncio.run(scenario(s))
    assert pressed == [1] and len([t for t in told(s) if t.endswith(CUT)]) == 1 and not s.memory.agreed()


def test_no_step_goes_out_when_its_start_cannot_be_written_down(monkeypatch, tmp_path, now):
    s = session(monkeypatch, tmp_path, [])
    s.memory.begin_agreed = lambda id: False
    s.watch_origin = {"agreed": {"id": 1}}
    with pytest.raises(RuntimeError):
        s.send({"type": "computer.commands", "commands": []})
    assert not s.channel.sent


def test_a_row_that_cannot_be_deleted_is_told_once(monkeypatch, tmp_path, now):
    s = session(monkeypatch, tmp_path, [TOLD, TOLD])
    due(s)
    monkeypatch.setattr(s.memory, "end_agreed", lambda id: None)
    looks(s, now)
    assert told(s) == ["Take the bread out."]


def test_a_newer_request_comes_first_and_it_is_told_after_it(monkeypatch, tmp_path, now):
    s = session(monkeypatch, tmp_path, [DONE, TOLD])
    due(s)

    async def scenario():
        s.model.start()
        s.tell_agreed()
        await asyncio.sleep(0)
        s.instruct("open Notes", replace=True)
        await asyncio.wait({s.model_task})
        assert s.memory.agreed()
        now("2026-03-05 13:26")
        s.tell_agreed()
        await s.model_task
        await s.model.close()
    asyncio.run(scenario())
    assert told(s)[-1] == "Take the bread out." and not s.memory.agreed()


def test_beside_a_task_without_an_end_it_is_only_said(monkeypatch, tmp_path, now):
    s = session(monkeypatch, tmp_path, [])
    s.memory.agree(at("2026-03-05 13:25"), "drink", "", 3600)
    s.model_task = types.SimpleNamespace(done=lambda: False)
    s.watch_origin = {"open": True}
    s.tell_agreed()
    s.tell_agreed()
    assert told(s) == ["It is time: drink. This is only a reminder, I did nothing."] and not s.queue
    assert [r["at"] for r in s.memory.agreed()] == [at("2026-03-05 14:25")]


def test_an_agreed_task_that_never_ends_is_not_told_while_it_runs(monkeypatch, tmp_path, now):
    s = session(monkeypatch, tmp_path, [])
    due(s)
    s.model_task = types.SimpleNamespace(done=lambda: False)
    s.watch_origin = {"open": True, "agreed": s.memory.agreed()[0]}
    s.tell_agreed()
    assert not told(s) and s.memory.agreed()


def test_one_that_comes_again_moves_on_by_itself(monkeypatch, tmp_path, now):
    s = session(monkeypatch, tmp_path, [{**KEEP, "remind": {"about": "drink", "every_min": 60}}, TOLD, TOLD])
    run(s, "tell me every hour to drink", lambda: now("2026-03-05 14:25"), s.tell_agreed, lambda: now("2026-03-05 17:00"), s.tell_agreed)
    assert told(s) == ["I'll tell you at 14:25.", "Take the bread out.", "Take the bread out."]
    assert [(r["at"], r["said"]) for r in s.memory.agreed()] == [(at("2026-03-05 17:25"), "tell me every hour to drink")]
    assert s.clock_line().endswith('\nAgreed, still to come: id 1, 17:25, in 25 min and every 1 h: "drink"')


def test_cancel_that_reaches_the_planner_only_when_nothing_can_be_stopped(monkeypatch, tmp_path, now):
    s = session(monkeypatch, tmp_path, [])
    assert not s.may_drop_agreed("cancel that")
    s.memory.agree(at("2026-03-05 14:20"), "take the bread out", "")
    for text in ("Cancel that.", "never mind"):
        assert s.may_drop_agreed(text) and not s.spoken_command(text)
    assert s.spoken_command("Stop.") and s.memory.agreed()
    s.takeover.clear()
    s.after_stop = False
    s.instruct("stop")
    assert told(s) == ["Stopped. Still to come: 14:20, take the bread out."] * 2 and not s.model_task
    s.queue.append(("open Notes", "typed", None))
    assert s.spoken_command("cancel that") and told(s)[-1].startswith("Stopped.") and s.memory.agreed()


def test_a_stop_right_after_the_agreement_takes_it_back(monkeypatch, tmp_path, now):
    s = session(monkeypatch, tmp_path, [KEEP, {**KEEP, "remind": {"about": "press Send", "in_min": 1}}, TOLD])
    run(s, "tell me in half an hour", "press Send in a minute", lambda: s.stop_task(), lambda: now("2026-03-05 13:27"), s.tell_agreed)
    assert told(s)[2:] == ["Stopped. Cancelled: 13:26, press Send."] and [r["id"] for r in s.memory.agreed()] == [1]


def test_the_next_request_hears_that_a_cut_off_action_may_be_done(monkeypatch, tmp_path, now):
    s = session(monkeypatch, tmp_path, [DONE, DONE])
    due(s, "press Send")
    s.memory.begin_agreed(1)
    run(s, "open Drafts", lambda: now("2026-03-05 13:26"), s.tell_agreed, "go on")
    _, (first, second) = turns(tmp_path)
    assert '"press Send" (already begun and then cut off' in first and "already begun" not in second
    assert "do not know whether it was finished" in second


def test_the_turn_that_does_the_action_is_not_told_to_leave_it(monkeypatch, tmp_path, now):
    s = session(monkeypatch, tmp_path, [{"plan": [{"action": "key", "keys": ["cmd", "n"]}]}, TOLD])
    due(s, "write to Bob and press Send", "write to Bob at 13:20")
    run(s, s.tell_agreed)
    _, (first, second) = turns(tmp_path)
    assert "Agreed, still to come: id 1" in second and "already begun" not in second
    assert not s.memory.agreed()


def test_a_later_stop_only_names_what_was_agreed(monkeypatch, tmp_path, now):
    s = session(monkeypatch, tmp_path, [KEEP])
    run(s, "tell me in half an hour", lambda: now("2026-03-05 13:27"), lambda: s.stop_task())
    assert told(s)[-1] == "Stopped. Still to come: 13:55, take the bread out." and s.memory.agreed()


def test_a_secret_is_not_written_down(monkeypatch, tmp_path, now):
    s = session(monkeypatch, tmp_path, [])
    s.memory.agree(at("2026-03-05 14:20"), "the pin is 4821", "tell me the pin is 4821")
    assert "4821" not in str(s.memory.agreed())


def test_the_session_looks_by_itself(monkeypatch, tmp_path, now):
    monkeypatch.setattr("server.AGREED_S", 0.01)
    s = session(monkeypatch, tmp_path, [TOLD])
    s.memory.agree(at("2026-03-05 13:20"), "take the bread out", "")

    async def scenario():
        s.model.start()
        looking = asyncio.ensure_future(s.keep_agreed())
        async with asyncio.timeout(10):
            while not told(s):
                await asyncio.sleep(0.01)
        looking.cancel()
        await s.model.close()
    asyncio.run(scenario())
    assert told(s) == ["Take the bread out."]


def test_an_agreed_time_keeps_an_update_away_only_when_it_is_near(monkeypatch, tmp_path, now):
    s = session(monkeypatch, tmp_path, [KEEP, TOLD])
    used = []
    look = lambda: used.append(s.in_use())
    run(s, look, "tell me in half an hour to take the bread out", look, lambda: now("2026-03-05 13:46"), look,
        lambda: now("2026-03-05 13:55"), s.tell_agreed, look)
    assert used == [False, False, True, False]


@pytest.mark.parametrize("name, value", [
    ("queue", [("open Mail", "text", None)]), ("jobs", [1]), ("later", {("p1", "c1"): {}}), ("asking", [(0, "and then?")]),
    ("parts", ["open the"]), ("kept", [(0, "open Mail", "text", None)]), ("decisions", {"c1": None}), ("judged", 1),
    ("live_task", {"wait": {}, "request": 1})])
def test_what_an_update_waits_for(monkeypatch, tmp_path, name, value):
    s = session(monkeypatch, tmp_path, [])
    assert not s.in_use()
    monkeypatch.setattr(s, name, value)
    assert s.in_use()
