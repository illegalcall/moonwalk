"""claude-cli adapter against a fake CLI process. MOONWALK_REAL_CLAUDE=1 also runs the real CLI."""
import asyncio
import json
import selectors
import sys
import time

import av
import pytest

import claude_cli
import server
from claude_cli import _reply, parse_action, pick_frames
from server import Frame, Session

FAKE_CLI = r'''
import json, os, sys, time
replies = json.loads(os.environ["FAKE_REPLIES"])
log = open(os.environ["FAKE_LOG"], "a")
log.write(json.dumps({"argv": sys.argv[1:], "api_key": "ANTHROPIC_API_KEY" in os.environ}) + "\n")
print(json.dumps({"type": "system", "subtype": "init", "model": "fake-model"}), flush=True)
i = -1
for line in sys.stdin:
    if json.loads(line).get("type") == "control_request":  # an interrupt: the CLI acknowledges it
        print(json.dumps({"type": "control_response", "response": {"subtype": "success"}}), flush=True)
        continue
    i += 1
    log.write(line)
    log.flush()
    text = replies[i]
    try:
        obj = json.loads(text)
        if obj.get("done") and "outcome" not in obj:
            text = json.dumps({**obj, "outcome": "observed"})
    except (ValueError, AttributeError):
        pass
    time.sleep(float(os.environ.get("FAKE_DELAY", "0")))
    for chunk in (text[:4], text[4:]):
        delta = {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": chunk}}
        print(json.dumps({"type": "stream_event", "event": delta}), flush=True)
    usage = {"input_tokens": 3, "cache_read_input_tokens": 90, "cache_creation_input_tokens": 7, "output_tokens": 9}
    print(json.dumps({"type": "result", "subtype": "success", "is_error": False, "result": text,
                      "duration_api_ms": 5 * (i + 1), "usage": usage}), flush=True)
'''

MAIL = {"type": "ax.snapshot", "app": "Mail", "window": "New Message", "elements": [
    {"id": "e1", "role": "AXTextField", "name": "To:", "frame": [92, 118, 620, 22], "enabled": True},
    {"id": "e2", "role": "AXTextField", "name": "Cc:", "frame": [92, 144, 620, 22], "enabled": True},
    {"id": "e3", "role": "AXTextField", "name": "Subject:", "frame": [92, 170, 620, 22], "enabled": True},
    {"id": "e4", "role": "AXTextArea", "name": "Message body", "frame": [20, 210, 700, 420], "enabled": True},
    {"id": "e5", "role": "AXButton", "name": "Send", "frame": [24, 60, 32, 28], "enabled": True},
    {"id": "e6", "role": "AXButton", "name": "Attach", "frame": [64, 60, 32, 28], "enabled": True},
    {"id": "e7", "role": "AXPopUpButton", "name": "From: me@example.com", "frame": [92, 196, 300, 22],
     "enabled": True},
    {"id": "e8", "role": "AXButton", "name": "Format", "frame": [104, 60, 32, 28], "enabled": False},
    {"id": "e9", "role": "AXMenuBarItem", "name": "File", "frame": [70, 0, 34, 24], "enabled": True},
    {"id": "e10", "role": "AXMenuBarItem", "name": "Edit", "frame": [104, 0, 36, 24], "enabled": True},
]}


HOTKEYS = [{"keys": ["cmd", "space"], "action": "Spotlight"}, {"keys": ["ctrl", "up"], "action": "Mission Control"}]


class FakeChannel:
    """Acks every command."""
    readyState = "open"

    def __init__(self):
        self.sent, self.session = [], None

    def send(self, raw):
        msg = json.loads(raw)
        self.sent.append(msg)
        if msg["type"] == "computer.commands":
            for c in msg["commands"]:
                reply = {"type": "computer.command.results", "id": c["id"], "ok": True}
                if self.session.active_mode == "fast_path" and not getattr(self, "no_effect", False):
                    self.session.window_text += c["id"]
                asyncio.get_running_loop().call_soon(self.session.on_message, json.dumps(reply))


