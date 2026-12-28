"""Several displays, the "of how" voice cutoff, and finishing canvas diagrams."""
import asyncio
import json

import av
import pytest

import claude_cli
import directed
import results
import server
import stt
import voice
from claude_cli import encode_frame, parse_action, parse_plan
from test_claude_cli import MAIL, make_session
from test_plan import plan_session, run, sent, turns

MAIN = {"id": 1, "name": "Built-in Retina Display", "main": True, "active": False, "x": 0, "y": 0, "width": 1512,
        "height": 982, "scale": 2}
LG = {"id": 2, "name": "LG UltraFine", "main": False, "active": True, "x": 1512, "y": -120, "width": 2560, "height": 1440,
      "scale": 1}
SCREEN_LG = {k: LG[k] for k in ("id", "x", "y", "width", "height", "scale")}


@pytest.fixture(autouse=True)
def fast(monkeypatch):
    monkeypatch.setattr(claude_cli, "SETTLE_MAX_S", 0)


def frame(w=1280, h=720):
    img = av.VideoFrame(width=w, height=h, format="yuv420p")
    for plane in img.planes:
        plane.update(bytes([128]) * plane.buffer_size)
    return server.Frame(img, 0.0, 1)


def test_crop_and_points_on_a_secondary_display():
    # A window at global (1612,-20) on the LG display, captured at half size: 2 points per pixel.
    _, sx, sy, ox, oy, cropped = encode_frame(frame(), SCREEN_LG, (1612, -20, 800, 600))
    assert cropped and (ox, oy) == (1612.0, -20.0) and sx == sy == 2.0  # 400x300 px, too small to scale down
    # The whole display: pixel (u,v) is global (1512 + u*sx, -120 + v*sy).
    _, sx, _, ox, oy, cropped = encode_frame(frame(), SCREEN_LG)
    assert not cropped and (ox, oy) == (1512.0, -120.0) and sx == pytest.approx(2560 / 1280)
    # A window on the main display is not on this frame, so nothing is cropped.
    assert encode_frame(frame(), SCREEN_LG, (100, 100, 800, 600))[5] is False
    # One display at the origin works as before.
    assert encode_frame(frame(), {"width": 2560, "height": 1440}, (200, 100, 800, 500))[3:6] == (200.0, 100.0, True)


def test_turn_lists_displays_in_the_pixels_of_the_picture():
    s = make_session(MAIL)
    s.on_message(json.dumps({"type": "state_snapshot", "screen": SCREEN_LG, "frontmost_app": "Mail",
                             "displays": [MAIN, LG]}))
    assert s.displays == [MAIN, LG] and s.screen == SCREEN_LG
    s.frame = frame()
    s.recent.append(s.frame)
    s.model.frames = 1
    text = s.model.turn("click Send", "none")[0]["text"]
    assert '- 1 "Built-in Retina Display" [-756,60,756,491] main\n- 2 "LG UltraFine" [0,0,1280,720] viewing' in text
    assert '{"action":"switch_screen","display":"next"}' in text
    # A sparse window: full size (1280 px of a 2560-point display) with the grid.
    assert s.model.view == claude_cli.View(1512, -120, 2, 2)
    assert "A faint grid on it marks these pixels" in text
    s.on_message(json.dumps({"type": "state_snapshot", "screen": {"width": 1440, "height": 900}, "displays": [MAIN]}))
    assert "Displays, in the pixels" not in s.model.turn("click Send", "none")[0]["text"]


def test_points_on_any_display_parse():
    els = {e["id"]: e for e in MAIL["elements"]}
    plan = parse_plan(json.dumps({"plan": [{"action": "click", "x": -300, "y": -80},
                                           {"action": "drag", "x": 1400, "y": 500, "to_x": 3900, "to_y": -60}]}), els, 6)
    assert [(st.get("x"), st.get("y"), st.get("to_x"), st.get("to_y")) for st in plan["plan"]] == [
        (-300, -80, None, None), (1400, 500, 3900, -60)]


