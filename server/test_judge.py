"""Speech heard hands-free while a task runs: what each answer of the judge does, and the judge's own process."""
import asyncio
import collections
import json
import os
import subprocess
import sys
import time
import types

import pytest

import claude_cli
import judge
import local_voice
import memory
import server
import stt
import voice
from test_multitask import paced_session, read_turns, sent, wait_turns

CLICK = '{"plan":[{"action":"click","target":"e1","check":{"contains":"completed"}}],"finish":"played the game"}'
DONE = '{"done":true,"message":"finished the rest"}'


class FakeJudge:
    """Answers from `replies` by what was heard, after `delay` seconds; an exception is raised."""

    def __init__(self, replies, delay=0.0):
        self.replies, self.delay, self.asked = replies, delay, []

    def start(self):
        pass

    def free(self):
        return 3

    async def ask(self, situation, heard):
        self.asked.append((heard, situation))
        await asyncio.sleep(self.delay)
        r = self.replies[heard]
        if isinstance(r, Exception):
            raise r
        return r if isinstance(r, tuple) else (r, "")

    async def close(self):
        pass


@pytest.fixture(autouse=True)
def judged(monkeypatch):
    monkeypatch.setattr(judge, "ENABLED", True)
    monkeypatch.setattr(judge, "playing", lambda: [])


def listening(monkeypatch, tmp_path, replies, answers, delay=0.0, judge_delay=0.0):
    """A session with an open hands-free mic whose first planner reply takes `delay` seconds."""
    s, log = paced_session(monkeypatch, tmp_path, replies, delays={"0": delay})
    s.stt = types.SimpleNamespace(last_dbfs=-20.0, last_decode_ms=1.0, final_ptt=False, ptt=False, final_started=0.0)
    s.judge = FakeJudge(answers, judge_delay)
    return s, log


def kinds(s):
    return [(t["text"], t["kind"]) for t in reversed(s.telemetry.list_transcripts()["items"])]


def drive(s, log, *said, typed=None, wait=0.05):
    """Starts a task, then says each text while it runs, and waits until everything has ended."""
    async def scenario():
        s.model.start()
        s.on_final("Play the game.") if typed is None else s.instruct(typed)
        await wait_turns(log, 1)
        for text in said:
            s.on_partial(text)
            s.on_final(text)
        await asyncio.sleep(wait)
        while s.is_busy() or s.queue:
            await asyncio.wait([s.model_task])
            await asyncio.sleep(0.01)
        await s.model.close()
    asyncio.run(asyncio.wait_for(scenario(), 15))


NOISE = ["ええ。", "Whoops.", "すごい。", "Half of them are blue.", "え。", "Maybe we should have left earlier.",
         "またね、気をつけて、バイバイ。", "なるほど。", "Perhaps."]


def test_speech_for_someone_else_leaves_no_trace(monkeypatch, tmp_path):
    s, log = listening(monkeypatch, tmp_path, [CLICK, DONE], dict.fromkeys(NOISE, "no"), delay=0.4)
    drive(s, log, *NOISE)
    turns = read_turns(log)
    assert len(turns) == 1 and "Instruction: Play the game.\n" in turns[0]["text"]
    assert [m["text"] for m in sent(s, "agent.message")] == ["played the game"]
    assert [m["text"] for m in sent(s, "transcript.final")] == ["", "Play the game."]
    assert not sent(s, "transcript.partial") and not sent(s, "transcript.dropped")
    assert s.model.history == [("Play the game.", "played the game")]
    assert s.telemetry.list_requests()["items"][0]["instruction"] == "Play the game."
    assert [k for k in kinds(s) if k[0] in NOISE] == [(t, "heard_no") for t in NOISE]


@pytest.mark.parametrize("typed", [None, "Play the game."])
def test_a_change_joins_the_running_task(monkeypatch, tmp_path, typed):
    s, log = listening(monkeypatch, tmp_path, [CLICK, DONE], {"The left one.": "change"}, delay=0.4)
    drive(s, log, "The left one.", typed=typed)
    assert "Instruction: Play the game. The left one.\n" in read_turns(log)[1]["text"]
    assert [m["text"] for m in sent(s, "agent.message")] == ["finished the rest"]
    assert len(s.telemetry.list_requests()["items"]) == 1


TWO = '{"plan":[{"action":"click","target":"e1"},\f{"action":"click","target":"e1"}]}'  # the second click is written 0.5 s later


def cut_calls(s):
    return s.telemetry.db.execute("SELECT count(*) FROM model_calls WHERE purpose = 'plan' AND status != 'ok'").fetchone()[0]


@pytest.mark.parametrize("verdict", ["add", "more", RuntimeError("no answer")])
def test_words_that_do_not_make_the_steps_wrong_cut_nothing(monkeypatch, tmp_path, verdict):
    """The running reply is used, and the next call has the words."""
    said = ["Tell me the score.", "And the time.", "And the round."]
    s, log = listening(monkeypatch, tmp_path, [CLICK, DONE], dict.fromkeys(said, verdict), delay=0.4)
    if isinstance(verdict, Exception):  # said with the talk key, so it is for moonwalk
        s.stt.final_ptt = True
    drive(s, log, *said)
    turns = read_turns(log)
    assert len(turns) == 2 and not cut_calls(s)
    assert "Instruction: Play the game. Tell me the score. And the time. And the round.\n" in turns[1]["text"]
    assert "p1 (1 steps): all steps ran" in turns[1]["text"]
    assert [m["text"] for m in sent(s, "agent.message")] == ["finished the rest"]


@pytest.mark.parametrize("answer", ['{"done":true,"message":"It is\f seven.","outcome":"observed"}',
                                    '{"done":true,"message":"It is seven.","outcome":"observed"\f}'])
def test_an_answer_without_the_words_added_meanwhile_is_not_told(monkeypatch, tmp_path, answer):
    s, log = listening(monkeypatch, tmp_path, [answer, DONE], {"And times two.": "add"})
    drive(s, log, "And times two.")
    assert [m["text"] for m in sent(s, "agent.message")] == ["finished the rest"]
    assert len(read_turns(log)) == 2


