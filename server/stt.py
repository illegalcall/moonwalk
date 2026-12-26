"""Streaming speech-to-text for the mic track: Silero VAD endpointing and a local voice model re-decoding the utterance buffer."""
import asyncio
import collections
import functools
import inspect
import logging
import os
import time
from concurrent.futures import ThreadPoolExecutor

import av
import numpy as np
from pysilero_vad import SileroVoiceActivityDetector

import voice
import voice_models

SR = 16000
CHUNK = 512  # Silero's fixed window, 32 ms at 16 kHz
# Utterances quieter than this are dropped before decoding. It only removes near silence: the VAD found every test
# sentence at -55 dBFS, and 3 of 8 at -65. Who the speech is meant for is decided from its words (judge.py).
MIN_DBFS = float(os.environ.get("MOONWALK_STT_MIN_DBFS", "-55"))
HANGOVER_S = float(os.environ.get("MOONWALK_STT_HANGOVER_S", "0.32"))  # silence that ends a normal utterance
HANGOVER_COMPLETE_S = float(os.environ.get("MOONWALK_STT_HANGOVER_COMPLETE_S", "0.18"))  # crisp standalone command
HANGOVER_INCOMPLETE_S = float(os.environ.get("MOONWALK_STT_HANGOVER_INCOMPLETE_S", "0.70"))  # unfinished trailing phrase
GOES_ON_S = 0.3  # speech that began before a stop and lasts this much longer goes on after it
NO_AUDIO_S = 0.5  # a mic that is turned off sends nothing, so this long without a frame also ends the utterance
RELEASE_S = 0.25  # longest wait for audio still in flight after push-to-talk release; the client sends 220 ms more
# A decode takes about 0.04 s and 0.03 s for each second of its clip. After KEEP_S of speech and a pause of PAUSE_S only
# what follows is decoded again, from BACK_S before the pause, and joined to the text so far by the words both have.
KEEP_S, PAUSE_S, BACK_S = 5.0, 0.224, 0.6
WARM_S = 30  # a model idle this long is decoded once on push-to-talk press so the first real decode is not cold

# One model runs one decode at a time, so load and every decode run on this one thread.
_executor = ThreadPoolExecutor(max_workers=1, thread_name_prefix="stt")
_beside = ThreadPoolExecutor(max_workers=1, thread_name_prefix="stt-load")  # loads the Hindi model meanwhile
_engine = None
_loads = set()
_warm_at = 0.0  # time.monotonic() of the last decode
log = logging.getLogger(__name__)


def _warm(model):
    engine = voice_models.Engine(model)
    for seconds in (1, 4):  # the first decode compiles the GPU kernels
        engine.decode(np.zeros(seconds * SR, np.float32))
    return engine


def _load(model):
    global _engine
    if _engine is None or _engine.model != model:
        engine = _warm(model)
        old, _engine = _engine, engine
        if old:
            old.close()


def _decode(pcm, english=False):
    global _warm_at
    _warm_at = time.monotonic()
    return _engine.decode(pcm, english)


def _join(before, after):
    """`before` and `after` as one text, `after` beginning with the last words of `before`; None without common words."""
    a, b = before.split(), after.split()
    x, y = [voice.fold(w) for w in a], [voice.fold(w) for w in b]
    for n in range(min(8, len(x), len(y)), 0, -1):
        for skip in (0, 1):  # `after` may begin inside a word
            for cut in (0, 1):  # and `before` end with a wrong one
                end = len(x) - cut
                if end >= n and x[end - n:end] == y[skip:skip + n] and (n > 1 or len(x[end - 1]) > 3):
                    return " ".join(a[:end - 1] + b[skip + n - 1:])
    return None


def _decode_after(kept, pcm, english=False):
    """The text of an utterance. `english`: it was English so far. `kept`: see _decode_kept."""
    if len(pcm) <= voice_models.SHORT_S * SR:
        return _decode_kept(kept, pcm)
    text = _decode_kept(kept, pcm, english)
    if english:
        text.language = "en"
    if getattr(text, "language", "") == "en":  # it may turn to Hindi
        text.reading = _engine.watch(pcm)
    return text


