"""Curved drags, clipboard_paste, moonwalk's own panel in the turn, and the coordinate grid on screenshots."""
import base64
import time

import av
import numpy as np
import pytest

import claude_cli
import pictures
import server
from claude_cli import encode_frame, parse_action
from pictures import draw_grid
from test_claude_cli import MAIL, make_session
from test_plan import SPLIT

import json


def blank(w, h, value=255):
    return np.full((h, w, 3), value, dtype=np.uint8)


def frame(arr):
    return server.Frame(av.VideoFrame.from_ndarray(arr, format="rgb24").reformat(format="yuv420p"), 0.0, 1)


def changed(a, b):
    return np.abs(a.astype(int) - b.astype(int)).sum(axis=2) > 0


def test_grid_on_a_full_screen():
    arr = blank(1440, 900)
    draw_grid(arr, 0, 0, 1, 1)  # one point per pixel
    diff = changed(arr, blank(1440, 900))
    for u in (0, 200, 400, 1400):
        assert diff[450, u]  # a line every 200 points: the view spans 1000 points or more
    assert not diff[450, 201] and not diff[450, 300]
    assert diff[600, 720] and not diff[601, 720]  # one pixel wide
    assert (arr[3:17, 202:240] == 255).all(axis=2).any() and (arr[3:17, 202:240] < 255).any()  # "200": white on dark
    small = blank(800, 500)
    draw_grid(small, 0, 0, 1, 1)
    assert changed(small, blank(800, 500))[250, 100]  # under 1000 points across: every 100


def test_grid_on_a_cropped_window_and_on_a_display_left_of_the_main_one():
    # A window at global (1612,-20) on a display at (1512,-120), two points per pixel.
    arr = blank(400, 300)
    draw_grid(arr, 1612, -20, 2, 2)
    diff = changed(arr, blank(400, 300))
    assert diff[150, 94] and diff[150, 194]  # x = 1800 and 2000
    assert diff[10, 300] and diff[110, 300]  # y = 0 and 200
    assert not diff[150, 95]
    # A display left of the main one: x from -1920.
    arr = blank(960, 540, value=20)  # a dark app
    draw_grid(arr, -1920, 0, 2, 2)
    diff = changed(arr, blank(960, 540, value=20))
    assert diff[300, 60] and diff[300, 160]  # x = -1800 and -1600
    assert (arr[3:17, 62:130] > 200).any()  # "-1800", drawn with the minus glyph


def test_labels_are_the_exact_points(monkeypatch):
    drawn = []
    monkeypatch.setattr(pictures, "_label", lambda arr, text, x, y: drawn.append(text))
    draw_grid(blank(1280, 720), -1512, 0, 1512 / 1280, 850 / 720)  # 1.18 points per pixel: rounding would show
    assert drawn[:7] == ["-1400", "-1200", "-1000", "-800", "-600", "-400", "-200"]
    assert all(int(t) % 200 == 0 for t in drawn)


def test_the_claude_planner_sends_webp_and_the_others_jpeg():
    import acp_cli, api, codex_cli
    f = frame(np.random.default_rng(1).integers(0, 256, (90, 160, 3), dtype=np.uint8).repeat(8, 0).repeat(8, 1))
    webp, jpeg = (encode_frame(f, {"width": 1280, "height": 720}, webp=w)[0] for w in (True, False))
    assert [claude_cli.image(p)["source"]["media_type"] for p in (webp, jpeg)] == ["image/webp", "image/jpeg"]
    a, b = (next(iter(av.CodecContext.create(c, "r").decode(av.Packet(base64.b64decode(p))))).to_ndarray(format="rgb24").astype(int)
            for c, p in (("webp", webp), ("mjpeg", jpeg)))
    assert a.shape == b.shape == (720, 1280, 3) and np.abs(a - b).mean() < 6
    assert [c.webp for c in (claude_cli.ClaudeCLI, acp_cli.AcpCLI, api.APIModel, codex_cli.CodexCLI)] == [True, False, False, False]


def test_encode_frame_draws_the_grid_where_the_points_are():
    # A white secondary display at (1512,-120), captured at 1280x720 for 2560x1440 points.
    screen = {"x": 1512, "y": -120, "width": 2560, "height": 1440}
    f = frame(blank(1280, 720))
    b64, sx, sy, ox, oy, cropped = encode_frame(f, screen, None, claude_cli.LONG_EDGE, grid=True)
    assert (sx, ox, oy, cropped) == (2.0, 1512.0, -120.0, False)
    import io
    img = next(av.open(io.BytesIO(base64.b64decode(b64))).decode(video=0)).to_ndarray(format="rgb24")
    u = 200  # labeled in the picture's own pixels
    assert img[300, u].astype(int).sum() < img[300, u + 6].astype(int).sum() - 60
    plain = encode_frame(f, screen, None, claude_cli.LONG_EDGE)
    assert plain[0] == base64.b64encode(claude_cli.jpeg(f.image, claude_cli.LONG_EDGE)).decode()  # no grid: as before
    assert plain[1:] == (sx, sy, ox, oy, cropped)


