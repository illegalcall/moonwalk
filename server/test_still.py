"""Native-size stills of the screen for planner calls (protocol.md, screen.still)."""
import asyncio
import base64
import io
import json
import time

import av
import numpy as np
import pytest
from aiohttp.test_utils import TestClient, TestServer

import claude_cli
import pictures
import server
from claude_cli import encode_frame
from parallel import JobView
from test_claude_cli import MAIL, make_session, red_frame
from test_plan import plan_session, sent, turns

MONITOR = {"x": 1512, "y": -120, "width": 2560, "height": 1440, "scale": 1}
LAPTOP = {"x": 0, "y": 0, "width": 1512, "height": 982, "scale": 2}


def native(screen, marks=()):
    """NV12 bytes of a native-size gray picture of `screen` with a white 4 pt square around each global point."""
    k = screen["scale"]
    w, h = screen["width"] * k, screen["height"] * k
    y = np.full((h, w), 90, np.uint8)
    for px, py in marks:
        u, v = (px - screen["x"]) * k, (py - screen["y"]) * k
        y[v - 2 * k:v + 2 * k, u - 2 * k:u + 2 * k] = 255
    return w, h, y.tobytes() + bytes([128]) * (w * h // 2)


def decoded(b64):
    return next(av.open(io.BytesIO(base64.b64decode(b64))).decode(video=0)).to_ndarray(format="rgb24")


def url(id, w, h, screen):
    return f"/still?id={id}&width={w}&height={h}&x={screen['x']}&y={screen['y']}&points_wide={screen['width']}&points_high={screen['height']}"


def with_client(use, screen=MONITOR):
    """Runs use(client, session) for a session on `screen` in a served app whose client can send stills."""
    async def go():
        app = server.make_app(server.ScriptedModel)
        async with TestClient(TestServer(app)) as c:
            s = make_session(MAIL)
            s.screen, s.sends_stills = screen, True
            app[server.SESSIONS].add(s)
            try:
                return await use(c, s)
            finally:
                app[server.SESSIONS].clear()
    return asyncio.run(go())


async def asked(s):
    """The id of the still the session asks for."""
    while not (ids := [m["id"] for m in s.channel.sent if m["type"] == "screen.still"]):
        await asyncio.sleep(0)
    return ids[-1]


@pytest.mark.parametrize("screen", [MONITOR, LAPTOP])
def test_a_posted_still_maps_back_to_exact_points(screen):
    mark = (screen["x"] + 1100, screen["y"] + 700)
    w, h, data = native(screen, [mark])

    async def use(c, s):
        still = asyncio.ensure_future(s.still())
        r = await c.post(url(await asked(s), w, h, screen), data=data)
        assert r.status == 200
        return await still
    f = with_client(use, screen)
    assert (f.image.width, f.image.height) == (w, h)
    for crop in (None, (screen["x"] + 300, screen["y"] + 200, 1000, 600)):
        b64, sx, sy, ox, oy, cropped = encode_frame(f, screen, crop)
        img = decoded(b64)
        assert cropped is bool(crop)
        if crop:
            assert sx == sy == 1 / screen["scale"]  # cut from native pixels
        assert abs(int(img[5, 5, 0]) - 90) <= 2  # full-range luma, neither stretched nor squeezed
        vs, us = np.nonzero(img[:, :, 0] > 170)
        assert abs(ox + (us.mean() + 0.5) * sx - mark[0]) <= 0.75 and abs(oy + (vs.mean() + 0.5) * sy - mark[1]) <= 0.75


def test_a_late_wrong_or_unasked_still_is_not_used(monkeypatch):
    monkeypatch.setattr(server, "STILL_TIMEOUT_S", 0.2)
    w, h, data = native(MONITOR)

    async def use(c, s):
        assert (await c.post(url("nobody", w, h, MONITOR), data=data)).status == 404
        still = asyncio.ensure_future(s.still())
        assert (await c.post(url(await asked(s), w, h, MONITOR), data=data[:100])).status == 400
        assert (await c.post(url(await asked(s), 0, -4, MONITOR), data=data)).status == 400
        assert (await c.post(url(await asked(s), "x", h, MONITOR), data=data)).status == 400
        assert await still is None  # nothing usable came in time
        s.channel.sent.clear()
        still = asyncio.ensure_future(s.still())
        await c.post(url(await asked(s), w, h, LAPTOP), data=data)  # a display the session no longer shows
        assert await still is None
        s.channel.sent.clear()
        s.sends_stills = False
        assert await s.still() is None and not s.channel.sent  # an older client is not asked
    with_client(use)


def test_the_turn_shows_the_still():
    s = make_session({"type": "ax.snapshot", "app": "Mail", "window": "Inbox", "elements": [
        {"id": f"e{i}", "role": "AXButton", "name": f"B{i}", "frame": [i, i, 5, 5]} for i in range(30)]})
    s.screen = {**MONITOR, "x": 0, "y": 0}
    s.recent.clear()
    for seq in (5, 6, 7):  # the video, already on its way when the still is taken
        s.frame = server.Frame(red_frame(), time.monotonic(), seq)
        s.recent.append(s.frame)
    image = av.VideoFrame.from_ndarray(np.full((1440, 2560, 3), 200, np.uint8), format="rgb24")
    content = s.model.turn("type hello", "none", server.Frame(image, time.monotonic(), 7))
    pictures = [decoded(c["source"]["data"]) for c in content if c["type"] == "image"]
    assert [p.shape[1] for p in pictures] == [1280]
    assert pictures[-1].min() > 190  # the still, not the red video
    assert s.model.view == claude_cli.View(0, 0, 2, 2)
    assert s.model.shown_seq == 7
    # A second still while no new video frame came is a new picture.
    dark = av.VideoFrame.from_ndarray(np.full((1440, 2560, 3), 20, np.uint8), format="rgb24")
    content = s.model.turn("type hello", "none", server.Frame(dark, time.monotonic(), 7))
    assert decoded(content[-1]["source"]["data"]).max() < 30


@pytest.mark.parametrize("size", [(2560, 1440), (3024, 1964), (5120, 2880), (1440, 2560), (1280, 720), (2576, 2576)])
def test_pictures_stay_within_what_claude_sees_unscaled(size):
    w, h = pictures.fit(*size, claude_cli.LONG_EDGE)
    assert max(w, h) <= 2576 and -(-w // 28) * -(-h // 28) <= 4784
    assert abs(w / h - size[0] / size[1]) < 0.003
    if size in ((2560, 1440), (1280, 720)):
        assert (w, h) == size  # native pixels


def test_jpeg_keeps_small_detail():
    rng = np.random.default_rng(1)
    src = np.repeat(rng.integers(0, 2, (720, 1280), np.uint8)[:, :, None] * 160 + 40, 3, axis=2).astype(np.uint8)
    got = decoded(base64.b64encode(claude_cli.jpeg(av.VideoFrame.from_ndarray(src, format="rgb24"))))
    assert 10 * np.log10(255 ** 2 / ((got.astype(float) - src) ** 2).mean()) > 32


def test_a_still_needs_the_token(monkeypatch):
    monkeypatch.setenv("MOONWALK_TOKEN", "tok")
    w, h, data = native(MONITOR)

    async def use(c, s):
        still = asyncio.ensure_future(s.still())
        to = url(await asked(s), w, h, MONITOR)
        assert (await c.post(to, data=data)).status == 403
        assert (await c.post(to, data=data, headers={"X-Moonwalk-Token": "wrong"})).status == 403
        assert not still.done()
        assert (await c.post(to, data=data, headers={"X-Moonwalk-Token": "tok"})).status == 200
        assert (await still).image.width == w
    with_client(use)


def test_while_the_capture_switches_displays_the_turn_waits_for_the_new_display(monkeypatch):
    """A still the client marks pending comes with the new display's first picture: it is waited for, up to a limit."""
    monkeypatch.setattr(server, "SWITCH_STILL_S", 0.5)
    w, h, data = native(LAPTOP)

    async def use(c, s):
        s.screen = LAPTOP
        still = asyncio.ensure_future(s.still())
        s.on_message(json.dumps({"type": "screen.still.pending", "id": await asked(s)}))
        await asyncio.sleep(0.3)  # longer than STILL_TIMEOUT_S
        assert (await c.post(url(await asked(s), w, h, LAPTOP), data=data)).status == 200
        assert (await still) is not None
        s.channel.sent.clear()
        t0 = time.monotonic()
        still = asyncio.ensure_future(s.still())
        s.on_message(json.dumps({"type": "screen.still.pending", "id": await asked(s)}))
        assert await still is None and 0.5 <= time.monotonic() - t0 < 1  # no picture came: the video frame, after the limit
        assert not s.still_pending
    with_client(use, LAPTOP)


def test_without_a_screen_the_still_is_waited_for_without_a_limit(monkeypatch):
    monkeypatch.setattr(server, "SWITCH_STILL_S", 0.2)
    w, h, data = native(LAPTOP)

    async def use(c, s):
        s.screen = LAPTOP
        for way in ("back", "stopped"):
            s.channel.sent.clear()
            still = asyncio.ensure_future(s.still())
            id = await asked(s)
            s.on_message(json.dumps({"type": "screen.still.pending", "id": id, "away": "locked"}))
            assert [m["detail"] for m in s.channel.sent if m["type"] == "agent.status"] == ["Waiting for you to unlock the Mac"]
            await asyncio.sleep(0.8)
            assert not still.done()
            if way == "back":
                s.on_message(json.dumps({"type": "screen.still.pending", "id": id, "away": False}))
                assert (await c.post(url(id, w, h, LAPTOP), data=data)).status == 200
                assert (await still) is not None
            else:
                still.cancel()
                await asyncio.gather(still, return_exceptions=True)
            assert not s.still_pending and not s.still_away
            s.on_message(json.dumps({"type": "screen.still.pending", "id": id, "away": "locked"}))  # nobody waits any more
            assert not s.still_away
    with_client(use, LAPTOP)


def test_a_task_goes_on_by_itself_when_the_screen_is_back(monkeypatch, tmp_path):
    """The display goes away for 3 s as the first plan arrives. No call and no step until it is back, then a new look."""
    click = {"action": "click", "target": "e6"}
    s = plan_session(monkeypatch, tmp_path, [{"plan": [click]}, {"plan": [click]}, {"done": True, "message": "sent", "outcome": "changed"}],
                     nack={"c1": {"reason": "screen_away"}})
    s.sends_stills, s.model.frames, send, asks = True, 1, s.channel.send, []

    def answer(raw):
        send(raw)
        if (m := json.loads(raw))["type"] == "screen.still":
            asks.append(m["id"])
            here = lambda: s.still_waiting[m["id"]].set_result(s.frame)
            if len(asks) == 2:
                s.on_message(json.dumps({"type": "screen.still.pending", "id": m["id"], "away": "no_display"}))
            else:
                here()
    s.channel.send = answer

    async def go():
        s.model.start()
        s.instruct("send it")
        for _ in range(500):
            if len(asks) == 2 or s.model_task.done():
                break
            await asyncio.sleep(0.01)
        await asyncio.sleep(3)
        assert not s.model_task.done() and len(turns(tmp_path)[1]) == 1 and len(sent(s, "computer.plan")) == 1
        s.still_waiting[asks[1]].set_result(s.frame)
        await asyncio.wait_for(s.model_task, 10)
        await s.model.close()
    asyncio.run(go())
    assert len(turns(tmp_path)[1]) == 3 and len(sent(s, "computer.plan")) == 2
    assert "the display was gone or locked" in turns(tmp_path)[1][1]
    assert sent(s, "agent.message")[-1]["text"] == "sent"


def test_only_what_the_planner_wrote_names_its_picture(monkeypatch, tmp_path):
    """The client refuses what was planned on a picture from before a lock. It answers the scroll with ok only when the
    message names no such picture, as it does after an unlock."""
    s = plan_session(monkeypatch, tmp_path, [{"plan": [{"action": "click", "target": "e6"}]},
                                             {"done": True, "message": "clicked", "outcome": "changed"}])
    s.sends_stills, s.model.frames, send, asks = True, 1, s.channel.send, []

    def answer(raw):
        send(raw)
        if (m := json.loads(raw))["type"] == "screen.still":
            asks.append(m["id"])
            s.still_waiting[m["id"]].set_result(s.frame)
    s.channel.send = answer

    async def go():
        s.model.start()
        for text in ("click the blue one", "scroll down"):
            s.instruct(text)
            await asyncio.wait_for(s.model_task, 10)
        await s.run_command({"action": "click", "target": "e6"}, None, via="plan")
        await s.model.close()
    asyncio.run(go())
    assert [m["still"] for m in sent(s, "computer.plan")] == asks[:1] and len(asks) == 3  # the third holds back the second reply
    scroll, click = sent(s, "computer.commands")
    assert scroll["commands"][0]["action"] == "scroll" and "still" not in scroll
    assert click["still"] == asks[1]


def test_each_task_names_its_own_picture():
    async def go():
        s = make_session(MAIL)
        s.sends_stills = True
        jobs = [s, JobView(s, "j1", "Notes", False)]
        for j in jobs:
            asking = asyncio.ensure_future(j.still())
            await asyncio.sleep(0)
            s.still_waiting[sent(s, "screen.still")[-1]["id"]].set_result(s.frame)
            await asking
        assert [j.still_id for j in jobs] == [m["id"] for m in sent(s, "screen.still")]
    asyncio.run(go())
