"""Loops and pages over the screen: what the planner may send, what it is told, and that talk does not end one while "stop" does."""
import asyncio
import base64
import functools
import io
import json
import re
from types import SimpleNamespace

import av
import numpy as np
import pytest

import claude_cli
import live
import pictures
from claude_cli import View, parse_action
from test_judge import judged, kinds, listening  # noqa: F401  judged is a fixture

ON = {"type": "live.state", "on": True, "ready": True, "title": "Following your hand", "lost": False, "failed": False}
PAGE = {"action": "page", "title": "Following your hand", "how": "Two fingers draw", "uses": ["hands"], "steps": ["click", "key:right"],
        "html": "<script>let color='red'; let width=4;</script>"}
LIVE = {**PAGE, "action": "live"}
SCREEN = {"width": 1440, "height": 900}


def test_what_the_planner_may_send():
    assert parse_action(PAGE) == LIVE
    assert parse_action({**PAGE, "uses": ["hands", "telepathy"], "extra": 1})["uses"] == ["hands"]
    assert parse_action({**PAGE, "steps": ["press", "release"]})["steps"] == ["press"]
    assert parse_action({"action": "page", "html": ""}) == parse_action({"action": "loop"}) == {"action": "live", "html": ""}
    for bad in ({"steps": ["type"]}, {"steps": ["open_app"]}, {"steps": "click"}, {"html": None}, {"html": "x" * 300_000}, {"change": []},
                {"change": [["a"]]}, {"change": [["", "b"]]}):
        with pytest.raises(ValueError):
            parse_action({**PAGE, **bad})


def test_all_that_the_guide_names_is_taken():
    loop, page = live.TEXT.split("\n\n")
    whole, change = (json.loads(re.search(start + ".*?}", page)[0].replace(", ...", "")) for start in ('{"action":"page","title"', '{"action":"page","change"'))
    assert parse_action(change)["change"] == change["change"] and set(parse_action(whole)) == set(whole)
    kinds = re.findall(r"[a-z]+", re.sub(r"\(.*?\)| and ", " ", re.search(r"in the same pixels: (.*?)\. Name", page)[1]))
    assert {"click", "release", "key"} <= set(kinds)
    uses = sorted(set(re.findall(r'page\.on\("(\w+)"', page)))
    step = parse_action({**whole, "uses": uses, "steps": [k + ":right" if k == "key" else k for k in kinds]})
    assert step["uses"] == uses and set(uses) == live.INPUTS
    assert set(step["steps"]) == {k + ":right" if k == "key" else k for k in kinds} - {"release"}

    look = {"action": "loop", "look": [1, 2, 3, 4]}
    assert parse_action({**look, "look": json.loads(re.search(r'"look":({"color".*?})', loop)[1].replace("r,g,b", "1,2,3").replace("w,h", "4,5"))})
    for do in (dos := re.findall(r'"(\w+)" (?:each one|keeps the pointer)', loop)):
        assert parse_action({**look, "do": do})["loop"]["do"] == do
    assert len(dos) == 3
    rule = json.loads(re.search(r'"do":\[({.*?}})', loop)[1])
    for when in ["seen", "gone", *(f"{k}{sign}4" for k in "xywh" for sign in "<>")]:
        assert parse_action({**look, "do": [{**rule, "when": when, "every": 50}]})["loop"]["do"][0]["every"] == 50
    for field in (flags := re.findall(r'"(\w+)":true', loop)):
        assert parse_action({**look, field: True})["loop"][field]
    for field in (times := re.findall(r'"(\w+)" (?:\(1500|if you give it)', loop)):
        assert parse_action({**look, field: 900})["loop"][field] == 900
    assert len(flags) == len(times) == 2


def test_a_change_is_made_in_the_page_that_runs():
    step = live.fill({"action": "live", "change": [["'red'", "'blue'"], ["width=4", "width=9"]]}, {**PAGE, "size": [9, 9], "corner": [1, 2]}, View(0, 0, 2, 2), SCREEN)
    assert step["html"] == "<script>let color='blue'; let width=9;</script>" and step["keeps"] and step["steps"] == PAGE["steps"]
    assert step["size"] == [9, 9] and step["corner"] == [1, 2] and "change" not in step, "its places stay those of its picture"
    for change, page in (([["green", "blue"]], PAGE), ([["let ", "var "]], PAGE), ([["'red'", "'blue'"]], None)):
        with pytest.raises(ValueError):
            live.fill({"action": "live", "change": change}, page, View(), SCREEN)


