"""Join a running session as its speech source and play a WAV file as the mic track, in real time.

Needs a server with MOONWALK_STT=1 and MOONWALK_TEST_JOIN=1. Prints when the first and last loud samples go out,
in wall-clock time, then keeps sending silence so the VAD can end the utterance.

    cd server && uv run python ../bench/inject_speech.py SESSION_ID speech.wav [seconds_after_end]
"""
import asyncio
import os
import sys
import time
import wave
from fractions import Fraction

import aiohttp
import av
import numpy as np
from aiortc import MediaStreamTrack, RTCPeerConnection, RTCSessionDescription

URL = os.environ.get("MOONWALK_URL", "http://127.0.0.1:8765/session")
# The Mac app starts its server with a token; the test passes it here.
HEADERS = {"X-Moonwalk-Token": os.environ["MOONWALK_TOKEN"]} if os.environ.get("MOONWALK_TOKEN") else {}


class WavTrack(MediaStreamTrack):
    kind = "audio"

    def __init__(self, samples, rate):
        super().__init__()
        self.samples, self.rate, self.n, self.pos, self.t0 = samples, rate, rate // 50, 0, None
        loud = np.nonzero(np.abs(samples.astype(np.int32)) > 0.02 * 32768)[0]
        self.first, self.last = int(loud[0]), int(loud[-1])
        self.ended = asyncio.Event()

    async def recv(self):
        self.t0 = self.t0 or time.time()
        await asyncio.sleep(max(0.0, self.t0 + self.pos / self.rate - time.time()))
        chunk = self.samples[self.pos:self.pos + self.n]
        chunk = np.concatenate([chunk, np.zeros(self.n - len(chunk), np.int16)])
        for name, at in (("speech_start", self.first), ("speech_end", self.last)):
            if self.pos <= at < self.pos + self.n:
                print(f"voice {name} t={time.time() + (at - self.pos) / self.rate:.3f}", flush=True)
                if name == "speech_end":
                    self.ended.set()
        frame = av.AudioFrame.from_ndarray(chunk.reshape(1, -1), format="s16", layout="mono")
        frame.sample_rate, frame.pts, frame.time_base = self.rate, self.pos, Fraction(1, self.rate)
        self.pos += self.n
        return frame


async def main(session_id, path, after):
    with wave.open(path) as w:
        assert w.getsampwidth() == 2 and w.getnchannels() == 1, "expects 16-bit mono"
        rate, samples = w.getframerate(), np.frombuffer(w.readframes(w.getnframes()), np.int16)
    track = WavTrack(samples, rate)
    pc = RTCPeerConnection()
    pc.addTransceiver(track, direction="sendonly")
    await pc.setLocalDescription(await pc.createOffer())
    async with aiohttp.ClientSession() as http:
        async with http.post(URL, headers=HEADERS, json={"sdp": pc.localDescription.sdp, "type": "offer", "join": session_id}) as r:
            answer = await r.json()
            if r.status != 200:
                raise SystemExit(f"join failed: {answer}")
    await pc.setRemoteDescription(RTCSessionDescription(**answer))
    await track.ended.wait()
    await asyncio.sleep(after)
    await pc.close()


if __name__ == "__main__":
    asyncio.run(main(sys.argv[1], sys.argv[2], float(sys.argv[3]) if len(sys.argv) > 3 else 20))