def make_session(snapshot):
    s = Session(None, claude_cli.ClaudeCLI)
    async def observed(*args):
        return True
    s.model.observe_after = observed
    s.channel = FakeChannel()
    s.channel.session = s
    s.on_message(json.dumps({"type": "state_snapshot", "screen": {"width": 1440, "height": 900, "scale": 2},
                             "frontmost_app": snapshot["app"], "symbolic_hotkeys": HOTKEYS}))
    s.on_message(json.dumps(snapshot))
    s.frame = Frame(red_frame(), time.monotonic(), 1)
    s.recent.append(s.frame)
    return s


def red_frame():
    img = av.VideoFrame(width=2880, height=1800, format="yuv420p")
    for plane, value in zip(img.planes, (76, 85, 255)):
        plane.update(bytes([value]) * plane.buffer_size)
    return img


async def run(s, *instructions):
    s.model.start()
    try:
        for text in instructions:
            await asyncio.wait_for(s.model.on_text(text), 120)
    finally:
        await s.model.close()
    return [m for m in s.channel.sent if m["type"] in ("computer.commands", "agent.message", "error",
                                                         "computer.safety.started")]


@pytest.fixture(autouse=True)
def no_settle(monkeypatch):
    """Commands in these tests produce no AX update or frame, so settling would always wait the maximum."""
    monkeypatch.setattr(claude_cli, "SETTLE_MAX_S", 0)


def test_settle(monkeypatch, tmp_path):
    # A clock that only waiting moves, so a busy Mac changes nothing.
    now = [time.monotonic()]
    monkeypatch.setattr(time, "monotonic", lambda: now[0])

    class Waits(selectors.DefaultSelector):
        def select(self, timeout=None):
            now[0] += timeout or 0
            return super().select(0)
    monkeypatch.setattr(claude_cli, "SETTLE_MAX_S", 1.5)
    replies = ['{"action":"key","keys":["cmd","n"]}', '{"action":"type","text":"a"}', '{"action":"type","text":"b"}',
               '{"action":"type","text":"c"}', '{"action":"wait","ms":1}', '{"done":true,"message":"ok"}']
    monkeypatch.setattr(claude_cli, "CLAUDE", [sys.executable, "-c", FAKE_CLI])
    monkeypatch.setenv("FAKE_REPLIES", json.dumps(replies))
    monkeypatch.setenv("FAKE_LOG", str(tmp_path / "log.jsonl"))
    monkeypatch.setenv("MOONWALK_CLAUDE_FRAMES", "0")
    s = make_session(MAIL)
    # Per command: seconds after it is sent at which an ax.diff arrives, and when one new frame arrives.
    plan = {"c1": ([0.05], 0.1),            # both early: the 150 ms minimum wins
            "c2": ([0.1, 0.18, 0.26, 0.34, 0.42], 0.05),  # last diff at 420 ms, then 100 ms quiet
            "c3": ([0.05], None),            # no new frame: the 1500 ms maximum
            "c4": ([], 0.05),                # only ax.activity, before the result: the minimum
            "c5": ([], None)}                # a wait changes nothing: the minimum
    channel_send = s.channel.send

    def new_frame():
        s.frame = Frame(red_frame(), time.monotonic(), s.frame.seq + 1)

    def send(raw):
        msg = json.loads(raw)
        if msg["type"] == "computer.commands" and msg["commands"][0]["id"] == "c4":
            asyncio.get_running_loop().call_soon(s.on_message, '{"type":"ax.activity"}')
        channel_send(raw)
        if msg["type"] == "computer.commands":
            diffs, frame_at = plan[msg["commands"][0]["id"]]
            loop = asyncio.get_running_loop()
            for t in diffs:
                loop.call_later(t, s.on_message, json.dumps({"type": "ax.diff", "added": [], "changed": [], "removed": []}))
            if frame_at is not None:
                loop.call_later(frame_at, new_frame)

    s.channel.send = send
    async def scenario():
        for reply in replies[:-1]:
            command = claude_cli.parse_action(claude_cli._reply(reply))
            await s.run_command(command, s.frame)
            await s.model.settle(command)
    asyncio.run(scenario(), loop_factory=lambda: asyncio.SelectorEventLoop(Waits()))
    first, second, third, fourth, fifth = s.model.settles
    assert 150 <= first < 250 and 500 <= second < 600 and 1500 <= third < 1600, s.model.settles
    assert 150 <= fourth < 250 and 150 <= fifth < 250, s.model.settles
    assert s.activity == s.ax_version + 1  # activity alone is not a new element list


