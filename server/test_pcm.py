import asyncio
from types import SimpleNamespace

import numpy as np
import pytest

import server
import stt


def test_pcm_chunks_and_timer(monkeypatch):
    monkeypatch.setattr(stt, '_engine', object())

    async def scenario():
        transcriber = stt.Transcriber(None, None)
        chunks = []
        def collect(chunk):
            chunks.append(chunk.copy())
            transcriber.speech = [chunk]
        transcriber._chunk = collect
        transcriber.resampler = None
        samples = np.tile(np.array([-32768, -1, 0, 32767], dtype='<i2'), 240)
        transcriber.feed_pcm(samples[:480].tobytes())
        assert not chunks and len(transcriber.pending) == 480
        transcriber.feed_pcm(bytearray(samples[480:].tobytes()))
        assert len(chunks) == 1 and len(transcriber.pending) == 448
        np.testing.assert_array_equal(chunks[0], samples[:512].astype(np.float32) / 32768)
        assert chunks[0].dtype == np.float32
        timer = transcriber.no_audio
        transcriber.feed_pcm(np.zeros(64, dtype='<i2').tobytes())
        assert len(chunks) == 2 and len(transcriber.pending) == 0
        assert timer.cancelled() and transcriber.no_audio is not timer
        transcriber.no_audio.cancel()
        with pytest.raises(ValueError):
            transcriber.feed_pcm(b'\x00')
    asyncio.run(scenario())


def test_pcm_ignored_before_model_load(monkeypatch):
    monkeypatch.setattr(stt, '_engine', None)
    transcriber = stt.Transcriber(None, None)
    transcriber.feed_pcm(b'\x00' * 1024)
    assert len(transcriber.pending) == 0 and transcriber.no_audio is None


def test_binary_channel_respects_listening():
    received = []
    session = SimpleNamespace(stt=SimpleNamespace(feed_pcm=received.append), listening=True)
    server.Session.on_message(session, b'\x00\x01')
    server.Session.on_message(session, bytearray(b'\x02\x03'))
    session.listening = False
    server.Session.on_message(session, b'\x04\x05')
    session.stt = None
    session.listening = True
    server.Session.on_message(session, b'\x06\x07')
    assert received == [b'\x00\x01', bytearray(b'\x02\x03')]


@pytest.mark.parametrize('busy', [False, True])
@pytest.mark.parametrize('ptt', [False, True])
def test_mic_off_finalizes_pcm_and_reopens(monkeypatch, busy, ptt):
    import json
    import time

    decoded, finals = [], []
    def decode(pcm):
        decoded.append(pcm.copy())
        return f'utterance {len(decoded)}'
    monkeypatch.setattr(stt, '_engine', object())
    monkeypatch.setattr(stt, '_decode', decode)
    monkeypatch.setattr(stt, '_warm_at', time.monotonic())
    monkeypatch.setattr(stt, 'SileroVoiceActivityDetector',
                        lambda: SimpleNamespace(process_samples=lambda samples: 1.0, reset=lambda: None))

    async def scenario():
        transcriber = stt.Transcriber(None, finals.append, step=10)
        session = SimpleNamespace(stt=transcriber, listening=True, is_busy=lambda: busy,
                                  emit_status=lambda *args: None)
        def message(kind, **fields):
            server.Session.on_message(session, json.dumps({'type': kind, **fields}))
        packet = np.full(480, 16384, dtype='<i2').tobytes()
        if ptt:
            message('voice.ptt', active=True)
        for _ in range(16):
            server.Session.on_message(session, packet)
        utterance = transcriber.utt
        resampler = transcriber.resampler
        if ptt:
            message('voice.ptt', active=False)
        releasing, no_audio = transcriber.releasing, transcriber.no_audio
        await asyncio.sleep(0.2)
        assert not finals and transcriber.speech
        if ptt:
            assert stt.RELEASE_S == 0.25 and not releasing.cancelled()
        message('voice.listening', on=False)
        assert transcriber.utt == utterance
        assert transcriber.speech is None and not transcriber.ptt
        assert transcriber.resampler is not resampler
        assert not len(transcriber.pending) and not transcriber.preroll
        assert no_audio.cancelled() and transcriber.no_audio is None
        if ptt:
            assert releasing.cancelled() and transcriber.releasing is None
        await asyncio.wait_for(transcriber.close(), 2)
        assert finals == ['utterance 1']
        np.testing.assert_array_equal(decoded[0], np.full(16 * 480, 0.5, np.float32))

        message('voice.listening', on=True)
        message('voice.ptt', active=True)
        server.Session.on_message(session, np.full(2 * stt.CHUNK, 8192, dtype='<i2').tobytes())
        message('voice.ptt', active=False)
        message('voice.listening', on=False)
        await asyncio.wait_for(transcriber.close(), 2)
        assert finals == ['utterance 1', 'utterance 2']
        np.testing.assert_array_equal(decoded[1], np.full(2 * stt.CHUNK, 0.25, np.float32))
    asyncio.run(scenario())


def test_mic_off_without_speech_resets(monkeypatch):
    transcriber = stt.Transcriber(None, None)
    resets = []
    monkeypatch.setattr(transcriber, 'reset', lambda: resets.append(True))
    for speech in (None, []):
        transcriber.speech = speech
        transcriber.stop_listening()
    assert resets == [True, True]
