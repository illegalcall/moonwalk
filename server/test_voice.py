"""Stop phrases, spoken yes/no to a held action, the model picker messages and early DNS, without a model or a client."""
import asyncio
import json

import pytest

import server
import stt
import voice
import voice_models


@pytest.mark.parametrize("text, expected", [
    ("Stop listening.", "stop_listening"), ("Okay, stop listening please.", "stop_listening"), ("Turn off.", "stop_listening"),
    ("Turn off the mic.", "stop_listening"), ("Don't listen.", "stop_listening"), ("Apágate.", "stop_listening"),
    ("सुनना बंद करो।", "stop_listening"), ("Stop.", "stop_task"), ("Never mind.", "stop_task"), ("रुको", "stop_task"),
    ("Turn off dark mode.", None), ("Stop listening to this song on Spotify.", None), ("Okay.", None), ("", None),
    ("Cancel the meeting tomorrow.", None), ("Type stop listening.", None),
    ("You can mute yourself.", "stop_listening"), ("Could you please stop listening now?", "stop_listening"),
    ("Okay, you can stop listening for now.", "stop_listening"), ("अब सुनना बंद कर दो", "stop_listening"),
    ("Puedes dejar de escuchar, por favor.", "stop_listening"), ("You can stop.", None), ("Can you turn off", None),
    ("You can mute yourself in the settings of the call.", None), ("How can you mute yourself in Zoom?", None),
])
def test_stop_phrases(text, expected):
    assert voice.command(text) == expected


def test_stop_phrases_count_in_the_languages_the_user_speaks(monkeypatch):
    assert voice.command("para") is None and not voice.may_mean_stop("やめて") and voice.may_mean_stop("ek minute, ruko")
    assert voice.foreign("やめて 그만") and not any(map(voice.foreign, ("Digo que para", "रुको", "open 山 in Notes", "", "42")))
    monkeypatch.setattr(voice, "LANGUAGES", ("es", "ja"))
    assert voice.command("Para.") == "stop_task" and voice.command("Stop.") is None and voice.may_mean_stop("やめて")
    assert voice.foreign("रुको") and not voice.foreign("やめて")


def test_partials_that_may_become_a_stop_phrase():
    assert all(voice.may_become_command(t) for t in ("Turn", "turn off", "Stop", "stop list", "you can mute"))
    assert not any(voice.may_become_command(t) for t in ("turn off the lights", "open Notes", "stop the music"))


@pytest.mark.parametrize("text, expected", [
    ("Yes.", True), ("Yeah, go ahead.", True), ("Yes, send it.", True), ("हाँ।", True), ("हाँ कर दो", True), ("Sí, dale.", True),
    ("No.", False), ("No, don't send it.", False), ("Cancel.", False), ("नहीं", False), ("Don't.", False),
    ("Okay.", "wait"), ("Hmm.", "wait"), ("Wait.", "wait"),
    ("Yes, but change the title first.", None), ("Yes or no?", None), ("No, click Reply instead.", None),
    ("Yesterday.", None), ("Open Notes.", None), ("Yes no.", None), ("", None),
])
def test_answers(text, expected):
    assert voice.answer(text) is expected


def test_hosts():
    assert voice.hosts("Open YouTube Music and then Gmail") == ["music.youtube.com", "mail.google.com"]
    assert voice.hosts("go to news.ycombinator.com") == ["news.ycombinator.com"]
    assert voice.hosts("यूट्यूब खोलो") == ["www.youtube.com"]
    assert voice.hosts("In TextEdit, type hello") == []


def test_resolver_looks_up_once_and_survives_failure(monkeypatch):
    asked = []

    async def main():
        async def getaddrinfo(host, port):
            asked.append(host)
            raise OSError("offline")
        monkeypatch.setattr(asyncio.get_running_loop(), "getaddrinfo", getaddrinfo)
        r = voice.Resolver()
        for partial in ("open", "open you tube", "open YouTube and Gmail"):
            r.prepare(partial)
            await asyncio.sleep(0)
        await asyncio.gather(*r.tasks)
    asyncio.run(main())
    assert asked == ["www.youtube.com", "mail.google.com"]