def test_parse_reply():
    assert parse_action(_reply('{"action":"click","target":"e5"}')) == \
        {"action": "click", "target": "e5", "button": "left", "count": 1}
    assert parse_action(_reply('{"action":"click","target":{"role":"AXButton","name":"Send"},"count":2}'))["count"] == 2
    assert parse_action(_reply('{"action":"move","dx":3000}')) == {"action": "move", "dx": 3000, "dy": 0}
    assert parse_action(_reply('{"action":"move","x":5,"y":6}')) == {"action": "move", "x": 5, "y": 6}
    assert parse_action(_reply('{"action":"scroll","x":10.4,"y":20,"dx":0,"dy":300}')) == \
        {"action": "scroll", "x": 10, "y": 20, "dx": 0, "dy": 300}
    assert parse_action(_reply('{"action":"key","keys":["CMD","l"]}')) == {"action": "key", "keys": ["cmd", "l"]}
    assert _reply('{"done":true,"message":"ok"}') == {"done": True, "message": "ok"}
    assert parse_action(_reply('{"action":"open_app","app":"Calculator"}')) == {"action": "open_app", "app": "Calculator"}
    # A note or a code fence around the object is skipped.
    for text in ('Text is in place. Next, {select} all.\n\n{"action":"wait","ms":1}', '```json\n{"action":"wait","ms":1}\n```'):
        assert parse_action(_reply(text)) == {"action": "wait", "ms": 1}
    for bad in ('{"action":"teleport"}', '{"action":"click"}',
                '{"action":"click","x":true,"y":1}', '{"action":"click","target":{"id":"e1"}}',
                '{"action":"type","text":3}', '[{"action":"wait","ms":1}]', 'Clicking Send.'):
        with pytest.raises(ValueError):
            parse_action(_reply(bad))


def test_describe_result():
    describe = claude_cli.describe_result
    assert describe({"action": "type"}, {"id": "c2", "ok": True, "focused_value": "moonwalk live test"}) == \
        'c2 type: ok, focused element value now ends with "moonwalk live test"'
    assert describe({"action": "type"}, {"id": "c2", "ok": True}) == "c2 type: ok"
    assert describe({"action": "click"}, {"type": "computer.input.nack", "id": "c3", "reason": "safety",
                                          "detail": "app_not_allowed"}) == "c3 click: refused, safety (app_not_allowed)"


def test_pick_frames():
    frames = [Frame(None, 0, seq) for seq in range(1, 11)]
    latest = frames[-1]
    assert [f.seq for f in pick_frames(frames, latest, 3, 3)] == [4, 7, 10]
    assert [f.seq for f in pick_frames(frames, latest, 8, 3)] == [9, 10]
    assert [f.seq for f in pick_frames(frames, latest, 10, 3)] == [10]
    assert [f.seq for f in pick_frames(frames, latest, 0, 1)] == [10]


