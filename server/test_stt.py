"""stt.Transcriber on `say` audio sent over a loopback WebRTC connection (Opus, 48 kHz) at real-time pace.

Runs only with MOONWALK_STT=1: it takes about 100 s and loads the chosen voice model (386 MB download on first use).
"""
import asyncio
import os
import re
import shutil
import statistics
import subprocess
import tempfile
import time
from fractions import Fraction

import av
import numpy as np
import pytest
from aiohttp import web
from aiortc import AudioStreamTrack, RTCPeerConnection
from aiortc.mediastreams import MediaStreamError

import server
import stt
from test_server import Client

SR = 48000
SAMPLES = 960  # 20 ms, what the browser's Opus encoder sends per packet
SENTENCES = [
    "Open the settings page and turn on dark mode.",
    "Search for flights from Delhi to Bangalore next Friday.",
    "Click the send button and then close the window.",
    "Scroll down to the pricing section and read me the first plan.",
    "Type hello world into the message box and press enter.",
    "Go back to the previous tab and refresh it.",
]

pytestmark = pytest.mark.skipif(not (os.environ.get("MOONWALK_STT") and shutil.which("say")),
                                reason="set MOONWALK_STT=1 on macOS to run the STT tests")


def say(text, voice):
    """Return int16 mono 48 kHz speech trimmed to where the waveform exceeds 300."""
    with tempfile.NamedTemporaryFile(suffix=".wav") as f:
        subprocess.run(["say", "-v", voice, "-o", f.name, f"--data-format=LEI16@{SR}", text], check=True)
        with av.open(f.name) as c:
            pcm = np.concatenate([fr.to_ndarray()[0] for fr in c.decode(audio=0)])
    loud = np.flatnonzero(np.abs(pcm.astype(np.int32)) > 300)
    return pcm[loud[0]:loud[-1] + 1]


def words(text):
    return re.sub(r"[^a-z0-9' ]+", " ", text.lower().replace("-", " ")).split()


def wer(ref, hyp):
    r, h = words(ref), words(hyp)
    prev = list(range(len(h) + 1))
    for i, rw in enumerate(r, 1):
        cur = [i]
        for j, hw in enumerate(h, 1):
            cur.append(min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (rw != hw)))
        prev = cur
    return prev[-1] / max(1, len(r))


class PcmTrack(AudioStreamTrack):
    """Sends pcm in 20 ms frames at real-time pace, then silence. t0 is when the first frame left."""

    def __init__(self, pcm):
        super().__init__()
        self.pcm, self.n, self.t0 = pcm, 0, None

    async def recv(self):
        if self.t0 is None:
            self.t0 = time.monotonic()
        await asyncio.sleep(max(0, self.t0 + self.n * SAMPLES / SR - time.monotonic()))
        chunk = self.pcm[self.n * SAMPLES:(self.n + 1) * SAMPLES]
        chunk = np.pad(chunk, (0, SAMPLES - len(chunk)))
        frame = av.AudioFrame.from_ndarray(chunk.reshape(1, -1), format="s16", layout="mono")
        frame.sample_rate, frame.pts, frame.time_base = SR, self.n * SAMPLES, Fraction(1, SR)
        self.n += 1
        return frame


