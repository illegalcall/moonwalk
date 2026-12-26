"""Model download and choice, against a local HTTP server."""
import asyncio
import concurrent.futures
import errno
import hashlib
import http.server
import threading
import types
import urllib.error
from dataclasses import dataclass, replace

import numpy as np
import pytest

import stt
import voice
import voice_models
from voice_models import CATALOG, VoiceModel, download

BODY = bytes(range(256)) * 20000  # 5 MB


@dataclass(frozen=True)
class LocalModel(VoiceModel):
    base: str = ""

    @property
    def url(self):
        return self.base


@pytest.fixture
def served(tmp_path, monkeypatch):
    """Yields (model, requests); requests collects Range headers, and `limit` cuts responses short."""
    monkeypatch.setattr(voice_models, "HOME", tmp_path)
    monkeypatch.setattr(voice_models, "DIR", tmp_path / "Models")
    monkeypatch.setattr(voice_models, "CHOICE", tmp_path / "voice-model")
    monkeypatch.delenv("MOONWALK_STT_MODEL", raising=False)

    class Handler(http.server.BaseHTTPRequestHandler):
        ranges, body, limit, honour_range = [], BODY, None, True

        def do_GET(self):
            r = self.headers.get("Range")
            Handler.ranges.append(r)
            start = int(r[6:-1]) if r and Handler.honour_range else 0
            self.send_response(206 if start else 200)
            self.end_headers()  # no Content-Length, so a short body looks like a dropped connection
            self.wfile.write(Handler.body[start:Handler.limit])

        def log_message(self, *args):
            pass
    s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=s.serve_forever, daemon=True).start()
    yield LocalModel("m", "M", "", "", "", "m.gguf", len(BODY), hashlib.sha256(BODY).hexdigest(),
                     base=f"http://127.0.0.1:{s.server_port}/"), Handler
    s.shutdown()
    Handler.ranges.clear()


def test_download_once(served):
    model, http_ = served
    seen = []
    assert download(model, seen.append).read_bytes() == BODY
    assert seen[-1] == 1.0 and seen == sorted(seen)
    download(model)
    assert http_.ranges == [None]


def test_a_second_download_of_the_same_file_waits_for_the_first(served):
    model, http_ = served
    with concurrent.futures.ThreadPoolExecutor(2) as pool:
        paths = list(pool.map(download, [model, model]))
    assert [p.read_bytes() == BODY for p in paths] == [True, True] and http_.ranges == [None]


def test_interrupted_download_resumes(served):
    model, http_ = served
    http_.limit = 3_000_000
    with pytest.raises(OSError, match="3000000 of 5120000"):
        download(model)
    assert not model.installed
    http_.limit = None
    assert download(model).read_bytes() == BODY
    assert http_.ranges == [None, "bytes=3000000-"]


def test_a_broken_download_goes_on_by_itself(served, monkeypatch):
    model, http_ = served
    pauses, seen = [], []

    async def sleep(s):
        pauses.append(s)
        if len(pauses) >= 8:  # nothing more came for a while; now it does
            http_.limit = None if len(pauses) == 9 else 4_000_000
    monkeypatch.setattr(voice_models.asyncio, "sleep", sleep)
    http_.limit = 2_000_000
    picker = voice_models.Picker()
    picker.watchers.add(lambda: seen.append(picker.downloading))
    assert asyncio.run(picker.use(model, save=False)) and picker.error is None and picker.selected == "m" and picker.downloading is None
    assert model.path.read_bytes() == BODY and http_.ranges[-2:] == ["bytes=2000000-", "bytes=4000000-"]
    assert pauses == [1, 2, 4, 8, 16, 30, 30, 30, 1]
    assert {"id": "m", "fraction": 0.39, "waiting": True} in seen and "waiting" not in seen[-2]