def test_ax_state_and_target_review():
    s = make_session(MAIL)
    assert s.ax_app == "Mail" and len(s.ax) == 10 and s.ax_version == 1
    s.on_message(json.dumps({"type": "ax.diff", "added": [{"id": "e11", "role": "AXButton", "name": "Discard"}],
                             "changed": [{"id": "e1", "role": "AXTextField", "name": "To: bob"}], "removed": ["e2"]}))
    assert s.ax["e1"]["name"] == "To: bob" and "e2" not in s.ax and "e11" in s.ax and s.ax_version == 2
    assert server.needs_review({"action": "click", "target": "e5"}, s.ax)
    assert server.needs_review({"action": "click", "target": {"role": "AXButton", "name": "Send"}})
    assert not server.needs_review({"action": "click", "target": "e3"}, s.ax)
    assert not server.needs_review({"action": "click", "target": "e404"}, s.ax)
    # The client matches part of a name, so a fragment that reaches Send is held too.
    assert server.needs_review({"action": "click", "target": {"role": "AXButton", "name": "sen"}}, s.ax)
    assert server.needs_review({"action": "click", "target": {"name": "Sen"}})
    assert server.needs_review({"action": "click", "target": {"role": "AXButton"}}, s.ax)
    assert not server.needs_review({"action": "click", "target": {"role": "AXButton", "name": "Attach"}}, s.ax)
    assert not server.needs_review({"action": "click", "target": {"role": "AXButton", "name": "1"}}, s.ax)


def test_an_answer_in_plain_words_twice_is_said(monkeypatch, tmp_path):
    monkeypatch.setattr(claude_cli, "CLAUDE", [sys.executable, "-c", FAKE_CLI])
    monkeypatch.setenv("FAKE_REPLIES", json.dumps(["Two tabs.", "Two tabs are open."]))
    monkeypatch.setenv("FAKE_LOG", str(tmp_path / "log.jsonl"))
    monkeypatch.setenv("MOONWALK_CLAUDE_FRAMES", "0")
    assert [m["text"] for m in asyncio.run(run(make_session(MAIL), "how many tabs are open"))] == ["Two tabs are open."]


def test_bad_json_twice_stops(monkeypatch, tmp_path):
    monkeypatch.setattr(claude_cli, "CLAUDE", [sys.executable, "-c", FAKE_CLI])
    monkeypatch.setenv("FAKE_REPLIES", json.dumps(["Sure!", '{"action":"click",']))
    monkeypatch.setenv("FAKE_LOG", str(tmp_path / "log.jsonl"))
    monkeypatch.setenv("MOONWALK_CLAUDE_FRAMES", "0")
    s = make_session(MAIL)
    out = asyncio.run(run(s, "send it"))
    assert len(out) == 1 and out[0]["text"].startswith("stopped: invalid model reply")
    lines = [json.loads(line) for line in (tmp_path / "log.jsonl").read_text().splitlines()]
    assert len(lines[1]["message"]["content"]) == 1 and "--effort" not in lines[0]["argv"]


def test_bad_effort(monkeypatch):
    monkeypatch.setenv("MOONWALK_CLAUDE_EFFORT", "turbo")
    out = asyncio.run(run(make_session(MAIL), "send it"))
    assert out == [{"type": "error", "message": "MOONWALK_CLAUDE_EFFORT must be off or one of "
                                                "low, medium, high, xhigh, max"}]


def test_thinking_suppression_flags_by_default(monkeypatch, tmp_path):
    """Default MOONWALK_CLAUDE_EFFORT=off passes --safe-mode and effortLevel:low (no --effort) to avoid hidden thinking."""
    log = tmp_path / "log.jsonl"
    monkeypatch.setattr(claude_cli, "CLAUDE", [sys.executable, "-c", FAKE_CLI])
    monkeypatch.setenv("FAKE_REPLIES", json.dumps(['{"done":true,"message":"ok"}']))
    monkeypatch.setenv("FAKE_LOG", str(log))
    monkeypatch.delenv("MOONWALK_CLAUDE_EFFORT", raising=False)
    s = make_session(MAIL)
    asyncio.run(run(s, "say ok"))
    argv = json.loads(log.read_text().splitlines()[0])["argv"]
    assert "--safe-mode" in argv
    assert '{"alwaysThinkingEnabled":false,"effortLevel":"low"}' in argv
    assert "--effort" not in argv