def test_switch_screen():
    assert parse_action({"action": "switch_screen"}) == {"action": "switch_screen", "display": "next"}
    assert parse_action({"action": "switch_screen", "display": " LG UltraFine "})["display"] == "LG UltraFine"
    assert parse_action({"action": "switch_screen", "display": 2})["display"] == "2"  # the client reads text
    for bad in ("", True, None, 1.5):
        with pytest.raises(ValueError):
            parse_action({"action": "switch_screen", "display": bad})
    assert server.step_label({"action": "switch_screen", "display": "main"}) == "Switch to main screen"
    assert not server.needs_review({"action": "switch_screen", "display": "next"})
    assert '{"action":"switch_screen","display":"next"}' in claude_cli.PLAN_PROMPT


def test_a_screen_switch_alone_never_finishes(monkeypatch, tmp_path):
    s = plan_session(monkeypatch, tmp_path, [
        {"plan": [{"action": "switch_screen", "display": "secondary"}], "finish": "Switched screens"},
        {"done": True, "message": "The LG display shows YouTube"}])
    asyncio.run(run(s, "what is on my other monitor"))
    assert len(turns(tmp_path)[1]) == 2 and sent(s, "agent.message")[-1]["text"] == "The LG display shows YouTube"


@pytest.mark.parametrize("text,display", [
    ("switch screen", "next"), ("switch screens", "next"), ("go to the other screen", "next"), ("other monitor", "next"),
    ("look at my laptop screen", "main"), ("show me the main display", "main"),
    ("switch to the external display", "secondary"), ("okay, the second monitor please", "secondary")])
def test_spoken_screen_switches(text, display):
    assert directed.parse(text, ["Notes"]) == (None, [{"action": "switch_screen", "display": display}])


def test_excalidraw_and_what_speech_hears_for_it():
    for text in ("visit excalidraw", "open excalibur", "go to Excalibur"):
        assert directed.parse(text, ["Notes"]) == (None, [{"action": "open_url", "url": "https://excalidraw.com"}])
    assert directed.parse("the screen", ["Notes"]) is None


def test_an_unfinished_question_waits_for_the_rest():
    """A question that breaks off after "how" waits through the pause."""
    for text in ("Um, show me with a small drawing of how", "show me what", "tell me why", "find out where",
                 "the one that"):
        assert voice.utterance_state(text) == "incomplete", text
    for text in ("copy that", "open notes"):
        assert voice.utterance_state(text) == "complete", text
    tr = stt.Transcriber(print, print)
    tr.candidate_text = "Um, show me with a small drawing of how"
    assert tr._hangover_chunks() == tr.incomplete_hangover > tr.hangover


def test_diagrams_are_finished():
    for prompt in (claude_cli.PLAN_PROMPT,):
        assert "draw every box, its label and every connecting arrow" in prompt
        assert "never stop with empty or unlabeled boxes" in prompt


def test_move_window_and_window_on_display_are_accepted():
    assert parse_action({"action": "move_window", "app": "Google Chrome", "display": "laptop", "position": "left"}) == {
        "action": "move_window", "app": "Google Chrome", "display": "laptop", "position": "left"}
    assert parse_action({"action": "move_window", "display": 1, "title": "New Tab"}) == {
        "action": "move_window", "display": "1", "title": "New Tab"}
    for bad in ({"action": "move_window"}, {"action": "move_window", "display": "main", "position": "top"},
                {"action": "move_window", "display": "main", "app": ""}):
        with pytest.raises(ValueError):
            parse_action(bad)
    claude_cli.check_check({"window_on_display": {"app": "Google Chrome", "display": "laptop"}})
    claude_cli.check_check({"window_on_display": {"display": 1, "title": "New Tab"}})
    for bad in ({"window_on_display": {"app": "Chrome"}}, {"window_on_display": "laptop"}):
        with pytest.raises(ValueError):
            claude_cli.check_check(bad)
    assert server.step_label({"action": "move_window", "app": "Google Chrome", "display": "laptop"}) == \
        "Move Google Chrome to laptop screen"
    assert results.check_goal({"window_on_display": {"app": "Google Chrome", "display": "laptop"}}) == \
        "Google Chrome on laptop"


