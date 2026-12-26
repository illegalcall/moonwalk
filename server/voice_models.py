"""Speech models that run on this Mac through transcribe.cpp: catalog, download with SHA-256 check, and the saved choice.

    uv run python voice_models.py              # list; * marks the model in use
    uv run python voice_models.py use MODEL    # download if needed and use it from the next server start
    uv run python voice_models.py languages en hi   # the languages the user speaks, most used first
"""
import asyncio
import errno
import hashlib
import json
import os
import re
import ssl
import sys
import threading
import urllib.error
import urllib.request
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from pathlib import Path

import names
import voice

if __name__ == "__main__":  # typed by the user, so it sets the app's choice
    os.environ.setdefault("MOONWALK_HOME", os.path.expanduser("~/Library/Application Support/moonwalk"))
from home import HOME  # noqa: E402

DIR = HOME / "Models"
SHARED = Path.home() / "Library/Application Support/moonwalk/Models"  # what the app downloaded, only read here
CHOICE = HOME / "voice-model"
LANGUAGES = HOME / "voice-languages"


@dataclass(frozen=True)
class VoiceModel:
    id: str
    name: str
    note: str
    repo: str  # handy-computer/<repo> on Hugging Face
    revision: str
    file: str
    size: int
    sha256: str
    earlier: str = ""  # the file it had before; who has it need not download again

    @property
    def url(self):
        return f"https://huggingface.co/handy-computer/{self.repo}/resolve/{self.revision}/{self.file}"

    @property
    def path(self):
        files = [folder / name for name in (self.file, self.earlier) if name for folder in (DIR, SHARED)]
        return next((f for f in files if f.exists()), files[0])

    @property
    def installed(self):
        return self.path.exists()  # download() renames the file into place only after the hash matched


CATALOG = {m.id: m for m in (
    VoiceModel("parakeet-v2", "Parakeet TDT v2", "English, fast", "parakeet-tdt-0.6b-v2-gguf",
               "58239cf6d0ecb0af921e7936c1e5e0a8dba91dbb", "parakeet-tdt-0.6b-v2-Q5_K_M.gguf", 539012608,
               "dfa904520b95451599683613fea47766c378c5fdf5d8cddf48151226b6eaec85"),
    VoiceModel("parakeet-v3", "Parakeet TDT v3", "25 European languages", "parakeet-tdt-0.6b-v3-gguf",
               "d8d8c32cb2017c57e5307767343e97870f8a7f53", "parakeet-tdt-0.6b-v3-Q5_K_M.gguf", 548946272,
               "cc722e76adc1a629fc0b2535de879d99b8160d07ad4c0215e2ca7d7ea0ae4b8f"),
    VoiceModel("cohere-2-nano", "Cohere Transcribe 2 Nano", "14 languages, no Hindi", "cohere-transcribe-2.0-nano-gguf",
               "e964315c3683c5c767418452ccce0819f455ac11", "cohere-transcribe-2.0-nano-Q5_K_M.gguf", 385788960,
               "b4777c482d026ef4f9b9df26692e41abf0a214cf4324ebbee86756e97c16286f", "cohere-transcribe-2.0-nano-Q8_0.gguf"),
    VoiceModel("whisper-turbo", "Whisper Large v3 Turbo", "99 languages, slow", "whisper-large-v3-turbo-gguf",
               "18ada752005f5fddef499256f9a458d0b37a203a", "whisper-large-v3-turbo-Q5_K_M.gguf", 619628096,
               "06fc9923c09fb3ae878ea12c34d1be3ed18fad039ab14b4b045c7b6c40af56b2"),
    VoiceModel("moonshine-small", "Moonshine Streaming Small", "English, smallest", "moonshine-streaming-small-gguf",
               "e53f28b0cb90308390c852068b950a1aadd238b0", "moonshine-streaming-small-Q8_0.gguf", 198506848,
               "d03670f69629b649085d0f44a63d97668b4119117cc9611a4e4ad94341713dfc"),
    VoiceModel("qwen3-asr", "Qwen3 ASR 0.6B", "Hindi, Hinglish, 28 more", "Qwen3-ASR-0.6B-gguf",
               "7e7c69a577fa2725dfedbe34b5e999336e30a19b", "Qwen3-ASR-0.6B-Q5_K_M.gguf", 645356192,
               "062a7bcb18675c2fe5ffd0e8b354eac6a1ceada9b2af9ef7168746ae16b54358"),
)}
DEFAULT = "cohere-2-nano"  # bench/README.md has the comparison
HINDI = CATALOG["qwen3-asr"]  # reads Hindi beside a model that does not know it


