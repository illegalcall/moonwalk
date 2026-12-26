"""Endpointing in stt.Transcriber with scripted speech probabilities and a fake decoder; no model is loaded."""
import asyncio
import threading
import types

import av
import numpy as np
import pytest

import stt


class Script:
    """Stands in for Silero: each chunk's first sample is the speech probability."""

    def process_samples(self, samples):
        return round(samples[0], 1)

    def reset(self):
        pass


async def settle():
    """Lets every decode a chunk started finish and its result reach the transcriber, however busy the Mac is. The
    decoder has one worker, so a no-op queued behind the decodes ends after them. A result can start one more decode
    (a candidate's final), hence the rounds."""
    loop = asyncio.get_running_loop()
    for _ in range(3):
        for _ in range(10):  # spawned tasks queue their decodes, and results wake the tasks waiting for them
            await asyncio.sleep(0)
        await loop.run_in_executor(stt._executor, lambda: None)
    for _ in range(10):
        await asyncio.sleep(0)


@pytest.fixture(autouse=True)
def no_release_timer(monkeypatch):
    """Only the test of the timer itself lets RELEASE_S run out while chunks are still being fed."""
    monkeypatch.setattr(stt, "RELEASE_S", 60)


@pytest.fixture
def decoded(monkeypatch):
    clips = []

    def decode(pcm):
        clips.append(pcm)
        return f"{len(pcm) // stt.CHUNK} chunks"
    monkeypatch.setattr(stt, "_decode", decode)
    monkeypatch.setattr(stt, "_engine", object())
    monkeypatch.setattr(stt, "SileroVoiceActivityDetector", Script)
    return clips


def play(pattern, level=0.9, wait=settle, **options):
    """Feed one 32 ms chunk per character, s speech or . silence, letting decodes finish after each. Return the events."""
    async def main():
        events = []
        tr = stt.Transcriber(lambda t: events.append(("partial", t)), lambda t: events.append(("final", t)),
                             **{"early": 0.192, **options})
        tr.loop = asyncio.get_running_loop()
        for i, c in enumerate(pattern):
            chunk = np.full(stt.CHUNK, level if c == "s" else 0.0, np.float32)
            chunk[1] = i / 1000  # makes every clip different
            tr._chunk(chunk)
            await wait()
        events.append(("end of audio", ""))
        await tr.close()
        return events, tr.stats
    return asyncio.run(main())


def test_final_reuses_the_early_decode(decoded):
    events, stats = play("." * 8 + "s" * 5 + "." * 10)
    # 5 chunks of pre-roll, 5 of speech, 6 of silence; decoded once, at 6 of the 10 silent chunks
    assert events == [("final", "16 chunks"), ("end of audio", "")]
    assert len(decoded) == 1 and stats == {"candidates": 1, "reused": 1, "finals": 1}


def test_the_early_clip_is_the_final_clip(decoded):
    pattern = "." * 8 + "s" * 5 + "." * 10
    play(pattern)
    play(pattern, early=1)  # no early decode: the final clip keeps the whole hangover
    play(pattern, early=0.192, hangover=0.192)  # endpoint at the early mark, so the final is decoded normally
    early, whole, normal = decoded
    assert np.array_equal(early, normal)
    assert np.array_equal(early, whole[:len(early)]) and len(whole) == len(early) + 4 * stt.CHUNK


def test_speech_that_resumes_revokes_the_early_decode(decoded):
    events, stats = play("." * 8 + "s" * 5 + "." * 8 + "s" * 3 + "." * 10)
    assert [e for e in events if e[0] == "final"] == [("final", "27 chunks")]
    assert stats == {"candidates": 2, "revoked": 1, "reused": 1, "finals": 1}


