import asyncio
import json
import time
from fractions import Fraction

import aiohttp
import av
from aiohttp import web
from aiortc import AudioStreamTrack, RTCRtpSender, RTCSessionDescription, VideoStreamTrack

import server
from aiohttp.test_utils import TestClient, TestServer
from server import ScriptedModel, local_peer, make_app, needs_review


class SyntheticScreen(VideoStreamTrack):
    """10 fps grey frames with a moving bar, so the H.264 encoder has something to encode."""

    def __init__(self):
        super().__init__()
        self.n = 0

    async def recv(self):
        await asyncio.sleep(0.1)
        self.n += 1
        frame = av.VideoFrame(width=640, height=360, format="yuv420p")
        y = bytearray(640 * 360)
        x = (self.n * 16) % 640
        for row in range(360):
            y[row * 640 + x: row * 640 + x + 16] = b"\xff" * 16
        frame.planes[0].update(bytes(y))
        frame.planes[1].update(b"\x80" * frame.planes[1].buffer_size)
        frame.planes[2].update(b"\x80" * frame.planes[2].buffer_size)
        frame.pts, frame.time_base = self.n * 9000, Fraction(1, 90000)
        return frame


class Client:
    mic = None  # audio track to send instead of silence

    async def connect(self, url):
        self.pc = local_peer()
        self.inbox = asyncio.Queue()
        self.statuses = []
        self.ch = self.pc.createDataChannel("events", ordered=True)
        self.ch.on("message", lambda m: self.inbox.put_nowait(json.loads(m)))
        opened = asyncio.Event()
        self.ch.on("open", opened.set)
        video = self.pc.addTransceiver(SyntheticScreen(), direction="sendonly")
        video.setCodecPreferences([c for c in RTCRtpSender.getCapabilities("video").codecs if c.mimeType == "video/H264"])
        self.pc.addTransceiver(self.mic or AudioStreamTrack(), direction="sendonly")
        await self.pc.setLocalDescription(await self.pc.createOffer())
        async with aiohttp.ClientSession() as http:
            async with http.post(url, json={"sdp": self.pc.localDescription.sdp, "type": "offer"}) as r:
                self.answer = await r.json()
        await self.pc.setRemoteDescription(RTCSessionDescription(**self.answer))
        await asyncio.wait_for(opened.wait(), 10)

    def send(self, **msg):
        self.ch.send(json.dumps(msg))

    async def expect(self, kind, timeout=5):
        deadline = time.monotonic() + timeout
        while True:
            msg = await asyncio.wait_for(self.inbox.get(), max(0.01, deadline - time.monotonic()))
            if msg["type"] == "agent.status" and kind != "agent.status":
                self.statuses.append(msg)
                continue
            if msg["type"] == "telemetry.updated" and kind != "telemetry.updated":
                continue
            assert msg["type"] == kind, msg
            return msg

    async def command(self, action):
        cmd = (await self.expect("computer.commands"))["commands"][0]
        assert cmd["action"] == action, cmd
        return cmd

    async def silent(self, seconds=0.5):
        await asyncio.sleep(seconds)
        while not self.inbox.empty():
            msg = self.inbox.get_nowait()
            if msg["type"] == "agent.status":
                self.statuses.append(msg)
                continue
            if msg["type"] == "telemetry.updated":
                continue
            raise AssertionError(f"unexpected message: {msg}")

    async def run_ok(self, *actions):
        for action in actions:
            cmd = await self.command(action)
            self.send(type="computer.command.results", id=cmd["id"], ok=True)


def test_needs_review():
    assert needs_review({"action": "type", "text": "Submit the form"})
    assert not needs_review({"action": "type", "text": "open notes"})
    assert needs_review({"action": "key", "keys": ["cmd", "return"]})
    assert needs_review({"action": "key", "keys": ["cmd", "backspace"]})
    assert needs_review({"action": "key", "keys": ["command", "return"]})
    assert needs_review({"action": "key", "keys": ["control", "forwarddelete"]})
    assert needs_review({"action": "key", "keys": ["cmd", "s"]})
    assert needs_review({"action": "key", "keys": ["cmd", "shift", "w"]})
    assert needs_review({"action": "key", "keys": ["command", "q"]})
    assert not needs_review({"action": "key", "keys": ["cmd", "n"]})
    assert not needs_review({"action": "key", "keys": ["ctrl", "s"]})
    assert not needs_review({"action": "key", "keys": ["return"]})
    assert not needs_review({"action": "click", "x": 1, "y": 1})