def test_the_file_a_model_had_before_still_counts(served):
    model, http_ = served
    model = replace(model, earlier="old.gguf")
    assert not model.installed and model.path.name == "m.gguf"
    voice_models.DIR.mkdir(parents=True)
    (voice_models.DIR / "old.gguf").write_bytes(b"old")
    assert model.installed and download(model).name == "old.gguf" and not http_.ranges
    (voice_models.DIR / "m.gguf").write_bytes(b"new")
    assert model.path.name == "m.gguf"


@pytest.mark.parametrize("error", [OSError(errno.ENETDOWN, "Network is down"), OSError(errno.ENETUNREACH, "Network is unreachable"),
                                   OSError(errno.EHOSTUNREACH, "No route to host"), urllib.error.HTTPError("u", 429, "Too Many Requests", {}, None)])
def test_a_download_goes_on_after(served, monkeypatch, error):
    model, _ = served
    tries, real, sleep = [], voice_models.download, asyncio.sleep

    def once(*a):
        tries.append(1)
        if len(tries) == 1:
            raise error
        return real(*a)
    monkeypatch.setattr(voice_models, "download", once)
    monkeypatch.setattr(voice_models.asyncio, "sleep", lambda s: sleep(0))
    assert asyncio.run(voice_models.Picker().use(model, save=False)) and len(tries) == 2


def test_another_model_can_be_used_while_a_download_waits(served, monkeypatch):
    model, _ = served
    other, sleep = replace(model, id="other"), asyncio.sleep

    async def load(m, progress):
        if m is model:
            raise ConnectionError("gone")
    monkeypatch.setattr(voice_models.asyncio, "sleep", lambda s: sleep(0.01))

    async def go():
        picker = voice_models.Picker(load)
        first = asyncio.ensure_future(picker.use(model, save=False))
        while not (picker.downloading or {}).get("waiting"):
            await sleep(0)
        assert await picker.use(other, save=False) and not await first
        assert (picker.selected, picker.busy, picker.downloading, picker.error) == ("other", False, None, None)
    asyncio.run(asyncio.wait_for(go(), 5))


def test_a_download_that_cannot_work_ends_with_the_reason(served, monkeypatch):
    model, _ = served
    picker = voice_models.Picker()
    for error in (urllib.error.HTTPError(model.url, 404, "Not Found", {}, None), OSError(errno.ENOSPC, "No space left on device")):
        def fail(*_, error=error):
            raise error
        monkeypatch.setattr(voice_models, "download", fail)
        assert not asyncio.run(picker.use(model)) and str(error) in picker.error and not picker.busy


def test_server_without_ranges_restarts(served):
    model, http_ = served
    http_.limit = 3_000_000
    with pytest.raises(OSError):
        download(model)
    http_.limit, http_.honour_range = None, False
    assert download(model).read_bytes() == BODY


def test_wrong_hash_is_deleted(served):
    model, http_ = served
    http_.body = b"x" + BODY[1:]
    with pytest.raises(ValueError, match="SHA-256"):
        download(model)
    assert not model.installed and not list(voice_models.DIR.iterdir())


def test_choice(served, monkeypatch):
    assert voice_models.chosen() == CATALOG[voice_models.DEFAULT]
    voice_models.choose("moonshine-small")
    assert voice_models.chosen().id == "moonshine-small"
    voice_models.CHOICE.write_text("gone-model\n")
    assert voice_models.chosen().id == voice_models.DEFAULT
    monkeypatch.setenv("MOONWALK_STT_MODEL", "whisper-turbo")
    assert voice_models.chosen().id == "whisper-turbo"


def test_catalog_is_pinned():
    for m in CATALOG.values():
        assert len(m.sha256) == 64 and len(m.revision) == 40 and m.revision in m.url


class FakeSession:
    """Answers run() from {language argument: (text, language the model says it heard)}; an exception is raised."""

    def __init__(self, answers):
        self.answers, self.asked = answers, []

    def run(self, pcm, language=None, timestamps=None):
        self.asked.append(language)
        a = self.answers[language]
        if isinstance(a, Exception):
            raise a
        return types.SimpleNamespace(text=a[0], language=a[1])


