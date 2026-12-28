"""What the planner knows of the time and of what was said before."""
import asyncio
import datetime
import json
import types

import pytest

import claude_cli
import clock
import judge
import memory
import parallel
from test_plan import plan_session, turns

DONE = {"done": True, "message": "ok"}


def at(text):
    return datetime.datetime.fromisoformat(text).timestamp()


@pytest.fixture
def now(monkeypatch):
    """Sets the time that server, telemetry and memory see: now("2026-03-05 14:06")."""
    shown = types.SimpleNamespace(at=at("2026-03-05 13:25"))
    monkeypatch.setattr("time.time", lambda: shown.at)

    def go(text):
        shown.at = at(text)
    return go


def line(text):
    return next((l for l in text.splitlines() if l.startswith("Now: ")), None)


@pytest.mark.parametrize("seconds, words", [(0, "0 s"), (59, "59 s"), (60, "1 min"), (2472, "41 min 12 s"), (3600, "1 h"),
                                            (11100, "3 h 5 min"), (86400, "1 day"), (190800, "2 days 5 h")])
def test_a_duration_in_words(seconds, words):
    assert clock.length(seconds) == words


def test_the_day_is_named_only_when_it_is_another_one():
    now = at("2026-03-05 00:10")
    assert clock.when(at("2026-03-05 00:02"), now) == "00:02, 8 min ago"
    assert clock.when(at("2026-03-04 23:50"), now) == "Wed 4 Mar 2026 23:50, 20 min ago"


def say(s, text):
    s.on_message(json.dumps({"type": "input.text.append", "text": text}))
    return s.model_task


def talk(monkeypatch, tmp_path, now, replies, *said):
    """Runs a talk: `said` holds (time, words). Returns the session and the turns the planner got."""
    s = plan_session(monkeypatch, tmp_path, replies)

    async def scenario():
        s.model.start()
        for time, text in said:
            now(time)
            await say(s, text)
        await s.model.close()
    asyncio.run(scenario())
    return s, turns(tmp_path)[1]


def test_a_turn_says_the_time_and_how_long_ago_the_last_words_were(monkeypatch, tmp_path, now):
    _, (first, second) = talk(monkeypatch, tmp_path, now, [DONE, DONE], ("2026-03-05 13:25", "the paint is on, it dries 30 minutes"),
                              ("2026-03-05 14:06", "how much of it is over?"))
    assert line(first) == "Now: Thu 5 Mar 2026 13:25."
    assert line(second) == ("Now: Thu 5 Mar 2026 14:06. The user's last message before this one: 13:25, 41 min ago. "
                            "Your last reply: 13:25, 41 min ago.")


def test_the_first_turn_after_a_restart_knows_the_last_words(monkeypatch, tmp_path, now):
    s, _ = talk(monkeypatch, tmp_path, now, [DONE], ("2026-03-04 23:50", "water the plants"))
    (tmp_path / "log.jsonl").unlink()
    again = plan_session(monkeypatch, tmp_path, [DONE])
    again.telemetry, again.memory = s.telemetry, s.memory
    now("2026-03-05 00:10")

    async def scenario():
        again.model.start()
        await say(again, "what did I ask last?")
        await again.model.close()
    asyncio.run(scenario())
    assert "The user's last message before this one: Wed 4 Mar 2026 23:50, 20 min ago." in line(turns(tmp_path)[1][0])


def test_a_request_that_waited_keeps_the_time_it_was_said(monkeypatch, tmp_path, now):
    s = plan_session(monkeypatch, tmp_path, [])
    s.user_said.extend([(at("2026-03-05 13:00"), "earlier"), (at("2026-03-05 13:20"), "open Notes")])
    s.said_at = at("2026-03-05 13:20")
    now("2026-03-05 13:25")
    assert s.clock_line() == ("Now: Thu 5 Mar 2026 13:25. This instruction was said 13:20, 5 min ago. "
                              "The user's last message before this one: 13:00, 25 min ago.")
    s.begin_telemetry_request("open Notes", was_queued=True)
    s.begin_telemetry_request("not said by the user", source="watch")
    assert [r["started_at"] for r in s.telemetry.list_requests()["items"]] == [at("2026-03-05 13:25"), at("2026-03-05 13:20")]


