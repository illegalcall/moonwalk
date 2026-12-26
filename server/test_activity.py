"""The line in the mic's glass: what each action is called, and when the server says it."""
import asyncio

import pytest

import server
from test_claude_cli import make_session
from test_judge import CLICK, listening
from test_multitask import paced_session, sent, wait_turns
from test_plan import MAIL

ELS = {e["id"]: e for e in MAIL["elements"]}


@pytest.mark.parametrize("cmd, kind, text", [
    ({"action": "open_url", "url": "https://www.wikipedia.org/"}, "open", "Opening wikipedia.org"),
    ({"action": "open_url", "url": "https://www.google.com/search?q=speed+of+sound"}, "search", "Searching for speed of sound"),
    ({"action": "open_url", "url": "https://www.youtube.com/results?search_query=a"}, "search", "Searching for a"),
    ({"action": "open_url", "url": "https://a-very-long-name-of-a-host.example.com/"}, "open", "Opening a page"),
    ({"action": "open_app", "app": "Notes"}, "open", "Opening Notes"),
    ({"action": "read_text"}, "read", "Reading the page"),
    ({"action": "screenshot"}, "look", "Looking"),
    ({"action": "click", "target": {"name": "Send"}}, "click", "Clicking Send"),
    ({"action": "click", "target": {"name": "Add this person to the list"}}, "click", "Clicking"),
    ({"action": "click", "target": "gone"}, "click", "Clicking"),
    ({"action": "click", "x": 4, "y": 5}, "click", "Clicking"),
    ({"action": "type", "text": "a secret"}, "type", "Typing"),
    ({"action": "type", "text": "wikipedia.org"}, "type", "Typing wikipedia.org"),
    ({"action": "type", "text": "https://www.wikipedia.org/wiki?a=b"}, "type", "Typing wikipedia.org"),
    ({"action": "type", "text": "See wikipedia.org"}, "type", "Typing"),
    ({"action": "key", "keys": ["cmd", "c"]}, "type", "Copying"),
    ({"action": "scroll", "dy": 300}, "scroll", "Scrolling"),
    ({"action": "wait", "ms": 500}, "wait", "Waiting"),
    ({"action": "drag", "x": 1, "y": 1, "to_x": 5, "to_y": 5}, "click", "Dragging"),
    ({"action": "drag", "points": [[1, 1], [2, 2]]}, "draw", "Drawing"),
    ({"action": "annotate"}, "draw", "Drawing"),
    ({"action": "create_artifact"}, "write", "Writing"),
    ({"action": "move_window"}, "work", "Working"),
])
def test_what_an_action_is_called(cmd, kind, text):
    assert server.activity(cmd, ELS) == {"kind": kind, "text": text}


def test_a_name_is_short():
    assert server.activity({"action": "click", "target": {"name": "one two three"}})["text"] == "Clicking one two three"
    assert server.activity({"action": "click", "target": {"name": "one two three four"}})["text"] == "Clicking"


def test_a_shortcut_is_never_shown(monkeypatch, tmp_path):
    s, _ = paced_session(monkeypatch, tmp_path, [])
    s.active_phase = "acting"
    s.runs({"action": "key", "keys": ["cmd", "l"]})
    assert lines(s) == ["Working"]
    s.runs({"action": "open_app", "app": "Safari"})
    s.runs({"action": "key", "keys": ["cmd", "l"]})
    s.runs({"action": "type", "text": "wikipedia.org"})
    s.runs({"action": "key", "keys": ["return"]})
    assert lines(s) == ["Working", "Opening Safari", "Typing wikipedia.org"]


def lines(s):
    """The activities in the order they were sent, each once."""
    out = []
    for m in sent(s, "agent.status"):
        a = m.get("activity")
        if a and (not out or out[-1] != a["text"]):
            out.append(a["text"])
    return out


