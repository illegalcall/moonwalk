"""Always-allow approvals for held actions, and the spoken mic-check reply."""
import asyncio
import json
import os
import stat
import time
from types import SimpleNamespace

import pytest

import server
import voice
from server import Approvals, Session, is_mic_check, review_rule

ELEMENTS = {"e5": {"role": "AXButton", "name": "Send"}, "e6": {"role": "AXButton", "name": "Attach"}}


def test_review_rule():
    cases = [({"action": "shortcut", "name": "close_tab"}, "shortcut:close_tab"),
             ({"action": "shortcut", "name": "save"}, "shortcut:save"),
             ({"action": "key", "keys": ["W", "command"]}, "key:cmd+w"),
             ({"action": "key", "keys": ["shift", "cmd", "return"]}, "key:cmd+shift+return"),
             ({"action": "click", "target": "e5"}, "click:send"),
             ({"action": "click", "target": {"role": "AXButton", "name": "Delete draft"}}, "click:delete"),
             ({"action": "type", "text": "please submit the form"}, "type:submit"),
             ({"action": "drag", "files": ["/tmp/a.png"], "target": "e6"}, "drop:files"),
             ({"action": "click", "target": "e6"}, None), ({"action": "type", "text": "hello"}, None)]
    for cmd, want in cases:
        assert review_rule(cmd, ELEMENTS) == want, cmd


def test_store_persists_privately_and_survives_io_errors(tmp_path, capsys):
    path = str(tmp_path / "moonwalk" / "approvals.json")
    a = Approvals(path)
    a.add("shortcut:close_tab", "close tab", "Google Chrome")
    a.add("click:send")
    saved = Approvals(path)
    assert set(saved.rules) == {"shortcut:close_tab", "click:send"}
    first = saved.items()[0]
    assert (first["rule"], first["label"], first["app"]) == ("shortcut:close_tab", "Close tab", "Google Chrome")
    assert saved.rules["click:send"]["label"] == "click:send" and saved.rules["click:send"]["app"] is None
    assert time.time() - first["created_at"] < 60
    assert [r["rule"] for r in json.load(open(path))["rules"]] == ["shortcut:close_tab", "click:send"]
    assert stat.S_IMODE(os.stat(path).st_mode) == 0o600
    (tmp_path / "old.json").write_text(json.dumps({"rules": ["key:cmd+w"]}))  # the first file format
    assert Approvals(str(tmp_path / "old.json")).items() == [
        {"rule": "key:cmd+w", "label": "key:cmd+w", "app": None, "created_at": 0.0}]
    blocked = tmp_path / "file"
    blocked.write_text("not a folder")
    b = Approvals(str(blocked / "approvals.json"))  # cannot be read or written
    b.add("key:cmd+w")
    assert set(b.rules) == {"key:cmd+w"} and "could not save approvals" in capsys.readouterr().out
    (tmp_path / "bad.json").write_text("[1, 2")
    assert Approvals(str(tmp_path / "bad.json")).rules == {}


class Client:
    """Acks every command, and answers each held action with `decision`."""
    readyState = "open"

    def __init__(self, decision=None):
        self.sent, self.session, self.decision = [], None, decision

    def send(self, raw):
        msg = json.loads(raw)
        self.sent.append(msg)
        loop = asyncio.get_running_loop()
        if msg["type"] == "computer.safety.started" and self.decision is not None:
            loop.call_soon(self.session.on_message, json.dumps({"type": "computer.safety.decision", "id": msg["id"],
                                                                 **self.decision}))
        for c in msg.get("commands") or []:
            loop.call_soon(self.session.on_message, json.dumps({"type": "computer.command.results", "id": c["id"], "ok": True}))


class NoCalls:
    def __init__(self, s):
        self.calls = []

    def start(self):
        pass

    async def on_text(self, text):
        self.calls.append(text)
        await asyncio.sleep(0.05)

    async def close(self):
        pass


def session(tmp_path, decision=None):
    s = Session(None, NoCalls, approvals=Approvals(str(tmp_path / "approvals.json")))
    s.channel = Client(decision)
    s.channel.session = s
    s.ax = dict(ELEMENTS)
    return s


def held(s):
    return [m for m in s.channel.sent if m["type"] == "computer.safety.started"]


def test_always_allow_from_the_client_skips_later_holds(tmp_path, monkeypatch):
    monkeypatch.setattr(server, "SAFETY_HOLD_S", 5)
    s = session(tmp_path, {"allowed": True, "always": True})
    close = {"action": "shortcut", "name": "close_tab"}

    async def go():
        first = await s.run_command(close, None)
        second = await s.run_command(close, None)
        other = await s.run_command({"action": "shortcut", "name": "save"}, None)
        return first, second, other
    first, second, other = asyncio.run(go())
    assert first["ok"] and second["ok"] and other["ok"]
    assert [m["what"] for m in held(s)] == ["close tab", "save"]  # the second close_tab was not held
    saved = Approvals(str(tmp_path / "approvals.json"))
    assert [(r["rule"], r["label"]) for r in saved.items()] == [("shortcut:close_tab", "Close tab"), ("shortcut:save", "Save")]
    assert server.needs_review(close)  # the policy itself is unchanged