async def run(clips, gap):
    """Stream clips separated by gap seconds of silence; return per-clip (speech_start, speech_end) and events."""
    silence = lambda s: np.zeros(int(s * SR), np.int16)
    parts, bounds, t = [silence(0.5)], [], 0.5
    for pcm in clips:
        bounds.append((t, t + len(pcm) / SR))
        parts += [pcm, silence(gap)]
        t += len(pcm) / SR + gap
    track = PcmTrack(np.concatenate(parts))

    events = []
    tr = stt.Transcriber(lambda s: events.append(("partial", s, time.monotonic())),
                         lambda s: events.append(("final", s, time.monotonic())))
    client, receiver = RTCPeerConnection(), RTCPeerConnection()
    client.addTrack(track)
    consumers = []

    @receiver.on("track")
    def on_track(remote):
        async def consume():
            try:
                while True:
                    tr.feed(await remote.recv())
            except MediaStreamError:
                pass
        consumers.append(asyncio.ensure_future(consume()))

    await client.setLocalDescription(await client.createOffer())
    await receiver.setRemoteDescription(client.localDescription)
    await receiver.setLocalDescription(await receiver.createAnswer())
    await client.setRemoteDescription(receiver.localDescription)
    while track.t0 is None:
        await asyncio.sleep(0.01)
    await asyncio.sleep(t + 1.0 - (time.monotonic() - track.t0))
    await client.close()
    await receiver.close()
    await asyncio.gather(*consumers)
    await tr.close()
    return [(track.t0 + s, track.t0 + e) for s, e in bounds], events


def measure(refs, bounds, events):
    finals = [e for e in events if e[0] == "final"]
    assert len(finals) == len(refs), [f[1] for f in finals]
    rows, prev = [], 0
    for ref, (s, e), (_, hyp, tf) in zip(refs, bounds, finals):
        partials = [ev for ev in events if ev[0] == "partial" and prev < ev[2] < tf]
        prev = tf
        rows.append({"ref": ref, "hyp": hyp, "wer": wer(ref, hyp), "partials": len(partials),
                     "first_partial": partials[0][2] - s if partials else None, "final": tf - e})
    for r in rows:
        fp = f"{r['first_partial']:.3f}" if r["first_partial"] is not None else "none"
        print(f"first partial {fp} s  final {r['final']:.3f} s  partials {r['partials']}  wer {r['wer']:.2f}  {r['hyp']!r}")
    return rows


def test_clips():
    async def main():
        await stt.load()
        refs = SENTENCES * 2
        clips = [say(s, "Samantha") for s in SENTENCES] + [say(s, "Daniel") for s in SENTENCES]
        rows = measure(refs, *await run(clips, gap=1.5))
        fp = [r["first_partial"] for r in rows if r["first_partial"] is not None]
        fin = [r["final"] for r in rows]
        mean_wer = statistics.mean(r["wer"] for r in rows)
        print(f"first partial median {statistics.median(fp):.3f} s max {max(fp):.3f} s; "
              f"final after speech end median {statistics.median(fin):.3f} s max {max(fin):.3f} s; "
              f"WER {mean_wer:.3f} over {len(rows)} clips")
        assert len(fp) == len(rows)
        assert statistics.median(fp) < 0.8
        assert statistics.median(fin) < 0.6
        assert mean_wer < 0.05
    asyncio.run(main())


def test_spoken_yes_and_stop_listening(monkeypatch):
    """Through the real server: "Delete it" is held, a spoken yes allows it, "stop listening" turns the mic off."""
    monkeypatch.setattr(server, "STT", True)
    monkeypatch.setattr(server, "SAFETY_ALLOW", False)
    monkeypatch.setattr(server, "SAFETY_HOLD_S", 8)

    async def main():
        app = server.make_app(server.ScriptedModel)
        runner = web.AppRunner(app)
        await runner.setup()
        site = web.TCPSite(runner, "127.0.0.1", 0)
        await site.start()
        gap = np.zeros(int(2.5 * SR), np.int16)
        track = PcmTrack(np.concatenate([gap] + [x for t in ("Delete it.", "Yes.", "Stop listening.") for x in (say(t, "Samantha"), gap)]))
        c, seen = Client(), []
        c.mic = track
        try:
            await c.connect(f"http://127.0.0.1:{site._server.sockets[0].getsockname()[1]}/session")
            while not seen or seen[-1] != {"type": "voice.listening", "on": False}:
                msg = await asyncio.wait_for(c.inbox.get(), 15)
                seen.append(msg)
                if msg["type"] == "computer.commands":
                    c.send(type="computer.command.results", id=msg["commands"][0]["id"], ok=True)
        finally:
            await c.pc.close()
            await runner.cleanup()
        kinds = [m["type"] for m in seen if m["type"] not in ("transcript.partial", "voice.models", "agent.status", "telemetry.updated")]
        assert kinds == ["session.created", "transcript.final", "computer.commands", "computer.commands",
                         "computer.safety.started", "transcript.final", "computer.safety.finished", "computer.commands",
                         "computer.commands", "agent.message", "transcript.final", "voice.listening"], kinds
        assert next(m for m in seen if m["type"] == "computer.safety.finished")["allowed"] is True
    asyncio.run(main())