class Model:
    def __init__(self, session):
        self.texts, self.partials, self.stopped = [], [], False

    def on_partial(self, text):
        self.partials.append(text)

    async def on_text(self, text):
        self.texts.append(text)
        try:
            await asyncio.sleep(60)
        except asyncio.CancelledError:
            self.stopped = True
            raise


class Transcriber:
    final_started = 0.0

    def __init__(self, *callbacks, **kwargs):
        pass


@pytest.fixture
def make_session(monkeypatch):
    monkeypatch.setattr(server, "STT", True)
    monkeypatch.setattr(server, "SAFETY_HOLD_S", 5)
    monkeypatch.setattr(server, "SAFETY_ALLOW", False)
    monkeypatch.setattr(stt, "Transcriber", Transcriber)

    def make(load=None):
        s = server.Session(None, Model, voice_models.Picker(load))
        s.sent = []
        s.send = s.sent.append
        return s
    return make


SEND = {"action": "click", "target": {"role": "AXButton", "name": "Send"}}


def say(s, text, started=None):
    s.stt.final_started = asyncio.get_running_loop().time() if started is None else started
    s.on_final(text)


async def hold(s):
    """Start SEND and return its task once the question is out."""
    t = asyncio.ensure_future(s.run_command(SEND, None))
    while not s.decisions:
        await asyncio.sleep(0.001)
    await asyncio.sleep(0.01)
    return t


def kinds(s):
    return [m["type"] for m in s.sent]


@pytest.mark.parametrize("by", ["voice", "button"])
@pytest.mark.parametrize("allow", [True, False])
def test_answer_to_a_held_action(make_session, by, allow):
    async def main():
        s = make_session()
        t = await hold(s)
        started = s.sent[-1]
        assert started == {"type": "computer.safety.started", "id": "c1", "what": 'click "Send"'}
        if by == "voice":
            say(s, "Yes, send it." if allow else "No.")
        else:
            s.on_message(json.dumps({"type": "computer.safety.decision", "id": "c1", "allowed": allow}))
        while s.sent[-1] is started or s.sent[-1]["type"] == "transcript.final":
            await asyncio.sleep(0.001)
        if allow:
            while "computer.commands" not in kinds(s):
                await asyncio.sleep(0.001)
            s.on_message('{"type":"computer.command.results","id":"c1","ok":true}')
            assert (await t)["ok"]
        else:
            assert (await t)["reason"] == "safety"
            assert s.sent[-1] == {"type": "computer.safety.finished", "id": "c1", "allowed": False, "reason": "user"}
            assert "computer.commands" not in kinds(s)
        assert s.model.texts == [] and not s.decisions
    asyncio.run(main())


def test_what_does_not_confirm(make_session, monkeypatch):
    async def main():
        s = make_session()
        t = await hold(s)
        s.on_message('{"type":"computer.safety.decision","id":"c9","allowed":true}')  # another action's id
        s.on_partial("yes")  # a partial may still become "yes but"
        say(s, "Okay.")
        await asyncio.sleep(0.01)
        assert not t.done() and s.decisions and s.model.partials == []
        say(s, "Yes.", started=s.asked_at - 1)  # began before the question: an instruction, not an answer
        await asyncio.sleep(0.01)
        assert s.model.texts == ["Yes."]
        assert not t.done()
        s.on_message('{"type":"user.takeover"}')
        assert (await t)["reason"] == "safety" and s.sent[-1]["reason"] == "user_takeover"
        assert "computer.commands" not in kinds(s)

        monkeypatch.setattr(server, "SAFETY_HOLD_S", 0.02)
        s.takeover.clear()
        assert (await s.run_command(SEND, None))["reason"] == "safety"  # nobody answered
        assert s.sent[-1]["reason"] == "policy"
    asyncio.run(main())


def test_stop_listening(make_session):
    async def main():
        s = make_session()
        s.on_partial("stop")
        say(s, "Stop listening.")
        assert not s.listening and s.model.partials == [] and s.model.texts == []
        assert {"type": "voice.listening", "on": False} in s.sent
        s.on_message('{"type":"voice.listening","on":true}')
        assert s.listening
    asyncio.run(main())