def test_plain_allow_is_not_remembered(tmp_path, monkeypatch):
    monkeypatch.setattr(server, "SAFETY_HOLD_S", 5)
    s = session(tmp_path, {"allowed": True})

    async def go():
        for _ in range(2):
            await s.run_command({"action": "click", "target": "e5"}, None)
    asyncio.run(go())
    assert len(held(s)) == 2 and s.approvals.rules == {}


def test_saying_always_allow_during_a_hold(tmp_path, monkeypatch):
    monkeypatch.setattr(server, "SAFETY_HOLD_S", 5)
    assert voice.answer("always allow") == voice.answer("Always allow it.") == "always"
    assert voice.answer("yes") is True and voice.answer("always open notes") is None
    s = session(tmp_path)
    s.stt = SimpleNamespace(final_started=time.monotonic() + 60, last_dbfs=None, last_decode_ms=None)

    async def go():
        task = asyncio.ensure_future(s.run_command({"action": "type", "text": "send it"}, None))
        while not s.decisions:
            await asyncio.sleep(0.01)
        s.on_final("Always allow.")
        return await task
    assert asyncio.run(go())["ok"] and s.approvals.rules["type:send"]["label"] == 'Type "send it"'


@pytest.mark.parametrize("text", ["yo", "yo yo", "Yo yo yo!", "io", "uh", "um", "hmm", "Hm.", "ah", "oh", "hey",
                                  "Hello?", "hi", "test", "testing", "Testing, one, two, three.", "mic check",
                                  "Mic check one two", "okay", "OK", "hello hello"])
def test_mic_checks(text):
    assert is_mic_check(text)


@pytest.mark.parametrize("text", ["two", "one two three", "mic", "hey open notes", "hello world", "test the login form",
                                  "what time is it", "okay open Safari", "check my email", "yes", ""])
def test_not_mic_checks(text):
    assert not is_mic_check(text)


def test_a_spoken_mic_check_is_answered_without_the_model(tmp_path):
    s = session(tmp_path)

    async def go():
        t0 = time.perf_counter()
        s.on_final("Yo yo yo.")
        ms = (time.perf_counter() - t0) * 1000
        s.on_final("Testing, one, two, three.")
        s.instruct("hello")  # typed text is never a mic check
        await s.model_task
        s.on_final("open notes")
        s.on_final("um")  # a task is running: filler is ignored, not answered
        await s.model_task
        return ms
    ms = asyncio.run(go())
    assert ms < 50 and s.model.calls == ["hello", "open notes"]
    said = [m["text"] for m in s.channel.sent if m["type"] == "agent.message"]
    assert said == [server.LISTENING, server.LISTENING]
    assert not [m for m in s.channel.sent if m["type"] == "computer.commands"]
    assert any(m["type"] == "agent.status" and m["phase"] == "done" and m["detail"] == server.LISTENING
               for m in s.channel.sent)


GRUNT_UTTERANCES = ["Yeah.", "And yeah.", "uh yeah", "um yeah", "Yep!", "mhm", "uh huh", "うん。", "ん?", "あ", "Hmm."]


def test_idle_grunts_get_silence(tmp_path):
    """Speech-to-text writes quiet breaths as うん。 or ん?; those and "yeah" must not start a task or a reply."""
    s = session(tmp_path)

    async def go():
        for text in GRUNT_UTTERANCES:
            s.on_final(text)
        await asyncio.sleep(0.01)
    asyncio.run(go())
    assert s.model.calls == [] and s.model_task is None
    assert not [m for m in s.channel.sent if m["type"] in ("agent.message", "agent.status", "computer.commands")]
    with s.telemetry.lock:
        kinds = [k for (k,) in s.telemetry.db.execute("SELECT kind FROM transcripts ORDER BY id")]
    assert kinds == ["filler"] * len(GRUNT_UTTERANCES)
    for text in GRUNT_UTTERANCES:
        assert voice.is_filler(text), text