def test_the_grid_can_show_the_pixels_of_another_picture(monkeypatch):
    drawn = {}
    monkeypatch.setattr(pictures, "_label", lambda arr, text, x, y: drawn.setdefault(text, (x, y)))
    whole = claude_cli.View(1512, -120, 2, 2)
    # The part at (1712, 80), 800x400 points, is [100, 100, 400, 200] in the whole picture.
    encode_frame(frame(blank(2560, 1440)), {"x": 1512, "y": -120, "width": 2560, "height": 1440}, (1712, 80, 800, 400), grid=whole)
    assert drawn["200"] == (202, 1) and drawn["100"][0] == 2


def test_grid_rendering_is_fast(capsys):
    arr = blank(1568, 882)
    f = frame(arr)
    screen = {"width": 2560, "height": 1440}
    for grid in (False, True):  # warm up
        encode_frame(f, screen, None, claude_cli.LONG_EDGE, grid=grid)
    times = {}
    for grid in (False, True):
        t0 = time.perf_counter()
        for _ in range(10):
            encode_frame(f, screen, None, claude_cli.LONG_EDGE, grid=grid)
        times[grid] = (time.perf_counter() - t0) * 100  # ms per frame
    t0 = time.perf_counter()
    for _ in range(10):
        draw_grid(arr.copy(), 0, 0, 2560 / 1568, 1440 / 882)
    lines_ms = (time.perf_counter() - t0) * 100
    print(f"GRID encode ms: plain {times[False]:.1f}, with grid {times[True]:.1f}, draw_grid alone {lines_ms:.2f}")
    assert lines_ms < 15


def test_turns_that_draw_or_drag_get_the_grid():
    dense = make_session(SPLIT)
    dense.model.frames = 1
    note = "A faint grid on it marks these pixels"
    assert note not in dense.model.turn("type hello in the form", "none")[0]["text"]
    text = dense.model.turn("click the Settings icon", "none")[0]["text"]  # something small to find
    assert note in text
    text = dense.model.turn("type hello in the form", "p1 (1 steps), passed: none; c1 click: refused (target_not_found)")
    assert note in text[0]["text"]  # the last action missed
    for instruction in ("draw a cat", "sketch a logo", "make a diagram of the API", "annotate the screen",
                        "drag the divider", "paint the sky", "doodle here"):
        text = dense.model.turn(instruction, "none")[0]["text"]
        assert note in text, instruction
    sparse = make_session(MAIL)  # 10 elements
    sparse.model.frames = 1
    assert note in sparse.model.turn("click Send", "none")[0]["text"]
    canvas = make_session({**SPLIT, "app": "Excalidraw", "window": "Excalidraw"})
    canvas.model.frames = 1
    assert note in canvas.model.turn("click Send", "none")[0]["text"]


def test_toolbar_first_and_curved_strokes_in_every_prompt():
    for prompt in (claude_cli.PLAN_PROMPT,):
        assert "never guess single-letter hotkeys, which differ per app and can pick the eraser or delete" in prompt
        assert 'one drag with "points" (2 to 80 waypoints' in prompt
        assert "draw_excalidraw" not in prompt
    assert claude_cli.LONG_REPLIES == ("create_artifact",)
    with pytest.raises(ValueError, match="unknown action"):
        parse_action({"action": "draw_excalidraw", "shapes": []})


def test_moonwalks_own_windows_do_not_keep_clicks_away():
    """Clicks pass through moonwalk's own windows, so Claude is not told to click around them."""
    s = make_session(MAIL)
    s.on_message(json.dumps({"type": "state_snapshot", "screen": {"width": 1440, "height": 900},
                             "own_frames": [[980, 12, 600, 87]]}))
    assert "Moonwalk's panel" not in s.model.turn("click Send", "none")[0]["text"]


def test_curved_drags_and_clipboard_paste():
    curve = parse_action({"action": "drag", "points": [[100, 200], [160.4, 150], [-220, 200]], "fast": True})
    assert curve == {"action": "drag", "points": [[100, 200], [160, 150], [-220, 200]], "fast": True}
    assert parse_action({"action": "drag", "points": [[0, 0], [5, 5]]}) == {"action": "drag", "points": [[0, 0], [5, 5]]}
    for bad in ([[0, 0]], [[i, i] for i in range(81)], [[0, "a"], [1, 1]], [[0, 0, 0], [1, 1]], "x", [[True, 0], [1, 1]]):
        with pytest.raises(ValueError):
            parse_action({"action": "drag", "points": bad})
    assert server.step_label(curve) == "Draw curve" and not claude_cli.unchecked_drag([{**curve, "check": None}])
    import telemetry
    assert telemetry.action_summary(curve) == "Draw curve"
    assert parse_action({"action": "clipboard_paste", "text": "hi"}) == {"action": "clipboard_paste", "text": "hi"}
    for bad in ("", None, "x" * (512 * 1024 + 1)):
        with pytest.raises(ValueError):
            parse_action({"action": "clipboard_paste", "text": bad})
    assert server.step_label({"action": "clipboard_paste", "text": "x" * 9000}) == "Paste text"
    assert telemetry.action_summary({"action": "clipboard_paste", "text": "x" * 9000}) == "Paste text"
    for prompt in (claude_cli.PLAN_PROMPT,):
        assert '{"action":"drag","points":[[100,200],[160,150],[220,200]],"fast":true}' in prompt
        assert '{"action":"clipboard_paste","text":"..."}' in prompt