def test_turn_lists_open_windows_by_display_once_until_they_change():
    s = make_session(MAIL)
    s.on_message(json.dumps({"type": "state_snapshot", "screen": SCREEN_LG, "frontmost_app": "Mail", "displays": [MAIN, LG]}))
    windows = [{"app": "Google Chrome", "title": "(11) YouTube", "display": 2, "minimized": False},
               {"app": "Finder", "title": "Downloads", "display": 1, "minimized": False},
               {"app": "Mail", "title": "Inbox", "display": 2, "minimized": False},
               {"app": "Notes", "title": "Groceries", "display": 1, "minimized": True}]
    s.on_message(json.dumps({"type": "windows", "windows": windows}))
    assert s.windows == windows

    class Running:  # a CLI process that is still running keeps what it was told
        def done(self):
            return False
    s.model.proc = Running()
    text = s.model.turn("what is open on my laptop versus my monitor", "none")[0]["text"]
    assert ('Open windows, front to back per display:\n- 2: Google Chrome "(11) YouTube"\n- 2: Mail "Inbox"\n'
            '- 1: Finder "Downloads"\n- 1: Notes "Groceries" (minimized)') in text
    assert "without switching" in text
    s.model.unsent = None  # the turn was sent
    assert "Open windows, front to back" not in s.model.turn("and now", "none")[0]["text"]
    s.on_message(json.dumps({"type": "windows", "windows": windows[:1]}))
    assert '- 2: Google Chrome "(11) YouTube"\n' in s.model.turn("and now", "none")[0]["text"] + "\n"


def test_prompt_moves_windows_after_opening():
    assert '"action":"move_window"' in claude_cli.ACTIONS and '"window_on_display"' in claude_cli.PLAN_PROMPT
    assert "then move_window" in claude_cli.ACTIONS


def test_move_mic_is_accepted():
    for step in ({"position": "left"}, {"position": "top left", "display": "laptop"}, {"display": "2"}, {"dx": -150}, {"position": "home"}):
        assert parse_action({"action": "move_mic", **step}) == {"action": "move_mic", **step}
    assert parse_action({"action": "move_mic", "position": "Middle", "dx": 0}) == {"action": "move_mic", "position": "center"}
    for bad in ({}, {"dx": 0}, {"position": "full"}, {"position": ""}, {"dx": "far"}):
        with pytest.raises(ValueError):
            parse_action({"action": "move_mic", **bad})
    # A shift is in pixels of the picture, like every distance.
    assert claude_cli.View(100, 0, 2, 2).points({"action": "move_mic", "dx": -150, "dy": 0})["dx"] == -300


def test_a_click_by_position_on_a_display_the_screenshot_does_not_show_needs_a_switch():
    monitor = {"id": 2, "x": 0, "y": 0, "width": 2560, "height": 1440}
    on_laptop = {"action": "click", "x": 500, "y": 1700}
    with pytest.raises(ValueError, match="switch_screen"):
        claude_cli.seen_points(on_laptop, monitor)
    with pytest.raises(ValueError, match="switch_screen"):
        claude_cli.seen_points({"action": "drag", "points": [[100, 100], [500, 1700]]}, monitor)
    for fine in ({"action": "click", "x": 500, "y": 700}, {"action": "click", "target": "e3"},
                 {"action": "when", "region": [400, 1600, 300, 200], "seen": "change", "ms": 5000}):
        assert claude_cli.seen_points(fine, monitor) is fine