def chosen():
    """MOONWALK_STT_MODEL, else the saved choice, else DEFAULT."""
    if env := os.environ.get("MOONWALK_STT_MODEL"):
        if env not in CATALOG:
            raise SystemExit(f"unknown MOONWALK_STT_MODEL {env}; one of: {', '.join(CATALOG)}")
        return CATALOG[env]
    saved = CHOICE.read_text().strip() if CHOICE.exists() else ""
    return CATALOG.get(saved, CATALOG[DEFAULT])


def choose(model_id):
    HOME.mkdir(parents=True, exist_ok=True)
    CHOICE.write_text(CATALOG[model_id].id + "\n")


def codes(text):
    """ISO 639-1 codes from "en, hi" or "en-US hi-IN", in order, each once."""
    return list(dict.fromkeys(c.split("-")[0] for c in re.findall(r"[a-z]{2}(?:-[a-z0-9]+)?", text.lower())))


def languages():
    """The languages the user speaks, most used first: MOONWALK_LANGUAGES, else the saved setting, else English and
    Hindi. Not from macOS: it can list only en-US for a user who also speaks Hindi."""
    if env := os.environ.get("MOONWALK_LANGUAGES"):
        return codes(env)
    saved = codes(LANGUAGES.read_text()) if LANGUAGES.exists() else []
    return saved or ["en", "hi"]


SAME = {"ur": "hi"}  # spoken Urdu and Hindi are nearly the same, so a model may name either for the user's Hindi


def is_hindi(heard):
    """Whether the model that wrote `heard` named Hindi, or Urdu."""
    return SAME.get(heard.language, heard.language) == "hi"


def save_languages(langs):
    HOME.mkdir(parents=True, exist_ok=True)
    LANGUAGES.write_text(" ".join(langs) + "\n")


class Heard(str):
    """Decoded text, with the language the model heard and whether that was none of the user's."""
    language = ""
    doubtful = False
    also = ""  # the same clip read in another language of the user, when it is unsure which one it was
    more = None  # the future of Engine.named, which goes on beside what the text already started
    reading = None  # the future of what the Hindi model hears, when the text did not wait for it


def doubts(text):
    """What else the clip of a Heard may have said, as far as that is known by now, for Claude; empty for most."""
    if also := getattr(text, "also", ""):
        words = json.dumps(also, ensure_ascii=False)
        if getattr(text, "language", "") == "hi" and not text.doubtful:
            also = f"A recogniser that knows no Hindi wrote the same words by ear: {words}. Use what makes sense in either."
        else:
            also = f"In the user's other language the same sound reads {words}. Take the reading that makes sense here."
    return " ".join(filter(None, (also, found(text))))


def found(text):
    """What Engine.named found in the clip of a Heard, or "" while it is not done."""
    more = getattr(text, "more", None)
    return more.result() if more and more.done() and not more.cancelled() and not more.exception() else ""


def broken(e):
    """Whether e comes from a lost connection or a busy server, so that a later try can work."""
    if isinstance(e, urllib.error.HTTPError):
        return e.code >= 500 or e.code in (408, 429)
    return isinstance(e, (urllib.error.URLError, ConnectionError, TimeoutError, ssl.SSLError)) or (
        isinstance(e, OSError) and e.errno in (errno.ENETDOWN, errno.ENETUNREACH, errno.EHOSTUNREACH))


_writing = defaultdict(threading.Lock)  # model id: one download at a time writes its .part file


def download(model, progress=None):
    """Return the path of the model file, downloading it first if it is missing. Blocking.

    An interrupted download continues from its .part file. progress(fraction) is called about once per percent.
    """
    with _writing[model.id]:
        return _download(model, progress)