def test_spoken_stop_ends_the_task(make_session):
    async def main():
        s = make_session()
        say(s, "Open Notes.")
        await asyncio.sleep(0)
        assert s.model.texts == ["Open Notes."]
        say(s, "Stop.")
        await asyncio.sleep(0)
        assert s.model.stopped and s.takeover.is_set() and s.listening
        say(s, "Open Mail.")
        await asyncio.sleep(0)
        assert s.model.texts[-1] == "Open Mail." and not s.takeover.is_set()
    asyncio.run(main())


def test_model_picker(make_session, monkeypatch, tmp_path):
    monkeypatch.setattr(voice_models, "HOME", tmp_path)
    monkeypatch.setattr(voice_models, "DIR", tmp_path)
    monkeypatch.setattr(voice_models, "CHOICE", tmp_path / "voice-model")
    fail = []

    async def load(model, progress):
        await asyncio.to_thread(progress, 0.5)
        await asyncio.sleep(0)  # lets the progress callback run even if the thread had already finished
        if fail:
            raise OSError("no network")

    async def pick(s, model_id):
        s.sent.clear()
        s.on_message(json.dumps({"type": "voice.model.set", "id": model_id}))
        await s.switching
        await asyncio.sleep(0)
        return [m for m in s.sent if m["type"] == "voice.models"]

    async def main():
        s = make_session(load)
        assert s.picker.selected is None
        seen = await pick(s, "qwen3-asr")
        assert {"id": "qwen3-asr", "fraction": 0.5} in [m["downloading"] for m in seen]
        assert seen[-1]["selected"] == "qwen3-asr" and seen[-1]["downloading"] is None and seen[-1]["error"] is None
        assert len(seen[-1]["models"]) == len(voice_models.CATALOG)
        assert voice_models.CHOICE.read_text() == "qwen3-asr\n"
        fail.append(1)
        seen = await pick(s, "whisper-turbo")
        assert seen[-1]["selected"] == "qwen3-asr" and "no network" in seen[-1]["error"]
        assert voice_models.CHOICE.read_text() == "qwen3-asr\n"
        s.on_message('{"type":"voice.model.set","id":"../x"}')
        assert s.sent[-1]["type"] == "error"
    asyncio.run(main())


def test_the_client_sets_the_languages(make_session, monkeypatch, tmp_path):
    monkeypatch.setattr(voice_models, "HOME", tmp_path)
    monkeypatch.setattr(voice_models, "LANGUAGES", tmp_path / "voice-languages")
    monkeypatch.delenv("MOONWALK_LANGUAGES", raising=False)
    monkeypatch.setattr(voice, "LANGUAGES", ("en", "hi"))

    async def main():
        s = make_session()
        assert s.picker.message()["languages"] == ["en", "hi"]
        s.on_message('{"type":"voice.languages.set","languages":["en","de"]}')
        assert s.sent[-1]["type"] == "voice.models" and s.sent[-1]["languages"] == ["en", "de"]
        assert voice_models.languages() == ["en", "de"] and voice.LANGUAGES == ("en", "de")
        for bad in ([], ["en", 1], ["../x"], "en", None):
            s.on_message(json.dumps({"type": "voice.languages.set", "languages": bad}))
            assert s.sent[-1]["type"] == "error" and voice_models.languages() == ["en", "de"]
    asyncio.run(main())


def test_model_picker_with_speech_off_only_downloads(make_session, monkeypatch, tmp_path):
    monkeypatch.setattr(server, "STT", False)
    monkeypatch.setattr(voice_models, "HOME", tmp_path)
    monkeypatch.setattr(voice_models, "DIR", tmp_path)
    monkeypatch.setattr(voice_models, "CHOICE", tmp_path / "voice-model")
    monkeypatch.setattr(voice_models, "download", lambda model, progress: model.path.write_bytes(b"x"))

    async def main():
        s = make_session()
        assert s.stt is None and s.picker.selected is None
        s.on_message('{"type":"voice.model.set","id":"qwen3-asr"}')
        await s.switching
        assert s.sent[-1]["selected"] == s.sent[-1]["chosen"] == "qwen3-asr" == voice_models.chosen().id
        assert voice_models.Picker().selected == "qwen3-asr"
    asyncio.run(main())