def test_end_to_end():
    asyncio.run(end_to_end())


async def end_to_end():
    server.SAFETY_HOLD_S = 0.3
    app = make_app(ScriptedModel)
    runner = web.AppRunner(app)
    await runner.setup()
    site = web.TCPSite(runner, "127.0.0.1", 0)
    await site.start()
    port = site._server.sockets[0].getsockname()[1]
    c = Client()
    try:
        await c.connect(f"http://127.0.0.1:{port}/session")
        assert "H264" in c.answer["sdp"]
        await c.expect("session.created")
        assert len((await c.expect("voice.models"))["models"]) == 6
        assert (await c.expect("voice.id"))["ready"] is False
        c.send(type="state_snapshot", screen={"width": 1440, "height": 900, "scale": 2}, frontmost_app="Finder")
        session = next(iter(app[server.SESSIONS]))
        deadline = time.monotonic() + 10
        while session.frames_seen < 5 or not session.audio_seq:
            assert time.monotonic() < deadline, "no media"
            await asyncio.sleep(0.05)
        assert (session.frame.image.width, session.frame.image.height) == (640, 360)

        # Full sequence with results.
        c.send(type="input.text.append", text="open notes")
        move = await c.command("move")
        assert (move["x"], move["y"]) == (720, 450)
        c.send(type="computer.command.results", id=move["id"], ok=True)
        await c.run_ok("click", "type", "key")
        assert (await c.expect("agent.message"))["text"] == "done"

        # Nack stops the sequence.
        c.send(type="input.text.append", text="hello")
        await c.run_ok("move")
        click = await c.command("click")
        c.send(type="computer.input.nack", id=click["id"], reason="unsupported", detail="button back")
        assert (await c.expect("agent.message"))["text"] == "stopped at click: unsupported (button back)"
        await c.silent()

        # Failed result stops the sequence.
        c.send(type="input.text.append", text="hello")
        await c.run_ok("move", "click", "type")
        key = await c.command("key")
        c.send(type="computer.command.results", id=key["id"], ok=False, error="no focus")
        assert (await c.expect("agent.message"))["text"] == "stopped at key: no focus"

        # Safety hold, then allowed.
        c.send(type="input.text.append", text="send the report")
        await c.run_ok("move", "click")
        started = await c.expect("computer.safety.started")
        t0 = time.monotonic()
        finished = await c.expect("computer.safety.finished")
        assert time.monotonic() - t0 >= 0.25
        assert finished == {"type": "computer.safety.finished", "id": started["id"], "allowed": True}
        typed = await c.command("type")
        assert typed["id"] == started["id"] and typed["text"] == "send the report"
        c.send(type="computer.command.results", id=typed["id"], ok=True)
        await c.run_ok("key")
        assert (await c.expect("agent.message"))["text"] == "done"

        # Takeover stops commands until the next instruction.
        c.send(type="input.text.append", text="draft")
        move = await c.command("move")
        c.send(type="user.takeover")
        c.send(type="computer.command.results", id=move["id"], ok=True)
        assert (await c.expect("agent.message"))["text"] == "stopped at click: user_takeover"
        await c.silent()

        # Takeover during a safety hold denies the held command.
        c.send(type="input.text.append", text="delete it")
        await c.run_ok("move", "click")
        started = await c.expect("computer.safety.started")
        c.send(type="user.takeover")
        finished = await c.expect("computer.safety.finished")
        assert finished == {"type": "computer.safety.finished", "id": started["id"], "allowed": False,
                            "reason": "user_takeover"}
        assert (await c.expect("agent.message"))["text"] == "stopped at type: safety"
        await c.silent()

        # Hold denied by policy when the default is deny.
        server.SAFETY_ALLOW = False
        c.send(type="input.text.append", text="buy it")
        await c.run_ok("move", "click")
        started = await c.expect("computer.safety.started")
        finished = await c.expect("computer.safety.finished")
        assert finished == {"type": "computer.safety.finished", "id": started["id"], "allowed": False, "reason": "policy"}
        assert (await c.expect("agent.message"))["text"] == "stopped at type: safety"
        await c.silent()
        server.SAFETY_ALLOW = True

        # The user's answer in the panel decides before the hold ends: deny, then allow.
        server.SAFETY_ALLOW = False
        for allowed in (False, True):
            c.send(type="input.text.append", text="send the report")
            await c.run_ok("move", "click")
            started = await c.expect("computer.safety.started")
            assert started["what"] == 'type "send the report"'
            t0 = time.monotonic()
            c.send(type="computer.safety.decision", id=started["id"], allowed=allowed)
            finished = await c.expect("computer.safety.finished")
            assert time.monotonic() - t0 < 0.2 and finished["allowed"] is allowed
            if allowed:
                await c.run_ok("type", "key")
                assert (await c.expect("agent.message"))["text"] == "done"
            else:
                assert finished["reason"] == "user" and (await c.expect("agent.message"))["text"] == "stopped at type: safety"
        server.SAFETY_ALLOW = True

        # dry_run nacks do not stop the sequence; the hold still comes before the held command.
        c.send(type="input.text.append", text="send it")
        for action in ("move", "click"):
            cmd = await c.command(action)
            c.send(type="computer.input.nack", id=cmd["id"], reason="dry_run")
        started = await c.expect("computer.safety.started")
        assert (await c.expect("computer.safety.finished"))["allowed"]
        typed = await c.command("type")
        assert typed["id"] == started["id"]
        c.send(type="computer.input.nack", id=typed["id"], reason="dry_run")
        key = await c.command("key")
        c.send(type="computer.input.nack", id=key["id"], reason="dry_run")
        assert (await c.expect("agent.message"))["text"] == "done"

        # Next instruction resumes.
        c.send(type="input.text.append", text="resume")
        await c.run_ok("move", "click", "type", "key")
        assert (await c.expect("agent.message"))["text"] == "done"

        assert len(session.latencies) >= 15
        assert session.held == 6
        assert {m["phase"] for m in c.statuses} >= {"planning", "held", "done", "takeover"}
    finally:
        await c.pc.close()
        await runner.cleanup()
    assert session.closed