def test_a_change_takes_the_place_of_the_steps_not_run_yet(monkeypatch, tmp_path):
    s, log = listening(monkeypatch, tmp_path, [TWO, DONE], {"The left one.": "change"})

    async def scenario():
        s.model.start()
        s.on_final("Play the game.")
        while not sent(s, "computer.plan"):
            await asyncio.sleep(0.01)
        s.on_final("The left one.")
        while s.is_busy():
            await asyncio.sleep(0.01)
        await s.model.close()
    asyncio.run(asyncio.wait_for(scenario(), 15))
    after = read_turns(log)[1]["text"]
    assert len(sent(s, "computer.plan")) == 1
    assert "Instruction: Play the game. The left one.\n" in after and "p1 (1 steps): all steps ran" in after
    assert "the rest of your last reply did not run, because the user said more" in after


def test_a_request_for_later_runs_after_the_task(monkeypatch, tmp_path):
    s, log = listening(monkeypatch, tmp_path, [CLICK, DONE], {"My mail.": "after"}, delay=0.4)
    drive(s, log, "My mail.")
    assert "Instruction: My mail.\n" in read_turns(log)[1]["text"]
    assert [m["text"] for m in sent(s, "agent.message")] == ["played the game", "finished the rest"]


def test_the_rest_of_a_sentence_joins_the_request_before_it(monkeypatch, tmp_path):
    """Also when that request still waits for the running task."""
    s, log = listening(monkeypatch, tmp_path, [CLICK, DONE], {"Draw the outline.": "after", "So I can see it.": "more"}, delay=0.4)
    drive(s, log, "Draw the outline.", "So I can see it.")
    turns = read_turns(log)
    assert len(turns) == 2 and "Instruction: Draw the outline. So I can see it.\n" in turns[1]["text"]
    folder = tmp_path / "2"
    folder.mkdir()
    s, log = listening(monkeypatch, folder, [CLICK, DONE], {"Larger, please.": "change", "Not that one.": "more"}, delay=0.4)
    drive(s, log, "Larger, please.", "Not that one.", typed="Play the game.")
    assert "Instruction: Play the game. Larger, please. Not that one.\n" in read_turns(log)[-1]["text"]


NOT = '{"done":true,"message":"not an instruction"}'


@pytest.mark.parametrize("replies, said", [
    ([CLICK, NOT], "played the game"),  # the task had finished when the words came
    (['{"plan":[{"action":"click","target":"e1"}]}', NOT, DONE], "finished the rest"),  # and when it had not
])
def test_a_task_that_acted_never_ends_as_no_instruction(monkeypatch, tmp_path, replies, said):
    s, log = listening(monkeypatch, tmp_path, replies, {"I think.": "add"}, delay=0.4)
    drive(s, log, "I think.", typed="Play the game.")
    assert [m["text"] for m in sent(s, "agent.message")] == [said]
    if len(replies) == 3:
        assert "Instruction: Play the game.\n" in read_turns(log)[2]["text"]


def test_a_stop_that_another_voice_ran_into_is_judged_by_what_was_first_heard(monkeypatch, tmp_path):
    s, log = listening(monkeypatch, tmp_path, [CLICK], {"Stop.": "stop", "We stopped at the lake.": "no"}, delay=0.4)

    async def scenario():
        s.model.start()
        s.on_final("Play the game.")
        await wait_turns(log, 1)
        s.on_partial("Stop.")
        s.on_final("We stopped at the lake.")
        await asyncio.sleep(0.05)
        await s.model.close()
    asyncio.run(asyncio.wait_for(scenario(), 10))
    assert [h for h, _ in s.judge.asked] == ["Stop."]
    assert sent(s, "agent.message")[-1]["text"] == "Stopped."


def test_do_this_instead_keeps_the_stopped_task(monkeypatch, tmp_path):
    s, log = listening(monkeypatch, tmp_path, [CLICK, DONE], {"Forget that, my mail.": "instead"}, delay=0.4)
    drive(s, log, "Forget that, my mail.")
    assert "Instruction: Forget that, my mail.\n" in read_turns(log)[1]["text"]
    assert [u["instruction"] for u in s.unfinished] == ["Play the game."]


@pytest.mark.parametrize("typed", [True, False])
def test_a_correction_that_came_too_late_is_told_what_ran(monkeypatch, tmp_path, typed):
    s, log = listening(monkeypatch, tmp_path, [DONE], {})

    async def scenario():
        s.model.start()
        s.instruction, s.model.history = "Play the game.", [("Play the game.", "Clicked Play.")]
        s.act_on("instead", None, "Keep it closed.", None, "Play the game.", typed=typed)
        await wait_turns(log, 1)
        while s.is_busy():
            await asyncio.sleep(0.01)
        await s.model.close()
    asyncio.run(asyncio.wait_for(scenario(), 10))
    assert "This corrects a request that had already ended with: Clicked Play." in read_turns(log)[0]["text"]


def test_what_a_correction_was_about_is_not_told_with_a_later_request(monkeypatch, tmp_path):
    s, log = listening(monkeypatch, tmp_path, [DONE], {})
    s.memory = memory.Memory(tmp_path / "memory.db")

    async def scenario():
        s.model.start()
        s.instruction, s.model.history = "Play the game.", [("Play the game.", "Clicked Play.")]
        s.act_on("instead", None, "Remember that I play chess only.", None, "Play the game.")
        while s.is_busy():
            await asyncio.sleep(0.01)
        s.instruct("Why is the sky blue?")
        while s.is_busy():
            await asyncio.sleep(0.01)
        await s.model.close()
    asyncio.run(asyncio.wait_for(scenario(), 10))
    assert s.memory.notes() and "This corrects" not in read_turns(log)[0]["text"]


def test_stop_ends_the_task_and_it_can_be_continued(monkeypatch, tmp_path):
    s, log = listening(monkeypatch, tmp_path, [CLICK], {"Arrête tout.": "stop"}, delay=0.4)
    drive(s, log, "Arrête tout.")
    assert not sent(s, "computer.plan")
    assert sent(s, "agent.message")[-1]["text"] == "Stopped."
    assert [u["instruction"] for u in s.unfinished] == ["Play the game."]


@pytest.mark.parametrize("rest, verdict", [("At eight.", "change"), ("At eight.", "more"), ("Go on.", "keep")])
def test_what_follows_an_objection_changes_the_task_instead_of_ending_it(monkeypatch, tmp_path, rest, verdict):
    s, log = listening(monkeypatch, tmp_path, [TWO, DONE], {"No.": "stop", rest: verdict})

    async def scenario():
        s.model.start()
        s.on_final("Play the game.")
        while not sent(s, "computer.plan"):
            await asyncio.sleep(0.01)
        s.on_final("No.")
        await asyncio.sleep(0.4)
        assert len(read_turns(log)) == 1 and s.is_busy()  # no call and no step before the rest is there
        s.on_final(rest)
        while s.is_busy():
            await asyncio.sleep(0.01)
        await asyncio.sleep(0.2)
        await s.model.close()
    monkeypatch.setattr(server, "HOLD_S", 0.8)
    asyncio.run(asyncio.wait_for(scenario(), 15))
    assert len(sent(s, "computer.plan")) == 1
    assert f"Instruction: Play the game. No. {rest}\n" in read_turns(log)[1]["text"]
    assert [m["text"] for m in sent(s, "agent.message")] == ["finished the rest"]