def _decode_kept(kept, pcm, english=False):
    """`kept`: the chunk to decode from, and the text known up to a little after it."""
    start, before = kept
    decode = functools.partial(_decode, english=True) if english else _decode
    if not start:
        return decode(pcm)
    after = decode(pcm[start * CHUNK:])
    text = _join(before, after)
    if text is None:
        return decode(pcm)
    text = voice_models.Heard(text)
    first = getattr(before, "language", "")
    text.language = first if first == "hi" else getattr(after, "language", "") or first  # only the Hindi model can read all of it
    text.doubtful = getattr(before, "doubtful", False) or getattr(after, "doubtful", False)
    text.also = _join(getattr(before, "also", ""), getattr(after, "also", "")) or ""
    return text


async def load(model=None, progress=None):
    """Download the model if it is missing, load and warm it. The previous model keeps working until then.

    Transcribers ignore audio until the first load has finished.
    """
    task = asyncio.current_task()
    _loads.add(task)
    try:
        model = model or voice_models.chosen()
        await asyncio.to_thread(voice_models.download, model, progress)
        await asyncio.get_running_loop().run_in_executor(_executor, _load, model)
    finally:
        _loads.discard(task)


def _needs_hindi():
    return _engine is not None and not _engine.hindi and "hi" not in _engine.knows and "hi" in voice.LANGUAGES


def _load_hindi():
    second = _warm(voice_models.HINDI)
    if _needs_hindi():  # the model may have changed since
        _engine.add_hindi(second)
    else:
        second.close()


async def load_hindi(progress=None):
    """Download and load the model for Hindi beside the loaded one, when the user speaks Hindi and that one does not know it."""
    if not _needs_hindi():
        return
    task = asyncio.current_task()
    _loads.add(task)
    try:
        await asyncio.to_thread(voice_models.download, voice_models.HINDI, progress)
        await asyncio.get_running_loop().run_in_executor(_beside, _load_hindi)
    finally:
        _loads.discard(task)


def _unload():
    global _engine, _warm_at
    engine, _engine = _engine, None
    if engine is not None:
        engine.close()
    _warm_at = 0.0


async def shutdown():
    """Free the speech model after queued loads and decodes finish."""
    loads = list(_loads)
    for task in loads:
        task.cancel()
    await asyncio.gather(*loads, return_exceptions=True)
    await asyncio.get_running_loop().run_in_executor(_beside, lambda: None)  # a load of the Hindi model ends first
    await asyncio.get_running_loop().run_in_executor(_executor, _unload)


def _semantic_default():
    return (os.environ.get("MOONWALK_SEMANTIC_ENDPOINT") or "1").strip().lower() not in ("0", "false", "off", "no")


def _read_again(pcm, words, decoded):
    """Reads a decoded clip again for the names in `words`, beside whatever its text already started."""
    text = None if decoded.cancelled() or decoded.exception() else decoded.result()
    if isinstance(text, voice_models.Heard) and text and (words or text.reading):
        text.more = _executor.submit(_engine.named, pcm, text, words)