def test_partials_rest_as_long_as_they_took(decoded, monkeypatch):
    clips, now = [], [0.0]

    def decode(pcm):
        clips.append(len(pcm) // stt.CHUNK)
        now[0] += 0.64  # 20 chunks
        return "words"
    monkeypatch.setattr(stt, "_decode", decode)
    monkeypatch.setattr(stt.time, "monotonic", lambda: now[0])
    play("." * 8 + "s" * 60)
    assert clips[:3] == [16, 36, 56]


@pytest.fixture
def spoken(decoded, monkeypatch):
    """Decodes to one word, "word<n>", for each 8 chunks of the utterance; collects first chunk and length of the clips."""
    clips = []

    def decode(pcm):
        first, n = round(float(pcm[1]) * 1000), len(pcm) // stt.CHUNK
        clips.append((first, n))
        return " ".join(f"word{i // 8}" for i in range(first, first + n) if i % 8 == 4)
    monkeypatch.setattr(stt, "_decode", decode)
    monkeypatch.setattr(stt, "KEEP_S", 1.6)  # 50 chunks
    return clips


def test_after_a_pause_only_the_end_is_decoded_again(spoken):
    events, _ = play("." * 8 + "s" * 60 + "." * 7 + "s" * 5 + "." * 7 + "s" * 5 + "." * 10, step=99)
    # The speech before the first pause ends with chunk 67. The next pause is less than KEEP_S later, so the start stays.
    assert spoken == [(3, 71), (49, 37), (49, 49)]
    assert [t for kind, t in events if kind == "final"] == [" ".join(f"word{i}" for i in range(12))]


def test_a_short_pause_does_not_split_the_utterance(spoken):
    play("." * 8 + "s" * 60 + "." * 6 + "s" * 5 + "." * 10, step=99)
    assert [first for first, _ in spoken] == [3, 3]


def test_the_next_utterance_is_decoded_from_its_start(spoken):
    events, _ = play("." * 8 + "s" * 60 + "." * 7 + "s" * 5 + "." * 20 + "s" * 5 + "." * 12, step=99)
    assert [first for first, _ in spoken] == [3, 49, 95]


def test_parts_without_common_words_are_decoded_whole(spoken, monkeypatch):
    decode = stt._decode
    monkeypatch.setattr(stt, "_decode", lambda pcm: "something else" if pcm[1] > 0.02 and decode(pcm) else decode(pcm))
    events, _ = play("." * 8 + "s" * 60 + "." * 7 + "s" * 5 + "." * 10, step=99)
    assert spoken == [(3, 71), (49, 37), (3, 83)]
    assert [t for kind, t in events if kind == "final"] == [" ".join(f"word{i}" for i in range(11))]


@pytest.mark.parametrize("before, after, whole", [
    ("Open the settings and then", "and then turn it off.", "Open the settings and then turn it off."),
    ("Set a timer for ten minutes. Anne", "minutes, and then stop.", "Set a timer for ten minutes, and then stop."),
    ("Zoom in on the map", "eh map and copy it", None),  # one short word is not enough
    ("Close this window", "in door. Then stop", None),
])
def test_join(before, after, whole):
    assert stt._join(before, after) == whole


def test_pause_shorter_than_early_decodes_nothing(decoded):
    _, stats = play("." * 8 + "s" * 3 + "." * 5 + "s" * 1 + "." * 10)
    assert stats == {"candidates": 1, "reused": 1, "finals": 1}


def test_revoked_decode_that_has_not_started_never_runs(decoded, monkeypatch):
    fake, gate = stt._decode, threading.Event()
    pattern = "." * 8 + "s" * 12 + "." * 7 + "s" + "." * 10
    resumed = pattern.rindex("s")

    def decode(pcm):
        gate.wait(10)  # the partial still runs while the candidate is queued and revoked
        return fake(pcm)

    class Gate(Script):
        def process_samples(self, samples):
            if round(samples[1] * 1000) == resumed + 1:  # the chunk after the one that revoked the candidate
                gate.set()
            return super().process_samples(samples)
    monkeypatch.setattr(stt, "_decode", decode)
    monkeypatch.setattr(stt, "SileroVoiceActivityDetector", Gate)

    async def turn():
        await asyncio.sleep(0)
    events, stats = play(pattern, wait=turn)
    assert stats["revoked"] == 1
    assert [len(c) // stt.CHUNK for c in decoded] == [16, 31]  # the partial and the final; not the 23-chunk candidate
    assert [e for e in events if e[0] == "final"] == [("final", "31 chunks")]


def test_partials_stop_at_the_final(decoded):
    events, _ = play("." * 8 + "s" * 25 + "." * 10)
    assert events == [("partial", "16 chunks"), ("partial", "26 chunks"), ("final", "36 chunks"), ("end of audio", "")]


def test_quiet_speech_is_never_decoded(decoded):
    events, stats = play("." * 8 + "s" * 5 + "." * 10, level=0.9)
    assert events[0][0] == "final"
    decoded.clear()
    stt_min, stt.MIN_DBFS = stt.MIN_DBFS, 0.0  # everything is too quiet
    try:
        events, stats = play("." * 8 + "s" * 25 + "." * 10)
    finally:
        stt.MIN_DBFS = stt_min
    assert events == [("end of audio", "")] and not decoded and not stats


def test_close_finalizes_speech_in_progress(decoded):
    events, _ = play("." * 8 + "s" * 5 + "." * 2)
    assert events == [("end of audio", ""), ("final", "12 chunks")]


def test_mic_turned_off_mid_speech_ends_the_utterance(decoded, monkeypatch):
    monkeypatch.setattr(stt, "NO_AUDIO_S", 0.05)

    async def main():
        finals = []
        tr = stt.Transcriber(print, finals.append)
        frame = av.AudioFrame.from_ndarray(np.full((1, 4096), 29000, np.int16), format="s16", layout="mono")
        frame.sample_rate = 16000
        tr.feed(frame)
        assert tr.speech and not finals
        await asyncio.sleep(0.15)
        await settle()
        assert tr.speech is None and len(finals) == 1
    asyncio.run(main())


def test_reset_starts_a_new_track_clean(decoded, monkeypatch):
    """A mic track closed mid push-to-talk, then a new track whose PTS restart: the new speech still ends in a final."""
    monkeypatch.setattr(stt, "NO_AUDIO_S", 0.05)
    resets = []
    monkeypatch.setattr(Script, "reset", lambda self: resets.append(1))

    def frame(pts, value=29000, n=4096):
        f = av.AudioFrame.from_ndarray(np.full((1, n), value, np.int16), format="s16", layout="mono")
        f.sample_rate, f.pts = 16000, pts
        return f

    async def main():
        finals = []
        tr = stt.Transcriber(print, finals.append)
        tr.set_ptt(True)
        tr.feed(frame(10 ** 6, 100, 4000))  # old track: key held, a partial chunk left over
        assert tr.ptt and tr.speech is not None and len(tr.pending)
        utt = tr.utt
        tr.reset()
        assert resets and not tr.ptt and tr.speech is None and not len(tr.pending) and tr.utt == utt + 1
        assert tr.releasing is None and tr.no_audio is None and not tr.preroll
        tr.feed(frame(0))  # new track starts at PTS 0
        await asyncio.sleep(0.15)
        await settle()
        assert len(finals) == 1
    asyncio.run(main())


def test_audio_before_the_model_is_loaded_is_ignored(monkeypatch):
    monkeypatch.setattr(stt, "_engine", None)

    async def main():
        tr = stt.Transcriber(print, print)
        frame = av.AudioFrame.from_ndarray(np.full((1, 4800), 9000, np.int16), format="s16", layout="mono")
        frame.sample_rate = 48000
        tr.feed(frame)
        assert not len(tr.pending) and tr.speech is None
    asyncio.run(main())


def play_timed(pattern, decode_fn, level=0.9, on_speech_active=None, **options):
    """Feed chunks with a custom decoder and record the chunk index of every partial, final, and speech-active event."""
    async def main():
        events = []
        step_idx = [0]

        def on_partial(t):
            events.append(("partial", step_idx[0], t))

        def on_final(t):
            events.append(("final", step_idx[0], t))

        def on_active():
            events.append(("active", step_idx[0], ""))

        cb_active = on_speech_active if on_speech_active is not None else on_active
        tr = stt.Transcriber(on_partial, on_final, on_speech_active=cb_active, **options)
        tr.loop = asyncio.get_running_loop()
        for i, c in enumerate(pattern):
            step_idx[0] = i
            chunk = np.full(stt.CHUNK, level if c == "s" else 0.0, np.float32)
            chunk[1] = i / 1000
            tr._chunk(chunk)
            await settle()
        step_idx[0] = len(pattern)
        await tr.close()
        return events, tr.stats, tr
    return asyncio.run(main())


def test_complete_command_endpoints_at_180ms_with_early_decode(decoded, monkeypatch):
    monkeypatch.setattr(stt, "_decode", lambda pcm: "Open Chrome")
    # 8 silence + 12 speech (indices 8..19, partial runs at chunk 18) + 12 silence (indices 20..31).
    events, stats, tr = play_timed("." * 8 + "s" * 12 + "." * 12, None)
    finals = [e for e in events if e[0] == "final"]
    assert len(finals) == 1 and finals[0][2] == "Open Chrome"
    # Speech ended at index 19; complete hangover is 6 chunks (192 ms) -> final fires at index 25 (6 silent chunks).
    silent_chunks = finals[0][1] - 19
    assert silent_chunks == tr.complete_hangover == 6  # 192 ms (~180 ms target), well below 10 chunks (320 ms)
    assert stats == {"candidates": 1, "reused": 1, "finals": 1}


def test_short_complete_command_without_partial_still_endpoints_fast(decoded, monkeypatch):
    monkeypatch.setattr(stt, "_decode", lambda pcm: "Undo")
    # Only 5 speech chunks (indices 8..12): too short for a partial, candidate at 6 silent chunks resolves "Undo".
    events, stats, tr = play_timed("." * 8 + "s" * 5 + "." * 12, None)
    finals = [e for e in events if e[0] == "final"]
    assert len(finals) == 1 and finals[0][2] == "Undo"
    silent_chunks = finals[0][1] - 12
    assert silent_chunks == 6  # 192 ms instead of 320 ms (10 chunks)
    assert stats == {"candidates": 1, "reused": 1, "finals": 1}


def test_stale_incomplete_partial_rescued_by_complete_candidate(decoded, monkeypatch):
    calls = []

    def decode(pcm):
        calls.append(len(pcm) // stt.CHUNK)
        # First decode (partial at chunk 16) hears only "Open"; candidate decode hears the full "Open Chrome".
        return "Open" if len(calls) == 1 else "Open Chrome"

    monkeypatch.setattr(stt, "_decode", decode)
    events, stats, tr = play_timed("." * 8 + "s" * 12 + "." * 15, None)
    finals = [e for e in events if e[0] == "final"]
    assert len(finals) == 1 and finals[0][2] == "Open Chrome"
    # Even though partial was "Open" (incomplete -> 704 ms), candidate saw "Open Chrome" (complete -> 192 ms).
    assert finals[0][1] - 19 == 6
    assert stats == {"candidates": 1, "reused": 1, "finals": 1}


def test_complete_partial_extended_when_candidate_ends_incomplete(decoded, monkeypatch):
    calls = []

    def decode(pcm):
        calls.append(len(pcm) // stt.CHUNK)
        # Partial hears "Open Chrome" (complete), but speaker added "and" before pausing.
        return "Open Chrome" if len(calls) == 1 else "Open Chrome and"

    monkeypatch.setattr(stt, "_decode", decode)
    events, stats, tr = play_timed("." * 8 + "s" * 12 + "." * 24, None)
    finals = [e for e in events if e[0] == "final"]
    assert len(finals) == 1 and finals[0][2] == "Open Chrome and"
    # Candidate overrode complete -> incomplete (22 chunks = 704 ms), so it waited instead of cutting at 6 chunks.
    assert finals[0][1] - 19 == tr.incomplete_hangover == 22
    assert stats == {"candidates": 1, "reused": 1, "finals": 1}


def test_incomplete_pause_does_not_split_one_thought(decoded, monkeypatch):

    def decode(pcm):
        # First burst is short (<= 25 chunks) -> "Open the"; combined utterance after 448 ms pause -> full request.
        return "Open the" if len(pcm) // stt.CHUNK <= 24 else "Open the Chrome browser"

    monkeypatch.setattr(stt, "_decode", decode)
    # 14 silent chunks = 448 ms pause (> 320 ms normal hangover, < 704 ms incomplete hangover).
    events, stats, _ = play_timed("." * 8 + "s" * 5 + "." * 14 + "s" * 6 + "." * 12, None)
    finals = [e for e in events if e[0] == "final"]
    assert [f[2] for f in finals] == ["Open the Chrome browser"]
    assert stats == {"candidates": 2, "revoked": 1, "reused": 1, "finals": 1}


def test_incomplete_phrase_eventually_finalizes_at_700ms(decoded, monkeypatch):
    monkeypatch.setattr(stt, "_decode", lambda pcm: "Open the")
    events, stats, tr = play_timed("." * 8 + "s" * 5 + "." * 25, None)
    finals = [e for e in events if e[0] == "final"]
    assert len(finals) == 1 and finals[0][2] == "Open the"
    assert finals[0][1] - 12 == tr.incomplete_hangover == 22  # 22 * 32 ms = 704 ms (~700 ms)
    assert stats == {"candidates": 1, "reused": 1, "finals": 1}


def test_normal_phrase_endpoints_at_standard_320ms(decoded, monkeypatch):
    monkeypatch.setattr(stt, "_decode", lambda pcm: "Open the settings page and turn on dark mode.")
    events, stats, tr = play_timed("." * 8 + "s" * 5 + "." * 14, None)
    finals = [e for e in events if e[0] == "final"]
    assert len(finals) == 1
    assert finals[0][1] - 12 == tr.hangover == 10  # 320 ms
    assert stats == {"candidates": 1, "reused": 1, "finals": 1}


def test_semantic_endpoint_env_disables_adaptive_hangover(decoded, monkeypatch):
    monkeypatch.setenv("MOONWALK_SEMANTIC_ENDPOINT", "0")

    monkeypatch.setattr(stt, "_decode", lambda pcm: "Open Chrome")
    events_c, _, tr_c = play_timed("." * 8 + "s" * 12 + "." * 14, None)
    assert not tr_c.semantic
    assert [e for e in events_c if e[0] == "final"][0][1] - 19 == 10

    monkeypatch.setattr(stt, "_decode", lambda pcm: "Open the")
    events_i, _, tr_i = play_timed("." * 8 + "s" * 5 + "." * 14, None)
    assert [e for e in events_i if e[0] == "final"][0][1] - 12 == 10


def test_on_speech_active_fires_once_per_utterance_before_partial_and_final(decoded, monkeypatch):
    monkeypatch.setattr(stt, "_decode", lambda pcm: "Open the browser window")
    # Utterance 1 pauses briefly (revoked candidate) and resumes; Utterance 2 follows after silence.
    events, _, _ = play_timed("." * 6 + "s" * 12 + "." * 7 + "s" * 4 + "." * 12 + "s" * 6 + "." * 12, None)
    actives = [e for e in events if e[0] == "active"]
    partials = [e for e in events if e[0] == "partial"]
    finals = [e for e in events if e[0] == "final"]
    assert len(actives) == 2
    assert len(finals) == 2
    # Fires on chunk 7 (2nd speech chunk of utterance 1), well before first partial and final.
    assert actives[0][1] == 7 and actives[0][1] < partials[0][1] < finals[0][1]
    assert actives[1][1] < finals[1][1]


def test_on_speech_active_ignores_single_click_and_quiet_audio_and_supports_async(decoded, monkeypatch):
    monkeypatch.setattr(stt, "_decode", lambda pcm: "Open Chrome")

    # Single-chunk spike (1 speech chunk) should not trigger on_speech_active.
    events_spike, _, _ = play_timed("." * 6 + "s" + "." * 12, None)
    assert not [e for e in events_spike if e[0] == "active"]

    # Quiet audio under MIN_DBFS should not trigger on_speech_active.
    monkeypatch.setattr(stt, "MIN_DBFS", 0.0)
    events_quiet, _, _ = play_timed("." * 6 + "s" * 6 + "." * 12, None)
    assert not [e for e in events_quiet if e[0] == "active"]

    # Async callback is awaited cleanly.
    monkeypatch.setattr(stt, "MIN_DBFS", -37.0)
    seen = []

    async def on_active_async():
        await asyncio.sleep(0)
        seen.append("warm")

    play_timed("." * 6 + "s" * 5 + "." * 10, None, on_speech_active=on_active_async)
    assert seen == ["warm"]


def play_ptt(pattern, level=0.9, **options):
    """Like play(), plus v presses and ^ releases push-to-talk, and ~ waits until RELEASE_S is over. Events carry the chunk
    index they happened at."""
    async def main():
        events, i = [], [0]
        tr = stt.Transcriber(lambda t: events.append(("partial", i[0], t)), lambda t: events.append(("final", i[0], t)),
                             on_drop=lambda *a: events.append(("drop", i[0], "")), **options)
        tr.loop = asyncio.get_running_loop()
        for c in pattern:
            if c in "v^":
                tr.set_ptt(c == "v")
            elif c == "~":
                async with asyncio.timeout(30):
                    while tr.releasing:
                        await asyncio.sleep(0.01)
            else:
                tr._chunk(np.full(stt.CHUNK, level if c == "s" else 0.0, np.float32))
                i[0] += 1
            await settle()
        events.append(("end of audio", i[0], ""))
        await tr.close()
        return events, tr
    return asyncio.run(main())


def test_ptt_held_through_a_2s_pause_does_not_endpoint(decoded):
    events, tr = play_ptt("." * 8 + "v" + "s" * 5 + "." * 62 + "s" * 5 + "." * 3 + "^" + "." * 10)
    finals = [e for e in events if e[0] == "final"]
    # Released at chunk 83, final at the next (silent) chunk. Clip: 6 chunks of pre-roll + 5 + 62 + 5 + 3.
    assert finals == [("final", 84, "81 chunks")]
    assert not tr.stats["candidates"]


def test_ptt_release_finalizes_at_the_first_silent_chunk(decoded):
    events, _ = play_ptt("." * 8 + "v" + "s" * 5 + "^" + "." * 20)
    assert [e for e in events if e[0] == "final"] == [("final", 14, "12 chunks")]  # one chunk after the release


def test_ptt_release_keeps_speech_still_in_flight(decoded):
    events, _ = play_ptt("." * 8 + "v" + "s" * 5 + "^" + "s" * 3 + "." * 20)
    assert [e for e in events if e[0] == "final"] == [("final", 17, "15 chunks")]  # the 3 late chunks are in the clip


def test_ptt_release_finalizes_after_release_s_without_silence(decoded, monkeypatch):
    monkeypatch.setattr(stt, "RELEASE_S", 1)
    events, _ = play_ptt("." * 8 + "v" + "s" * 5 + "^" + "s" * 2 + "~" + "s" * 38)
    finals = [e for e in events if e[0] == "final"]
    assert finals[0][1] == 15  # cut by the timer while speech continued; the rest is a new hands-free utterance
    events, _ = play_ptt("." * 8 + "v" + "s" * 5 + "^")  # no audio after the release: close() is not needed
    assert [e[0] for e in events][:1] == ["end of audio"]


def test_ptt_press_during_release_keeps_both_utterances(decoded):
    events, _ = play_ptt("." * 8 + "v" + "s" * 5 + "^" + "v" + "s" * 4 + "^" + ".")
    assert [e[2] for e in events if e[0] == "final"] == ["11 chunks", "5 chunks"]


def test_ptt_release_without_speech_drops_cleanly(decoded):
    events, _ = play_ptt("v^" + "." * 5)  # pressed before any audio: empty buffer
    assert events == [("end of audio", 5, "")] and not decoded
    events, _ = play_ptt("." * 8 + "v" + "." * 10 + "^" + ".")  # silence only
    assert [e[0] for e in events] == ["drop", "end of audio"] and not decoded


def test_ptt_key_repeat_keeps_the_utterance(decoded):
    events, _ = play_ptt("." * 8 + "v" + "s" * 5 + "v" + "s" * 5 + "^" + ".")
    assert [e for e in events if e[0] == "final"] == [("final", 19, "17 chunks")]


def test_ptt_press_discards_hands_free_speech_in_progress(decoded):
    events, _ = play_ptt("." * 8 + "s" * 5 + "." * 2 + "v" + "s" * 3 + "^" + ".")
    # The hands-free utterance (5 chunks) is dropped; the push-to-talk one is 3 chunks + 1 with no pre-roll left.
    assert [e for e in events if e[0] == "final"] == [("final", 19, "4 chunks")]


def test_ptt_press_warms_an_idle_model_once(decoded, monkeypatch):
    monkeypatch.setattr(stt, "_warm_at", 0.0)
    play_ptt("v^")
    play_ptt("v^")  # within WARM_S of the first warm-up
    assert [len(c) for c in decoded] == [stt.SR // 2]
    assert not decoded[0].any()


def test_hands_free_endpointing(decoded):
    pattern = "." * 8 + "s" * 25 + "." * 10 + "s" * 6 + "." * 12
    plain, _ = play_ptt(pattern)
    assert [e[0] for e in plain] == ["partial", "partial", "final", "final", "end of audio"]


def test_close_removes_completed_tasks_before_discard_callbacks(decoded, monkeypatch):
    gather = asyncio.gather
    calls = 0

    async def bounded_gather(*tasks, **kwargs):
        nonlocal calls
        calls += 1
        assert calls == 1, 'close repeated gather without running completion callbacks'
        return await gather(*tasks, **kwargs)

    monkeypatch.setattr(asyncio, 'gather', bounded_gather)

    async def main():
        tr = stt.Transcriber(lambda _: None, lambda _: None)
        task = asyncio.create_task(asyncio.sleep(0))
        await task
        tr.tasks.add(task)
        task.add_done_callback(tr.tasks.discard)
        await tr.close()
        assert not tr.tasks

    asyncio.run(main())


def test_the_final_says_when_its_language_was_none_of_the_users(decoded, monkeypatch):
    import voice_models
    seen = []

    def decode(pcm):
        heard = voice_models.Heard("Yes.")
        heard.language, heard.doubtful = "ja", True
        return heard
    monkeypatch.setattr(stt, "_decode", decode)

    async def main():
        tr = stt.Transcriber(print, lambda t: seen.append((t, t.language, t.doubtful)))
        tr.loop = asyncio.get_running_loop()
        for c in "." * 8 + "s" * 5 + "." * 12:
            tr._chunk(np.full(stt.CHUNK, 0.9 if c == "s" else 0.0, np.float32))
            await settle()
        await tr.close()
    asyncio.run(main())
    assert seen == [("Yes.", "ja", True)]


@pytest.mark.parametrize("pattern, kept", [("ss|.........", False), ("ss|sssssss.........", False), ("..|s.........", True), ("s|" + "s" * 12 + "." * 9, True),
                                           ("kkk|.kk", True), ("kkk.|kk", True), ("kkk-|..", False)])
def test_a_stop_ends_speech_unless_it_goes_on_or_the_key_is_held(decoded, monkeypatch, pattern, kept):
    """s speech, . silence, k talk key held, - released; the stop comes at |."""
    now, stop, finals = [100.0], [], []
    monkeypatch.setattr(stt, "time", types.SimpleNamespace(monotonic=lambda: now[0], time=lambda: now[0]))

    async def main():
        tr = stt.Transcriber(print, lambda t: finals.append(tr.final_until), early=0.192)
        tr.loop = asyncio.get_running_loop()
        for c in pattern:
            if c == "|":
                stop.append(now[0])
                continue
            tr.set_ptt(c == "k" or c == "." and tr.ptt)
            now[0] += stt.CHUNK / stt.SR
            tr._chunk(np.full(stt.CHUNK, 0.9 if c in "sk" else 0.0, np.float32))
            await settle()
        await tr.close()
    asyncio.run(main())
    assert len(finals) == 1 and (finals[0] >= stop[0]) == kept


def test_hearing_lasts_from_the_second_voiced_chunk_until_the_final_was_given(decoded):
    async def main():
        seen, finals = [], []
        tr = stt.Transcriber(lambda t: None, lambda t: finals.append(tr.hearing), on_speech_active=lambda: None, early=0.192)
        tr.loop = asyncio.get_running_loop()
        for c in "..s" + "." * 20 + "ssss" + "." * 20:
            tr._chunk(np.full(stt.CHUNK, 0.9 if c == "s" else 0.0, np.float32))
            if len(finals) < 2:
                seen.append(tr.hearing)
            await settle()
        assert finals == [False, True], "one voiced chunk is a click or a knock"
        assert not any(seen[:24]) and all(seen[24:]) and not tr.hearing
        await tr.close()
    asyncio.run(main())
