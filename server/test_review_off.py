"""MOONWALK_REVIEW=off, as the Mac app runs the server: nothing is held for approval. Without it every kind is held."""
import asyncio
import json

import claude_cli
import server
import stt
from test_claude_cli import MAIL, make_session
from test_plan import plan_session, sent

HELD = [{"action": "click", "target": {"role": "AXButton", "name": "Submit"}},
        {"action": "click", "target": "e5"},  # Send
        {"action": "type", "text": "delete everything"},
        {"action": "key", "keys": ["cmd", "s"]}, {"action": "key", "keys": ["cmd", "w"]}, {"action": "key", "keys": ["cmd", "q"]},
        {"action": "key", "keys": ["cmd", "return"]},
        {"action": "shortcut", "name": "close_tab"}, {"action": "shortcut", "name": "save"},
        {"action": "open_url", "url": "tel:5551234"},
        {"action": "drag", "files": ["/tmp/secret.txt"], "target": "e1"}]
SEND = {"plan": [{"action": "click", "target": {"role": "AXButton", "name": "Send"}, "check": None}], "finish": "sent"}


def test_review_off_holds_no_kind(monkeypatch):
    s = make_session(MAIL)
    s.instruction = "fill in the form"
    for cmd in HELD:
        assert s.needs_review(cmd), cmd
    monkeypatch.setenv("MOONWALK_REVIEW", "off")
    for cmd in HELD:
        assert not s.needs_review(cmd), cmd


def test_the_prompt_says_nothing_of_approval_with_review_off(monkeypatch):
    model = make_session(MAIL).model
    on = model.system_prompt()
    assert "held for the user's review" in on and "wait for the user's approval" in on
    monkeypatch.setenv("MOONWALK_REVIEW", "off")
    off = model.system_prompt()
    assert "approval" not in off and "held for" not in off
    assert "Never ask for permission" in off


def drive(s, text):
    async def go():
        s.model.start()
        try:
            s.instruct(text)
            await asyncio.wait_for(s.model_task, 30)
        finally:
            await s.model.close()
    asyncio.run(go())


def test_a_send_step_runs_without_a_card(monkeypatch, tmp_path):
    monkeypatch.setattr(server, "DIRECTED", False)
    monkeypatch.setattr(server, "SAFETY_HOLD_S", 0.01)
    monkeypatch.setenv("MOONWALK_REVIEW", "off")
    s = plan_session(monkeypatch, tmp_path, [SEND])
    drive(s, "send it")
    assert not sent(s, "computer.safety.started")
    assert any(st.get("target", {}).get("name") == "Send" for p in sent(s, "computer.plan") for st in p["steps"])
    assert not any(m.get("detail", "").startswith("Waiting for approval") for m in sent(s, "agent.status"))

    monkeypatch.delenv("MOONWALK_REVIEW")
    (tmp_path / "log.jsonl").unlink()
    s = plan_session(monkeypatch, tmp_path, [SEND])
    drive(s, "send it")
    assert sent(s, "computer.safety.started")


def test_a_hand_off_in_hands_free_drops_the_unfinished_speech():
    s = make_session(MAIL)
    calls = []

    class Speech:
        def stop_listening(self, discard=False):
            calls.append(discard)
    s.stt = Speech()
    s.on_message(json.dumps({"type": "voice.listening", "on": False, "discard": True}))
    s.on_message(json.dumps({"type": "voice.listening", "on": False}))
    assert calls == [True, False]

    finals = []
    tr = stt.Transcriber(print, finals.append)
    tr.speech, utt = 1.0, tr.utt  # an utterance in progress
    tr.stop_listening(discard=True)
    assert tr.speech is None and tr.utt == utt + 1 and finals == []


def test_only_claude_without_an_effort_is_told_not_to_think(monkeypatch):
    model = make_session(MAIL).model
    monkeypatch.delenv("MOONWALK_CLAUDE_EFFORT", raising=False)
    assert model.system_prompt().endswith(claude_cli.NO_THINKING)
    monkeypatch.setenv("MOONWALK_CLAUDE_EFFORT", "high")
    assert claude_cli.NO_THINKING not in model.system_prompt()
    monkeypatch.delenv("MOONWALK_CLAUDE_EFFORT")
    model.name = "codex-cli"
    assert claude_cli.NO_THINKING not in model.system_prompt()