def test_places_are_those_of_the_picture_claude_saw():
    window = View(200, 100, 2, 2)
    step = live.fill(dict(LIVE), None, window, SCREEN)
    assert step["size"] == [720, 450] and step["corner"] == [-100, -50]
    assert live.places(View(0, 0, 2, 2), SCREEN, None) == ""
    assert "x -100 to 620 and y -50 to 400" in live.places(window, SCREEN, step) and "plus" not in live.places(window, SCREEN, step)
    assert "those here plus (-100, -50)" in live.places(View(0, 0, 2, 2), SCREEN, step)


def test_the_client_hears_of_a_page_while_it_is_written():
    reply = json.dumps({"plan": [PAGE], "finish": ""})
    known = [n for n in range(len(reply)) if live.early(reply[:n])]
    assert reply[:known[0]].endswith('"uses": ["hands"]')
    assert live.early(reply) == {"type": "live.plan", "title": PAGE["title"], "how": PAGE["how"], "uses": ["hands"]}
    assert live.early('{"plan":[{"action":"page","change":[["a"') == {"type": "live.plan", "changing": True}
    assert live.early('{"plan":[{"action":"page","html":""}]}') is None and live.early('{"done":true,"message":"live"}') is None


RED = av.VideoFrame.from_ndarray(np.full((450, 720, 3), (200, 40, 40), np.uint8), format="rgb24")
ELEMENTS = {"e1": {"name": "Hit", "frame": [100, 100, 40, 20]}, "e2": {"name": "Send mail", "frame": [300, 300, 80, 40]},
            "e3": {"name": "Window", "frame": [0, 0, 1440, 900]}}


def order(step, page=None, wish=1, view=View(0, 0, 2, 2)):
    picture = functools.partial(claude_cli.cut, SimpleNamespace(image=RED), SCREEN, None, 720)
    return live.fill(parse_action(view.points(step)), page, view, SCREEN, ELEMENTS, picture, wish)


def test_a_loop_is_a_page_the_server_writes():
    step = order({"action": "loop", "look": [10, 10, 30, 20], "in": [0, 0, 300, 200], "do": "click"})
    assert (step["title"], step["steps"], step["uses"], step["size"]) == ("Clicking", ["click", "move"], [], [720, 450])
    got = json.loads(step["html"].split("const O = ")[1].split(";\n")[0])
    assert got["in"] == [0, 0, 300, 200] and got["screen"] == [0, 0, 720, 450] and got["look"]["box"] == [10, 10, 30, 20] and got["look"]["at"] == [0, 0]
    assert got["look"]["pic"].startswith("data:image/jpeg;base64,/9j/")
    rules = [{"when": "y>40", "step": {"action": "click", "target": "e1"}}, {"when": "gone", "step": {"action": "key", "keys": ["space"]}}]
    step = order({"action": "loop", "look": "e1", "do": rules})
    assert step["steps"] == ["click", "key:space"] and step["loop"]["in"] == [0, 0, 720, 450]
    assert order({"action": "loop", "look": "e1", "in": [-20, 400, 100, 100]})["loop"]["in"] == [0, 400, 80, 50]
    assert (step["loop"]["do"][0]["step"]["x"], step["loop"]["do"][0]["step"]["y"]) == (60, 55)


@pytest.mark.parametrize("bad", [
    {"look": [1, 2]}, {"look": [10, 10, 30, 20], "do": "type"}, {"look": "e1", "in": [800, 0, 10, 10]}, {"look": [10, 10, 30, 20], "do": []}, {"look": [900, 10, 30, 20]}, {"look": "e9"},
    {"look": [10, 10, 30, 20], "do": [{"when": "x=3", "step": {"action": "click", "x": 1, "y": 1}}]},
    {"look": [10, 10, 30, 20], "do": [{"when": "seen", "step": {"action": "open_app", "app": "Mail"}}]},
    {"look": "e2"}, {"look": [155, 155, 20, 10]},  # both the Send button
    {"look": "e1", "do": [{"when": "seen", "step": {"action": "click", "x": 160, "y": 160}}]},
    {"look": "e1", "do": [{"when": "seen", "step": {"action": "key", "keys": ["cmd", "return"]}}]}])
def test_a_loop_that_cannot_run_or_would_send_is_refused(bad):
    with pytest.raises(ValueError):
        order({"action": "loop", **bad})