def test_telemetry_summary_by_purpose():
    import telemetry
    store = telemetry.Telemetry()
    for purpose, status, rid in [("hybrid_fast", "ok", 1), ("hybrid_fast", "ok", 2), ("hybrid_fast", "error", 3),
                                 ("hybrid_escalated", "ok", 2), ("hybrid_smart", "ok", 4)]:
        store.record_call("s1", provider="local", purpose=purpose, status=status, request_id=rid, input_tokens=100,
                          output_tokens=10, ttft_ms=400)
    app = make_app(ScriptedModel, telemetry_store=store)

    async def scenario():
        async with TestClient(TestServer(app)) as c:
            return await (await c.get("/telemetry/summary")).json()
    body = asyncio.run(scenario())
    assert {"totals", "by_model", "by_app"} <= set(body)  # the existing blocks are unchanged
    assert body["by_purpose"] == [
        {"purpose": "hybrid_fast", "calls": 3, "requests": 3, "errors": 1, "input_tokens": 300, "output_tokens": 30,
         "ttft_ms_avg": 400},
        {"purpose": "hybrid_escalated", "calls": 1, "requests": 1, "errors": 0, "input_tokens": 100,
         "output_tokens": 10, "ttft_ms_avg": 400},
        {"purpose": "hybrid_smart", "calls": 1, "requests": 1, "errors": 0, "input_tokens": 100, "output_tokens": 10,
         "ttft_ms_avg": 400}]