def _download(model, progress):
    if model.installed:
        return model.path
    DIR.mkdir(parents=True, exist_ok=True)
    part = model.path.with_suffix(".part")
    sha, have = hashlib.sha256(), 0
    if part.exists() and part.stat().st_size < model.size:
        with part.open("rb") as f:
            while chunk := f.read(1 << 20):
                sha.update(chunk)
                have += len(chunk)
    request = urllib.request.Request(model.url, headers={"Range": f"bytes={have}-"} if have else {})
    with urllib.request.urlopen(request, timeout=30) as r:
        if have and r.status != 206:  # the server sends the whole file again
            sha, have = hashlib.sha256(), 0
        with part.open("ab" if have else "wb") as f:
            percent = -1
            while chunk := r.read(1 << 20):
                f.write(chunk)
                sha.update(chunk)
                have += len(chunk)
                if progress and have * 100 // model.size > percent:
                    percent = have * 100 // model.size
                    progress(min(1.0, have / model.size))
                if have > model.size:
                    break
    if have < model.size:
        raise ConnectionError(f"{model.file}: connection closed after {have} of {model.size} bytes; run again to continue")
    if sha.hexdigest() != model.sha256:
        part.unlink()
        raise ValueError(f"{model.file}: SHA-256 is {sha.hexdigest()}, expected {model.sha256}; deleted the download")
    part.rename(model.path)
    return model.path


WATCH_S = 2.0  # the end of an English utterance in which the Hindi model looks for Hindi
SHORT_S = 1.5  # a clip up to this long is read in every language of the user when the model's guess is none of them


