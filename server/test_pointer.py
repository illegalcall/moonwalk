"""Where the user's mouse pointer is, as planner turns get it."""
import asyncio
import json
import time

import av
import numpy as np
import pytest

import claude_cli
from server import Frame
from test_claude_cli import make_session
from test_still import LAPTOP, MONITOR, asked, decoded, native, url, with_client

SCREENS = [{"id": 1, "name": "Laptop", "main": True, **LAPTOP}, {"id": 2, "name": "LG", "main": False, **MONITOR}]


def session(pointer=None, screen=SCREENS[1]):
    """A session on the LG with 30 elements, and a still taken with the pointer at `pointer`."""
    elements = [{"id": f"e{i}", "role": "AXButton", "name": f"B{i}", "frame": [2000 + 40 * i, 300, 30, 20]} for i in range(29)]
    elements.append({"id": "e99", "role": "AXGroup", "name": "Player", "frame": [1900, 200, 1400, 800]})
    s = make_session({"type": "ax.snapshot", "app": "Mail", "window": "Inbox", "elements": elements})
    s.screen, s.displays = screen, SCREENS
    s.recent.clear()
    image = av.VideoFrame.from_ndarray(np.full((1440, 2560, 3), 90, np.uint8), format="rgb24").reformat(format="nv12")
    return s, Frame(image, time.monotonic(), 9, pointer)


def text_and_pictures(content):
    return content[0]["text"], [decoded(c["source"]["data"]) for c in content if c["type"] == "image"]


def test_the_position_is_always_in_the_text():
    s, still = session((2010, 310))
    text, pictures = text_and_pictures(s.model.turn("open notes", "none", still))
    assert 'Mouse pointer: now at (249,215) on display 2 "LG", over e0 AXButton "B0".' in text  # not the group around it
    assert len(pictures) == 1 and np.ptp(pictures[0][:, :, 0]) < 8  # nothing is drawn when the words do not point


def test_the_place_meant_is_where_the_pointer_was_when_the_user_began_to_speak():
    s, still = session((3900, 1200))
    s.model.asked_pointer = (2050, 310)
    text, pictures = text_and_pictures(s.model.turn("what is this", "none", still))
    assert ('Mouse pointer: at (269,215) on display 2 "LG", over e1 AXButton "B1", when the user began to speak; '
            'now at (1194,660) on display 2 "LG".') in text
    assert "sharp pieces of it: 1: [149,135,240,160] around the pointer." in text
    close, full = pictures
    assert close.shape[:2] == (320, 480) and full.shape[:2] == (720, 1280)  # the piece has native pixels
    assert np.ptp(close[:, :, 0]) < 8  # nothing covers the place
    u, v = (2050 - 1512) // 2, (310 + 120) // 2
    ring = np.abs(full[v - 24:v + 24, u - 24:u + 24].astype(int) - 90).max(2) > 60
    rows, cols = np.nonzero(ring)
    assert abs(rows.mean() - 23.5) < 1 and abs(cols.mean() - 23.5) < 1 and not ring[18:30, 18:30].any()
    # The next call of the task has the close-up already.
    still.arrived += 1
    assert len(text_and_pictures(s.model.turn("what is this", "p1 (1 steps), passed", still))[1]) == 1


def test_a_pointer_on_the_other_display_is_only_named():
    s, still = session((100, 100))
    text, pictures = text_and_pictures(s.model.turn("what is this", "none", still))
    assert 'now at (-706,110) on display 1 "Laptop", which the screenshot does not show.' in text
    assert len(pictures) == 1 and np.ptp(pictures[0][:, :, 0]) < 8


def test_words_that_point():
    for words in ("what is this", "do you see my pointer?", "click here", "What's that?", "where is my cursor"):
        assert claude_cli.POINTS_AT.search(words)
    for words in ("open notes", "is there a new mail", "write the thesis"):
        assert not claude_cli.POINTS_AT.search(words)
    assert claude_cli.plan_key("click here") is None and claude_cli.plan_key("click at my pointer") is None  # never replayed


def test_the_still_carries_the_pointer():
    w, h, data = native(MONITOR)

    async def use(c, s):
        still = asyncio.ensure_future(s.still())
        assert (await c.post(url(await asked(s), w, h, MONITOR) + "&pointer_x=1600&pointer_y=-5", data=data)).status == 200
        assert (await still).pointer == (1600, -5)
        s.channel.sent.clear()
        still = asyncio.ensure_future(s.still())
        assert (await c.post(url(await asked(s), w, h, MONITOR), data=data)).status == 200
        assert (await still).pointer is None  # an older client
    with_client(use)


@pytest.mark.parametrize("stills", [True, False])
def test_the_pointer_is_asked_for_when_speech_starts(stills, monkeypatch):
    s, _ = session()
    s.sends_stills = stills
    monkeypatch.setattr(s, "instruct", lambda *a, **k: None)
    s.on_speech_active()
    assert [m for m in s.channel.sent if m["type"] == "pointer.get"] == [{"type": "pointer.get"}] * stills
    if not stills:
        return
    s.on_message(json.dumps({"type": "pointer", "x": 2050.4, "y": 310}))
    s.on_final("what is this")
    s.on_speech_active()  # talk after it does not move the place meant
    s.on_message(json.dumps({"type": "pointer", "x": 5, "y": 5}))
    s.on_message(json.dumps({"type": "pointer", "x": "a"}))
    assert s.spoke_at("what is this") == (2050, 310)
    assert s.spoke_at("something typed") is None


def test_a_close_up_at_the_edge_stays_on_the_display():
    s, still = session((1512, -120))  # the LG's top-left corner
    text, (close, full) = text_and_pictures(s.model.turn("what is this", "none", still))
    assert "sharp pieces of it: 1: [0,0,120,80] around the pointer" in text and close.shape[:2] == (160, 240)
    still = Frame(still.image, still.arrived + 1, 9)  # a still without the pointer's position
    s.model.asked_pointer = (1700, 100)
    assert 'Mouse pointer: at (94,110) on display 2 "LG", when the user began to speak.' in \
        text_and_pictures(s.model.turn("what is this", "none", still))[0]