def test_a_loop_gets_the_part_of_the_screenshot_it_looks_at_or_as_much_as_fits():
    def look(image, **more):
        picture = functools.partial(claude_cli.cut, SimpleNamespace(image=image), SCREEN, None, 720)
        got = live.fill(parse_action(View(0, 0, 2, 2).points({"action": "loop", "look": [300, 200, 30, 20], **more})), None, View(0, 0, 2, 2), SCREEN, {}, picture, 1)["loop"]
        data = base64.b64decode(got["look"]["pic"].split(",")[1])
        with av.open(io.BytesIO(data)) as f:
            shown = next(f.decode(video=0))
        return got, shown.width, shown.height
    got, w, h = look(RED, **{"in": [200, 100, 300, 250]}, turns=True)
    assert (got["look"]["at"], got["look"]["box"], w, h, got["turns"]) == ([200, 100], [100, 100, 30, 20], 300, 250, True)
    got, w, h = look(RED, **{"in": [400, 300, 100, 100]})  # the thing is marked outside of where it will be looked for
    assert (got["look"]["at"], got["look"]["box"], w, h) == ([294, 194], [6, 6, 30, 20], 206, 206)
    noise = av.VideoFrame.from_ndarray(np.random.default_rng(1).integers(0, 255, (450, 720, 3), np.uint8), format="rgb24")
    got, w, h = look(noise)
    (x, y), box = got["look"]["at"], got["look"]["box"]
    assert len(got["look"]["pic"]) < pictures.MAX_PIC and (x + box[0], y + box[1]) == (300, 200) and 100 < w < 720


def test_the_picture_goes_to_the_client_once_and_fits_into_a_message(monkeypatch, tmp_path):
    noise = av.VideoFrame.from_ndarray(np.random.default_rng(1).integers(0, 255, (900, 1440, 3), np.uint8), format="rgb24")
    picture = functools.partial(claude_cli.cut, SimpleNamespace(image=noise), SCREEN, None, 1440)
    step = live.fill(parse_action(View().points({"action": "loop", "look": [300, 200, 30, 20]})), None, View(), SCREEN, {}, picture, 1)
    s, _ = listening(monkeypatch, tmp_path, [], {})
    asyncio.run(asyncio.wait_for(s.run_plan([step]), 5))
    raw = next(json.dumps(m) for m in s.channel.sent if m["type"] == "computer.plan")
    assert raw.count("data:image") == 1 and 50_000 < len(raw) < 200_000 and s.live_page["loop"] == step["loop"]
    page = (live.LOOP * 9)[:live.MAX_PAGE]
    full = live.written({**step["loop"], "look": {**step["loop"]["look"], "pic": "x" * pictures.MAX_PIC}, "page": page})
    assert len(page) == live.MAX_PAGE and len(json.dumps({"type": "computer.plan", "steps": [{**step, "html": full, "loop": None}]})) < 262_144


def test_a_page_beside_a_loop_has_to_do_better_unless_the_user_said_something_new():
    loop = order({"action": "loop", "look": "e1"})
    both = order(dict(PAGE), loop)
    assert '"page": "<script>let color' in both["html"] and "<\\/script>" in both["html"] and set(both["steps"]) == {"click", "key:right", "move"}
    assert '\'blue\'' in order({"action": "page", "change": [["'red'", "'blue'"]]}, both)["html"]
    assert order(dict(PAGE), loop, wish=2)["html"] == order(dict(PAGE), loop, wish=None)["html"] == PAGE["html"]
    with pytest.raises(ValueError):
        order({"action": "page", "change": [["'red'", "'blue'"]]}, loop)
    with pytest.raises(ValueError):
        order(dict(PAGE), loop, view=View(200, 100, 2, 2))
    assert live.note(ON, page=loop).startswith("Your loop") and live.note(ON, page=both).startswith("Your page")


def test_the_prompt_has_loops_and_pages():
    prompt = claude_cli.ClaudeCLI.system_prompt(SimpleNamespace(max_steps=6, name="claude-cli", s=None))
    assert prompt.index('{"action":"loop"') < prompt.index('{"action":"page"') < prompt.index("\nChecks:\n")


def hear(monkeypatch, tmp_path, *said, answers={}, messages=(ON,), replies=('{"done":true,"message":"ok"}',)):
    """What the client gets when the texts are heard hands-free while nothing runs but the page."""
    s, _ = listening(monkeypatch, tmp_path, list(replies), answers)

    async def scenario():
        for m in messages:
            s.on_message(json.dumps(m))
        for text in said:
            s.on_partial(text)
            s.on_final(text)
            await asyncio.sleep(0.05)
        while s.is_busy():
            await asyncio.sleep(0.01)
        await s.model.close()
    asyncio.run(scenario())
    return s, [m["type"] for m in s.channel.sent]