def test_stateful_ax_lines_and_secure_field_exclusion():
    """ax_lines concisely renders value and selected on stateful controls, while skipping AXSecureTextField values."""
    els = [
        {"id": "e1", "role": "AXCheckBox", "name": "Auto-hide Dock", "frame": [10, 20, 24, 24], "value": False, "enabled": True},
        {"id": "e2", "role": "AXRadioButton", "name": "Dark", "frame": [50, 20, 60, 44], "selected": True, "enabled": True},
        {"id": "e3", "role": "AXSlider", "name": "Size", "frame": [10, 80, 200, 20], "value": 42, "enabled": True},
        {"id": "e4", "role": "AXPopUpButton", "name": "Position", "frame": [10, 110, 120, 24], "value": "Bottom", "enabled": False},
        {"id": "e5", "role": "AXSecureTextField", "name": "Password", "frame": [10, 150, 200, 24], "value": "topsecret", "enabled": True},
    ]
    rendered = claude_cli.ax_lines(els)
    assert 'e1 AXCheckBox "Auto-hide Dock" [10,20,24,24] val=false' in rendered
    assert 'e2 AXRadioButton "Dark" [50,20,60,44] selected' in rendered
    assert 'e3 AXSlider "Size" [10,80,200,20] val=42' in rendered
    assert 'e4 AXPopUpButton "Position" [10,110,120,24] val="Bottom" disabled' in rendered
    assert "topsecret" not in rendered


def test_prewarm_cache_and_cropped_window_coordinate_scaling(monkeypatch):
    """Speech-time prewarm caches AX + cropped JPEG for sparse/canvas windows with exact pixel->point scaling."""
    import av
    import base64
    from io import BytesIO
    s = make_session({"type": "ax.snapshot", "app": "Google Chrome", "window": "Excalidraw", "elements": [
        {"id": "e1", "role": "AXButton", "name": "Ellipse", "frame": [220, 120, 32, 32], "enabled": True},
    ]})
    s.on_message(json.dumps({
        "type": "state_snapshot",
        "screen": {"width": 1440, "height": 900},
        "frontmost_app": "Google Chrome",
        "window_title": "Excalidraw",
        "window_frame": [200, 100, 800, 500],
        "tabs": ["Excalidraw", "GitHub"],
    }))
    assert s.window_title == "Excalidraw" and s.window_frame == [200.0, 100.0, 800.0, 500.0]
    assert s.tabs == ["Excalidraw", "GitHub"]

    # Create a 1280x720 video frame and check cropped encode coordinate round-trip.
    img = av.VideoFrame(width=1280, height=720, format="rgb24")
    s.frame = Frame(img, time.monotonic(), 7)
    s.recent.append(s.frame)

    assert claude_cli.should_crop_window("Google Chrome", "Excalidraw", s.ax, s.window_frame, s.screen)
    # Dense non-canvas app filling screen is NOT cropped.
    dense = {f"e{i}": {"id": f"e{i}", "role": "AXButton", "name": f"B{i}"} for i in range(25)}
    assert not claude_cli.should_crop_window("Mail", "Inbox", dense, [0, 0, 1440, 900], s.screen)

    calls = {"encode": 0}
    real_encode = claude_cli.encode_frame

    def counted_encode(*args, **kwargs):
        calls["encode"] += 1
        return real_encode(*args, **kwargs)

    monkeypatch.setattr(claude_cli, "encode_frame", counted_encode)
    # Pre-warm during speech via on_speech_active + on_partial (caches all frames picked for the turn!)
    s.on_speech_active()
    prewarm_calls = calls["encode"]
    assert prewarm_calls >= 1
    s.on_partial("draw a circle")
    assert calls["encode"] == prewarm_calls  # cached on second call!

    content = s.model.turn("draw a circle", "none")
    assert calls["encode"] == prewarm_calls  # turn() hit the pre-encoded cache in ~0 ms (0 encodes)!
    assert "A screenshot of the front window now follows" in content[0]["text"]
    b64, sx, sy, ox, oy, cropped = s.model._frame_cache[(s.frame.arrived, (200, 100, 800, 500), claude_cli.PICTURE_LONG_EDGE, True, None)]
    assert cropped is True
    # Decode JPEG dimensions and verify top-left and bottom-right map back to [200..1000, 100..600] within 3 pt.
    c = av.open(BytesIO(base64.b64decode(b64)))
    jf = next(c.decode(video=0))
    assert abs(ox - 200) <= 3 and abs(oy - 100) <= 3
    assert abs((ox + jf.width * sx) - 1000) <= 3 and abs((oy + jf.height * sy) - 600) <= 3