@pytest.fixture(autouse=True)
def keep_languages(monkeypatch):
    monkeypatch.setattr(voice, "LANGUAGES", voice.LANGUAGES)


def engine(answers, knows=("en", "hi", "ja"), speaks=("en", "hi")):
    e = voice_models.Engine.__new__(voice_models.Engine)
    voice.LANGUAGES = tuple(speaks)
    e._session, e.knows, e.reports = FakeSession(answers), list(knows), None
    return e


def test_speech_in_one_of_the_users_languages_is_decoded_once():
    e = engine({None: ("कैलेंडर खोलो", "hi")})
    heard = e.decode(np.zeros(16000, np.float32))
    assert heard == "कैलेंडर खोलो" and heard.language == "hi" and not heard.doubtful
    assert e._session.asked == [None]


def test_another_language_is_decoded_again_in_the_users_first_and_doubted():
    """The model can write words in a script that the user does not speak."""
    e = engine({None: ("はい", "ja"), "en": ("Yes.", "")})
    heard = e.decode(np.zeros(32000, np.float32))
    assert heard == "Yes." and heard.language == "ja" and heard.doubtful
    assert e._session.asked == [None, "en"]


@pytest.mark.parametrize("speaks", [("en", "hi"), ("hi", "en")])
@pytest.mark.parametrize("guess, english, hindi, text, also", [
    ("Rút chậu", "Rudder.", "रुक जाओ", "रुक जाओ", "Rudder."),  # Hindi, taken for Vietnamese
    ("No.", "No.", None, "No.", ""),  # English, called Chinese: Hindi is not tried
    ("是。", "Stop.", "स्टॉप", "Stop.", "स्टॉप"),  # only the English one is a stop
    ("노트", "Note.", "", "Note.", "")])
def test_a_short_clip_in_no_language_of_the_user_is_read_in_both(speaks, guess, english, hindi, text, also):
    e = engine({None: (guess, "vi"), "en": (english, ""), "hi": (hindi, "")}, speaks=speaks)
    heard = e.decode(np.zeros(16000, np.float32))
    assert heard == text and heard.also == also and heard.doubtful
    assert e._session.asked == [None, "en"] + ["hi"] * (hindi is not None)


def both(cohere, hindi, speaks=("en", "hi")):
    """An engine that knows no Hindi and names no language, with the Hindi model beside it."""
    e = engine({None: (cohere, ""), "en": (cohere, "")}, knows=("en", "ja"), speaks=speaks)
    e.reports = False
    e.add_hindi(engine(hindi, speaks=speaks))
    return e


LONG, SHORT = np.zeros(32000, np.float32), np.zeros(16000, np.float32)


@pytest.mark.parametrize("clip, cohere, hindi, text, also", [
    (LONG, "Vikaska number dhundho.", {None: ("विकास का नंबर ढूंढो", "hi")}, "विकास का नंबर ढूंढो", "Vikaska number dhundho."),
    (LONG, "Find the number.", {None: ("Find a number.", "en")}, "Find the number.", ""),
    (LONG, "Find the number.", {None: ("Cari nombor", "ms")}, "Find the number.", ""),  # people talk behind
    (SHORT, "Bus.", {None: ("बस", "hi")}, "बस", ""),
    (LONG, "Play Something by Lata.", {None: ("play something by Lata", "hi")}, "Play Something by Lata.", ""),
    (SHORT, "Go.", {None: ("狗", "zh"), "hi": ("गो", "")}, "Go.", "गो"),
    (SHORT, "Rook.", {None: ("Rút", "vi"), "hi": ("रुको", "")}, "रुको", "Rook."),  # only the Hindi one is a stop
    (SHORT, "Stop.", {None: ("是", "zh")}, "Stop.", ""), (SHORT, "", {None: ("", "")}, "", "")])
def test_hindi_is_read_by_the_model_that_knows_it(clip, cohere, hindi, text, also):
    heard = both(cohere, hindi).decode(clip)
    assert heard == text and heard.also == also