@pytest.mark.parametrize("then, verdict", [(None, None), ("No!", "stop"), ("Nice weather.", "no")])
def test_an_objection_ends_the_task_when_nothing_follows_for_it(monkeypatch, tmp_path, then, verdict):
    monkeypatch.setattr(server, "HOLD_S", 0.3)
    s, log = listening(monkeypatch, tmp_path, [CLICK], {"No.": "stop", then: verdict}, delay=0.6)
    drive(s, log, "No.", *[then] * bool(then))
    assert not sent(s, "computer.plan") and len(read_turns(log)) == 1
    assert [m["text"] for m in sent(s, "agent.message")] == ["Stopped."]


def test_a_request_after_a_stop_does_not_wait_for_what_follows_an_objection(monkeypatch, tmp_path):
    monkeypatch.setattr(server, "HOLD_S", 60)
    s, log = listening(monkeypatch, tmp_path, [CLICK, DONE], {"No.": "stop", "No!": "stop"}, delay=0.4)
    drive(s, log, "No.", "No!")
    assert not s.is_busy() and s.objection.done()


def test_everything_on_the_screen_stands_still_while_an_objection_waits(monkeypatch, tmp_path):
    s, log = listening(monkeypatch, tmp_path, [TWO, DONE], {"No.": "stop", "At eight.": "change"})
    s.channel.silent = True  # the client is in the middle of the first step

    async def scenario():
        s.model.start()
        s.on_final("Play the game.")
        while not s.at_step:
            await asyncio.sleep(0.01)
        s.on_final("No.")
        await asyncio.sleep(0.3)
        plan = sent(s, "computer.plan")[0]["plan_id"]
        assert [m["plan_id"] for m in sent(s, "plan.cancel")][:1] == [plan] and s.is_busy() and not s.at_step
        assert sent(s, "agent.status")[-1]["phase"] == "waiting"
        s.on_final("At eight.")
        while s.is_busy():
            await asyncio.sleep(0.01)
        await s.model.close()
    asyncio.run(asyncio.wait_for(scenario(), 15))
    turn = read_turns(log)[1]["text"]
    assert "Instruction: Play the game. No. At eight.\n" in turn and "c1 click: ended by the user's objection, it can have begun; later" in turn
    assert sum("correction" in m.get("detail", "") for m in sent(s, "agent.status")) == 1


def test_a_question_after_an_objection_is_answered_and_the_task_still_ends(monkeypatch, tmp_path):
    monkeypatch.setattr(server, "HOLD_S", 0.3)
    wait = server.Session.stop_unless_more

    async def late(*args):  # the answer can come before this task has begun
        await asyncio.sleep(0.05)
        await wait(*args)
    monkeypatch.setattr(server.Session, "stop_unless_more", late)
    s, log = listening(monkeypatch, tmp_path, [CLICK], {"No.": "stop", "What time is it?": ("keep", "Ten.")}, delay=0.6)
    drive(s, log, "No.", "What time is it?")
    assert len(read_turns(log)) == 1
    assert [m["text"] for m in sent(s, "agent.message")] == ["Ten."]  # the last line is what the user sees
    assert s.telemetry.list_requests()["items"][0]["status"] == "interrupted"


def test_a_correction_without_a_verdict_keeps_the_task(monkeypatch, tmp_path):
    s, log = listening(monkeypatch, tmp_path, [CLICK, DONE], {"No.": "stop", "At eight.": OSError("gone")}, delay=0.4)
    drive(s, log, "No.", "At eight.")
    assert "Instruction: Play the game. No. At eight.\n" in read_turns(log)[1]["text"]


@pytest.mark.parametrize("said", ["Stop that now.", "No, wait.", "Leave it alone."])
def test_a_stop_word_or_a_whole_sentence_ends_the_task_at_once(monkeypatch, tmp_path, said):
    monkeypatch.setattr(server, "HOLD_S", 60)
    s, log = listening(monkeypatch, tmp_path, [CLICK], {said: "stop"}, delay=0.4)
    drive(s, log, said)
    assert not s.objection and [m["text"] for m in sent(s, "agent.message")] == ["Stopped."]


@pytest.mark.parametrize("answer, want", [(("keep", ""), []), (("keep", "On the second of four levels."), ["On the second of four levels."])])
def test_a_remark_changes_nothing_and_a_question_is_answered_beside_the_task(monkeypatch, tmp_path, answer, want):
    said = "That was the radio, carry on."
    s, log = listening(monkeypatch, tmp_path, [CLICK], {said: answer}, delay=0.4)
    drive(s, log, said)
    assert len(read_turns(log)) == 1
    assert [m["text"] for m in sent(s, "agent.message")] == want + ["played the game"]


def test_no_step_starts_while_the_words_could_mean_stop(monkeypatch, tmp_path):
    """"stop" in a video costs a pause, not the task."""
    s, log = listening(monkeypatch, tmp_path, [CLICK], {"Now stop the recording.": "no"}, delay=0.2, judge_delay=0.6)
    at = {}

    async def scenario():
        loop = asyncio.get_running_loop()
        s.model.start()
        s.on_final("Play the game.")
        await wait_turns(log, 1)
        t0 = loop.time()
        s.on_final("Now stop the recording.")
        while not sent(s, "computer.plan"):
            await asyncio.sleep(0.01)
        at["step"] = loop.time() - t0
        await s.model_task
        await s.model.close()
    asyncio.run(asyncio.wait_for(scenario(), 10))
    assert 0.55 < at["step"] < 1.0
    assert [m["text"] for m in sent(s, "agent.message")] == ["played the game"]


