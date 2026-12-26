"""Looks of a live action: when Claude is asked, what reaches the page, and that nothing runs without a live action."""
import asyncio
import base64
import json
import sys
import time

import av
import numpy as np
import pytest

import claude_cli
import eyes
from test_claude_cli import MAIL, make_session

# Answers each turn with the next of FAKE_SAYS, "-" to a first turn, and writes down what it was asked.
FAKE_CLI = """
import json, os, sys, time
says = json.loads(os.environ["FAKE_SAYS"])
log = open(os.environ["FAKE_LOG"], "a")
n = 0
for line in sys.stdin:
    content = json.loads(line)["message"]["content"]
    text, picture = content[0]["text"], len(content) > 1
    print(json.dumps({"pid": os.getpid(), "text": text, "picture": picture}), file=log, flush=True)
    say = "-"
    if picture:
        say, n = says[min(n, len(says) - 1)], n + 1
    if say == "die":
        sys.exit(1)
    time.sleep(float(os.environ.get("FAKE_S", "0")))
    print(json.dumps({"type": "result", "result": say}), flush=True)
"""


@pytest.fixture
def fake(monkeypatch, tmp_path):
    def says(*words, seconds=0):
        monkeypatch.setattr(claude_cli, "CLAUDE", [sys.executable, "-c", FAKE_CLI])
        monkeypatch.setenv("FAKE_SAYS", json.dumps(words))
        monkeypatch.setenv("FAKE_LOG", str(tmp_path / "log"))
        monkeypatch.setenv("FAKE_S", str(seconds))
    says.turns = lambda: [json.loads(x) for x in (tmp_path / "log").read_text().splitlines()] if (tmp_path / "log").exists() else []
    return says


def picture(light, w=640, h=400):
    a = np.full((h, w, 3), 20, np.uint8)
    a[100:300, 200:440] = light
    return av.VideoFrame.from_ndarray(a, format="rgb24")


async def until(ok, s=5):
    end = time.monotonic() + s
    while not ok():
        assert time.monotonic() < end, "timed out"
        await asyncio.sleep(0.01)


def looking(fake, scenario, **msg):
    sent = []

    async def run():
        e = eyes.Eyes(sent.append, lambda: {"x": 0, "y": 0, "width": 640, "height": 400})
        try:
            e.look({"type": "live.look", "id": "a", "wish": "Say ON when the lamp is on.", "answers": ["ON"], **msg})
            await scenario(e)
        finally:
            await e.close()
    asyncio.run(run())
    return sent


def test_claude_is_asked_only_when_the_picture_changes_and_only_new_answers_are_sent(fake):
    fake("-", "ON", "ON", "-", "ON")
    asked = lambda: sum(t["picture"] for t in fake.turns())

    async def scenario(e):
        for i, light in enumerate((20, 200, 120, 20, 200), 1):
            for _ in range(3):
                e.see(picture(light), time.monotonic())
                await asyncio.sleep(0.01)
            await until(lambda: asked() == i)
            await asyncio.sleep(0.05)
        await asyncio.sleep(0.2)
        assert asked() == 5
    sent = looking(fake, scenario)
    assert [(m["type"], m["id"], m["answer"]) for m in sent] == [("live.seen", "a", "ON")] * 2
    assert all(0 <= m["age_ms"] < 2000 for m in sent)


def test_what_came_and_went_during_a_turn_is_looked_at(fake):
    fake("-", "ON", seconds=0.3)

    async def scenario(e):
        e.see(picture(20), time.monotonic())
        await until(lambda: sum(t["picture"] for t in fake.turns()) == 1)
        for light in (200, 20):  # while the first turn runs
            e.see(picture(light), time.monotonic())
        await until(lambda: sent_now(e))
    sent_now = lambda e: e.looks["a"].last == "ON"
    assert len(looking(fake, scenario)) == 1


def test_another_answer_than_the_allowed_ones_is_not_sent(fake):
    fake("The lamp is off", "on.")

    async def scenario(e):
        for i, light in enumerate((20, 200), 1):
            e.see(picture(light), time.monotonic())
            await until(lambda: sum(t["picture"] for t in fake.turns()) == i)
            await asyncio.sleep(0.05)
    assert [m["answer"] for m in looking(fake, scenario)] == ["ON"]


@pytest.mark.parametrize("said, answers, want", [
    ("-", ["ON"], "-"), ("", ["ON"], "-"), ('"On".', ["ON"], "ON"), ("OFF", ["ON"], None), ("12", ["number"], "12"),
    ("twelve", ["number"], None), ("a red car", [], "a red car"), ("x" * 61, [], None)])
def test_allowed(said, answers, want):
    assert eyes.allowed(said, answers) == want


def test_a_new_process_goes_on_with_what_was_answered(fake, monkeypatch):
    monkeypatch.setattr(eyes, "RENEW_AFTER", 1)
    fake("3")

    async def scenario(e):
        for light in (20, 200):
            e.see(picture(light), time.monotonic())
            await until(lambda: sum(t["picture"] for t in fake.turns()) == (1 if light == 20 else 2))
            await asyncio.sleep(0.05)
    assert len(looking(fake, scenario, answers=["number"])) == 1  # the same count is not sent again
    firsts = [t["text"] for t in fake.turns() if not t["picture"]]
    assert "answers so far" not in firsts[0] and "3 after 0 s" in firsts[1]