def test_the_hindi_model_is_not_asked_when_the_user_speaks_no_hindi():
    e = both("Find the number.", {}, speaks=("en", "de"))
    assert e.decode(LONG) == "Find the number." and not e.hindi._session.asked


@pytest.mark.parametrize("kept", [(0, ""), (30, "Open the settings and look at")])
@pytest.mark.parametrize("joins", [True, False])
def test_the_hindi_model_hears_only_the_end_of_an_english_sentence(monkeypatch, kept, joins):
    e = both("look at the sound" if joins else "Something else", {None: ("आवाज़ कम करो", "hi")})
    monkeypatch.setattr(stt, "_engine", e)
    go, run, heard = threading.Event(), e.hindi._run, []
    e.hindi._run = lambda pcm, lang: heard.append(len(pcm)) or go.wait(5) and run(pcm, lang)
    clip = np.zeros(8 * 16000, np.float32)
    said = stt._decode_after(kept, clip, True)  # does not wait
    assert said.language == "en" and stt.Transcriber._english(types.SimpleNamespace(partial_text=said))
    go.set()
    assert "आवाज़ कम करो" in e.named(clip, said, [])
    assert heard == [2 * 16000, len(clip)] and not stt.Transcriber._english(types.SimpleNamespace(partial_text=said))


@pytest.mark.parametrize("english", [True, False])
def test_hindi_at_the_end_of_an_english_sentence_is_told(monkeypatch, english):
    e = both("Set a timer or gana band kardo", {})

    def hear(pcm, lang):  # the whole sentence is English to the Hindi model, its end is not
        end = len(pcm) <= 32000
        said = voice_models.Heard("गाना बंद कर दो" if end else "Set a timer.")
        said.language = "hi" if end else "en"
        return said
    e.hindi._run = hear
    monkeypatch.setattr(stt, "_engine", e)
    clip = np.zeros(5 * 16000, np.float32)
    said = stt._decode_after((0, ""), clip, english)
    assert said == "Set a timer or gana band kardo"
    assert e.named(clip, said, []) == 'Its last 2 seconds, read as Hindi, are "गाना बंद कर दो".'


def test_an_utterance_that_began_in_hindi_stays_hindi_when_english_follows(monkeypatch):
    whole = "मेरे फ़ोन पर अलार्म लगा दो and brightness forty percent"
    before = voice_models.Heard("मेरे फ़ोन पर अलार्म लगा दो and brightness")
    before.language = "hi"
    e = both("and brightness forty", {None: ("and brightness forty", "en")})
    monkeypatch.setattr(stt, "_engine", e)
    clip = np.zeros(8 * 16000, np.float32)
    said = stt._decode_after((150, before), clip)
    assert said == "मेरे फ़ोन पर अलार्म लगा दो and brightness forty" and said.language == "hi"
    e._session.answers = dict.fromkeys([None, "en"], ("Mere phone par alarm laga do and brightness 40%", ""))  # joins with nothing
    e.hindi._session.answers = {None: (whole, "hi")}
    assert stt._decode_after((150, before), clip, stt.Transcriber._english(types.SimpleNamespace(partial_text=said))) == whole


@pytest.mark.parametrize("later, english", [(None, True), ("en", True), ("hi", False)])
def test_an_utterance_is_english_until_hindi_is_heard_in_it(later, english):
    said = voice_models.Heard("Brightness forty percent")
    said.language = "en"
    if later:
        heard = voice_models.Heard("...")
        heard.language, said.reading = later, concurrent.futures.Future()
        said.reading.set_result(heard)
    assert stt.Transcriber._english(types.SimpleNamespace(partial_text=said)) == english


def test_what_claude_is_told_of_the_second_text():
    heard = both("Vikaska number.", {None: ("विकास का नंबर", "hi")}).decode(LONG)
    assert "knows no Hindi" in voice_models.doubts(heard) and "Vikaska number." in voice_models.doubts(heard)