def test_a_partial_that_could_mean_stop_is_judged_before_its_final(monkeypatch, tmp_path):
    s, log = listening(monkeypatch, tmp_path, [CLICK], {"wait": "stop", "Wait, not yet.": "no"}, delay=0.1, judge_delay=0.3)

    async def scenario(final, pause):
        s.model.start()
        s.on_final("Play the game.")
        await wait_turns(log, 1)
        s.on_partial("wait")
        await asyncio.sleep(pause)
        assert not sent(s, "computer.plan")  # the reply came, but its step is held
        t0 = asyncio.get_running_loop().time()
        s.on_final(final)
        while s.is_busy():
            await asyncio.sleep(0.01)
        await s.model.close()
        return asyncio.get_running_loop().time() - t0
    assert asyncio.run(asyncio.wait_for(scenario("Wait.", 0.25), 10)) < 0.2
    assert [h for h, _ in s.judge.asked] == ["wait"] and sent(s, "agent.message")[-1]["text"] == "Stopped."
    folder = tmp_path / "2"
    folder.mkdir()
    s, log = listening(monkeypatch, folder, [CLICK], {"wait": "stop", "Wait, not yet.": "no"}, delay=0.1, judge_delay=0.3)
    asyncio.run(asyncio.wait_for(scenario("Wait, not yet.", 0.25), 10))
    assert [h for h, _ in s.judge.asked] == ["wait", "Wait, not yet."]
    assert sent(s, "agent.message")[-1]["text"] == "played the game"


@pytest.mark.parametrize("trouble", ["late", "failed"])
def test_without_an_answer_only_a_clear_stop_stops(monkeypatch, tmp_path, trouble):
    monkeypatch.setattr(server, "HOLD_S", 0.1)
    monkeypatch.setattr(server, "JUDGE_S", 0.1)
    for said, reply in (("Please stop.", "Stopped."), ("Stop, stop, stop.", "Stopped."), ("ruko", "Stopped."),
                        ("They stopped, so wait a bit there.", "played the game"), ("The blue one.", "played the game")):
        folder = tmp_path / said[:4]
        folder.mkdir()
        answer = "no" if trouble == "late" else RuntimeError("no login")
        s, log = listening(monkeypatch, folder, [CLICK], {said: answer}, delay=0.4,
                           judge_delay=0.3 if trouble == "late" else 0)
        drive(s, log, said, wait=0.2)
        turns = read_turns(log)
        if reply == "Stopped.":
            assert sent(s, "agent.message")[-1]["text"] == reply and len(turns) == 1
        else:  # the task goes on, and the words are not lost: the planner decides about them
            assert reply in [m["text"] for m in sent(s, "agent.message")]
            assert len(turns) == 2 and f"Instruction: {said}" in turns[1]["text"] and said not in turns[0]["text"]


def test_a_slow_answer_costs_a_pause_and_can_still_stop(monkeypatch, tmp_path):
    monkeypatch.setattr(server, "HOLD_S", 0.3)
    s, log = listening(monkeypatch, tmp_path, [CLICK, CLICK], {"Can you wait there?": "stop"}, delay=0.1, judge_delay=0.6)
    at = {}

    async def scenario():
        loop = asyncio.get_running_loop()
        s.model.start()
        s.on_final("Play the game.")
        await wait_turns(log, 1)
        t0 = loop.time()
        s.stop_task = lambda **kw: at.setdefault("stop", loop.time() - t0)
        s.on_final("Can you wait there?")
        while not sent(s, "computer.plan"):
            await asyncio.sleep(0.01)
        at["step"] = loop.time() - t0
        await asyncio.sleep(0.6)
        await s.model.close()
    asyncio.run(asyncio.wait_for(scenario(), 10))
    assert 0.25 < at["step"] < 0.55 < at["stop"] < 0.9


@pytest.mark.parametrize("said", ["止めて、ストップ。", "停下 그만해요", "توقف عن ذلك"])
def test_a_language_the_user_does_not_speak_stops_nothing(monkeypatch, tmp_path, said):
    s, log = listening(monkeypatch, tmp_path, [CLICK], {said: "stop"}, delay=0.3)
    drive(s, log, said)
    assert [m["text"] for m in sent(s, "agent.message")] == ["played the game"]
    monkeypatch.setattr(voice, "LANGUAGES", ("ja", "ko", "zh", "ar"))
    folder = tmp_path / "2"
    folder.mkdir()
    s, log = listening(monkeypatch, folder, [CLICK], {said: "stop"}, delay=0.3)
    drive(s, log, said)
    assert sent(s, "agent.message")[-1]["text"] == "Stopped."


class Heard(str):
    """What stt.py passes on when the recogniser took the words for a language the user does not speak."""
    doubtful = True


@pytest.mark.parametrize("said, verdict, reply", [
    ("We have to stop at the shop.", "stop", "played the game"), ("Open the other one.", "instead", "played the game"),
    ("Stop.", "no", "played the game"), ("Stop.", "stop", "Stopped.")])
def test_doubtful_words_stop_a_task_only_as_a_bare_stop_the_judge_confirms(monkeypatch, tmp_path, said, verdict, reply):
    s, log = listening(monkeypatch, tmp_path, [CLICK], {said: verdict}, delay=0.3)
    drive(s, log, Heard(said))
    assert [m["text"] for m in sent(s, "agent.message")] == [reply]
    assert all("does not speak" in situation for _, situation in s.judge.asked)


def test_judge_and_planner_see_both_readings_of_a_short_word(monkeypatch, tmp_path):
    said = Heard("आगे")
    said.also = "Age."
    s, log = listening(monkeypatch, tmp_path, [CLICK], {said: "no"}, delay=0.3)
    drive(s, log, said)
    assert all('"Age."' in situation for _, situation in s.judge.asked) and s.judge.asked
    heard = []
    s.model.hear, s.is_busy = lambda text, wrong: not heard.append(text), lambda: True
    s.act_on("change", "", said, None, s.instruction)
    assert "Age." in heard[0]
    folder = tmp_path / "2"
    folder.mkdir()
    s, log = listening(monkeypatch, folder, [NOT], {})

    async def scenario():
        s.model.start()
        s.on_final(said)
        await s.model_task
        await s.model.close()
    asyncio.run(asyncio.wait_for(scenario(), 10))
    assert '"Age."' in read_turns(log)[0]["text"]


@pytest.mark.parametrize("said", ["Open Notes.", "Take a screenshot."])
def test_doubtful_words_when_idle_go_to_the_planner_alone(monkeypatch, tmp_path, said):
    monkeypatch.setattr(local_voice, "FAST_PATH", True)
    s, log = listening(monkeypatch, tmp_path, [NOT], {})

    async def scenario():
        s.model.start()
        s.on_partial(Heard(said))
        s.on_final(Heard(said))
        await s.model_task
        await s.model.close()
    asyncio.run(asyncio.wait_for(scenario(), 10))
    assert "does not speak" in read_turns(log)[0]["text"]
    assert not sent(s, "computer.commands", "computer.plan", "agent.message")