def test_a_look_whose_process_keeps_ending_stops_and_says_so(fake):
    fake("die")

    async def scenario(e):
        e.see(picture(200), time.monotonic())  # one picture: each new process looks at it again
        await asyncio.wait_for(e.looks["a"].task, 5)
    assert [m.get("error") for m in looking(fake, scenario)] == ["the look has ended"]
    assert sum(t["picture"] for t in fake.turns()) == eyes.MAX_FAILURES


def test_a_question_is_answered_from_the_last_seconds(fake):
    fake("CABLE ERROR")

    async def scenario(e):
        e.start()
        for light in (20, 200, 20):
            e.see(picture(light), time.monotonic())
        await until(lambda: len(e.memory.tiles) == 3)
        e.look({"id": "q", "ask": "What did the red message say?"})
        await until(lambda: not e.tasks)
    sent = looking(fake, scenario, wish=None)
    assert [(m["id"], m["answer"]) for m in sent] == [("q", "CABLE ERROR")]


def test_a_look_at_the_camera_sees_only_the_camera(fake):
    fake("ON")

    async def scenario(e):
        e.see(picture(20), time.monotonic())
        await asyncio.sleep(0.1)
        assert not e.looks["a"].tiles
        e.see_jpeg("no picture", time.monotonic(), "camera")
        e.see_jpeg(base64.b64encode(claude_cli.jpeg(picture(200))).decode(), time.monotonic(), "camera")
        await until(lambda: e.looks["a"].last == "ON")
    assert len(looking(fake, scenario, **{"from": "camera"})) == 1


def test_a_tile_shows_the_region_and_strips_choose_by_time_or_by_change():
    f = picture(200, 1280, 800)  # two pixels a point
    screen = {"x": 100, "y": 50, "width": 640, "height": 400}
    assert eyes.tile(f, screen, [205, 105, 100, 80]).mean() > 190  # inside the light part
    assert eyes.tile(f, screen, None).shape == (266, 426, 3)
    assert eyes.tile(f, screen, [5000, 5000, 10, 10]).size  # off the screen: its edge
    assert eyes.evenly(list(range(15))) == [0, 2, 4, 6, 8, 10, 12, 14]
    tiles = [(i, i, np.full((18, 32), 200.0 if i in (31, 32) else 20.0)) for i in range(100)]
    assert {31, 99} <= set(eyes.by_change(tiles, 8))


def test_without_a_live_action_nothing_runs(fake):
    """No process, no work on pictures and no message, before a live action, after it, and for a late page."""
    fake("ON")

    async def scenario():
        s = make_session(MAIL)
        s.on_message(json.dumps({"type": "live.look", "id": "a", "wish": "Say ON."}))
        s.on_message(json.dumps({"type": "live.picture", "jpeg": ""}))
        assert s.eyes is None and not fake.turns()
        s.start_eyes()
        e, s.screen = s.eyes, {"x": 0, "y": 0, "width": 640, "height": 400}
        s.on_message(json.dumps({"type": "live.look", "id": "a", "wish": "Say ON.", "answers": ["ON"]}))
        e.see(picture(200), time.monotonic())
        await until(lambda: e.looks["a"].last == "ON")
        running = await asyncio.gather(*e.launched)
        assert len(running) == 2  # the look's and a spare
        s.live_plan({"type": "live.plan", "uses": ["seen"]})
        assert s.eyes is e and e.looks  # the page that runs goes on while the next is written
        s.on_message(json.dumps({"type": "live.state", "on": False}))
        assert s.eyes is None
        await asyncio.wait_for(asyncio.gather(*(p.wait() for p in running)), 5)
        n = len(fake.turns())
        s.on_message(json.dumps({"type": "live.look", "id": "b", "wish": "Say ON."}))
        await asyncio.sleep(0.1)
        assert len(fake.turns()) == n and s.eyes is None
        await s.close()
    asyncio.run(scenario())


class Agent:
    """Another agent's planner: answers `says` in turn, each after `seconds`."""
    proc = rules = None

    def __init__(self, says, seconds=0):
        self.says, self.seconds, self.asked, self.closed = list(says), seconds, [], 0

    def start(self, prime=True):
        pass

    async def call(self, content):
        self.asked.append(content)
        await asyncio.sleep(self.seconds if len(content) > 1 else 0)
        return self.says.pop(0) if len(content) > 1 else "-"

    async def close(self):
        self.closed += 1


@pytest.mark.parametrize("seconds, off, answer", [(0, False, {"answer": "ON"}), (0.3, False, {"error": "the look has ended"}),
                                                  (0, True, {"error": "no looks with this agent"})])
def test_another_agent_watches_or_ends_quietly(monkeypatch, seconds, off, answer):
    monkeypatch.setattr(eyes, "SLOW_S", 0.1)
    monkeypatch.setattr(eyes.judge, "launch", None)  # Claude is not started
    made, sent = [], []

    async def scenario():
        e = eyes.Eyes(sent.append, make=lambda room: made.append(Agent(["-", "ON"], seconds)) or made[-1], off=off)
        e.start()
        e.look({"id": "a", "wish": "Say ON when the lamp is on.", "answers": ["ON"]})
        for light in (20, 200):
            await asyncio.sleep(0.05)
            e.see(picture(light), time.monotonic())
        await until(lambda: sent)
        await e.close()
    asyncio.run(asyncio.wait_for(scenario(), 10))
    assert len(sent) == 1 and answer.items() <= sent[0].items()
    assert all(a.closed == 1 for a in made) and (not made if off else made[0].system_prompt() == eyes.PROMPT)