def test_words_for_somebody_else_are_no_message_of_the_user(monkeypatch, tmp_path):
    s = plan_session(monkeypatch, tmp_path, [])
    s.user_said.append((1.0, "pass me the salt"))
    s.act_on("no", "", "pass me the salt", None, "a task")
    assert not s.user_said
    s.instruction, s.unsure = "see you later", ["see you later"]
    s.user_said.append((1.0, "see you later"))
    assert s.not_an_instruction() and not s.user_said


def test_a_handover_keeps_the_time_of_each_request():
    log = [{"kind": "turn", "instruction": "order", "last": "none", "app": "Mail", "window": "", "at": at("2026-03-05 13:25")},
           {"kind": "turn", "instruction": "order ink", "last": "none", "app": "Mail", "window": "", "at": at("2026-03-05 13:26")},
           {"kind": "end", "instruction": "order ink", "said": "Ordered."},
           {"kind": "turn", "instruction": "saved before", "last": "none", "app": "", "window": ""}]
    text = claude_cli.handover_text(log)
    assert 'Request: "order ink" (in Mail), Thu 5 Mar 2026 13:25\n' in text and text.endswith('Request: "saved before"')


def record(s, *rows):
    for when, words, reply, *more in rows:
        i = s.telemetry.begin_request(s.id, words, started_at=at(when), source=(more or ["voice"])[0])
        s.telemetry.end_request(i, reply=reply, ended_at=at(when) + 40)


TALK = (("2026-03-03 09:00", "book the dentist for May", "Booked."), ("2026-03-04 18:00", "a video in the room", ""),
        ("2026-03-04 18:30", "a page about dentists", "Look at it.", "watch"), ("2026-03-04 20:00", "write to Ana", "Sent."),
        ("2026-03-05 11:00", "what do dentists earn?", "It depends."))


def test_the_history_step_finds_earlier_words_with_their_times(monkeypatch, tmp_path, now):
    s = plan_session(monkeypatch, tmp_path, [])
    record(s, *TALK)
    now("2026-03-05 14:00")
    assert s.look_back("the dentists", 0, 9e9) == (
        '2 found, newest first\n  Thu 5 Mar 2026 11:00, 3 h ago, the user: "what do dentists earn?" You, 40 s later: "It depends."'
        '\n  Tue 3 Mar 2026 09:00, 2 days 5 h ago, the user: "book the dentist for May" You, 40 s later: "Booked."')
    assert s.look_back("", at("2026-03-04"), at("2026-03-05")).count("the user:") == 1  # neither the room nor the watched page
    assert s.look_back("dentist May ink", 0, 9e9).startswith("1 found")  # the most of the words
    assert s.look_back("ink", 0, 9e9).startswith("nothing was found in the record of earlier requests")
    s.model.log.append({"kind": "forgot", "note": "You book a dentist for May"})
    assert "for May" not in s.look_back("dentist", 0, 9e9)
    s.model.log.append({"kind": "forgot", "note": "It is."})
    assert s.look_back("dentist", 0, 9e9).startswith("1 found")


def test_a_plan_with_only_the_history_step_never_ends_the_task(monkeypatch, tmp_path, now):
    s = plan_session(monkeypatch, tmp_path, [{"plan": [{"action": "history", "words": "ink"}], "finish": "Told you."}, DONE])
    record(s, ("2026-03-05 13:00", "order ink", "Ordered."))

    async def scenario():
        s.model.start()
        await say(s, "when did I last ask for ink?")
        await s.model.close()
    asyncio.run(scenario())
    _, second = turns(tmp_path)[1]
    assert "1 found, newest first" in second and "25 min ago" in second and "when did I last" not in second.partition("1 found")[2].partition("Elements")[0]


def test_after_clearing_nothing_is_found(monkeypatch, tmp_path, now):
    s = plan_session(monkeypatch, tmp_path, [])
    record(s, *TALK)
    s.memory = memory.Memory(tmp_path / "memory.db")
    s.memory.forget_tasks()
    assert s.look_back("", 0, 9e9).startswith("nothing") and "last message" not in s.clock_line()
    s.memory = None
    assert "found, newest" in s.look_back("", 0, 9e9)
    s.telemetry.clear()
    assert s.look_back("", 0, 9e9).startswith("nothing")