class Engine:
    """A loaded model. Use it from one thread."""

    def __init__(self, model):
        import transcribe_cpp
        transcribe_cpp.set_log_callback(None)  # it logs every buffer allocation
        self.model = model
        self._model = transcribe_cpp.Model(download(model))
        self._session = self._model.session()
        self.knows = list(self._model.capabilities.languages)
        voice.LANGUAGES = tuple(languages())
        self.reports = None  # whether the model says which language it heard; learnt from its first words

    hindi = reading = None  # the Engine of HINDI, see add_hindi, and the future of the last clip it was given

    def add_hindi(self, engine):
        """From now on `engine` reads every clip too, on a thread of its own."""
        self.beside = ThreadPoolExecutor(1, "stt-hindi")
        self.hindi = engine

    def decode(self, pcm, english=False):
        """Text of 16 kHz mono float32 samples, as Heard. `english`: the utterance was English so far, so the Hindi model
        does not run: it would slow this one down on the same graphics chip. watch() then looks for Hindi."""
        return self._both(pcm) if self.hindi and not english and "hi" in voice.LANGUAGES else self._alone(pcm)

    def watch(self, pcm):
        """The future of what the Hindi model hears in the end of an English utterance, None without that model."""
        if not self.hindi or "hi" not in voice.LANGUAGES:
            return None
        if self.reading:
            self.reading.cancel()
        self.reading = self.beside.submit(self.hindi._run, pcm[-int(WATCH_S * 16000):], None)
        return self.reading

    def _both(self, pcm):
        """The text of this model, or the one of the Hindi model when that names Hindi. A short stop, yes or no does not
        wait for it.

        In a clip of a word or two the Hindi model often takes Hindi and English for a third language. Then its Hindi
        reading is the text only when just that one is a stop, a yes or a no; else Claude gets it as a second reading."""
        if self.reading:
            self.reading.cancel()  # not begun yet, and this clip has the same words or later ones
        reading = self.reading = self.beside.submit(self.hindi._run, pcm, None)
        mine, short = self._alone(pcm), len(pcm) <= SHORT_S * 16000
        if short and (voice.command(mine) == "stop_task" or voice.answer(mine) in (True, False)):
            return mine
        heard = reading.result()
        if is_hindi(heard) and voice.fold(heard) != voice.fold(mine):
            heard.language, heard.also = "hi", "" if short else str(mine)
            return heard
        mine.language = heard.language
        if short and heard and heard.language != "en" and not is_hindi(heard):
            heard = self.hindi._run(pcm, "hi")
            if voice.is_plain(heard) and not voice.is_plain(mine):
                heard.language, heard.also, heard.doubtful = "hi", str(mine), True
                return heard
            mine.also = "" if voice.fold(heard) == voice.fold(mine) else str(heard)
        return mine

    def _alone(self, pcm):
        """The model picks the language; when it picks none of the user's, the clip is decoded again in the user's first
        language it knows, and the text is doubtful. A model that names no language gets that language from the start:
        left to guess, it writes other scripts.

        For a word or two the guess is often wrong: Hindi is taken for Vietnamese or Korean. English words are then mostly
        spelled right all the same. So a short clip whose English text is not the guess is read in the user's next
        language too, and that is the text, unless only the English one is a stop, a yes or a no."""
        speaks = voice.LANGUAGES
        mine = [lang for lang in speaks if lang in self.knows]
        fixed = mine[0] if mine else None
        if self.reports is False and fixed:
            return self._run(pcm, fixed)
        heard = self._run(pcm, None)
        if heard and self.reports is None:
            self.reports = bool(heard.language)
        if SAME.get(heard.language) in speaks:
            heard.language = SAME[heard.language]
        if not heard or not fixed or heard.language in speaks:
            return heard
        if "en" in mine and len(mine) > 1 and len(pcm) <= SHORT_S * 16000:
            again = self._run(pcm, "en")
            if voice.fold(again) != voice.fold(heard):
                other = self._run(pcm, next(lang for lang in mine if lang != "en"))
                if other and (voice.is_plain(other) or not voice.is_plain(again)):
                    again, other = other, again
                again.also = str(other)
        else:
            again = self._run(pcm, fixed)
        again.language, again.doubtful = heard.language, bool(heard.language)
        return again

    def named(self, pcm, heard, words):
        """Reads the clip of `heard` again with the names among `words` that sound like something in it. Returns what to tell
        Claude of a name it may contain, or "": only who knows the situation can tell a name from a word that sounds like it."""
        if self.hindi and heard.language == "hi":
            return self.hindi.named(pcm, heard, words)
        if heard.reading and not heard.reading.cancelled() and is_hindi(heard.reading.result()):
            other = self.beside.submit(self.hindi._run, pcm, None).result()
            if is_hindi(other):
                return f"Read as Hindi, the same sound is {json.dumps(other, ensure_ascii=False)}. Take the reading that makes sense here."
            return f"Its last {WATCH_S:.0f} seconds, read as Hindi, are {json.dumps(heard.reading.result(), ensure_ascii=False)}."
        close = names.sounding(heard, names.known(words))
        if close and self._model.supports("context_prompt"):
            again = self._run(pcm, None, prompt="Names: " + ", ".join(close))
            if names.swapped(heard, again, close):
                return (f"With a name the user knows, the same sound could also be {json.dumps(again, ensure_ascii=False)}. Words "
                        "that make sense as they were heard are meant so: then the name is a question at most, never a step.")
        near = names.alone(heard) and names.sounding(heard, close, names.LIKELY)
        return f"Part of it sounds like a name the user knows: {', '.join(near)}." if near else ""

    def _run(self, pcm, language, **more):
        import transcribe_cpp
        try:
            r = self._session.run(pcm, language=language, timestamps="none", **more)
        except transcribe_cpp.OutputTruncated as e:  # also OutputRepetition: the text before it is kept
            r = e.partial_result
        heard = Heard(r.text.partition("<|endoftext|>")[0].strip())  # seldom, Qwen3 writes on after its end mark
        heard.language = r.language or ""
        return heard

    def close(self):
        if self.hindi:
            self.beside.shutdown()
            self.hindi.close()
        self._model.close()


