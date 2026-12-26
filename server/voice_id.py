"""Voice ID: whether speech heard hands-free is the user's own voice.

Only a vector of the voice is stored, in voice-id.json. Without it, or with the switch off, no model is loaded and
everybody is heard."""
import asyncio
import json
import os
from concurrent.futures import ThreadPoolExecutor

import numpy as np

import voice
from home import HOME

SR = 16000
FILE = HOME / "voice-id.json"
# Speech whose best part scores less than this is another voice. It starts at START and then follows what the user's own
# speech scores, as that depends on the voice and the microphone. bench/README.md has the measurements.
START, LOWEST, HIGHEST, BELOW = 0.26, 0.22, 0.42, 0.25
BY_LENGTH = ((1.3, 2.2, 4.0), (-0.14, 0.0, 0.04))  # seconds of speech, and what they add to it
SURE = 0.4  # only speech that scores this much counts as the user's own
MIN_S = 1.2  # clips with less speech than this are never refused
PART_S, HOP_S = 1.5, 0.5  # parts of a clip that are scored, so that one with two voices counts as the user's
TAIL_S = 0.9  # the end of a clip, its last pause included, where the user may have begun to speak after another voice:
CHANGED, LIKE = 0.3, 0.15  # it scores less than this against what came before, and at least this against the user's voice
WAIT_S = 0.008  # longest a text waits for its score; without one the speech counts as the user's

SENTENCES = ("Play something quiet while I finish this page.",
             "Open my notes from Monday and read me the second one.",
             "Move the big window to the left, then find a good photo.")
SAME = 0.5  # the sentences of one set-up score at least this against each other
QUIET_DBFS = -45.0
NOISY = 0.3  # a sentence that sounds more mixed than this is not learnt from
SILENT_S = (10, 40)  # without a word for this long the set-up says so, and this much later it ends
READ = 0.7  # share of a sentence's words that must be heard

_pool = ThreadPoolExecutor(max_workers=1, thread_name_prefix="voice-id")


def unit(v):
    return v / np.linalg.norm(v)