@pytest.mark.parametrize("step, want", [
    ({}, ("", 0, float("inf"))), ({"words": "ink", "from": "2026-03-04", "to": "2026-03-04"}, ("ink", at("2026-03-04"), at("2026-03-05"))),
    ({"to": "2026-03-04 18:00"}, ("", 0, at("2026-03-04 18:00")))])
def test_the_span_of_a_history_step(step, want):
    got = claude_cli.parse_action({"action": "history", **step})
    assert (got["words"], got["from"], got["to"]) == want


def test_a_time_that_cannot_be_read_is_refused():
    with pytest.raises(ValueError, match="2026-12-25"):
        claude_cli.parse_action({"action": "history", "from": "yesterday"})


def test_the_judge_knows_the_time(now):
    assert judge.describe().endswith("\nNow: Thu 5 Mar 2026 13:25")


def test_a_history_cleared_by_an_older_version_stays_cleared(monkeypatch, tmp_path, now):
    s = plan_session(monkeypatch, tmp_path, [])
    record(s, *TALK)
    db = memory.Memory(tmp_path / "memory.db").db
    db.execute("PRAGMA user_version = 0")
    now("2026-03-05 14:00")
    s.memory = memory.Memory(tmp_path / "memory.db")
    assert s.look_back("", 0, 9e9).startswith("nothing")
    db.execute("INSERT INTO tasks (instruction, state, at) VALUES ('write to Ana', 'done', ?)", (at("2026-03-04 20:00"),))
    db.execute("PRAGMA user_version = 0")
    s.memory = memory.Memory(tmp_path / "memory.db")
    assert s.look_back("", 0, 9e9).startswith("2 found")


def test_a_parallel_job_does_not_find_what_was_removed(monkeypatch, tmp_path, now):
    s = plan_session(monkeypatch, tmp_path, [])
    record(s, *TALK)
    s.model.log.append({"kind": "forgot", "note": "You book a dentist for May"})
    job = parallel.ParallelJob(s, "when was the dentist?", "voice", None, None, True)
    assert "for May" not in job.view.look_back("dentist", 0, 9e9)


def test_a_removed_note_hides_only_what_says_the_same(monkeypatch, tmp_path, now):
    s = plan_session(monkeypatch, tmp_path, [])
    record(s, ("2026-03-05 11:00", "write to Mira that we meet on Friday", "Sent."))
    s.model.log.append({"kind": "forgot", "note": "Mira is your sister"})
    assert s.look_back("Mira", 0, 9e9).startswith("1 found")


def test_only_the_users_own_request_gets_the_time_of_the_words(monkeypatch, tmp_path, now):
    s = plan_session(monkeypatch, tmp_path, [DONE, DONE])
    s.memory = memory.Memory(tmp_path / "memory.db")
    words = "tell me when the build is done"

    async def scenario():
        s.model.start()
        now("2026-03-05 10:00")
        await say(s, words)
        now("2026-03-05 13:00")
        await s.watch_turn(words, {"wait": {"task": words}, "note": "it is done"})
        await s.model.close()
    asyncio.run(scenario())
    s.begin_telemetry_request(words, source="reopen")
    assert [(r["source"], r["started_at"]) for r in s.telemetry.list_requests()["items"]] == [
        ("reopen", at("2026-03-05 13:00")), ("watch", at("2026-03-05 13:00")), ("typed", at("2026-03-05 10:00"))]


def test_overheard_words_are_no_message_of_the_user_also_when_more_was_said_since(monkeypatch, tmp_path, now):
    s = plan_session(monkeypatch, tmp_path, [])
    s.user_said.extend([(1.0, "pass me the salt"), (4.0, "open Notes")])
    s.instruction, s.unsure = "pass me the salt", ["pass me the salt"]
    assert s.not_an_instruction()
    assert list(s.user_said) == [(4.0, "open Notes")]