def test_the_line_follows_what_runs(monkeypatch, tmp_path):
    s, _ = paced_session(monkeypatch, tmp_path, [
        '{"plan":[{"action":"click","target":"e1"},{"action":"type","text":"bob","check":{"contains":"completed"}}]}',
        '{"done":true,"message":"It is there."}'])

    async def scenario():
        s.model.start()
        s.instruct("Put bob in To")
        await asyncio.wait_for(s.model_task, 10)
        await s.model.close()
    asyncio.run(scenario())
    assert lines(s) == ["Thinking", "Clicking To:", "Typing", "Thinking"]
    last = sent(s, "agent.status")[-1]
    assert last["phase"] == "done" and "activity" not in last
    assert "bob" not in "".join(lines(s))


def test_claude_reads_while_it_works_with_a_page(monkeypatch, tmp_path):
    s, _ = paced_session(monkeypatch, tmp_path, [])
    s.active_goal = "What does it say?"
    s.emit_status(phase="planning")
    s.runs({"action": "open_url", "url": "https://www.wikipedia.org/"})
    s.emit_status(phase="planning")
    s.emit_status(phase="acting")
    s.runs({"action": "read_text"})
    s.emit_status(phase="planning")
    assert lines(s) == ["Thinking", "Opening wikipedia.org", "Thinking", "Reading the page"]
    n = len(s.channel.sent)
    s.runs({"action": "read_text"})
    assert len(s.channel.sent) == n, "the same line is not sent again"
    s.reset_active()
    s.emit_status(phase="planning")
    assert sent(s, "agent.status")[-1]["activity"]["text"] == "Thinking"


def test_the_words_show_when_a_plan_starts(monkeypatch, tmp_path):
    s, log = listening(monkeypatch, tmp_path, [CLICK.replace('"plan":[', '"plan":[\f')], {})
    before = []

    async def scenario():
        s.model.start()
        s.on_final("Play the game.")
        await wait_turns(log, 1)
        await asyncio.sleep(0.25)  # the fake planner waits 0.5 s at \f
        before.extend(s.channel.sent)
        await s.model_task
        await s.model.close()
    asyncio.run(asyncio.wait_for(scenario(), 10))
    assert {"type": "transcript.final", "text": "Play the game.", "late": True} in before
    assert not any(m["type"] == "computer.plan" for m in before)
    assert [m for m in before if m["type"] == "agent.status"][-1]["goal"] == "Play the game."



def test_the_screen_lights_up_once_the_words_count(monkeypatch, tmp_path):
    s, log = listening(monkeypatch, tmp_path, [
        '{"plan":[{"action":"click","target":"e1"},{"action":"type","text":"bob","check":{"contains":"completed"}}]}',
        '{"done":true,"message":"It is there."}'], {})
    s.model.frames = 1

    async def scenario():
        s.model.start()
        s.on_final("Play the game.")
        await s.model_task
        await s.model.close()
    asyncio.run(asyncio.wait_for(scenario(), 10))
    light = {"type": "overlay.look", "frame": [0, 0, 1440, 900]}
    assert len(log.read_text().splitlines()) == 2 and sent(s, "overlay.look") == [light]
    said = {"type": "transcript.final", "text": "Play the game.", "late": True}
    assert s.channel.sent.index(light) == s.channel.sent.index(said) + 1


def test_only_another_display_or_window_lights_up_again():
    s, window = make_session(MAIL), (100, 100, 600, 400)
    looks = lambda: [m["frame"] for m in sent(s, "overlay.look")]
    for part in (None, None, window, None, window):
        s.looks_at(part)
    assert looks() == [[0, 0, 1440, 900], list(window)]
    s.screen = {"x": 1440, "y": 0, "width": 2560, "height": 1440}
    s.looks_at()
    assert looks()[2:] == [[1440, 0, 2560, 1440]]
    s.untold = {"type": "transcript.final", "text": "Maybe.", "late": True}
    s.looks_at((0, 0, 500, 500))
    s.untold = None  # the words were not for moonwalk
    s.tell()
    assert len(looks()) == 3