def test_rolling_summary_and_stt_correct(monkeypatch, tmp_path):
    """Rolling 5-task summary redacts secrets, and stt_correct is wired into finals and turns."""
    class FakeSttCorrect:
        @staticmethod
        def build_context_vocab(installed_apps=(), frontmost_app=None, window_title=None, tabs=(), ax_elements=None, memory_notes=()):
            return list(installed_apps) + list(tabs)

        @staticmethod
        def correct_transcript(text, vocab):
            if "Excalibur" in text and "Excalidraw" in vocab:
                return text.replace("Excalibur", "Excalidraw"), [("Excalibur", "Excalidraw")]
            return text, []

        @staticmethod
        def format_vocab_hint(vocab, limit=16):
            return ", ".join(vocab[:limit])

    monkeypatch.setattr(server, "stt_correct", FakeSttCorrect)
    monkeypatch.setattr(claude_cli, "stt_correct", FakeSttCorrect)

    log = tmp_path / "log.jsonl"
    monkeypatch.setattr(claude_cli, "CLAUDE", [sys.executable, "-c", FAKE_CLI])
    monkeypatch.setenv("FAKE_REPLIES", json.dumps(['{"done":true,"message":"colored the cat"}']))
    monkeypatch.setenv("FAKE_LOG", str(log))
    monkeypatch.setenv("MOONWALK_CLAUDE_FRAMES", "0")

    s = make_session(MAIL)
    s.allowed_apps = ["Google Chrome", "Excalidraw"]
    s.on_message(json.dumps({
        "type": "state_snapshot",
        "screen": {"width": 1440, "height": 900},
        "frontmost_app": "Google Chrome",
        "window_title": "Excalidraw",
        "tabs": ["Excalidraw"],
    }))
    # Record 6 summaries (keeps last 5) including one with a secret to verify redaction.
    for i in range(6):
        s.active_action_notes = [f"Draw part {i}"]
        secret_note = "password is s3cr3t!" if i == 5 else f"drew shape {i}"
        s.record_task_summary(f"Draw cat part {i}", secret_note)
    rolling = s.rolling_summary_text()
    assert len(s.task_summaries) == 5
    assert "Draw cat part 0" not in rolling and "Draw cat part 5" in rolling
    assert "s3cr3t!" not in rolling and "[redacted]" in rolling


    # Test stt_correct in on_final + vocab hint in turn()
    async def scenario():
        s.model.start()
        s.on_final("Color it yellow in Excalibur")
        await asyncio.wait_for(s.model_task, 10)
        await s.model.close()

    asyncio.run(scenario())
    finals = [m["text"] for m in s.channel.sent if m["type"] == "transcript.final"]
    assert finals == ["Color it yellow in Excalidraw"]
    turns_sent = [json.loads(l)["message"]["content"][0]["text"] for l in log.read_text().splitlines()[1:]
                  if "message" in json.loads(l)]
    assert "Context terms: Google Chrome, Excalidraw" in turns_sent[0]
    assert "Instruction: Color it yellow in Excalidraw" in turns_sent[0]


INBOX = {"type": "ax.snapshot", "app": "Mail", "window": "Inbox", "elements": [
    {"id": "e1", "role": "AXButton", "name": "New Message", "frame": [24, 60, 32, 28], "enabled": True},
    {"id": "e2", "role": "AXTextField", "name": "Search", "frame": [1100, 60, 200, 22], "enabled": True},
    {"id": "e3", "role": "AXTable", "name": "Messages", "frame": [240, 100, 500, 760], "enabled": True},
    {"id": "e4", "role": "AXStaticText", "name": "Message sent", "frame": [760, 100, 300, 20], "enabled": True},
]}


