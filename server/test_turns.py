"""What each turn tells the planner: the elements after a stop or a new process, which elements a long list keeps, and
the refusal rule."""
import asyncio
import json

import pytest

import claude_cli
from claude_cli import ax_lines
from test_claude_cli import MAIL, make_session


def test_a_long_element_list_keeps_the_controls():
    """Live failure: 160 message rows filled the list, so the composer at its end was cut and the planner guessed."""
    rows = [{"id": f"e{i}", "role": "AXStaticText", "name": f"Message {i}: status update with detail text " * 2,
             "frame": [300, 90 + 24 * i, 1800, 20]} for i in range(200)]
    composer = {"id": "e900", "role": "AXTextArea", "name": "Message composer", "frame": [300, 1360, 1900, 60]}
    send = {"id": "e901", "role": "AXButton", "name": "Send", "frame": [2210, 1370, 40, 40]}
    text = ax_lines(rows[:100] + [composer] + rows[100:] + [send])
    assert len(text) <= claude_cli.MAX_AX_CHARS + 80
    assert 'e900 AXTextArea "Message composer"' in text and 'e901 AXButton "Send"' in text
    assert text.splitlines()[-1].endswith("more elements omitted, static text first")
    lines = text.splitlines()
    assert lines.index('e900 AXTextArea "Message composer" [300,1360,1900,60]') < lines.index(
        'e901 AXButton "Send" [2210,1370,40,40]')  # the order on screen is kept
    short = ax_lines(MAIL["elements"])
    assert "omitted" not in short and len(short.splitlines()) == 10


def test_a_list_too_long_for_its_controls_keeps_the_text_fields():
    """The client lists the message box of a long page after everything else."""
    rows = [{"id": f"e{i}", "role": "AXButton", "name": f"Open the conversation number {i} in the sidebar", "frame": [0, 24 * i, 300, 20]}
            for i in range(300)]
    box = {"id": "e900", "role": "AXTextArea", "name": "Message", "frame": [300, 1360, 1900, 60]}
    secret = {"id": "e901", "role": "AXSecureTextField", "name": "Password", "frame": [300, 1300, 1900, 60]}
    lines = ax_lines([*rows, box, secret]).splitlines()
    assert sum(map(len, lines[:-1])) <= claude_cli.MAX_AX_CHARS
    assert [line.split()[0] for line in lines[:2] + lines[-3:-1]] == ["e0", "e1", "e900", "e901"]


@pytest.mark.parametrize("fields", [10, 200, 250])
def test_a_page_with_many_text_fields_keeps_its_buttons(fields):
    buttons = [{"id": f"b{i}", "role": "AXButton", "name": name, "frame": [100 * i, 0, 90, 20]} for i, name in enumerate(["Save", "Cancel", "Next"])]
    rows = [{"id": f"f{i}", "role": "AXTextField", "name": f"Quantity in the order, row number {i}", "value": "12", "frame": [0, 24 * i, 300, 20]} for i in range(fields)]
    ids = [line.split()[0] for line in ax_lines([rows[0], *buttons, *rows[1:]]).splitlines()]
    assert ids[:4] == ["f0", "b0", "b1", "b2"] and f"f{fields - 1}" in ids


def test_refused_shortcuts_send_the_planner_to_the_control():
    for prompt in (claude_cli.PLAN_PROMPT,):
        assert "If a key or shortcut is refused or changes nothing, click the control on screen" in prompt


def test_one_conversation_across_idle_time_and_a_stop(monkeypatch, tmp_path):
    import sys
    import time
    from test_claude_cli import FAKE_CLI

    monkeypatch.setattr(claude_cli, 'CLAUDE', [sys.executable, '-c', FAKE_CLI])
    monkeypatch.setenv('FAKE_REPLIES', json.dumps(['{"done":true,"message":"ok"}'] * 4))
    monkeypatch.setenv('FAKE_LOG', str(tmp_path / 'turns.jsonl'))
    monkeypatch.setenv('MOONWALK_CLAUDE_FRAMES', '0')
    session = make_session(MAIL)
    model = session.model
    launches = []
    launch = model.launch
    async def counted(**kw):
        process = await launch(**kw)
        launches.append(process)
        return process
    model.launch = counted

    async def scenario():
        model.start()
        try:
            await model.on_text('first')
            await model.on_text('second')
            assert len(launches) == 1 and len(model.calls) == 2
            model.last_call_at = time.monotonic() - 3600  # an hour idle
            await model.on_text('third')
            session.take_over()
            assert model.proc is not None
            session.takeover.clear()
            await model.on_text("fourth")
            assert len(launches) == 1 and len(model.calls) == 4
        finally:
            await model.close()
            await asyncio.gather(*session.tasks, return_exceptions=True)
    asyncio.run(scenario())
    turns = [json.loads(line)['message']['content'][0]['text']
             for line in (tmp_path / 'turns.jsonl').read_text().splitlines() if '"message"' in line]
    assert 'Elements: unchanged' in turns[1] and 'Elements: unchanged' in turns[2]  # idle time changes nothing
    assert 'Elements (10):' in turns[3] and 'System hotkeys:' in turns[3]  # after the stop, the whole screen again


def test_exited_process_resends_full_state():
    from types import SimpleNamespace

    model = make_session(MAIL).model
    model.proc = SimpleNamespace(done=lambda: False)
    model.turn('first', 'none')
    model.proc = SimpleNamespace(done=lambda: True, cancelled=lambda: False,
                                 exception=lambda: None, result=lambda: SimpleNamespace(returncode=1))
    text = model.turn('second', 'none')[0]['text']
    assert 'Elements (10):' in text and 'System hotkeys:' in text and 'unchanged' not in text


def test_readable_text_is_requested_bounded_and_invalidated():
    s = make_session(MAIL)
    m = s.model
    assert claude_cli.parse_action({"action": "read_text"}) == {"action": "read_text"}
    assert "Readable window text" not in m.turn("click Send", "none")[0]["text"]
    version = s.ax_version
    m.text_requested = True
    s.on_message('{"type":"ax.text","text":"Invoice A total: $120.50"}')
    assert s.ax_version == version + 1
    text = m.turn("read invoice", "Read front-window text")[0]["text"]
    assert "Invoice A total: $120.50" in text
    s.on_message('{"type":"ax.text","text":"Invoice A total: $120.50"}')
    assert s.ax_version == version + 1
    s.on_message(json.dumps({"type": "ax.text", "text": "a" * 10000}))
    assert len(s.window_text) == 8000
    s.on_message(json.dumps({**MAIL, "window": "Other window"}))
    assert s.window_text == ""
    s.on_message(json.dumps({"type": "ax.text", "text": "cached document"}))
    m.text_requested = False
    m._ax_cache = None
    m.sent_ax_version = None
    assert "cached document" not in m.turn("click Send", "none")[0]["text"]
