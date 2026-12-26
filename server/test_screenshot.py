"""The screenshot action, the paste shortcut, and screenshots taken without a model call."""
import asyncio
import json

import pytest

import claude_cli
import server
from artifacts import ArtifactStore
from claude_cli import parse_action, parse_plan
from test_claude_cli import MAIL
from test_plan import sent as kinds


def test_screenshot_and_paste_parse():
    assert parse_action({"action": "screenshot"}) == {"action": "screenshot", "scope": "screen", "save": False, "copy": False}
    assert parse_action({"action": "screenshot", "scope": "window", "save": False, "copy": True}) == {
        "action": "screenshot", "scope": "window", "save": False, "copy": True}
    for bad in ({"scope": "desktop"}, {"scope": 1}, {"save": "yes"}, {"copy": "yes"}):
        with pytest.raises(ValueError):
            parse_action({"action": "screenshot", **bad})
    assert parse_action({"action": "shortcut", "name": "paste"}) == {"action": "shortcut", "name": "paste"}
    els = {e["id"]: e for e in MAIL["elements"]}
    plan = parse_plan(json.dumps({"plan": [{"action": "screenshot", "scope": "window", "copy": True, "timeout_ms": 3000},
                                           {"action": "click", "target": {"name": "Message body"}},
                                           {"action": "shortcut", "name": "paste"},
                                           {"action": "key", "keys": ["return"]}]}), els, 6)["plan"]
    assert plan[0] == {"action": "screenshot", "scope": "window", "save": True, "copy": True, "check": None, "timeout_ms": 3000}
    assert [st["action"] for st in plan] == ["screenshot", "click", "shortcut", "key"]
    assert not server.needs_review(plan[0]) and server.step_label(plan[0]) == "Take screenshot of window"


def test_prompts_explain_screenshot_and_paste():
    for prompt in (claude_cli.PLAN_PROMPT,):
        assert '{"action":"screenshot"}' in prompt and '"scope":"window"' in prompt
        assert "not cmd+shift+3 or ctrl+shift+cmd+3" in prompt
        assert "copy, paste, select_all" in prompt and 'paste, then key ["return"] to send' in prompt


class Client:
    """Answers commands; a screenshot is copied and saved to `saved` unless `refuse`."""

    readyState = "open"

    def __init__(self, saved=None, refuse=False):
        self.sent, self.session, self.saved, self.refuse = [], None, saved, refuse

    def send(self, raw):
        msg = json.loads(raw)
        self.sent.append(msg)
        for c in msg.get("commands") or []:
            if self.refuse:
                reply = {"type": "computer.input.nack", "id": c["id"], "reason": "screen_recording_denied"}
            else:
                where = f"; saved {self.saved}" if self.saved else ""  # the client's wording
                reply = {"type": "computer.command.results", "id": c["id"], "ok": True,
                         "detail": "copied screenshot to clipboard (2880x1800)" + where}
            asyncio.get_running_loop().call_soon(self.session.on_message, json.dumps(reply))


class NoCalls:
    def __init__(self, s):
        self.calls = []

    def start(self):
        pass

    async def on_text(self, text):
        self.calls.append(text)

    async def close(self):
        pass


def session(tmp_path, **client):
    s = server.Session(None, NoCalls)
    s.channel = Client(**client)
    s.channel.session = s
    s.artifacts = ArtifactStore(tmp_path / "Artifacts")
    return s


def test_standalone_screenshot_needs_no_model(tmp_path):
    png = tmp_path / "Screenshot 2026-12-20 at 17.10.32.png"  # names with spaces, like the client's
    png.write_bytes(b"\x89PNG\r\n\x1a\nimage")
    s = session(tmp_path, saved=str(png))
    asyncio.run(s.handle("Take a screenshot of this window."))
    assert [c for m in kinds(s, "computer.commands") for c in m["commands"]] == [
        {"id": "c1", "action": "screenshot", "scope": "window", "save": True, "copy": True}]
    assert s.model.calls == [] and s.active_mode == "screenshot"
    assert kinds(s, "agent.message")[-1]["text"] == (
        f"Took a screenshot of the window and copied it to the clipboard; saved to {png}.")
    created = kinds(s, "artifact.created")
    assert len(created) == 1 and created[0]["auto_open"] is False and created[0]["artifact"]["kind"] == "image"
    assert s.artifacts.list()[0]["mime"] == "image/png"
    for text, scope in [("take a screenshot", "screen"), ("screenshot", "screen"),
                        ("grab a screenshot of the whole screen", "screen"), ("please take a window screenshot", "window")]:
        m = server.SCREENSHOT_ONLY.match(text)
        assert m and ("window" in (m["w1"], m["w2"]) or m["what"] in ("window", "app")) == (scope == "window"), text


def test_compound_screenshot_requests_go_to_the_planner(tmp_path):
    s = session(tmp_path)
    for text in ("Take the screenshot and mail it to Priya.", "take a screenshot and paste it in Notes",
                 "screenshot the chart and attach it"):
        asyncio.run(s.handle(text))
    assert s.model.calls == ["Take the screenshot and mail it to Priya.", "take a screenshot and paste it in Notes",
                             "screenshot the chart and attach it"]
    assert not kinds(s, "computer.commands")


def test_screenshot_reply_survives_a_full_disk_and_a_refusal(tmp_path):
    png = tmp_path / "shot.png"
    png.write_bytes(b"\x89PNG\r\n\x1a\nimage")
    s = session(tmp_path, saved=str(png))

    def full(*args, **kwargs):
        raise OSError(28, "No space left on device")
    s.artifacts.attach = full
    asyncio.run(s.handle("take a screenshot"))
    assert kinds(s, "agent.message")[-1]["text"].startswith("Took a screenshot of the screen and copied it")
    assert not kinds(s, "artifact.created")
    s2 = session(tmp_path, refuse=True)
    asyncio.run(s2.handle("take a screenshot"))
    assert kinds(s2, "agent.message")[-1]["text"] == "Could not take the screenshot: screen_recording_denied"
    s3 = session(tmp_path)  # copied but not saved: no path, no artifact
    asyncio.run(s3.handle("screenshot"))
    assert kinds(s3, "agent.message")[-1]["text"] == "Took a screenshot of the screen and copied it to the clipboard."