def test_a_refused_key_tells_claude_what_to_do_instead():
    nack = {"type": "computer.input.nack", "id": "c1", "reason": "safety", "detail": "key_not_allowed"}
    text = claude_cli.describe_result({"action": "key"}, nack)
    assert text.startswith("c1 key: refused, safety (key_not_allowed): ") and "click the item" in text
    assert claude_cli.describe_result({"action": "click"}, {**nack, "detail": "app_changed"}) == "c1 click: refused, safety (app_changed)"
    assert "the user can quit it from the moonwalk menu" in claude_cli.describe_result({"action": "key"}, {**nack, "detail": "quit_moonwalk"})


def test_a_screenshot_step_shows_the_whole_display_once():
    """Pictures of a sparse window are cropped to it; after a completed screenshot of the screen the next one is the
    whole display. An interrupted or empty plan, and a new instruction, leave the crop on."""
    from test_plan import PlanClient
    s = make_session({"type": "ax.snapshot", "app": "Target", "window": "Trains", "elements": [
        {"id": "e1", "role": "AXStaticText", "name": "Train to Pune", "frame": [1521, 401, 398, 32], "enabled": True}]})
    s.on_message(json.dumps({"type": "state_snapshot", "screen": {"width": 2560, "height": 1440}, "frontmost_app": "Target",
                             "window_title": "Trains", "window_frame": [1500, 300, 440, 252]}))
    s.frame = Frame(av.VideoFrame(width=2560, height=1440, format="rgb24"), time.monotonic(), 1)
    s.recent.append(s.frame)

    def cropped(quiet=False):
        s.model.quiet = quiet
        s.model.turn("read it", "none")
        s.model.quiet = False
        return s.model.view.x > 0

    def plan(steps, **client):
        s.channel = PlanClient(**client)
        s.channel.session = s
        s.takeover.clear()
        asyncio.run(asyncio.wait_for(s.run_plan(steps), 5))
        return s.whole_screen
    shot = [{"id": "c1", "action": "screenshot", "scope": "screen", "check": None}]
    assert plan(shot)
    assert cropped(quiet=True) and not cropped() and cropped()  # a warming turn does not use it up
    assert not plan([{"id": "c2", "action": "screenshot", "scope": "screen", "check": None}], takeover="c2")
    assert not plan([])
    assert not plan([{**shot[0], "region": [0, 0, 100, 100]}]) and not plan([{**shot[0], "earlier": True}])
    assert plan(shot)

    async def ask():
        s.instruct("what does Orders say")
        return s.whole_screen
    assert not asyncio.run(ask())


def test_a_click_that_changed_nothing_is_told_to_the_planner_and_shown_as_done():
    sent = [{"id": "c1", "action": "click", "x": 10, "y": 10}, {"id": "c2", "action": "type", "text": "hi"}]
    results = [{"type": "plan.step_result", "id": "c1", "ok": True, "changed": False, "detail": "nothing changed on the screen after it"}]
    end = {"type": "plan.stopped", "plan_id": "p1", "id": "c1", "reason": "unchanged"}
    line = claude_cli.describe_plan("p1", sent, results, end)
    assert "c1 click: nothing changed on the screen after it; later steps did not run" in line
    results[0]["detail"] = "nothing changed around it, but something new at the top right on the other display LG after it"
    assert "c1 click: nothing changed around it, but something new at the top right on the other display LG after it; later" in claude_cli.describe_plan("p1", sent, results, end)
    steps = [{"label": "Click"}, {"label": "Type hi"}]
    claude_cli.mark_plan(steps, results, end)
    assert [s["status"] for s in steps] == ["done", "skipped"]  # no failed step for the user to see