def test_two_utterances():
    async def main():
        await stt.load()
        refs = SENTENCES[:2]
        # 0.6 s gap: longer than the 320 ms hangover, short enough to catch a hangover that never fires
        rows = measure(refs, *await run([say(s, "Samantha") for s in refs], gap=0.6))
        assert all(r["wer"] < 0.2 for r in rows)
    asyncio.run(main())


def test_semantic_endpointing_real_speech():
    """Crisp complete commands endpoint faster than normal phrases, and a mid-thought pause stays one utterance."""
    async def main():
        await stt.load()
        complete_refs = ["Open Chrome.", "New tab.", "Scroll down.", "Undo."]
        complete_rows = measure(complete_refs, *await run([say(s, "Samantha") for s in complete_refs], gap=1.0))
        normal_refs = SENTENCES[:2]
        normal_rows = measure(normal_refs, *await run([say(s, "Samantha") for s in normal_refs], gap=1.0))
        complete_med = statistics.median(r["final"] for r in complete_rows)
        normal_med = statistics.median(r["final"] for r in normal_rows)
        print(f"semantic endpoint median: complete {complete_med:.3f} s vs normal {normal_med:.3f} s")
        assert complete_med < normal_med
        assert complete_med < 0.36
        # Incomplete phrase followed by a 0.45 s mid-thought pause stays a single utterance.
        pause_clip = np.concatenate([say("Open the", "Samantha"), np.zeros(int(0.45 * SR), np.int16), say("Chrome browser.", "Samantha")])
        _, events = await run([pause_clip], gap=1.2)
        finals = [e[1] for e in events if e[0] == "final"]
        print(f"mid-thought pause finals: {finals}")
        assert len(finals) == 1
        assert "chrome" in finals[0].lower()
    asyncio.run(main())


def test_push_to_talk_real_speech(monkeypatch):
    """Held through a 1.5 s pause, the instruction stays one utterance; release finalizes without waiting for silence."""
    async def main():
        await stt.load()
        monkeypatch.setattr(stt, "_warm_at", 0.0)  # idle model: the press warms it
        finals = []
        tr = stt.Transcriber(print, lambda t: finals.append((t, time.monotonic())))
        held = np.concatenate([np.zeros(int(0.3 * SR), np.int16), say("Open the", "Samantha"), np.zeros(int(1.5 * SR), np.int16),
                               say("Chrome browser.", "Samantha"), np.zeros(int(0.1 * SR), np.int16)])
        pcm = np.concatenate([held, np.zeros(int(0.22 * SR), np.int16)])  # the client sends 220 ms after the release
        tr.set_ptt(True)
        t0, released = time.monotonic(), None
        for n in range(0, len(pcm), SAMPLES):
            if released is None and n >= len(held):
                released = time.monotonic()
                tr.set_ptt(False)
            frame = av.AudioFrame.from_ndarray(pcm[n:n + SAMPLES].reshape(1, -1), format="s16", layout="mono")
            frame.sample_rate = SR
            tr.feed(frame)
            await asyncio.sleep(max(0, t0 + (n + SAMPLES) / SR - time.monotonic()))
        await tr.close()
        print(f"push-to-talk final {finals[0][1] - released:.3f} s after release: {finals[0][0]!r}")
        assert len(finals) == 1 and "chrome" in finals[0][0].lower()
        assert finals[0][1] - released < 0.25
    asyncio.run(main())