def test_a_stop_word_from_an_earlier_utterance_does_not_count_again(monkeypatch, tmp_path):
    s, log = listening(monkeypatch, tmp_path, [CLICK], {"Stop.": "stop", "The lake.": "no"}, delay=0.4)
    s.is_busy = lambda: False

    async def scenario():
        s.early = "Stop.", asyncio.ensure_future(s.ask_judge("Stop.")), asyncio.get_running_loop().create_future()
        s.on_dropped(-60.0, -50.0)
        assert s.early is None
    asyncio.run(asyncio.wait_for(scenario(), 10))


@pytest.mark.parametrize("how", ["talk key", "first after a click"])
def test_speech_that_was_asked_for_is_never_judged_away(monkeypatch, tmp_path, how):
    s, log = listening(monkeypatch, tmp_path, [CLICK, DONE], {"The left one.": "no"}, delay=0.4)

    async def scenario():
        s.model.start()
        s.instruct("Play the game.")
        await wait_turns(log, 1)
        if how == "talk key":
            s.stt.final_ptt = True
        else:
            s.on_message('{"type":"voice.listening","on":true}')
        s.on_final("The left one.")
        await asyncio.sleep(0.05)
        while s.is_busy():
            await asyncio.wait([s.model_task])
            await asyncio.sleep(0.01)
        await s.model.close()
    asyncio.run(asyncio.wait_for(scenario(), 10))
    assert "The left one." in read_turns(log)[1]["text"]
    assert "certainly" in s.judge.asked[0][1]


def test_stop_with_the_talk_key_does_not_wait_for_the_judge(monkeypatch, tmp_path):
    s, log = listening(monkeypatch, tmp_path, [CLICK], {}, delay=0.4)
    s.stt.final_ptt = s.stt.ptt = True
    drive(s, log, "Stop.")
    assert not s.judge.asked and sent(s, "agent.message")[-1]["text"] == "Stopped."


@pytest.mark.parametrize("clicked", [False, True])
def test_idle_speech_the_planner_finds_is_no_instruction_shows_nothing(monkeypatch, tmp_path, clicked):
    monkeypatch.setattr(memory, "PATH", str(tmp_path / "memory.db"))
    s, log = listening(monkeypatch, tmp_path, ['{"done":true,"message":"not an instruction"}'], {})
    s.clicked = clicked

    async def scenario():
        s.model.start()
        s.on_final("Maybe.")
        await s.model_task
        await s.model.close()
    asyncio.run(asyncio.wait_for(scenario(), 10))
    if clicked:
        assert sent(s, "agent.message")
        return
    assert not sent(s, "agent.message") and not s.model.history and not s.recent_done and not s.unfinished
    assert s.memory.tasks() == []
    assert [m["reason"] for m in sent(s, "transcript.dropped")] == ["not_directed"]
    assert "Maybe" not in json.dumps(s.channel.sent)
    assert sent(s, "agent.status")[-1]["phase"] == "listening" and "goal" not in sent(s, "agent.status")[-1]


@pytest.mark.parametrize("reply", [CLICK, '{"done":true,"outcome":"observed","message":"It is noon."}'])
def test_idle_speech_is_shown_once_it_is_taken_as_an_instruction(monkeypatch, tmp_path, reply):
    s, log = listening(monkeypatch, tmp_path, [reply], {}, delay=0.2)
    before = []

    async def scenario():
        s.model.start()
        for text in ("Play", "Play the", "Play the game"):
            s.on_partial(text)
        s.on_final("Play the game.")
        await wait_turns(log, 1)
        before.extend(s.channel.sent)
        await s.model_task
        await s.model.close()
    asyncio.run(asyncio.wait_for(scenario(), 10))
    assert "Play" not in json.dumps(before)
    assert [m["type"] for m in before if m["type"].startswith("transcript")] == ["transcript.partial", "transcript.final"]
    final = {"type": "transcript.final", "text": "Play the game.", "late": True}
    rest = s.channel.sent[len(before):]
    assert rest.count(final) == 1
    at = rest.index(final)
    assert rest[at + 1]["type"] == "agent.status" and rest[at + 1]["goal"] == "Play the game."
    assert not any(m["type"] in ("computer.plan", "agent.message", "agent.message.partial") for m in rest[:at])


@pytest.mark.parametrize("how", ["talk key", "first after a click"])
def test_speech_that_was_asked_for_is_shown_as_it_is_said(monkeypatch, tmp_path, how):
    s, log = listening(monkeypatch, tmp_path, [CLICK], {})
    s.clicked = how != "talk key"
    s.stt.ptt = s.stt.final_ptt = how == "talk key"

    async def scenario():
        s.model.start()
        s.on_partial("Play the")
        s.on_final("Play the game.")
        await s.model_task
        await s.model.close()
    asyncio.run(asyncio.wait_for(scenario(), 10))
    assert [m for m in s.channel.sent if m["type"].startswith("transcript")] == [
        {"type": "transcript.partial", "text": "Play the"}, {"type": "transcript.final", "text": "Play the game."}]


def test_the_situation_names_what_the_judge_needs(monkeypatch, tmp_path):
    s, log = listening(monkeypatch, tmp_path, [CLICK], {"Maybe.": "no", "The left one.": "no"}, delay=0.4)
    monkeypatch.setattr(judge, "playing", lambda: ["QuickTime Player plays sound"])
    s.send({"type": "agent.message", "text": "Which game should I play?"})
    drive(s, log, "Maybe.", "The left one.")
    situation = s.judge.asked[1][1]
    for part in ("Play the game.", "Which game should I play?", "Mail", "New Message", "QuickTime Player plays sound", "Maybe."):
        assert part in situation


def test_the_situation_tells_what_belongs_to_an_earlier_task(monkeypatch, tmp_path):
    """Live failure: "for the town, please write Pune" was taken as done, because the task before had ended with "registered, with Pune"."""
    s, log = listening(monkeypatch, tmp_path, [CLICK], {"Maybe.": "no", "The left one.": "no"}, delay=0.4)
    s.send({"type": "agent.message", "text": "She is registered, with Pune."})
    s.heard_lately.append((time.monotonic(), "No, Pune.", "change"))
    drive(s, log, "Maybe.", "The left one.")
    situation = s.judge.asked[1][1]
    assert 's ago, before this task: "She is registered, with Pune."' in situation
    assert 's before, during an earlier task: "No, Pune." (change)' in situation and 's before: "Maybe."' in situation