class VoiceID:
    """The fingerprint, the switch and the model, for every session's voice.id message."""

    def __init__(self):
        self.on, self.print, self.net = False, None, None
        self.usual = []  # the last scores of the user's own speech
        self.trouble = False  # the user's fingerprint cannot be used and has to be read again
        self.watchers = set()  # called without arguments after every change
        if FILE.exists():
            try:
                saved = json.loads(FILE.read_text())
                self.on, self.print = saved["on"] is True, np.array(saved["voice"], np.float32)
                if self.print.shape != (192,) or not abs(np.linalg.norm(self.print) - 1) < 0.01:
                    raise ValueError("not a voice")
                self.usual = [float(x) for x in saved.get("usual", [])][-10:]
            except (OSError, ValueError, KeyError, TypeError) as e:
                self.fail(f"cannot read {FILE.name}: {e}")

    def message(self):
        return {"type": "voice.id", "on": self.on, "ready": self.print is not None, "trouble": self.trouble}

    def changed(self):
        for w in list(self.watchers):
            w()

    def fail(self, why):
        print(f"voice id: {why}; everybody is heard", flush=True)
        self.on, self.print, self.trouble = False, None, True

    async def load(self, progress=None):
        """Load the model, downloading it first if it is missing."""
        if self.net is None:
            import speaker
            import voice_models

            def work():
                net = speaker.Net(voice_models.download(speaker.MODEL, progress))
                net(np.zeros(SR, np.float32) + 1e-4)
                return net
            self.net = await asyncio.get_running_loop().run_in_executor(_pool, work)

    async def start(self):
        """Load the model at server start if the user has switched Voice ID on."""
        if self.on:
            try:
                await self.load()
            except Exception as e:  # network, disk, hash or a damaged model
                self.fail(e)
                self.changed()

    def save(self):
        HOME.mkdir(parents=True, exist_ok=True)
        part = FILE.with_suffix(".part")
        part.unlink(missing_ok=True)
        with os.fdopen(os.open(part, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as f:
            json.dump({"on": self.on, "voice": [round(float(x), 6) for x in self.print], "usual": self.usual}, f)
        part.replace(FILE)

    async def switch(self, on):
        """Turn the check on or off; the fingerprint stays. Without one there is nothing to turn on."""
        if self.print is not None:
            self.on = on
            self.save()
            await self.start()
            if not self.on:
                self.net = None
        self.changed()

    def learn(self, vectors):
        self.print, self.on, self.trouble, self.usual = unit(np.mean(vectors, 0)), True, False, []
        self.save()
        self.changed()

    def remove(self):
        FILE.unlink(missing_ok=True)
        self.on, self.print, self.net, self.trouble, self.usual = False, None, None, False, []
        self.changed()

    def clip(self, on_other=None):
        """What scores the next utterance, or None while nobody is refused."""
        return Clip(self, on_other) if self.on and self.net and self.print is not None else None

    def limit(self, seconds):
        usual = min(HIGHEST, max(LOWEST, float(np.median(self.usual)) - BELOW)) if len(self.usual) >= 5 else START
        return usual + float(np.interp(seconds, *BY_LENGTH))

    def follow(self, clip):
        """Learn what the user's speech usually scores from a clip that was taken as theirs."""
        if self.print is None or clip.best is None:
            return
        if clip.other:  # it was theirs all the same, with a cold or another microphone: start again from here
            self.usual = [round(clip.best, 2)] * 5
        elif clip.best >= SURE and clip.seconds >= 1.7:
            self.usual = [*self.usual[-9:], round(clip.best, 2)]
        else:
            return
        self.save()


class Clip:
    """Scores one utterance in parts while it is being said. on_other(other) is called when that changes: another
    voice so far, or the user after all."""

    def __init__(self, voice_id, on_other=None):
        self.id, self.net, self.print, self.on_other = voice_id, voice_id.net, voice_id.print, on_other
        self.best, self.seconds, self.next, self.jobs, self.told = None, 0.0, MIN_S, [], False
        self.mixed = []  # how much each part sounds like several voices or music
        self.changed = False  # the end may be the user after another voice
        self.late = False  # the text went out before all scores were there

    @property
    def other(self):
        return (not self.late and self.best is not None and self.seconds >= MIN_S and self.best < self.id.limit(self.seconds)
                and np.median(self.mixed) < 0 and not self.changed)

    def add(self, chunks, seconds):
        """`chunks` is the utterance so far, `seconds` how much of it is speech."""
        self.seconds = seconds
        size = len(chunks[0])
        if len(chunks) * size >= self.next * SR:
            self.next += HOP_S
            self._score(np.concatenate(chunks[-round(PART_S * SR / size):]))

    def end(self, pcm):
        """The utterance may be over: score its end, and all of it."""
        if self.seconds >= MIN_S:
            if len(pcm) > PART_S * SR:
                self._score(pcm[-round(PART_S * SR):])
            tail = round(TAIL_S * SR)
            if len(pcm) > tail + SR:
                self._score(pcm[-tail - round(PART_S * SR):-tail], pcm[-tail:])
            self._score(pcm[-4 * SR:])

    def _score(self, pcm, then=None):
        def work():
            vector, mixed = self.net(pcm)
            end = None if then is None else self.net(then)[0]
            return float(vector @ self.print), mixed, end is not None and end @ vector < CHANGED and end @ self.print >= LIKE
        job = asyncio.get_running_loop().run_in_executor(_pool, work)
        self.jobs.append(job)
        job.add_done_callback(self._scored)

    def _scored(self, job):
        if job.cancelled() or job.exception():
            return
        score, mixed, changed = job.result()
        self.changed |= bool(changed)
        self.mixed.append(mixed)
        self.best = score if self.best is None else max(self.best, score)
        if not self.late and self.other != self.told and self.on_other:
            self.told = self.other
            self.on_other(self.told)

    async def finish(self):
        """Wait for scores still being worked out, but not for long: a text is never held back for them."""
        self.late = bool(self.jobs and (await asyncio.wait(self.jobs, timeout=WAIT_S))[1])
        await asyncio.sleep(0)  # _scored of the last job runs

    async def settled(self):
        """Wait for late scores. Returns whether it was another voice."""
        await asyncio.wait(self.jobs)
        await asyncio.sleep(0)
        self.late = False
        return self.other


def words(text):
    return voice.fold(text).split()


def matched(sentence, said):
    """How far into the sentence the words that were said reach, and how many of its words they contain, in order."""
    at = count = last = 0
    for word in said:
        if word in sentence[at:at + 3]:  # up to two words may be misheard in a row
            at = sentence.index(word, at) + 1
            count, last = count + 1, at
    return last, count


class Setup:
    """The user reads three sentences. `send` gets each voice.id.setup message, `end` is called when it is over."""

    def __init__(self, voice_id, send, end):
        self.id, self.send, self.end = voice_id, send, end
        self.vectors, self.misses, self.ready, self.closed = [], 0, False, False
        self.said, self.pcm = [], []  # of the sentence being read, which may come in several clips
        self.silence = None  # timer

    def show(self, lit=0, say=""):
        if not self.closed:
            n = len(self.vectors)
            self.send({"type": "voice.id.setup", "step": n, "sentence": SENTENCES[n], "lit": lit, "say": say})
            self.wait(SILENT_S[0], self.silent)

    def wait(self, seconds, then):
        if self.silence:
            self.silence.cancel()
        self.silence = asyncio.get_running_loop().call_later(seconds, then)

    def silent(self):
        self.show(say="I hear nothing. Is this the right microphone?")
        self.wait(SILENT_S[1], lambda: self.fail("Nothing was heard. Check the microphone and try again."))

    def fail(self, why):
        if not self.closed:
            self.send({"type": "voice.id.setup", "failed": why})
            self.end()

    async def start(self, hearing):
        """`hearing` tells whether the speech model is loaded."""
        loop = asyncio.get_running_loop()

        def progress(fraction):
            loop.call_soon_threadsafe(lambda: self.closed or self.send(
                {"type": "voice.id.setup", "loading": round(fraction, 2)}))
        try:
            await self.id.load(progress)
            failed = "" if hearing() else "Speech is still loading. Try again in a moment."
        except Exception as e:  # network, disk, hash or a damaged model
            print(f"voice id: the model did not load: {e}", flush=True)
            failed = "The voice model could not be loaded. Try again later."
        if failed:
            return self.fail(failed)
        self.ready = True
        self.show()

    def partial(self, text):
        if self.ready:
            self.show(lit=matched(words(SENTENCES[len(self.vectors)]), self.said + words(text))[0])

    def again(self, say):
        self.said, self.pcm = [], []
        self.show(say=say)
        return say

    async def phrase(self, text, pcm, dbfs):
        """Take what was read. Returns what is wrong with it, "" when it was good, None when the sentence goes on."""
        if not self.ready or self.closed:
            return None
        if dbfs < QUIET_DBFS:
            return self.again("A little louder, please. Read it again.")
        sentence, now = words(SENTENCES[len(self.vectors)]), words(text)
        self.said += now
        self.pcm.append(pcm)
        lit, count = matched(sentence, self.said)
        if count < READ * len(sentence):
            if len(now) >= 3 and matched(sentence, now)[1] < len(now) / 2 or lit >= len(sentence) - 1:
                return self.again("That was different. Read these words.")
            self.show(lit)
            return None
        clip = np.concatenate(self.pcm)
        vector, parts, mixed = await asyncio.get_running_loop().run_in_executor(_pool, self._vectors, clip)
        if self.closed:
            return None
        if mixed > NOISY:
            return self.again("Too noisy here. Read it again.")
        known = unit(np.mean(self.vectors, 0)) if self.vectors else vector
        if min(float(vector @ known), *(float(p @ vector) for p in parts)) < SAME:
            self.misses += 1
            if self.misses > 1:  # the first sentence may have been the other voice
                self.vectors, self.misses = [], 0
            return self.again("I heard another voice. Read it alone, please.")
        self.vectors.append(vector)
        self.said, self.pcm, self.misses = [], [], 0
        if len(self.vectors) < len(SENTENCES):
            self.show()
        else:
            self.id.learn(self.vectors)
            self.send({"type": "voice.id.setup", "done": True})
            self.end()
        return ""

    def _vectors(self, clip):
        import speaker

        size = 2 * SR
        starts = range(0, max(1, len(clip) - size + 1), SR)
        vector, mixed = self.id.net(clip)
        return (unit(np.mean([vector, *(self.id.net(x)[0] for x in speaker.microphones(clip))], 0)),
                [self.id.net(clip[s:s + size])[0] for s in starts], mixed)

    def close(self):
        self.closed = True
        if self.silence:
            self.silence.cancel()
        if not self.id.on:
            self.id.net = None
