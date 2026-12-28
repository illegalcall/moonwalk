"""One picture per turn, with every position in its pixels, and the conversion to global points."""
import re
import time
from types import SimpleNamespace

import av
import numpy as np

import claude_cli
from claude_cli import PLAN_PROMPT, View, parse_plan
from pictures import SMALL_PICTURE
from server import Frame
from test_claude_cli import make_session
from test_still import MONITOR, decoded

BUTTONS = [{"id": f"e{i}", "role": "AXButton", "name": f"B{i}", "frame": [2000 + 40 * i, 300, 30, 20]} for i in range(30)]


def session():
    s = make_session({"type": "ax.snapshot", "app": "Mail", "window": "Inbox", "elements": BUTTONS})
    s.screen = MONITOR  # at (1512, -120), 2560x1440 points: 2 points per pixel of the picture
    s.recent.clear()
    return s


def still(shade=90, seq=9):
    return Frame(av.VideoFrame.from_ndarray(np.full((1440, 2560, 3), shade, np.uint8), format="rgb24"), time.monotonic(), seq)


def pictures(content):
    return [decoded(c["source"]["data"]) for c in content if c["type"] == "image"]


def test_positions_of_every_kind_become_points():
    v = View(100, -50, 2, 3)
    assert v.pixels([120, 10]) == [10, 20] and v.pixels([120, 10, 40, 30]) == [10, 20, 20, 10]
    for given, wanted in (
            ({"action": "click", "x": 10, "y": 20, "count": 2}, {"action": "click", "x": 120, "y": 10, "count": 2}),
            ({"action": "drag", "target": "e1", "to_x": 1, "to_y": 1}, {"action": "drag", "target": "e1", "to_x": 102, "to_y": -47}),
            ({"action": "drag", "points": [[0, 0], [1, 1]]}, {"action": "drag", "points": [[100, -50], [102, -47]]}),
            ({"action": "scroll", "x": 0, "y": 0, "dx": 0, "dy": 100}, {"action": "scroll", "x": 100, "y": -50, "dx": 0, "dy": 300}),
            ({"action": "when", "region": [10, 20, 30, 40], "ms": 500}, {"action": "when", "region": [120, 10, 60, 120], "ms": 500}),
            ({"action": "key", "keys": ["a"], "at_ms": {"from": 0, "every": 5, "count": 2}},) * 2,
            ({"points": [{"target": [0, 0, 1, 1], "text": "a"}, {"target": "e1", "text": "b"}]},
             {"points": [{"target": [100, -50, 2, 3], "text": "a"}, {"target": "e1", "text": "b"}]}),
            ({"action": "annotate", "shapes": [{"kind": "path", "points": [[0, 0], [1, 1]], "width": 3},
                                               {"kind": "pill", "frame": [0, 0, 1, 1], "from": [1, 1], "text": "t"}]},
             {"action": "annotate", "shapes": [{"kind": "path", "points": [[100, -50], [102, -47]], "width": 3},
                                               {"kind": "pill", "frame": [100, -50, 2, 3], "from": [102, -47], "text": "t"}]})):
        assert v.points(given) == wanted
    assert v.points({"action": "click", "x": "left", "y": True}) == {"action": "click", "x": "left", "y": True}  # the parser refuses it


def test_every_number_the_prompt_shows_is_known_as_a_position_or_not():
    """A field that is new in the prompt fails here until View.points turns it into points or it is listed as no position."""
    no_position = {"timeout_ms", "at_ms", "every", "count", "hold_ms", "ms", "frames", "from", "id", "in_min", "every_min"}  # {"from":0} is a time, "from":[x,y] a place
    shown = re.findall(r'"(\w+)":? ?(\[\[|\[[xywh\d][xywh\d., ]*\]|-?\d+(?=[,}\]]))', PLAN_PROMPT.replace('"name" [x,y,w,h]', ""))
    assert {"x", "y", "to_x", "to_y", "dx", "dy", "region", "target", "frame", "from", "points"} <= {key for key, _ in shown}
    v = View(100, -50, 2, 3)
    for key, example in shown:
        if example == "[[":
            assert v.points({key: [[7, 11]]}) == {key: [[114, -17]]}, key
        elif example.startswith("["):
            n = example.count(",") + 1
            assert v.points({key: [7, 11, 13, 17][:n]}) == {key: [114, -17, 26, 51][:n]}, key
        else:
            assert (v.points({key: 7}) == {key: 7}) == (key in no_position), key


def test_places_in_the_result_of_a_plan_are_in_pixels():
    s = session()
    text = s.model.turn("go on", "p1 (2 steps): all steps ran and passed their checks (c1: seen 812 ms after it began, at (2014, 310); "
                        "c2: it had already changed since your last input, at (1512, -120))", still())[0]["text"]
    assert "began, at (251, 215)" in text and "input, at (0, 0)" in text
    assert View(100, 0, 2, 2).result("refused, invalid (point (90, 40) is outside the screen 1512x982)") == \
        "refused, invalid (point (-5, 20) is outside the screen)"


def test_the_turn_gives_pixels_and_the_reply_comes_back_in_points():
    s = session()
    text = s.model.turn("open notes", "none", still())[0]["text"]
    assert 'e0 AXButton "B0" [244,210,15,10]' in text
    reply = '{"plan":[{"action":"click","x":251,"y":215}]}'
    step = parse_plan(reply, s.ax, 6, s.model.view)["plan"][0]
    assert (step["x"], step["y"]) == (2014, 310)
    s.model.proc, s.model.unsent = SimpleNamespace(done=lambda: False), None  # a running process has seen the last turn
    assert "unchanged since your last turn" in s.model.turn("open notes", "none", still())[0]["text"]
    s.screen = {**MONITOR, "x": 0, "y": 0}  # the same elements lie elsewhere in the new picture
    assert 'e0 AXButton "B0" [1000,150,15,10]' in s.model.turn("open notes", "none", still())[0]["text"]