FAKE_JUDGE = r'''
import json, os, sys, time
for i, line in enumerate(sys.stdin):
    print(json.dumps({"type": "system", "subtype": "init", "model": "claude-sonnet-5-6"}), flush=True)
    text = json.loads(line)["message"]["content"]
    if "die" in text:
        sys.exit(1)
    if "slow" in text:
        time.sleep(0.4)
    if "early" in text:
        for part in ("st", "op"):
            print(json.dumps({"type": "stream_event", "event": {"type": "content_block_delta", "delta": {"text": part}}}), flush=True)
        time.sleep(0.5)
    reply = "keep: on round two" if "question" in text else "Change." if "blue" in text else "no"
    if "explain" in text:
        reply = "It asks a thing.\n\nkeep: on round two"
    print(json.dumps({"type": "result", "is_error": False, "result": reply, "usage": {"input_tokens": 5}}), flush=True)
'''


def test_the_judges_process(monkeypatch):
    """Answers in order, survives a caller that stopped waiting, and starts again after its process ends."""
    monkeypatch.setattr(claude_cli, "CLAUDE", [sys.executable, "-c", FAKE_JUDGE])

    async def scenario():
        j = judge.Judge()
        j.start()
        out = [await j.ask("", "blue"), await j.ask("", "a question")]
        assert await j.ask("", "explain") == ("keep", "on round two")
        with pytest.raises(TimeoutError):
            await asyncio.wait_for(j.ask("", "slow"), 0.05)
        out.append(await j.ask("", "blue"))
        t0 = asyncio.get_running_loop().time()
        assert await j.ask("", "early") == ("stop", "") and asyncio.get_running_loop().time() - t0 < 0.4
        out.append(await j.ask("", "blue"))  # waits for the end of that turn, and gets its own answer
        with pytest.raises(RuntimeError):
            await j.ask("", "die")
        out.append(await j.ask("", "blue"))
        assert (j.model, j.resolved_model) == ("sonnet", "claude-sonnet-5-6")  # the name the planner's calls are stored under
        await j.close()
        return out
    assert asyncio.run(asyncio.wait_for(scenario(), 10)) == [
        ("change", ""), ("keep", "on round two"), ("change", ""), ("change", ""), ("change", "")]


PMSET = '''   pid 85351(QuickTime Player): [0x1] 00:00:30 PreventUserIdleDisplaySleep named: "com.apple.coremedia.iq.ca.client-1"
   pid 563(coreaudiod): [0x2] 00:00:30 PreventUserIdleSystemSleep named: "com.apple.audio.BuiltInSpeakerDevice.context.preventuseridlesleep"
	Created for PID: 111.
	Resources: audio-out BuiltInSpeakerDevice
   pid 563(coreaudiod): [0x3] 00:00:42 PreventUserIdleSystemSleep named: "com.apple.audio.BuiltInMicrophoneDevice.context.preventuseridlesleep"
	Created for PID: 222.
	Resources: BuiltInMicrophoneDevice
   pid 563(coreaudiod): [0x4] 00:00:42 PreventUserIdleSystemSleep named: "com.apple.audio.BuiltInMicrophoneDevice.context.preventuseridlesleep"
	Created for PID: 333.
	Resources: BuiltInMicrophoneDevice
'''


def test_playing_names_other_apps_that_use_sound():
    names = {111: "QuickTime Player", 222: "moonwalk", 333: "zoom.us"}
    assert judge.sound_users(PMSET, names.get, own={222}) == ["QuickTime Player plays sound", "zoom.us uses the microphone"]


def test_quiet_speech_reaches_the_judge():
    assert stt.MIN_DBFS <= -50


@pytest.mark.parametrize("module", ["server", "judge", "claude_cli"])
def test_each_module_can_be_imported_first(module):
    subprocess.run([sys.executable, "-c", f"import {module}"], cwd=os.path.dirname(judge.__file__), check=True, timeout=60)


def test_speech_queued_during_a_task_that_is_no_instruction_shows_nothing(monkeypatch, tmp_path):
    """The planner finds no instruction in words that were queued after a task: the user gets nothing instead of
    "No actions ran for this instruction."."""
    s, log = listening(monkeypatch, tmp_path, [CLICK, '{"done":true,"message":"not an instruction"}'],
                       {"the corner.": "after"}, delay=0.4)
    drive(s, log, "the corner.")
    said = [m["text"] for m in sent(s, "agent.message")]
    assert "No actions ran for this instruction." not in said and len(said) == 1, said


BROKEN_OFF = '{"done":true,"unfinished":true,"message":"What is wrong with the lamp?"}'


def speak(s, said, gap, after=0.0):
    """Says each text when the request before it has ended, `gap` seconds later, and waits `after` seconds at the end."""
    async def scenario():
        s.model.start()
        for text in said:
            s.on_partial(text)
            s.on_final(text)
            if s.is_busy():
                await s.model_task
            await asyncio.sleep(gap)
        await asyncio.sleep(after)
        await s.model.close()
    asyncio.run(asyncio.wait_for(scenario(), 15))


@pytest.mark.parametrize("clicked", [False, True])
def test_words_that_break_off_show_nothing_and_join_the_next(monkeypatch, tmp_path, clicked):
    s, log = listening(monkeypatch, tmp_path, [BROKEN_OFF, BROKEN_OFF, DONE], {})
    s.stt.final_ptt = clicked
    speak(s, ["The shelf by the, uh", "kitchen is", "too bright."], 0.05)
    assert "Instruction: The shelf by the, uh kitchen is too bright.\n" in read_turns(log)[2]["text"]
    assert [m["text"] for m in sent(s, "agent.message")] == ["finished the rest"] and not sent(s, "agent.message.partial")
    assert s.model.history == [("The shelf by the, uh kitchen is too bright.", "finished the rest")]
    if not clicked:
        assert [m["text"] for m in sent(s, "transcript.final") if m["text"]] == ["The shelf by the, uh kitchen is too bright."]


def test_words_that_break_off_are_asked_about_once_when_nothing_follows(monkeypatch, tmp_path):
    monkeypatch.setattr(server, "MORE_S", 1.5)
    s, log = listening(monkeypatch, tmp_path, [BROKEN_OFF, DONE], {})

    async def scenario():
        s.model.start()
        s.on_final("The shelf by the, uh")
        await s.model_task
        await asyncio.sleep(0.8)
        s.on_partial("Uh")  # still thinking
        await asyncio.sleep(1)
        assert not sent(s, "agent.message") and sent(s, "agent.status")[-1]["phase"] == "listening"
        await asyncio.sleep(1)
        assert [m["text"] for m in sent(s, "agent.message")] == ["What is wrong with the lamp?"]
        await s.model.close()
    asyncio.run(asyncio.wait_for(scenario(), 10))
    assert s.parts is None