@pytest.mark.parametrize("text, expected", [
    # Crisp complete commands (~180 ms endpoint)
    ("Open Chrome", "complete"),
    ("Open Google Chrome.", "complete"),
    ("Open Visual Studio Code", "complete"),
    ("Open my Chrome", "complete"),
    ("Switch to Finder", "complete"),
    ("Go to Gmail", "complete"),
    ("Hide Slack", "complete"),
    ("New tab", "complete"),
    ("Close tab", "complete"),
    ("Reopen tab", "complete"),
    ("Next tab", "complete"),
    ("Previous tab", "complete"),
    ("Reload", "complete"),
    ("Refresh", "complete"),
    ("Go back", "complete"),
    ("Go forward", "complete"),
    ("Undo", "complete"),
    ("Redo", "complete"),
    ("Copy", "complete"),
    ("Paste", "complete"),
    ("Cut", "complete"),
    ("Save", "complete"),
    ("Clear", "complete"),
    ("Select all", "complete"),
    ("Scroll up", "complete"),
    ("Scroll down", "complete"),
    ("Scroll to top", "complete"),
    ("Scroll to bottom", "complete"),
    ("Zoom in", "complete"),
    ("Zoom out", "complete"),
    ("Reset zoom", "complete"),
    ("Multiply 6 by 7", "complete"),
    ("Multiply twenty three by four.", "complete"),
    ("Divide 100 by 5", "complete"),
    ("Add 12 and 34", "complete"),
    ("Subtract 5 from 20", "complete"),
    ("6 * 7", "complete"),
    ("Stop.", "complete"),
    ("Stop listening.", "complete"),
    ("Yes.", "complete"),
    ("No.", "complete"),
    ("Yes, send it.", "complete"),
    ("Click Send", "complete"),
    ("Can you open Notes", "complete"),
    ("Please undo", "complete"),
    ("Okay, scroll down", "complete"),
    # Incomplete trailing phrases & turn-taking (~700 ms endpoint)
    ("Okay", "incomplete"),
    ("ok", "incomplete"),
    ("um", "incomplete"),
    ("uh", "incomplete"),
    ("and", "incomplete"),
    ("and also", "incomplete"),
    ("or", "incomplete"),
    ("but", "incomplete"),
    ("so", "incomplete"),
    ("then", "incomplete"),
    ("the", "incomplete"),
    ("a", "incomplete"),
    ("an", "incomplete"),
    ("to", "incomplete"),
    ("in", "incomplete"),
    ("on", "incomplete"),
    ("at", "incomplete"),
    ("for", "incomplete"),
    ("with", "incomplete"),
    ("from", "incomplete"),
    ("of", "incomplete"),
    ("Open Chrome and", "incomplete"),
    ("Open Chrome and also", "incomplete"),
    ("Open the", "incomplete"),
    ("Go to", "incomplete"),
    ("Can you", "incomplete"),
    ("Could you", "incomplete"),
    ("Make it", "incomplete"),
    ("Give it", "incomplete"),
    ("Draw the", "incomplete"),
    ("Click on", "incomplete"),
    ("Search for", "incomplete"),
    ("Open", "incomplete"),
    ("Okay, open", "incomplete"),
    ("Can you type", "incomplete"),
    ("Multiply 6", "incomplete"),
    ("Multiply 6 by", "incomplete"),
    ("Wait", "incomplete"),
    ("Hold on", "incomplete"),
    ("Open Chrome and then open", "incomplete"),
    # Normal phrases (~320 ms endpoint)
    ("Open the settings page and turn on dark mode.", "normal"),
    ("Search for flights from Delhi to Bangalore next Friday.", "normal"),
    ("Click the save button and then close the tab.", "normal"),
    ("Type hello world into the message box.", "normal"),
    ("Type hello world", "normal"),
    ("Draw a blue square on the right side", "normal"),
    ("16 chunks", "normal"),
    ("", "normal"),
])
def test_utterance_state(text, expected):
    assert voice.utterance_state(text) == expected


def test_the_notes_of_the_models_are_plain_words():
    assert not [m["note"] for m in voice_models.Picker().message()["models"] if "WER" in m["note"] or "%" in m["note"]]