def test_yeah_still_allows_a_held_action(tmp_path, monkeypatch):
    monkeypatch.setattr(server, "SAFETY_HOLD_S", 5)
    s = session(tmp_path)
    s.stt = SimpleNamespace(final_started=time.monotonic() + 60, last_dbfs=None, last_decode_ms=None)

    async def go():
        task = asyncio.ensure_future(s.run_command({"action": "type", "text": "send it"}, None))
        while not s.decisions:
            await asyncio.sleep(0.01)
        s.on_final("Yeah.")
        return await task
    res = asyncio.run(go())
    assert res["ok"] and res["type"] == "computer.command.results"  # allowed, not swallowed as filler
    finished = [m for m in s.channel.sent if m["type"] == "computer.safety.finished"]
    assert finished == [{"type": "computer.safety.finished", "id": "c1", "allowed": True}]
    assert s.approvals.rules == {}  # a plain yes is not "always"


def test_instructions_that_start_with_yeah_still_run(tmp_path):
    s = session(tmp_path)
    s.installed_apps = ["Google Chrome"]

    async def go():
        s.on_final("Yeah, delete this.")
        await s.model_task
        s.on_final("And yeah, open Chrome.")
        await s.model_task
    asyncio.run(go())
    assert s.model.calls == ["Yeah, delete this."]
    opened = [c for m in s.channel.sent if m["type"] == "computer.commands" for c in m["commands"]]
    assert [(c["action"], c.get("app")) for c in opened] == [("open_app", "Google Chrome")]  # no model call
    assert not voice.is_filler("Yeah, delete this.") and not server.is_mic_check("And yeah, open Chrome.")


def test_idle_filler_never_looks_like_a_task(tmp_path):
    """Live failure: "Mm-hmm" went out as a plain transcript.final, the island showed "planning" for 60 s, and nothing
    ever ended it. A filler's transcript.final now says filler, and no status or reply follows."""
    s = session(tmp_path)

    async def go():
        for text in ("Mm-hmm", "Okay, yeah.", "So..."):
            s.on_final(text)
        await asyncio.sleep(0.01)
    asyncio.run(go())
    finals = [m for m in s.channel.sent if m["type"] == "transcript.final"]
    assert finals == [{"type": "transcript.final", "text": t, "filler": True} for t in ("Mm-hmm", "Okay, yeah.", "So...")]
    assert not [m for m in s.channel.sent if m["type"] in ("agent.status", "agent.message")]
    assert s.model.calls == [] and s.model_task is None
    with s.telemetry.lock:
        assert [k for (k,) in s.telemetry.db.execute("SELECT kind FROM transcripts")] == ["filler"] * 3


def test_okay_yeah_still_allows_a_held_action(tmp_path, monkeypatch):
    monkeypatch.setattr(server, "SAFETY_HOLD_S", 5)
    assert voice.answer("Okay, yeah.") is True and voice.answer("so yes") is True and voice.answer("okay") == "wait"
    s = session(tmp_path)
    s.stt = SimpleNamespace(final_started=time.monotonic() + 60, last_dbfs=None, last_decode_ms=None)

    async def go():
        task = asyncio.ensure_future(s.run_command({"action": "type", "text": "send it"}, None))
        while not s.decisions:
            await asyncio.sleep(0.01)
        s.on_final("Okay, yeah.")
        return await task
    assert asyncio.run(go())["ok"]
    final = next(m for m in s.channel.sent if m["type"] == "transcript.final")
    assert "filler" not in final  # an answer, not filler


def test_a_breath_mid_task_does_not_join_the_goal(monkeypatch, tmp_path):
    import claude_cli
    from test_plan import plan_session
    monkeypatch.setattr(claude_cli, "SETTLE_MAX_S", 0)
    monkeypatch.setattr(server, "DIRECTED", False)
    monkeypatch.setenv("FAKE_DELAY", "0.3")
    s = plan_session(monkeypatch, tmp_path, [{"done": True, "message": "Mail is open"}])

    async def go():
        s.model.start()
        try:
            s.on_final("Show me my mail.")
            await asyncio.sleep(0.1)
            assert s.model.voice_running
            s.on_final("うん。")
            heard = list(s.model.heard)
            await asyncio.wait_for(s.model_task, 30)
            return heard
        finally:
            await s.model.close()
    assert asyncio.run(go()) == ["Show me my mail."]
    assert [m for m in s.channel.sent if m["type"] == "transcript.final"][-1] == {
        "type": "transcript.final", "text": "うん。", "filler": True}
    assert [m["text"] for m in s.channel.sent if m["type"] == "agent.message"] == ["Mail is open"]


@pytest.mark.parametrize('role,name', [
    ('AXButton', 'Send'), ('AXButton', 'Delete'), ('AXButton', 'Buy'), ('AXMenuButton', 'Send'),
])
def test_harmless_id_approval_does_not_cover_a_repurposed_control(role, name):
    command = {'action': 'click', 'target': 'e1'}
    assert not server.needs_review(command, {'e1': {'role': 'AXButton', 'name': 'Open panel'}})
    assert server.needs_review(command, {'e1': {'role': role, 'name': name}})
