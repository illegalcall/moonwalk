"""Voice ID: what another voice may do, the stored fingerprint and the set-up. The network and the speech model are stand-ins:
samples of 0.1 are the user's voice, of -0.1 somebody else's, of -0.2 somebody else's over music."""
import asyncio
import json
import types

import numpy as np
import pytest

import server
import speaker
import stt
import voice_id
import voice_models
from test_judge import kinds, listening
from test_multitask import wait_turns
from test_queue import until

ME, OTHER, MUSIC = 0.1, -0.1, -0.2

MICROPHONES = speaker.microphones


def speech(voice, seconds):
    return np.full(int(seconds * 16000) // 512 * 512, voice, np.float32)


def vector(*at):
    v = np.zeros(192, np.float32)
    v[list(at)] = 1
    return voice_id.unit(v)


def net(pcm):
    """The user's voice when it is at least half of the samples."""
    return vector(0) if (pcm > 0.05).sum() >= (pcm < -0.05).sum() else vector(1), 1.0 if (pcm < -0.15).any() else -1.0


@pytest.fixture(autouse=True)
def home(tmp_path, monkeypatch):
    monkeypatch.setattr(voice_id, "HOME", tmp_path)
    monkeypatch.setattr(voice_id, "FILE", tmp_path / "voice-id.json")
    monkeypatch.setattr(voice_id, "WAIT_S", 2)
    monkeypatch.setattr(speaker, "Net", lambda path: net)
    monkeypatch.setattr(speaker, "microphones", lambda pcm: [])
    monkeypatch.setattr(voice_models, "download", lambda model, progress=None: "model")


def known():
    v = voice_id.VoiceID()
    v.net = net
    v.learn([vector(0)] * 3)
    return v


def hear(*clips, v=None, ptt=False, setup=None):
    """The (text, whether it was another voice) of each final."""
    heard = []

    async def go():
        tr = stt.Transcriber(lambda text: None, lambda text: heard.append((str(text), bool(tr.last_who and tr.last_who.other))))
        tr.vad = types.SimpleNamespace(process_samples=lambda x: float(any(x)), reset=lambda: None)
        tr.voice_id, tr.setup = v, setup
        if ptt:
            tr.set_ptt(True)
        for clip in clips:
            for i in range(0, len(clip), 512):
                tr.feed_pcm((clip[i:i + 512] * 32767).astype("<i2").tobytes())
            if ptt:
                tr.set_ptt(False)
            tr.feed_pcm(bytes(1024 * 12))
            await asyncio.sleep(0.05)
        await tr.close()
    asyncio.run(asyncio.wait_for(go(), 10))
    return heard


@pytest.fixture
def decoder(monkeypatch):
    monkeypatch.setattr(stt, "_engine", types.SimpleNamespace(decode=lambda pcm, english: "open the notes"))
    monkeypatch.setattr(stt.voice, "utterance_state", lambda text: "normal")


def test_another_voice_is_told_apart(decoder):
    v = known()
    assert hear(speech(ME, 2), speech(OTHER, 2), v=v) == [("open the notes", False), ("open the notes", True)]
    assert hear(speech(OTHER, 1), v=v) == [("open the notes", False)]  # too short to refuse
    assert hear(speech(OTHER, 2), v=v, ptt=True) == [("open the notes", False)]
    assert hear(speech(MUSIC, 2), v=v) == [("open the notes", False)]  # the user may be under the music


def clip(best, seconds=2.2, other=False):
    return types.SimpleNamespace(best=best, seconds=seconds, other=other, late=False)


def test_the_limit_follows_what_the_users_speech_scores():
    v = known()
    assert v.limit(2.2) == voice_id.START and v.limit(1.3) < v.limit(2.2) < v.limit(4)
    for score in (0.2, 0.39, 0.6, 0.6, 0.6, 0.6):  # the first two may be somebody else's
        v.follow(clip(score))
    v.follow(clip(0.9, seconds=1.3))
    assert v.limit(2.2) == voice_id.START
    v.follow(clip(0.6))
    assert v.limit(2.2) == pytest.approx(0.35) == voice_id.VoiceID().limit(2.2)
    for _ in range(10):
        v.follow(clip(0.95))
    assert v.limit(2.2) == voice_id.HIGHEST
    v.follow(clip(0.35, other=True))  # refused, but the user had clicked the mic
    assert v.limit(2.2) == voice_id.LOWEST
    v.learn([vector(0)] * 3)
    assert v.limit(2.2) == voice_id.START


@pytest.mark.parametrize("clip", [np.r_[speech(OTHER, 4), speech(ME, 1.5)], np.r_[speech(ME, 1.5), speech(OTHER, 4)],
                                  np.r_[speech(OTHER, 4), speech(ME, 0.6)]])
def test_a_clip_with_the_user_in_a_part_of_it_is_the_users(decoder, clip):
    assert hear(clip, v=known()) == [("open the notes", False)]


def test_without_a_fingerprint_no_model_is_loaded_and_nobody_is_refused(decoder):
    v = voice_id.VoiceID()
    asyncio.run(v.start())
    assert v.net is None and v.clip() is None and hear(speech(OTHER, 3), v=v) == [("open the notes", False)]


def test_a_late_score_never_holds_a_text_back(decoder, monkeypatch):
    import time
    monkeypatch.setattr(voice_id, "WAIT_S", 0.008)
    v = known()
    v.net = lambda pcm: time.sleep(0.3) or (vector(1), -1.0)
    assert hear(speech(OTHER, 2), v=v) == [("open the notes", False)]


def test_a_late_score_tells_the_voice_in_the_end(monkeypatch):
    import time
    monkeypatch.setattr(voice_id, "WAIT_S", 0.008)
    v = known()
    v.net = lambda pcm: time.sleep(0.1) or (vector(1), -1.0)

    async def go():
        c = v.clip()
        c.seconds = 2
        c.end(speech(OTHER, 2))
        await c.finish()
        assert c.late and not c.other
        assert await c.settled() and not c.late
    asyncio.run(go())


def test_the_fingerprint_lasts_and_goes(home):
    v = known()
    assert voice_id.FILE.stat().st_mode & 0o777 == 0o600
    again = voice_id.VoiceID()
    asyncio.run(again.start())
    assert again.on and again.net and np.allclose(again.print, v.print)
    asyncio.run(again.switch(False))
    assert again.net is None and voice_id.VoiceID().message() == {"type": "voice.id", "on": False, "ready": True, "trouble": False}
    again.remove()
    assert not voice_id.FILE.exists() and not voice_id.VoiceID().message()["ready"]


@pytest.mark.parametrize("text", ["", "{", "[]", '{"on": true}', '{"on": true, "voice": [1, 2]}', '{"on": true, "voice": "x"}',
                                  json.dumps({"on": True, "voice": [0.0] * 192}), json.dumps({"on": True, "voice": [float("nan")] * 192})])
def test_a_damaged_fingerprint_means_everybody_is_heard(text):
    voice_id.FILE.write_text(text)
    v = voice_id.VoiceID()
    assert v.message() == {"type": "voice.id", "on": False, "ready": False, "trouble": True} and v.clip() is None


def test_a_model_that_does_not_load_means_everybody_is_heard(monkeypatch):
    known()
    v = voice_id.VoiceID()

    def broken(path):
        raise ValueError("damaged")
    monkeypatch.setattr(speaker, "Net", broken)
    asyncio.run(v.start())
    assert v.message() == {"type": "voice.id", "on": False, "ready": False, "trouble": True} and v.clip() is None


def test_what_another_voice_may_do_during_a_task(monkeypatch, tmp_path):
    """It is ignored without asking the judge, but its "stop" stops the task."""
    s, log = listening(monkeypatch, tmp_path, ['{"done":true}'], {}, delay=5)
    other = clip(0.1, other=True)

    async def go():
        s.model.start()
        s.on_final("Play the game.")
        await wait_turns(log, 1)
        s.stt.last_who = s.stt.who = other
        s.on_partial("Put it on the shelf.")
        s.on_final("Put it on the shelf.")
        assert s.is_busy() and not s.judge.asked and not s.queue
        s.on_final("Stop.")
        await asyncio.sleep(0.05)
        assert not s.is_busy()
        await s.model.close()
    asyncio.run(asyncio.wait_for(go(), 15))
    assert ("Put it on the shelf.", "other_voice") in kinds(s)
    row = next(t for t in s.telemetry.list_transcripts()["items"] if t["kind"] == "other_voice")
    assert row["voice"] == 0.1


def test_another_voice_starts_nothing(monkeypatch, tmp_path):
    s, log = listening(monkeypatch, tmp_path, ['{"done":true}'], {})
    s.stt.last_who = s.stt.who = clip(0.1, other=True)
    monkeypatch.setattr(server, "OTHER_S", 0.01)

    async def go():
        s.on_other_voice(True)
        s.on_partial("Open the notes and read them")
        s.on_final("Open the notes and read them.")
        await asyncio.sleep(0.05)
    asyncio.run(go())
    assert [m["on"] for m in s.channel.sent if m["type"] == "voice.other"] == [True, False]
    assert not s.is_busy() and not s.queue and not [m for m in s.channel.sent if m["type"].startswith("transcript")]


def test_the_first_words_after_a_click_on_the_mic_are_the_users(monkeypatch, tmp_path):
    s, log = listening(monkeypatch, tmp_path, ['{"done":true}'], {})
    s.voice_id = known()
    s.stt.last_who = s.stt.who = clip(0.3, other=True)

    async def go():
        s.model.start()
        s.on_message('{"type":"voice.listening","on":true}')
        s.ignore_voice()
        s.on_final("Play the game.")
        await wait_turns(log, 1)
        await s.model.close()
    asyncio.run(asyncio.wait_for(go(), 15))
    assert s.voice_id.limit(2.2) == voice_id.LOWEST and ("Play the game.", "other_voice") not in kinds(s)

    async def later():
        s.on_final("Play the second one.")
    asyncio.run(later())
    assert ("Play the second one.", "other_voice") in kinds(s)


class Late:
    """A clip whose scores come `after` seconds after its text."""
    late, other, best, seconds, transcript_id = True, False, 0.1, 2.2, None

    def __init__(self, after, other=True):
        self.after, self.is_other = after, other

    async def settled(self):
        await asyncio.sleep(self.after)
        self.late, self.other = False, self.is_other
        return self.other


def late(monkeypatch, tmp_path, say, who, delay=0.5, before=None, wait=1.2, ended=None):
    """A request with a late voice score; the planner takes `delay` seconds. Lasts `wait` seconds, or until `ended`."""
    tmp_path.mkdir(exist_ok=True)
    s, log = listening(monkeypatch, tmp_path, ['{"done":true}'], {"Open the notes as well.": "more"}, delay=delay)
    s.voice_id = known()
    s.stt.last_who = who

    async def go():
        s.model.start()
        if before:
            before(s)
            await wait_turns(log, 1)
        say(s)
        await (until(lambda: ended(s)) if ended else asyncio.sleep(wait))
        await s.model.close()
    asyncio.run(asyncio.wait_for(go(), 15))
    return s, [m["type"] for m in s.channel.sent]


def test_a_late_other_voice_is_taken_back_before_the_first_step(monkeypatch, tmp_path):
    s, types_ = late(monkeypatch, tmp_path, lambda s: s.on_final("Play the game."), Late(0.1))
    assert not s.is_busy() and not s.unfinished and not {"agent.message", "computer.plan", "computer.commands"} & set(types_)
    assert not [m for m in s.channel.sent if m["type"] == "transcript.final" and m["text"]]
    assert kinds(s) == [("Play the game.", "other_voice")]
    assert [m["on"] for m in s.channel.sent if m["type"] == "voice.other"][0]
    assert not s.user_said and not s.said_before()


def test_after_the_first_step_a_late_other_voice_changes_nothing(monkeypatch, tmp_path):
    s, types_ = late(monkeypatch, tmp_path, lambda s: s.on_final("Play the game."), Late(0.6), delay=0.0)
    assert "agent.message" in types_ and kinds(s) == [("Play the game.", "final")]


def test_a_late_score_does_not_touch_a_click_or_typed_text(monkeypatch, tmp_path):
    def click(s):
        s.on_message('{"type":"voice.listening","on":true}')
        s.on_final("Play the game.")
    s, types_ = late(monkeypatch, tmp_path, click, Late(0.1), delay=0.3)
    assert "agent.message" in types_ and "voice.other" not in types_

    def typed(s):
        s.on_final("Play the game.")
        s.on_message('{"type":"input.text.append","text":"Water the plants"}')
    s, types_ = late(monkeypatch, tmp_path / "typed", typed, Late(0.1), delay=0.3, wait=2)
    assert [m["text"] for m in s.channel.sent if m["type"] == "agent.message"] == ["done"]
    assert "Water the plants" in (tmp_path / "typed" / "turns.jsonl").read_text().splitlines()[-1]


def test_a_late_other_voice_during_a_task(monkeypatch, tmp_path):
    """What it says is dropped whatever the judge answers; its "stop" stops the task."""
    monkeypatch.setattr(server.judge, "ENABLED", True)

    def game(s):
        s.stt.last_who, who = None, s.stt.last_who
        s.on_final("Play the game.")
        s.stt.last_who = who
    s, types_ = late(monkeypatch, tmp_path, lambda s: s.on_final("Open the notes as well."), Late(0.1), delay=5, before=game,
                     ended=lambda s: len(kinds(s)) == 2)
    assert ("Open the notes as well.", "other_voice") in kinds(s) and not s.queue
    s, types_ = late(monkeypatch, tmp_path / "stop", lambda s: s.on_final("Stop."), Late(0.1), delay=5, before=game,
                     ended=lambda s: s.takeover.is_set())
    assert s.takeover.is_set()


GOOD = [(text, ME) for text in voice_id.SENTENCES]


def read(*said, dbfs=-20.0):
    """The answers to what was read, the messages of the set-up and the VoiceID after it."""
    v, out, ended = voice_id.VoiceID(), [], []

    async def go():
        setup = voice_id.Setup(v, out.append, lambda: ended.append(setup.close()))
        await setup.start(lambda: True)
        return [await setup.phrase(text, speech(who, 3), dbfs) for text, who in said]
    return asyncio.run(asyncio.wait_for(go(), 10)), out, v


def test_three_sentences_teach_the_voice():
    answers, out, v = read(*GOOD)
    assert answers == ["", "", ""] and v.on and v.print[0] > 0.99
    assert [m.get("step") for m in out] == [0, 1, 2, None] and out[-1]["done"]


def test_two_voices_are_not_learnt():
    answers, out, v = read(GOOD[0], (GOOD[1][0], OTHER), GOOD[1])
    assert answers[0] == "" and "another voice" in answers[1] and answers[2] == "" and not v.on and not voice_id.FILE.exists()
    # When the second sentence never fits the first, the first may have been the other voice.
    answers, out, v = read((GOOD[0][0], OTHER), GOOD[1], GOOD[1], *GOOD)
    assert out[3]["step"] == 0 and answers[3:] == ["", "", ""] and v.print[0] > 0.99


def test_what_asks_for_the_sentence_again():
    assert "louder" in read(GOOD[0], dbfs=-50.0)[0][0]
    assert "noisy" in read((GOOD[0][0], MUSIC))[0][0]
    assert "different" in read(("What is the weather in Delhi today", ME))[0][0]
    # A pause inside the sentence is no mistake.
    assert read(("Play something quiet", ME), ("while I finish this page.", ME))[0] == [None, ""]


def test_a_set_up_that_hears_nothing_ends(monkeypatch):
    monkeypatch.setattr(voice_id, "SILENT_S", (0.05, 0.05))
    out = []

    async def go():
        setup = voice_id.Setup(voice_id.VoiceID(), out.append, lambda: setup.close())
        await setup.start(lambda: True)
        await asyncio.sleep(0.3)
    asyncio.run(go())
    assert "I hear nothing" in out[1]["say"] and "Nothing was heard" in out[2]["failed"] and len(out) == 3


def test_a_failed_new_set_up_keeps_the_old_voice():
    known()
    before = voice_id.FILE.read_text()
    read(GOOD[0], GOOD[1])
    assert voice_id.FILE.read_text() == before


def test_words_light_up_as_they_are_heard():
    sentence = voice_id.words("Play something quiet while I finish this page.")
    assert [voice_id.matched(sentence, voice_id.words(s))[0] for s in ("", "play", "play some thing quiet", "lay something quiet while eye finish")] == [0, 1, 3, 6]


def test_the_set_up_keeps_its_words_to_itself(decoder):
    got = []

    class Setup:
        partial = got.append

        async def phrase(self, text, pcm, dbfs):
            got.append(text)
    assert hear(speech(ME, 2), v=known(), setup=Setup()) == [] and "open the notes" in got


def test_simulated_microphones_keep_the_length():
    pcm = np.random.default_rng(0).standard_normal(20000).astype(np.float32) * 0.1
    assert all(x.shape == pcm.shape and x.dtype == np.float32 and np.isfinite(x).all() for x in MICROPHONES(pcm))