def test_stop_listening_also_drops_words_that_broke_off(monkeypatch, tmp_path):
    monkeypatch.setattr(server, "MORE_S", 0.2)
    s, log = listening(monkeypatch, tmp_path, [BROKEN_OFF], {})
    speak(s, ["The shelf by the, uh", "Could you please stop listening now?"], 0.02, after=0.4)
    assert [m["text"] for m in sent(s, "agent.message")] == ["Stopped listening."] and not s.listening


SEND = '{"plan":[{"action":"click","target":"e1"},{"action":"click","target":{"role":"AXButton","name":"Send"},"check":{"contains":"completed"}}],"finish":"sent it"}'


def test_a_change_stops_the_steps_planned_before_it(monkeypatch, tmp_path):
    monkeypatch.setenv("MOONWALK_REVIEW", "off")
    s, log = listening(monkeypatch, tmp_path, [SEND, DONE], {"Hold on, not yet.": "change"}, delay=0.2, judge_delay=0.4)

    async def scenario():
        s.model.start()
        s.on_final("Send it.")
        await wait_turns(log, 1)
        s.on_partial("hold on")
        await asyncio.sleep(0.4)
        s.on_final("Hold on, not yet.")
        t0 = time.monotonic()
        while s.is_busy():
            await asyncio.sleep(0.01)
        assert time.monotonic() - t0 < 2  # the words are judged after 0.8 s; nothing waits longer
        await s.model.close()
    asyncio.run(asyncio.wait_for(scenario(), 10))
    assert not sent(s, "computer.plan")
    turn = read_turns(log)[1]["text"]
    assert "Instruction: Send it. Hold on, not yet.\n" in turn and "was cut short because the user said more" in turn
    assert [m["text"] for m in sent(s, "agent.message")] == ["finished the rest"]


def test_talk_in_the_room_does_not_delay_a_send(monkeypatch, tmp_path):
    monkeypatch.setenv("MOONWALK_REVIEW", "off")
    s, log = listening(monkeypatch, tmp_path, [SEND], {"Is the tea ready?": "no"}, delay=0.2, judge_delay=2)

    async def scenario():
        s.model.start()
        s.on_final("Send it.")
        await wait_turns(log, 1)
        s.on_partial("is the tea")
        s.on_final("Is the tea ready?")
        while len(sent(s, "computer.plan")) < 2:
            await asyncio.sleep(0.01)
        assert not s.heard_lately  # the judge has not answered yet
        while s.is_busy():
            await asyncio.sleep(0.01)
        await s.model.close()
    asyncio.run(asyncio.wait_for(scenario(), 10))


@pytest.mark.parametrize("said, held", [("Stop the timer.", True), ("Okay, stop the timer.", True), ("ruko, timer band karo", True),
                                        ("Wait for the bell.", False), ("We have to stop at the shop.", False)])
def test_words_that_begin_with_stop_hold_the_task_until_the_verdict(monkeypatch, tmp_path, said, held):
    monkeypatch.setattr(server, "HOLD_S", 0.2)
    s, log = listening(monkeypatch, tmp_path, [CLICK, DONE], {}, delay=0.1, judge_delay=0.6)
    s.judge.replies = collections.defaultdict(lambda: "own")

    async def scenario():
        s.model.start()
        s.on_final("Play the game.")
        await wait_turns(log, 1)
        s.on_partial(said)
        await asyncio.sleep(0.4)
        assert bool(sent(s, "computer.plan")) != held
        t0 = time.monotonic()
        s.on_final(said)
        while not sent(s, "computer.plan"):
            await asyncio.sleep(0.01)
        assert time.monotonic() - t0 < 0.5
        while s.is_busy() or s.queue:
            await asyncio.sleep(0.01)
        await s.model.close()
    asyncio.run(asyncio.wait_for(scenario(), 10))
    turns = read_turns(log)
    assert "played the game" in [m["text"] for m in sent(s, "agent.message")] and f"Instruction: {said}" in turns[1]["text"]


@pytest.mark.parametrize("how", ["spoken", "with the key", "typed"])
@pytest.mark.parametrize("said, ends", [("Stop, make the title blue.", True), ("ruko, title neela karo", True), ("रुको, टाइटल नीला करो", True),
                                        ("Wait, the red one.", False), ("They stopped it over there.", False)])
def test_without_a_verdict_a_request_after_stop_takes_the_place_of_the_task(monkeypatch, tmp_path, said, ends, how):
    monkeypatch.setattr(server, "HOLD_S", 0.1)
    monkeypatch.setattr(server, "JUDGE_S", 0.5)
    s, log = listening(monkeypatch, tmp_path, [CLICK, DONE], {said: "own"}, delay=0.2, judge_delay=5)

    async def scenario():
        s.model.start()
        s.on_final("Play the game.")
        await wait_turns(log, 1)
        if how == "typed":
            s.instruct(said)
        else:
            s.stt.final_ptt = how == "with the key"
            s.on_final(said)
        await wait_turns(log, 2)
        while s.is_busy() or s.queue:
            await asyncio.sleep(0.01)
        await s.model.close()
    asyncio.run(asyncio.wait_for(scenario(), 10))
    assert said in read_turns(log)[1]["text"]
    assert ("played the game" in [m["text"] for m in sent(s, "agent.message")]) == (not ends)
    assert bool(sent(s, "computer.plan")) == (not ends)


@pytest.mark.parametrize("partial, final, questions", [
    ("No, the town is Pune.", "No, the town is Pune!", 1),
    ("No, the town is Pune.", "No, the town is Pune, not Nashik.", 2),
    ("The number is 551.", "The number is 5510.", 2),
    ("Take the forest", "Take the forest.", 1),  # not finished, so only the final is asked about
])
def test_the_answer_about_a_partial_counts_only_for_the_same_words(monkeypatch, tmp_path, partial, final, questions):
    s, log = listening(monkeypatch, tmp_path, [CLICK, DONE], {partial: "no", final: "no"} if questions > 1 else {partial: "add", final: "add"},
                       delay=0.4)

    async def scenario():
        s.model.start()
        s.instruct("Play the game.")
        await wait_turns(log, 1)
        s.on_partial(partial)
        await asyncio.sleep(0.05)
        assert not [k for _, k in kinds(s) if k.startswith("heard")]  # nothing happens before the final
        s.on_final(final)
        await asyncio.sleep(0.05)
        while s.is_busy():
            await asyncio.wait([s.model_task])
        await s.model.close()
    asyncio.run(asyncio.wait_for(scenario(), 10))
    assert len(s.judge.asked) == questions
    assert (final, "heard_no" if questions > 1 else "heard_add") in kinds(s)


