"""A second peer joins a session as its speech source (MOONWALK_TEST_JOIN=1); the Parakeet model is not loaded."""
import asyncio
import time

import aiohttp
import aioice.ice
from aiohttp import web
from aiortc import AudioStreamTrack, RTCSessionDescription

import server
import stt
from server import ScriptedModel, local_peer, make_app
from test_server import Client

FED = []  # audio frames passed to Transcriber.feed


async def post(url, pc, **extra):
    await pc.setLocalDescription(await pc.createOffer())
    async with aiohttp.ClientSession() as http:
        async with http.post(url, json={"sdp": pc.localDescription.sdp, "type": "offer", **extra}) as r:
            return r.status, await r.json()


def test_join_feeds_stt(monkeypatch):
    monkeypatch.setattr(server, "STT", True)
    monkeypatch.setattr(server, "TEST_JOIN", True)

    async def no_load(*args):
        pass
    monkeypatch.setattr(stt, "load", no_load)
    FED.clear()
    monkeypatch.setattr(stt.Transcriber, "feed", lambda self, f: FED.append(f))
    asyncio.run(scenario())


async def scenario():
    app = make_app(ScriptedModel)
    runner = web.AppRunner(app)
    await runner.setup()
    site = web.TCPSite(runner, "127.0.0.1", 0)
    await site.start()
    url = f"http://127.0.0.1:{site._server.sockets[0].getsockname()[1]}/session"
    c, mic = Client(), local_peer()
    try:
        await c.connect(url)
        session = next(iter(app[server.SESSIONS]))
        status, _ = await post(url, local_peer(), join="nope")
        assert status == 404
        # Before the join nothing feeds STT: a voice test must never transcribe the real microphone.
        while not session.audio_seq:
            await asyncio.sleep(0.05)
        await asyncio.sleep(0.3)
        assert not FED
        mic.addTransceiver(AudioStreamTrack(), direction="sendonly")
        status, _ = await post(url, mic, join=session.id, mic=True)  # nor may a real microphone join
        assert status == 409
        status, answer = await post(url, mic, join=session.id)
        assert status == 200 and len(app[server.SESSIONS]) == 1
        await mic.setRemoteDescription(RTCSessionDescription(**answer))
        deadline = time.monotonic() + 10
        while session.stt_track is None:
            assert time.monotonic() < deadline, "joined track never arrived"
            await asyncio.sleep(0.05)
        # From now on only the joined track feeds STT: the times of its frames go up, those of both tracks would jump.
        while len(FED) < 50:
            assert time.monotonic() < deadline + 20, "the joined track feeds nothing"
            await asyncio.sleep(0.05)
        times = [f.pts for f in FED]
        assert times == sorted(set(times))
    finally:
        await mic.close()
        await c.pc.close()
        await runner.cleanup()


def test_microphone_joins_and_leaves(monkeypatch):
    monkeypatch.setattr(server, "STT", True)
    asked = []  # a STUN server on the internet, which can take 5 s to not answer
    monkeypatch.setattr(aioice.ice, "server_reflexive_candidate", lambda *a: asked.append(a) or asyncio.sleep(0))

    async def no_load():
        pass
    monkeypatch.setattr(stt, "load", no_load)
    resets = []
    real_reset = stt.Transcriber.reset
    monkeypatch.setattr(stt.Transcriber, "reset", lambda self: resets.append(1) or real_reset(self))

    async def run():
        app = make_app(ScriptedModel)
        runner = web.AppRunner(app)
        await runner.setup()
        site = web.TCPSite(runner, "127.0.0.1", 0)
        await site.start()
        url = f"http://127.0.0.1:{site._server.sockets[0].getsockname()[1]}/session"
        c = Client()
        try:
            await c.connect(url)
            session = next(iter(app[server.SESSIONS]))
            for _ in range(2):  # talking again opens a new connection
                mic = local_peer()
                mic.addTransceiver(AudioStreamTrack(), direction="sendonly")
                t0 = time.monotonic()
                status, answer = await post(url, mic, join=session.id, mic=True)
                assert status == 200
                await mic.setRemoteDescription(RTCSessionDescription(**answer))
                while mic.connectionState != "connected":
                    assert time.monotonic() - t0 < 10
                    await asyncio.sleep(0.01)
                assert session.stt_track and len(session.joined) == 1
                joined_at = len(resets)
                assert joined_at  # the joined track starts from a clean transcriber
                await mic.close()
                while session.joined:
                    assert time.monotonic() - t0 < 20
                    await asyncio.sleep(0.05)
                assert session.stt_track is None and len(resets) > joined_at  # and so does the mic it hands back to
            before = len(resets)
            session.on_message('{"type":"voice.listening","on":false}')  # mic off while idle
            assert len(resets) == before + 1
            assert not asked
        finally:
            await c.pc.close()
            await runner.cleanup()
    asyncio.run(run())