class Transcriber:
    """Feed av.AudioFrames (any rate and layout); get on_partial(text) while speech is active and one on_final(text) per utterance.

    Callbacks may be plain functions or coroutines. Partials of an utterance are never delivered after its final.

    After `early` seconds of silence the clip is decoded ahead of the endpoint at `hangover`. The final clip is cut at
    the same sample, so that text is the final unless speech resumed, which discards it.

    With semantic endpointing enabled (default, MOONWALK_SEMANTIC_ENDPOINT=1), crisp complete commands endpoint faster
    (~180 ms), incomplete trailing phrases wait longer (~700 ms) to avoid splitting mid-thought pauses, and normal
    phrases use `hangover` (~320 ms).

    set_ptt(True) starts an utterance that silence does not end; set_ptt(False) finalizes it at the first silent chunk
    after the release, or after RELEASE_S.
    """

    def __init__(self, on_partial, on_final, hangover=HANGOVER_S, early=0.096, step=0.32, threshold=0.5, preroll=0.192,
                 on_drop=None, on_speech_active=None, semantic=None,
                 complete_hangover=HANGOVER_COMPLETE_S, incomplete_hangover=HANGOVER_INCOMPLETE_S):
        self.on_partial, self.on_final, self.on_drop = on_partial, on_final, on_drop
        self.on_speech_active = on_speech_active
        self.ptt = False  # push-to-talk key held
        self.releasing = None  # timer that finalizes a released push-to-talk utterance
        self.semantic = _semantic_default() if semantic is None else bool(semantic)
        self.hangover = round(hangover * SR / CHUNK)  # chunks of non-speech that end a normal utterance
        self.complete_hangover = min(round(complete_hangover * SR / CHUNK), self.hangover)
        self.incomplete_hangover = max(round(incomplete_hangover * SR / CHUNK), self.hangover)
        self.early = min(round(early * SR / CHUNK), self.hangover)  # chunks of non-speech kept at the end of the clip
        self._early_enabled = self.early < self.hangover
        self.step = round(step * SR / CHUNK)  # chunks of new speech between partial decodes
        self.threshold = threshold
        self.vad = SileroVoiceActivityDetector()
        self.resampler = av.AudioResampler(format="s16", layout="mono", rate=SR)
        self.pending = np.zeros(0, np.float32)  # resampled audio short of a full VAD chunk
        self.preroll = collections.deque(maxlen=round(preroll * SR / CHUNK))  # VAD fires a little after speech starts
        self.speech = None  # chunks of the current utterance, None between utterances
        self.utt = 0  # current utterance number
        self.started = 0.0  # time.monotonic() when the current utterance started
        self.silent = 0
        self.speech_chunks = 0
        self.active_fired = False
        self.next_partial = 0
        self.decoding = 0  # utterance whose partial decode is queued or running
        self.partial_text = ""  # latest partial text of the current utterance
        self.candidate_text = None  # decoded text of the active early candidate once ready
        self.candidate = None  # future with the text of the clip up to `early`
        self.candidate_keep = None  # silent chunks included in the active early candidate clip
        self.candidate_tried = False
        self.kept = 0, ""  # what _decode_after needs to decode only the end of the utterance
        self.final_ptt = False  # whether the utterance on_final is called for was said with the talk key held
        self.final_started = 0.0  # `started` of the utterance on_final is called for
        self.voiced = self.released = 0.0  # when the last sound of speech came, and when the talk key was let go
        self.final_until = 0.0  # a stop after this ended the utterance on_final is called for
        self.last_dbfs = None  # dBFS of the utterance on_final is called for
        self.last_decode_ms = None  # decode ms of the utterance on_final is called for
        self.last_final = None  # the task that recognises the last words
        self.voice_id = None  # voice_id.VoiceID, for speech without the talk key
        self.names = tuple  # called for words that may be names the user says
        self.on_other = None  # called with True when the voice now speaking turns out to be somebody else's, False when not
        self.who = None  # voice_id.Clip that scores the current utterance
        self.last_who = None  # the one of the utterance on_final is called for
        self.setup = None  # voice_id.Setup that gets all speech but "stop" while the user reads its sentences
        self.stats = collections.Counter()  # candidates, revoked, reused, finals
        self.tasks = set()
        self.loop = self.no_audio = None

    def ready(self):
        return _engine is not None

    def _utterance_state(self):
        if not self.semantic:
            return "normal"
        text = self.candidate_text if self.candidate_text is not None else self.partial_text
        return voice.utterance_state(text) if text else "normal"

    def _hangover_chunks(self):
        state = self._utterance_state()
        if state == "complete":
            return self.complete_hangover
        if state == "incomplete":
            return self.incomplete_hangover
        return self.hangover

    def _early_chunks(self, target):
        if not self._early_enabled:
            return target
        if target < self.hangover:
            return min(self.early, max(1, target - 2))
        return self.early

    def feed(self, frame):
        if _engine is None:  # still downloading; transcribing this later would act on an old instruction
            return
        self.loop = self.loop or asyncio.get_running_loop()
        for f in self.resampler.resample(frame):
            self.pending = np.concatenate([self.pending, f.to_ndarray()[0] / np.float32(32768)])
        self._feed_pending()

    def feed_pcm(self, pcm_bytes):
        """Feed 16 kHz mono signed Int16 little-endian audio."""
        if _engine is None or not pcm_bytes:
            return
        if len(pcm_bytes) % 2:
            raise ValueError("PCM audio must contain whole Int16 samples")
        self.loop = self.loop or asyncio.get_running_loop()
        samples = np.frombuffer(pcm_bytes, dtype="<i2").astype(np.float32) / np.float32(32768)
        self.pending = np.concatenate([self.pending, samples])
        self._feed_pending()

    def _feed_pending(self):
        n = len(self.pending) // CHUNK
        for i in range(n):
            self._chunk(self.pending[i * CHUNK:(i + 1) * CHUNK])
        self.pending = self.pending[n * CHUNK:]
        if self.no_audio:
            self.no_audio.cancel()
        self.no_audio = self.loop.call_later(NO_AUDIO_S, self._audio_stopped) if self.speech is not None else None

    def _audio_stopped(self):
        if self.speech is not None and not self.ptt:
            self._finish()

    def reset(self):
        """Forget all audio and utterance state, for a mic that closed or a new audio track. The new track's PTS
        restart, and a half-heard utterance or VAD state from the old one would stall detection on the new one."""
        for handle in (self.releasing, self.no_audio, self.candidate):
            if handle:
                handle.cancel()
        self.vad.reset()
        self.resampler = av.AudioResampler(format="s16", layout="mono", rate=SR)
        self.pending = np.zeros(0, np.float32)
        self.preroll.clear()
        self.utt += 1  # decodes still running for the old utterance are dropped
        self.kept = 0, ""
        self.speech = self.releasing = self.no_audio = self.who = None
        self.ptt = self.active_fired = self.candidate_tried = False
        self.silent = self.speech_chunks = self.next_partial = 0
        self.partial_text = ""
        self.candidate = self.candidate_text = self.candidate_keep = None

    def stop_listening(self, discard=False):
        """Finalize buffered speech before clearing microphone state; with `discard`, drop it."""
        if discard or not self.speech:
            self.reset()
            return
        self._finish()
        self.resampler = av.AudioResampler(format="s16", layout="mono", rate=SR)
        self.pending = np.zeros(0, np.float32)
        self.preroll.clear()
        self.ptt = False

    def set_ptt(self, active):
        """Push-to-talk key pressed (True) or released (False)."""
        if active == self.ptt:
            return
        self.loop = self.loop or asyncio.get_running_loop()
        self.ptt = active
        if active:
            if self.releasing:
                self._finish()
            if self.candidate:
                self.candidate.cancel()
            self.speech = list(self.preroll)  # drops any hands-free utterance in progress
            self.preroll.clear()
            self.utt += 1
            self.kept = 0, ""
            self.started = time.monotonic()
            self.who = None
            self.silent = self.speech_chunks = 0
            self.next_partial = len(self.speech) + self.step
            self.active_fired = False
            self.partial_text = ""
            self.candidate = self.candidate_text = self.candidate_keep = None
            self.candidate_tried = False
            self.warmup()
        elif self.speech:
            self.released = time.monotonic()
            self.releasing = self.loop.call_later(RELEASE_S, self._audio_stopped)
        else:
            self.speech = None  # released before any audio arrived

    def warmup(self):
        """Decode 0.5 s of silence in the background if the model has not decoded in WARM_S seconds."""
        global _warm_at
        if _engine is None or time.monotonic() - _warm_at < WARM_S:
            return None
        _warm_at = time.monotonic()
        loop = self.loop or asyncio.get_running_loop()
        return loop.run_in_executor(_executor, _decode, np.zeros(SR // 2, np.float32))

    def _chunk(self, chunk):
        p = self.vad.process_samples(chunk.tolist())
        if self.speech is None:
            self.preroll.append(chunk)
            if p >= self.threshold:
                self.speech = list(self.preroll)
                self.preroll.clear()
                self.utt += 1
                self.kept = 0, ""
                self.started = self.voiced = time.monotonic()
                self.silent, self.next_partial = 0, len(self.speech) + self.step
                self.speech_chunks = 1
                self.who = self.voice_id.clip(self.on_other) if self.voice_id and not self.setup else None
                self.active_fired = False
                self.partial_text = ""
                self.candidate_text = None
                self.candidate_keep = None
                self.candidate_tried = False
            return
        self.speech.append(chunk)
        # Silero's usual hysteresis: stay in speech until the probability drops 0.15 below the start threshold.
        pause, self.silent = self.silent, 0 if p >= self.threshold - 0.15 else self.silent + 1
        if not self.silent:
            self.voiced = time.monotonic()
            self.speech_chunks += 1
            if self.who:
                self.who.add(self.speech, self.speech_chunks * CHUNK / SR)
            self.candidate_tried = False
            self.candidate_text = None
            self.candidate_keep = None
            if self.candidate:
                start = len(self.speech) - 1 - pause - round(BACK_S * SR / CHUNK)
                if pause * CHUNK / SR >= PAUSE_S and (start - self.kept[0]) * CHUNK / SR >= KEEP_S - BACK_S:
                    self.candidate.add_done_callback(functools.partial(self._keep, self.utt, start))
                else:
                    self.candidate.cancel()  # takes effect only if the decode has not started
                self.candidate = None
                self.stats["revoked"] += 1
            if self.on_speech_active and not self.setup and not self.active_fired and self.speech_chunks >= 2:
                if loudness(np.concatenate(self.speech)) >= MIN_DBFS:
                    self.active_fired = True
                    self._spawn(_call(self.on_speech_active))
        elif self.releasing:
            self._finish()
            return
        elif not self.ptt:
            if (self.semantic and self.candidate and self.candidate.done()
                    and not self.candidate.cancelled() and self.candidate_text is None):
                try:
                    self.candidate_text = self.candidate.result()
                except Exception:
                    pass
            target = self._hangover_chunks()
            early_at = self._early_chunks(target)
            if (self._early_enabled and not self.candidate_tried and self.candidate is None
                    and early_at < target and self.silent >= early_at):
                self.candidate_tried = True
                clip = self._clip(keep=self.silent)
                if loudness(clip) >= MIN_DBFS:
                    self.candidate = self._decode_named(self.kept, clip, self._english())
                    if self.who:
                        self.who.end(clip)
                    self.candidate_keep = self.silent
                    self.stats["candidates"] += 1
                    if self.semantic:
                        self._spawn(self._watch_candidate(self.utt, self.candidate))
            if self.silent >= target:
                if not (self.semantic and self.candidate and not self.candidate.done() and self.silent < self.hangover):
                    self._finish()
                return
        if not self.silent and len(self.speech) >= self.next_partial and self.decoding != self.utt:
            self.decoding = self.utt
            self.next_partial = len(self.speech) + self.step
            self._spawn(self._partial(self.utt, np.concatenate(self.speech)))

    def _keep(self, utt, start, candidate):
        if utt == self.utt and self.speech and not candidate.cancelled() and not candidate.exception() and candidate.result():
            self.kept = start, candidate.result()

    def _clip(self, keep=None):
        keep = self.early if keep is None else keep
        return np.concatenate(self.speech[:len(self.speech) - max(0, self.silent - keep)])

    @property
    def hearing(self):
        """Whether words are being said or recognised now."""
        return self.speech is not None and self.active_fired or bool(self.last_final and not self.last_final.done())

    def _finish(self):
        if not self.speech:  # push-to-talk released before any audio arrived
            self.speech = None
            return
        ptt = self.ptt or self.releasing is not None
        until = self.released if self.releasing else time.monotonic() if ptt else max(self.started, self.voiced - GOES_ON_S)
        clip, candidate, who, english = self._clip(keep=self.candidate_keep), self.candidate, self.who, self._english()
        if who and not candidate:
            who.end(clip)
        self.who = None
        self.speech = self.candidate = None
        self.candidate_keep = self.candidate_text = None
        self.partial_text = ""
        self.candidate_tried = False
        for timer in (self.no_audio, self.releasing):
            if timer:
                timer.cancel()
        self.no_audio = self.releasing = None
        self.vad.reset()
        final = self._spawn(self._final(clip, candidate, self.kept, self.started, until, time.monotonic(), ptt, who, self.setup, english))  # queued behind any partial of this utterance
        if self.active_fired:
            self.last_final = final

    async def _watch_candidate(self, utt, candidate):
        try:
            text = await candidate
        except (asyncio.CancelledError, Exception):
            return
        if utt != self.utt or self.speech is None or self.candidate is not candidate:
            return
        self.candidate_text = text
        if self.silent >= self._hangover_chunks():
            self._finish()

    async def _partial(self, utt, pcm):
        if loudness(pcm) < MIN_DBFS:
            if self.decoding == utt:
                self.decoding = 0
            return
        began = time.monotonic()
        text = await self.loop.run_in_executor(_executor, _decode_after, self.kept, pcm, self._english())
        if utt == self.utt and self.speech is not None:  # as long a rest, so the final seldom waits for a partial
            self.next_partial = max(self.next_partial, len(self.speech) + round((time.monotonic() - began) * SR / CHUNK))
        if self.decoding == utt:
            self.decoding = 0
        if text and utt == self.utt and self.speech is not None:
            self.partial_text = text
            if self.setup:
                self.setup.partial(text)
                return
            if self.on_speech_active and not self.active_fired:
                self.active_fired = True
                await _call(self.on_speech_active)
            await _call(self.on_partial, text)
            if (self.semantic and not self.ptt and self.speech is not None and utt == self.utt
                    and self.silent > 0 and self.candidate is None and self.silent >= self._hangover_chunks()):
                self._finish()

    async def _final(self, clip, candidate, kept, started, until, ended, ptt, who, setup, english):
        self.final_ptt = ptt
        level = loudness(clip)
        if level < MIN_DBFS:
            print(f"stt: dropped an utterance at {level:.1f} dBFS, under MOONWALK_STT_MIN_DBFS={MIN_DBFS}", flush=True)
            if setup:
                await setup.phrase("", clip, level)
            elif self.on_drop:
                await _call(self.on_drop, round(float(level), 1), float(MIN_DBFS))
            return
        text = await (candidate or self._decode_named(kept, clip, english))
        self.stats["finals"] += 1
        self.stats["reused"] += candidate is not None
        ms = (time.monotonic() - ended) * 1000
        print(f"stt: final at {level:.1f} dBFS, {ms:.1f} ms after the endpoint{', early decode' if candidate else ''}", flush=True)
        if setup and voice.command(text) != "stop_task":
            await setup.phrase(text, clip, level)
            return
        if text:
            if who:
                await who.finish()
            self.last_who = who
            self.final_started, self.final_until, self.final_ptt = started, until, ptt
            self.last_dbfs = round(float(level), 1)
            self.last_decode_ms = round(float(ms), 1)
            await _call(self.on_final, text)

    def _english(self):
        """Whether the last partial was English, and the Hindi model has not heard Hindi in it since."""
        said = self.partial_text
        later = getattr(said, "reading", None)
        return getattr(said, "language", "") == "en" and not (
            later and later.done() and not later.cancelled() and not later.exception() and voice_models.is_hindi(later.result()))

    def _decode_named(self, kept, clip, english):
        decoded = self.loop.run_in_executor(_executor, _decode_after, kept, clip, english)
        decoded.add_done_callback(functools.partial(_read_again, clip, self.names()))
        return decoded

    def _spawn(self, coro):
        t = self.loop.create_task(coro)
        self.tasks.add(t)
        t.add_done_callback(_done)
        t.add_done_callback(self.tasks.discard)
        return t

    async def close(self):
        """Finalize speech still in progress and wait for pending decodes."""
        if self.speech is not None:
            self._finish()
        while self.tasks:
            pending = list(self.tasks)
            await asyncio.gather(*pending, return_exceptions=True)
            self.tasks.difference_update(pending)


def loudness(pcm):
    """dBFS of the 90th-percentile chunk RMS: the speech, not the pauses in it."""
    n = len(pcm) // CHUNK
    rms = np.sqrt((pcm[:n * CHUNK].reshape(n, CHUNK) ** 2).mean(axis=1)) if n else np.zeros(1)
    return 20 * np.log10(max(float(np.percentile(rms, 90)), 1e-9))


async def _call(cb, *args):
    r = cb(*args)
    if inspect.isawaitable(r):
        await r


def _done(t):
    if not t.cancelled() and t.exception():
        log.error("stt task failed", exc_info=t.exception())