def test_a_failed_question_about_a_partial_is_asked_again_for_the_final(monkeypatch, tmp_path):
    s, log = listening(monkeypatch, tmp_path, [CLICK, DONE], {"Take the forest.": RuntimeError("gone")}, delay=0.4)

    async def scenario():
        s.model.start()
        s.instruct("Play the game.")
        await wait_turns(log, 1)
        s.on_partial("Take the forest.")
        await asyncio.sleep(0.05)
        s.judge.replies["Take the forest."] = "no"
        s.on_final("Take the forest.")
        await asyncio.sleep(0.05)
        while s.is_busy():
            await asyncio.wait([s.model_task])
        await s.model.close()
    asyncio.run(asyncio.wait_for(scenario(), 10))
    assert ("Take the forest.", "heard_no") in kinds(s)


def test_a_question_about_a_partial_leaves_a_process_for_the_final():
    async def scenario():
        j = judge.Judge(spare=2)
        assert j.free() == 3
        await j.lock.acquire()
        await j.spare.lock.acquire()
        assert j.free() == 1
    asyncio.run(scenario())


WORDS = "And times two."
PLAIN = "It is seven."  # no JSON: a correction turn follows, and after a second one these words are the answer


@pytest.mark.parametrize("bad, told", [(PLAIN, PLAIN), ("{bad", "stopped: invalid model reply (expected one JSON object)")])
@pytest.mark.parametrize("verdict", ["add", "more", "change", "own", "after"])
@pytest.mark.parametrize("typed", [None, "Play the game."])
def test_words_said_while_it_thinks_are_not_lost_with_a_reply_that_ends_the_task(monkeypatch, tmp_path, bad, told, verdict, typed):
    """The correction turn does not have the words, and its answer ends the task."""
    s, log = listening(monkeypatch, tmp_path, [bad, bad, DONE], {WORDS: verdict}, delay=0.3)
    drive(s, log, WORDS, typed=typed)
    turns = read_turns(log)
    assert sum(WORDS in t["text"] for t in turns) == 1
    if verdict == "change":  # this cuts the reply, and the next turn has the words
        assert "Instruction: Play the game. And times two.\n" in turns[1]["text"]
        return
    assert WORDS in turns[-1]["text"] and [m["text"] for m in sent(s, "agent.message")][-1] == "finished the rest"
    if verdict in ("add", "more"):  # they came too late for the task, so they are a request of their own
        assert [m["text"] for m in sent(s, "agent.message")][0] == told
        assert "Instruction: And times two.\n" in turns[-1]["text"]
        assert [asked for asked, _ in s.model.history] == ["Play the game.", WORDS]


def test_several_things_said_while_it_thinks_stay_in_order(monkeypatch, tmp_path):
    said = [WORDS, "Then add one.", "And show it."]
    s, log = listening(monkeypatch, tmp_path, [PLAIN, PLAIN, DONE], dict.fromkeys(said, "add"), delay=0.3)
    drive(s, log, *said)
    assert f"Instruction: {' '.join(said)}\n" in read_turns(log)[-1]["text"]


@pytest.mark.parametrize("judge_delay", [0, 0.1, 0.2, 0.28, 0.3, 0.32, 0.4])
@pytest.mark.parametrize("replies", [[DONE, DONE], [CLICK, DONE], [PLAIN, PLAIN, DONE]])
def test_words_that_arrive_as_the_reply_comes_are_kept(monkeypatch, tmp_path, judge_delay, replies):
    """Whichever is first, the words are in a turn of the planner, once as something new."""
    s, log = listening(monkeypatch, tmp_path, replies, {WORDS: "add"}, delay=0.3, judge_delay=judge_delay)

    async def scenario():
        s.model.start()
        s.on_final("Play the game.")
        await wait_turns(log, 1)
        s.on_final(WORDS)
        while s.is_busy() or s.queue or s.judged:
            await asyncio.sleep(0.01)
        await s.model.close()
    asyncio.run(asyncio.wait_for(scenario(), 15))
    assert WORDS in read_turns(log)[-1]["text"] and not s.model.heard


def test_words_said_while_a_step_runs_are_kept_when_the_next_reply_ends_the_task(monkeypatch, tmp_path):
    s, log = listening(monkeypatch, tmp_path, ['{"plan":[{"action":"click","target":"e1"}]}', PLAIN, PLAIN, DONE], {WORDS: "add"})

    async def scenario():
        s.model.start()
        s.on_final("Play the game.")
        await wait_turns(log, 3)  # the correction turn of the second reply
        s.on_final(WORDS)
        while s.is_busy() or s.queue or s.judged:
            await asyncio.sleep(0.01)
        await s.model.close()
    monkeypatch.setenv("FAKE_DELAYS", json.dumps({"2": 0.3}))
    asyncio.run(asyncio.wait_for(scenario(), 15))
    assert "Instruction: And times two.\n" in read_turns(log)[-1]["text"]


@pytest.mark.parametrize("said, verdict", [("Stop.", "stop"), ("Half of them are blue.", "no")])
def test_a_stop_or_talk_in_the_room_leaves_nothing_to_do_after_such_a_reply(monkeypatch, tmp_path, said, verdict):
    s, log = listening(monkeypatch, tmp_path, [PLAIN, PLAIN, DONE], {WORDS: "add", said: verdict}, delay=0.3)

    async def scenario():
        s.model.start()
        s.on_final("Play the game.")
        await wait_turns(log, 1)
        if verdict == "stop":
            s.on_final(WORDS)
            while WORDS not in s.model.heard:
                await asyncio.sleep(0.01)
        s.on_final(said)
        while s.is_busy() or s.queue or s.judged:
            await asyncio.sleep(0.01)
        await s.model.close()
    asyncio.run(asyncio.wait_for(scenario(), 15))
    assert all(WORDS not in t["text"] and said not in t["text"] for t in read_turns(log))
    assert len(sent(s, "agent.message")) == 1