def test_talk_to_others_changes_nothing(monkeypatch, tmp_path):
    s, sent = hear(monkeypatch, tmp_path, "Look, I am drawing a car.", answers={"Look, I am drawing a car.": "no"})
    assert "live.stop" not in sent and "agent.message" not in sent
    assert kinds(s) == [("Look, I am drawing a car.", "heard_no")]
    assert "Runs over the screen: Following your hand" in s.judge.asked[0][1]


def test_stop_ends_the_page_with_no_task_running(monkeypatch, tmp_path):
    assert "live.stop" in hear(monkeypatch, tmp_path, "Stop.", answers={"Stop.": "stop"})[1]


def test_a_new_order_runs_and_the_page_goes_on(monkeypatch, tmp_path):
    s, sent = hear(monkeypatch, tmp_path, "Use red now.", answers={"Use red now.": "change"})
    assert "live.stop" not in sent
    assert [m["text"] for m in s.channel.sent if m["type"] == "agent.message"] == ["ok"]


def test_a_page_that_fails_by_itself_is_told_once(monkeypatch, tmp_path):
    off = {**ON, "on": False, "failed": True, "why": "the page crashed"}
    s, sent = hear(monkeypatch, tmp_path, messages=(ON, off, off))
    assert sent.count("agent.message") == 1 and s.live_page is None
    assert "agent.message" not in hear(monkeypatch, tmp_path, messages=(ON, {**off, "failed": False, "why": "stopped"}))[1]


@pytest.mark.parametrize("page, stops", [(None, 1), (PAGE, 0)])
def test_a_page_an_interrupted_request_was_writing_is_taken_back(monkeypatch, tmp_path, page, stops):
    s, _ = listening(monkeypatch, tmp_path, [], {})
    s.live_page = page  # one that ran before goes on

    async def cut_off(text):
        s.live_plan({"type": "live.plan", "title": "Soon"})
        raise asyncio.CancelledError
    monkeypatch.setattr(s.model, "on_text", cut_off)
    with pytest.raises(asyncio.CancelledError):
        asyncio.run(s.handle("play the game"))
    assert [m["type"] for m in s.channel.sent].count("live.stop") == stops


def test_a_page_can_ask_for_a_turn(monkeypatch, tmp_path):
    assert "agent.message" in hear(monkeypatch, tmp_path, messages=(ON, {"type": "live.tell", "text": "3 taps"}))[1]


def test_each_turn_says_what_runs():
    assert "runs." in live.note(ON) and "not seen a hand" in live.note({**ON, "ready": False})
    assert "refused: move" in live.note({**ON, "refused": "move was not named in steps"})
    assert live.note(ON, "saw 3\nsaw 4").endswith("runs. The last lines of its log:\nsaw 3\nsaw 4")
    camera = live.ended({**ON, "why": "macOS does not let moonwalk use the camera"})
    assert "open_app System Settings" in camera and "x-apple" not in camera, "the app opens no address of System Settings"


@pytest.mark.parametrize("idle, calls", [(False, 2), (True, 1)])
def test_done_is_not_taken_while_a_loop_works(monkeypatch, tmp_path, idle, calls):
    done = '{"done":true,"outcome":"observed","message":"it runs"}'
    s, _ = listening(monkeypatch, tmp_path, [done, done], {})

    async def scenario():
        s.on_message(json.dumps(ON))
        s.live_page, s.loop_idle = {"loop": {}}, idle
        s.instruct("hit the targets")
        while s.is_busy():
            await asyncio.sleep(0.01)
        await s.model.close()
    asyncio.run(scenario())
    sent = [m["type"] for m in s.channel.sent]
    assert sent.count("agent.message") == 1 and sent.index("live.stop") < sent.index("agent.message"), "asked once, then what runs ends"
    assert len(s.model.calls) == calls


def test_what_a_loop_says_joins_the_running_task(monkeypatch, tmp_path):
    s, _ = listening(monkeypatch, tmp_path, [], {})
    s.live_page, heard = {"loop": {}}, []
    monkeypatch.setattr(s.model, "hear", lambda text, wrong=False: heard.append((text, wrong)) or True)
    s.on_message(json.dumps({"type": "live.tell", "text": "nothing left"}))
    assert heard == [("From your page or loop: nothing left", True)] and s.wishes == -1 and not s.is_busy()