def test_the_picker_adds_the_hindi_model_and_goes_on_without_it(monkeypatch, tmp_path):
    monkeypatch.setattr(voice_models, "HOME", tmp_path)
    monkeypatch.setattr(voice_models, "LANGUAGES", tmp_path / "voice-languages")
    calls = []

    async def load(model, progress):
        calls.append(model.id)

    async def load_hindi(progress):
        calls.append("hindi")
        raise ConnectionError("lost") if len(calls) == 2 else OSError("disk full")
    sleep = asyncio.sleep
    monkeypatch.setattr(voice_models.asyncio, "sleep", lambda s: sleep(0))

    async def go():
        p = voice_models.Picker(load, load_hindi)
        assert await p.use(CATALOG["cohere-2-nano"], save=False)
        await p.adding
        p.speak(["hi", "en"])
        await p.adding
        return p
    p = asyncio.run(go())
    assert calls == ["cohere-2-nano"] + ["hindi"] * 3 and p.error is None and p.downloading is None


def test_a_loaded_model_follows_a_change_of_the_languages(tmp_path, monkeypatch):
    monkeypatch.setattr(voice_models, "HOME", tmp_path)
    monkeypatch.setattr(voice_models, "LANGUAGES", tmp_path / "voice-languages")
    monkeypatch.delenv("MOONWALK_LANGUAGES", raising=False)
    e = engine({None: ("はい", "ja"), "en": ("Yes.", "")})
    assert e.decode(np.zeros(32000, np.float32)).doubtful
    voice_models.Picker().speak(["en", "ja"])
    heard = e.decode(np.zeros(16000, np.float32))
    assert heard == "はい" and not heard.doubtful


def test_a_model_that_names_no_language_gets_the_users_first_it_knows():
    e = engine({None: ("كتاب على", ""), "en": ("Kettle, all set.", "")}, knows=("en", "ja", "ar"))
    assert e.decode(np.zeros(16000, np.float32)) == "Kettle, all set."
    assert e.decode(np.zeros(16000, np.float32)) == "Kettle, all set."
    assert e._session.asked == [None, "en", "en"]  # learnt from the first decode with words


def test_a_repeating_decode_keeps_its_text():
    import transcribe_cpp
    err = transcribe_cpp.OutputRepetition("repeats")
    err.partial_result = types.SimpleNamespace(text="Open the", language="en")
    assert engine({None: err}).decode(np.zeros(16000, np.float32)) == "Open the"


def test_text_after_the_end_mark_is_dropped():
    assert engine({None: ("Tomorrow.<|endoftext|>Weather is", "en")}).decode(np.zeros(16000, np.float32)) == "Tomorrow."


def test_languages_come_from_the_setting_else_english_and_hindi(tmp_path, monkeypatch):
    monkeypatch.setattr(voice_models, "LANGUAGES", tmp_path / "voice-languages")
    monkeypatch.delenv("MOONWALK_LANGUAGES", raising=False)
    assert voice_models.languages() == ["en", "hi"]  # this Mac lists only en-US, but the user speaks Hindi too
    voice_models.save_languages(["en", "de"])
    assert voice_models.languages() == ["en", "de"]
    monkeypatch.setenv("MOONWALK_LANGUAGES", "hi, en")
    assert voice_models.languages() == ["hi", "en"]


@pytest.mark.parametrize("text,heard", [("कैलेंडर खोलो", "hi"), ("Calendar खोलो और 3 बजे की meeting दिखाओ", "hi"),
                                        ("کیلنڈر کھولو", "ur")])
def test_hindi_and_mixed_speech_are_not_doubted_by_default(tmp_path, monkeypatch, text, heard):
    monkeypatch.setattr(voice_models, "LANGUAGES", tmp_path / "voice-languages")
    monkeypatch.delenv("MOONWALK_LANGUAGES", raising=False)
    e = engine({None: (text, heard)}, speaks=voice_models.languages())
    got = e.decode(np.zeros(16000, np.float32))
    assert got == text and got.language == "hi" and not got.doubtful