def test_a_screen_with_fine_detail_no_element_names_gets_a_larger_picture(monkeypatch):
    s = session()
    arr = np.full((1440, 2560, 3), 240, np.uint8)
    arr[400:900:2, 400:1200] = 20  # lines one pixel high: 1280 px across turn them grey
    fine = Frame(av.VideoFrame.from_ndarray(arr, format="rgb24"), time.monotonic(), 9)

    def width(frame, elements, version, words="open notes"):
        s.ax, s.ax_version = {e["id"]: e for e in elements}, version
        shown = pictures(s.model.turn(words, "none", frame))[0]
        assert abs(s.model.view.sx * shown.shape[1] - 2560) < 1
        return shown.shape[1]
    assert width(still(), BUTTONS, 1) == 1280
    assert width(fine, BUTTONS, 2) == 2560
    texts = [{"id": f"t{i}", "role": "AXStaticText", "name": "a line", "frame": [1512 + 400, -120 + 400 + 20 * i, 800, 20]} for i in range(25)]
    assert width(fine, BUTTONS + texts, 3) == 1280
    complete = "It has every pixel of the screen"
    assert complete not in s.model.turn("open notes", "none", fine)[0]["text"]
    assert width(fine, BUTTONS, 4, "press B10, please") == 1280
    assert width(fine, BUTTONS, 5, "press B100") == 2560
    assert width(fine, [*BUTTONS, {**BUTTONS[0], "id": "m", "role": "AXMenuBarItem", "name": "Notes"}], 6) == 2560
    s.ax, s.ax_version = {e["id"]: e for e in BUTTONS}, 7
    assert complete in s.model.turn("open notes", "none", fine)[0]["text"]
    monkeypatch.setattr("pictures.small_pictures", True)  # a model that reads less
    s.model._frame_cache.clear()
    content = s.model.turn("open notes", "none", fine)
    w = pictures(content)[0].shape[1]
    assert w <= SMALL_PICTURE and abs(s.model.view.sx * w - 2560) < 1 and complete not in content[0]["text"]


def test_sharp_pieces_come_once_and_have_their_own_pixels():
    s = session()
    s.model.turn("open notes", "none", still())
    look = parse_plan('{"plan":[{"action":"screenshot","region":[100,100,300,200]},{"action":"screenshot","region":[1200,5,40,8]}]}',
                      s.ax, 6, s.model.view)["plan"]
    assert look[0]["region"] == [1712, 80, 600, 400]
    s.model.look = look
    content = s.model.turn("open notes", "p1", still())
    assert [p.shape[:2] for p in pictures(content)] == [(400, 600), (178, 360), (720, 1280)]
    # The second was only 8 px high: it is made larger, as far as the display goes.
    assert "sharp pieces of it: 1: [100,100,300,200], 2: [1100,0,180,89]." in content[0]["text"]
    reply = '{"plan":[{"action":"click","x":10,"y":20,"piece":1},{"action":"click","x":10,"y":20,"piece":2},{"action":"click","x":10,"y":20}]}'
    assert [(st["x"], st["y"]) for st in parse_plan(reply, s.ax, 6, s.model.view, s.model.pieces)["plan"]] == [(1722, 100), (3722, -100), (1532, -80)]
    assert len(pictures(s.model.turn("open notes", "p2", still()))) == 1 and not s.model.pieces
    try:
        parse_plan(reply, s.ax, 6, s.model.view, s.model.pieces)
    except ValueError as e:
        assert "no sharp piece" in str(e)
    else:
        raise AssertionError("a place in a piece that was not sent was accepted")


def test_earlier_screens_come_when_asked_for():
    s = session()
    s.model.turn("watch it", "none", still(seq=1))
    for i, shade in enumerate((30, 60)):
        s.recent.append(still(shade, 2 + i))
    assert len(pictures(s.model.turn("watch it", "p1", still(seq=4)))) == 1
    s.model.look = [{"action": "screenshot", "earlier": True}]
    content = s.model.turn("watch it", "p2", still(seq=5))
    assert [round(p.mean(), -1) for p in pictures(content)] == [30, 60, 90] and "2 earlier screenshots, oldest first" in content[0]["text"]


def test_a_turn_for_a_copy_leaves_the_view_of_the_running_call():
    s = session()
    s.model.turn("open notes", "none", still())
    view = s.model.view
    s.screen = {**MONITOR, "x": 0}
    s.model.full_turn(claude_cli.PRIME)
    assert s.model.view == view


def test_streamed_steps_shapes_and_points_are_in_points():
    import asyncio
    import annotate
    s = session()
    s.model.turn("open notes", "none", still())
    got = []

    async def call(content, on_delta=None):
        for c in ('{"plan":[{"action":"click","x":10,"y":20},{"action":"annotate","shapes":[{"kind":"ring","frame":[0,0,10,10]},'
                  '{"kind":"ring","target":"e0"}]}]}'):
            on_delta(c)
        return ""
    s.model.call = call

    async def run():
        await (await s.model.start_call([{"type": "text", "text": ""}], lambda kind, obj: got.append((kind, obj))))
    asyncio.run(run())
    assert got[0] == ("step", {"action": "click", "x": 1532, "y": -80})
    frames = [sh["frame"] for m in s.channel.sent if m["type"] == "overlay.annotate" for sh in m["shapes"]]
    assert frames == [[1512, -120, 20, 20], [2000, 300, 30, 20]]  # the element's own frame is in points already
    assert annotate.validate_shapes(got[1][1]["shapes"])