class Picker:
    """The voice model in use and the download in progress, for every session's voice.models message.

    load(model, progress) downloads and loads it; without one (speech is off) a model is only downloaded and saved.
    """

    def __init__(self, load=None, load_hindi=None):
        self.load = load or (lambda model, progress: asyncio.to_thread(download, model, progress))
        self.load_hindi = load_hindi  # load_hindi(progress) adds HINDI to a model that needs it
        self.adding = None
        self.selected = None if load else chosen().id if chosen().installed else None
        self.downloading = self.error = None
        self.busy = False
        self.job = None  # the latest use(); one that waits for the connection ends when another starts
        self.watchers = set()  # called without arguments after every change

    def message(self):
        return {"type": "voice.models", "selected": self.selected, "chosen": chosen().id,
                "models": [{"id": m.id, "name": m.name, "note": m.note, "size": m.size, "installed": m.installed}
                           for m in CATALOG.values()],
                "downloading": self.downloading, "error": self.error, "languages": languages()}

    def changed(self):
        for w in list(self.watchers):
            w()

    def speak(self, langs):
        """Save the user's languages, most used first. They count from the next decode."""
        save_languages(dict.fromkeys(langs))
        voice.LANGUAGES = tuple(languages())
        self.changed()
        self.add_hindi()

    def add_hindi(self):
        """Load the Hindi model beside the one in use, which already works meanwhile."""
        if self.load_hindi and self.selected and (not self.adding or self.adding.done()):
            self.adding = asyncio.ensure_future(self._add_hindi())

    async def _add_hindi(self):
        loop = asyncio.get_running_loop()

        def at(fraction):
            if not self.downloading or self.downloading["id"] == HINDI.id:
                self.downloading = {"id": HINDI.id, "fraction": round(fraction, 2)} if fraction < 1 else None
                self.changed()
        pause = 1
        while True:
            try:
                await self.load_hindi(lambda fraction: loop.call_soon_threadsafe(at, fraction))
                break
            except Exception as e:  # network, disk, hash or model errors: the model in use goes on alone
                print(f"voice model: {HINDI.name}: {e}", flush=True)
                if not broken(e):
                    break
            await asyncio.sleep(pause)
            pause = min(2 * pause, 30)
        at(1)

    async def use(self, model, save=True):
        """Switch to model, downloading it first if needed. A broken download goes on by itself. Returns whether that worked."""
        if self.busy:
            self.error = "another voice model is still loading"
            self.changed()
            return False
        loop = asyncio.get_running_loop()

        def at(fraction):
            if self.busy:
                self.downloading = {"id": model.id, "fraction": round(fraction, 2)}
                self.changed()
        self.busy, self.error, self.job = True, None, (job := object())
        if not model.installed:
            self.downloading = {"id": model.id, "fraction": 0}
            print(f"voice model: downloading {model.name}, {model.size / 1e6:.0f} MB", flush=True)
        self.changed()
        try:
            pause, had = 1, 0  # seconds before the next try, twice as long after each one without progress
            while True:
                try:
                    await self.load(model, lambda fraction: loop.call_soon_threadsafe(at, fraction))
                    break
                except Exception as e:
                    if not broken(e) or not self.downloading:
                        raise
                    if self.downloading["fraction"] > had:
                        pause, had = 1, self.downloading["fraction"]
                    print(f"voice model: {e}; trying again in {pause} s", flush=True)
                    self.busy, self.downloading = False, {**self.downloading, "waiting": True}
                    self.changed()
                    await asyncio.sleep(pause)
                    if self.job is not job:
                        return False
                    self.busy = True
                    pause = min(2 * pause, 30)
            self.selected = model.id
            if save:
                choose(model.id)
        except Exception as e:  # network, disk, hash or model errors: keep the model that works and tell the user
            self.error = f"{model.name}: {e}"
            print(f"voice model: {self.error}", flush=True)
        else:
            print(f"voice model: {model.name}", flush=True)
        finally:
            if self.job is job:
                self.busy, self.downloading = False, None
                self.changed()
        self.add_hindi()
        return self.error is None


def main(args):
    if args[:1] == ["languages"]:
        if args[1:]:
            save_languages(codes(" ".join(args[1:])))
        print(" ".join(languages()))
    elif args[:1] == ["use"] and len(args) == 2 and args[1] in CATALOG:
        download(CATALOG[args[1]], lambda p: print(f"\r{args[1]} {p:.0%}", end="", flush=True))
        choose(args[1])
        print(f"\nusing {args[1]}")
    elif not args:
        for m in CATALOG.values():
            state = "installed" if m.installed else f"{m.size / 1e6:.0f} MB download"
            print(f"{'*' if m == chosen() else ' '} {m.id:16} {m.name:28} {m.note:30} {state}")
    else:
        raise SystemExit(__doc__)


if __name__ == "__main__":
    main(sys.argv[1:])
