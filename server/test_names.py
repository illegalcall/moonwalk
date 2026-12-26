import asyncio
import concurrent.futures
import threading
import types

import numpy as np
import pytest

import judge
import names
import stt
import voice_models
from test_endpoint import Script
from test_judge import CLICK, DONE, drive, listening
from test_multitask import paced_session, read_turns, wait_turns


@pytest.fixture(autouse=True)
def dictionary(monkeypatch, tmp_path):
    (tmp_path / "words").write_text("continental\nplay\ngame\ncarry\npressing\n")
    monkeypatch.setattr(names, "DICTIONARY", str(tmp_path / "words"))
    monkeypatch.setattr(names, "_english", {})


def named(first, second, words=("Continentle", "Zorbix")):
    """What the engine makes of a clip that reads `first`, and `second` when it is given names."""
    e = voice_models.Engine.__new__(voice_models.Engine)
    e.asked = []
    e._model = types.SimpleNamespace(supports=lambda feature: True)
    e._session = types.SimpleNamespace(run=lambda pcm, prompt="", **_: e.asked.append(prompt) or types.SimpleNamespace(
        text=second, language="en"))
    return e.named(np.zeros(16000, np.float32), voice_models.Heard(first), words), e.asked


def test_names_come_from_what_moonwalk_wrote_without_english_words():
    found = names.candidates(["Opened Continentle at zorbix.io.", "Carried the Game", None, "continentle again"])
    assert names.known(found) == ["Continentle", "Zorbix"]


def test_a_reading_with_a_name_is_told_beside_the_first():
    note, asked = named("Play continental game", "Play Continentle game")
    assert '"Play Continentle game"' in note and asked == ["Names: Continentle"]


def test_speech_without_a_name_is_read_once():
    assert named("Close this window", "") == ("", [])


def test_a_reading_that_differs_in_more_than_the_name_is_dropped():
    assert named("Play continental then rest a while", "Continentle Zorbix")[0] == ""


def test_spelled_letters_are_one_word():
    assert named("O N T A N E N T L I", "O N T A N E N T L I")[0] == "Part of it sounds like a name the user knows: Continentle."


def test_the_first_reading_does_not_wait_for_the_second(monkeypatch):
    gate, finals = threading.Event(), []
    monkeypatch.setattr(stt, "_engine", types.SimpleNamespace(
        decode=lambda pcm, english: voice_models.Heard("Play continental"), named=lambda pcm, text, words: gate.wait(5) and f"{text}: {words}"))
    monkeypatch.setattr(stt, "SileroVoiceActivityDetector", Script)

    async def main():
        tr = stt.Transcriber(None, finals.append, early=0.192)
        tr.loop, tr.names = asyncio.get_running_loop(), lambda: ["Continentle"]
        for c in "." * 8 + "s" * 5 + "." * 10:
            tr._chunk(np.full(stt.CHUNK, 0.9 if c == "s" else 0.0, np.float32))
            await asyncio.sleep(0.01)
        await tr.close()
        assert finals == ["Play continental"] and voice_models.doubts(finals[0]) == ""
        gate.set()
        await asyncio.wrap_future(finals[0].more)
    asyncio.run(main())
    assert voice_models.doubts(finals[0]) == "Play continental: ['Continentle']"


@pytest.mark.parametrize("found", ["Maybe Zara.", ""])
def test_hindi_with_a_second_text_is_told_a_late_name_once_and_nothing_else(monkeypatch, tmp_path, found):
    s, log = paced_session(monkeypatch, tmp_path, [CLICK, CLICK], delays={"0": 0.5})
    said, rereads = voice_models.Heard("ज़ारा को लिखो"), []
    said.language, said.also, said.more = "hi", "Zahra ko likho", concurrent.futures.Future()

    async def main():
        s.model.start()
        reread = s.model.reread
        s.model.reread = lambda: rereads.append(1) or reread()
        s.on_final(said)
        await wait_turns(log, 1)
        said.more.set_result(found)
        await s.model_task
        await s.model.close()
    asyncio.run(asyncio.wait_for(main(), 10))
    told = "".join(t["text"] for t in read_turns(log))
    assert len(rereads) == bool(found) and told.count("Zahra ko likho") == 1 and told.count("Maybe Zara.") == bool(found)
    assert "Zahra ko likho" in voice_models.doubts(said) and voice_models.doubts(said).endswith(found)


def test_a_late_second_reading_reaches_the_planner_before_a_step(monkeypatch, tmp_path):
    s, log = paced_session(monkeypatch, tmp_path, [CLICK, CLICK], delays={"0": 0.5})
    said = voice_models.Heard("Play continental")
    said.more = concurrent.futures.Future()

    async def main():
        s.model.start()
        s.on_final(said)
        await wait_turns(log, 1)
        said.more.set_result("Maybe Continentle.")
        await s.model_task
        await s.model.close()
    asyncio.run(asyncio.wait_for(main(), 10))
    first, second = read_turns(log)
    assert "Continentle" not in first["text"] and "About the words that were heard: Maybe Continentle.\n" in second["text"]
    assert len(s.model.task["plans"]) == 1


@pytest.mark.parametrize("also", ["", "Kontinental phir se"])
def test_words_the_judge_refused_are_judged_again_with_the_second_reading(monkeypatch, tmp_path, also):
    monkeypatch.setattr(judge, "ENABLED", True)
    monkeypatch.setattr(judge, "playing", lambda: [])
    s, log = listening(monkeypatch, tmp_path, [CLICK, DONE], {}, delay=0.5)
    said, asked = voice_models.Heard("Continental again."), []
    said.language, said.also, said.more = "hi", also, concurrent.futures.Future()

    async def ask(situation, heard):
        asked.append("Maybe Continentle." in situation)
        if len(asked) == 1:
            said.more.set_result("Maybe Continentle.")
        return ("add" if asked[-1] else "no"), ""
    s.judge.ask = ask
    drive(s, log, said)
    assert asked == [False, True] and "Maybe Continentle.)" in read_turns(log)[1]["text"]
