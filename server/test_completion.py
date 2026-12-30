import asyncio
import json
import time

import pytest

import claude_cli
import server
from results import has_settled, shows_a_page
from test_claude_cli import MAIL, make_session, run
from test_plan import plan_session, sent, turns


def test_unchecked_finish_requires_observation(monkeypatch, tmp_path):
    s = plan_session(monkeypatch, tmp_path, [
        {'plan': [{'action': 'type', 'text': 'draft'}], 'finish': 'Saved'},
        {'plan': [{'action': 'key', 'keys': ['return'], 'check': {'contains': 'Saved'}}], 'finish': 'Saved'},
    ], shows=True)
    asyncio.run(run(s, 'save the draft'))
    assert len(s.model.calls) == 2
    assert len(sent(s, 'computer.plan')) == 2
    assert sent(s, 'agent.message')[-1]['text'] == 'Saved'


def test_a_claimed_change_without_a_command_is_asked_about(monkeypatch, tmp_path):
    s = plan_session(monkeypatch, tmp_path, [{'done': True, 'message': 'Changed it', 'outcome': 'changed'},
                                             {'done': True, 'message': 'Nothing to change', 'outcome': 'observed'}])
    asyncio.run(run(s, 'change the document'))
    assert not sent(s, 'computer.plan', 'computer.commands')
    assert [m['text'] for m in sent(s, 'agent.message')] == ['Nothing to change']


def test_refused_step_is_not_cached(monkeypatch, tmp_path):
    s = plan_session(monkeypatch, tmp_path, [
        {'plan': [{'action': 'click', 'target': 'e1'}]},
        {'done': True, 'message': 'Refused', 'outcome': 'unable'},
    ], nack={'c1': {'reason': 'app_not_allowed'}})
    asyncio.run(run(s, 'click To'))
    assert not s.model.cache


def test_takeover_drops_cached_plans_and_reply():
    s = make_session(MAIL)
    s.model.cache['task'] = ([{'action': 'click', 'target': 'e1'}], 'Old reply')
    s.reply = {'type': 'agent.message', 'text': 'Old reply'}
    s.model.said = 'Old reply'
    s.take_over()
    assert not s.model.cache and s.reply is None and not s.model.said


def test_checked_finish_needs_no_extra_call(monkeypatch, tmp_path):
    s = plan_session(monkeypatch, tmp_path, [
        {'plan': [{'action': 'type', 'text': 'value', 'check': {'contains': 'value'}}], 'finish': 'Entered value'},
    ])
    asyncio.run(run(s, 'enter value'))
    assert len(s.model.calls) == 1
    assert sent(s, 'agent.message')[-1]['text'] == 'Entered value'


def test_observation_waits_for_new_state(monkeypatch):
    s = make_session(MAIL)
    async def scenario():
        task = asyncio.create_task(claude_cli.ClaudeCLI.observe_after(s.model, s.frame, s.ax_version))
        await asyncio.sleep(0.03)
        assert not task.done()
        s.ax_version += 1
        assert await task
    asyncio.run(scenario())


def observed_in(s, settled, *events):
    """Seconds observe_after takes; each event is (seconds until it, message from the client or None for the same video frame again)."""
    async def scenario():
        loop, t = asyncio.get_running_loop(), time.monotonic()
        for at, msg in events:
            loop.call_later(at, *((s.on_message, json.dumps(msg)) if msg else (setattr, s, 'frame', server.Frame(None, t, 1))))
        assert await claude_cli.ClaudeCLI.observe_after(s.model, s.frame, s.ax_version, settled)
        return time.monotonic() - t
    return asyncio.run(scenario())


def test_a_settled_screen_is_not_waited_for_until_its_frame_comes_again():
    assert 0.15 < observed_in(make_session(MAIL), True, (0.8, None)) < 0.6
    assert observed_in(make_session(MAIL), False, (0.8, None)) > 0.75


def test_a_change_announced_after_a_settled_step_is_waited_for():
    s = make_session(MAIL)
    new = {'type': 'ax.diff', 'added': [{'id': 'e90', 'role': 'AXStaticText', 'name': 'Not sent'}]}
    assert observed_in(s, True, (0.05, {'type': 'ax.activity'}), (0.4, new)) > 0.35
    assert 'e90' in s.ax and s.model.sent_ax_version is None


@pytest.mark.parametrize('result,settled', [
    ({'ok': True, 'settle_ms': 310}, True), ({'ok': True, 'settle_ms': 310, 'load': {'state': 'done', 'ms': 900}}, True),
    ({'ok': True, 'settle_ms': 310, 'load': {'state': 'loading'}}, False), ({'ok': True, 'settle_ms': 310, 'changed': False}, False),
    ({'ok': True}, False), ({'ok': False, 'settle_ms': 310}, False)])
def test_has_settled(result, settled):
    assert has_settled(result) is settled


@pytest.mark.parametrize('elements, app, page', [
    ({'e1': {'role': 'AXButton'}}, 'Mail', False), ({'e1': {'role': 'AXButton'}, 'e2': {'role': 'AXLink'}}, 'Slack', True),
    ({'e1': {'role': 'AXButton'}}, 'Google Chrome', True), ({}, 'Mail', True)])
def test_a_window_that_can_show_a_web_page_keeps_the_full_wait(elements, app, page):
    assert shows_a_page(elements, app) is page


@pytest.mark.parametrize('stills', [True, False])
def test_only_a_client_that_sends_stills_shortens_the_wait(monkeypatch, tmp_path, stills):
    s = plan_session(monkeypatch, tmp_path, [
        {'plan': [{'action': 'click', 'target': 'e1'}]}, {'done': True, 'message': 'Opened it', 'outcome': 'changed'}])
    s.sends_stills, asked = stills, []

    async def observe_after(frame, version, settled):
        asked.append(settled)
        return True
    s.model.observe_after = observe_after
    asyncio.run(run(s, 'open it'))
    assert asked == [stills]


def test_restart_drops_cache_and_old_reply(monkeypatch):
    s = make_session(MAIL)
    s.model.cache['partial'] = ([{'action': 'type', 'text': 'draft'}], 'Old reply')
    s.reply = {'text': 'Old reply'}
    p = type('P', (), {'argv': ['--session-id', s.model.session_id], 'answered': 1, 'returncode': 1})()

    async def scenario():
        s.model.proc = asyncio.get_running_loop().create_future()
        s.model.proc.set_result(p)
        return s.model.release(p)  # the process ended: the next call resumes the conversation in a new one
    assert asyncio.run(scenario()) and s.model.proc is None
    assert not s.model.cache and s.reply is None and s.model.ran is None


def test_missing_observation_goes_on_with_the_screen_as_it_is(monkeypatch, tmp_path):
    monkeypatch.setattr(claude_cli, 'OBSERVATION_TIMEOUT_S', 0)
    s = plan_session(monkeypatch, tmp_path, [
        {'plan': [{'action': 'type', 'text': 'draft'}], 'finish': 'Saved'},
        {'done': True, 'message': 'Saved', 'outcome': 'changed'},
    ])
    s.model.observe_after = lambda *args: claude_cli.ClaudeCLI.observe_after(s.model, *args)
    asyncio.run(run(s, 'save the draft'))
    assert len(turns(tmp_path)[1]) == 2  # the finish is not taken unseen: Claude looks at the screen once more
    assert not sent(s, 'error') and sent(s, 'agent.message')[-1]['text'] == 'Saved'


def test_late_reply_after_takeover_is_discarded():
    s = make_session(MAIL)
    s.takeover.set()
    s.model.say('Changed it')
    assert s.reply['text'] == 'stopped: user takeover'


def test_read_text_uses_its_result_without_another_frame(monkeypatch, tmp_path):
    s = plan_session(monkeypatch, tmp_path, [
        {'plan': [{'action': 'read_text'}]},
        {'done': True, 'message': 'Document contents', 'outcome': 'observed'},
    ])
    s.window_text = 'Document contents'
    async def unexpected_wait(*args):
        raise AssertionError('read_text already returned fresh state')
    s.model.observe_after = unexpected_wait
    asyncio.run(run(s, 'read the document'))
    assert len(s.model.calls) == 2
    assert 'Readable window text:\nDocument contents' in turns(tmp_path)[1][1]
    assert s.model.acted_steps == 0


def test_every_text_read_in_one_plan_reaches_the_planner(monkeypatch, tmp_path):
    s = plan_session(monkeypatch, tmp_path, [
        {'plan': [{'action': 'read_text'}, {'action': 'click', 'target': 'e1'}, {'action': 'read_text'}]},
        {'done': True, 'message': 'Both say hello', 'outcome': 'observed'},
    ])
    shown, send = iter(['Ravi: hello', 'Mum: hello']), s.send
    def answer(msg):
        if msg['type'] == 'computer.plan' and msg['steps'][0]['action'] == 'read_text':
            s.window_text = next(shown)
        send(msg)
    s.send = answer
    asyncio.run(run(s, 'what do they say'))
    turn = turns(tmp_path)[1][1]
    assert 'Readable window text:\nMum: hello' in turn and turn.count('Mum: hello') == 1
    assert 'Text you read before that' in turn and turn.count('Ravi: hello') == 1


OPEN_FIRST = {'plan': [{'action': 'click', 'target': 'e1'}]}
VERIFY = {'done': True, 'message': 'Verified result', 'outcome': 'changed'}


@pytest.mark.parametrize('step, shown, calls', [
    # The check reads back text or finds an element that the step brought.
    ({'action': 'type', 'text': 'result', 'check': {'value_of': {'role': 'AXTextArea'}, 'contains': 'result'}}, None, 2),
    ({'action': 'key', 'keys': ['return'], 'check': {'appears': {'role': 'AXImage', 'name': 'total.txt'}}}, None, 2),
    ({'action': 'key', 'keys': ['return'], 'check': {'all': [{'frontmost_app': 'Mail'}, {'appears': {'name': 'Sent'}}]}}, None, 2),
    # A drawing is put on a screen that was already seen.
    ({'action': 'annotate', 'shapes': [{'kind': 'ring', 'target': 'e1'}]}, None, 2),
    # x_invoices: the save dialog closed and the title was right, but the file was in another folder.
    ({'action': 'click', 'target': 'e2', 'check': {'disappears': {'role': 'AXButton', 'name': 'Save'}}}, None, 3),
    ({'action': 'click', 'target': 'e2', 'check': {'window_title_contains': 'total'}}, None, 3),
    ({'action': 'open_app', 'app': 'Mail', 'check': {'frontmost_app': 'Mail'}}, None, 3),
    ({'action': 'key', 'keys': ['return'], 'check': {'any': [{'frontmost_app': 'Mail'}, {'appears': {'name': 'Sent'}}]}}, None, 3),
    # True before the step, so it says nothing about the step.
    ({'action': 'key', 'keys': ['return'], 'check': {'value_of': {'role': 'AXTextField'}, 'contains': 'kiwi'}},
     {'role': 'AXTextField', 'name': 'Search', 'value': 'kiwi'}, 3),
    ({'action': 'key', 'keys': ['return'], 'check': {'appears': {'name': 'total.txt'}}},
     {'role': 'AXTextField', 'name': 'total.txt'}, 3),
    ({'action': 'key', 'keys': ['return'], 'check': {'contains': 'kiwi'}},
     {'role': 'AXTextField', 'name': 'Search', 'value': 'kiwi', 'focused': True}, 3),
    # x_shopping: the typed text shows up before it is committed.
    ({'action': 'type', 'text': 'Green apples', 'check': {'appears': {'role': 'AXTextField', 'name': 'Green apples'}}}, None, 3),
])
def test_later_finish_needs_a_check_that_shows_the_result(monkeypatch, tmp_path, step, shown, calls):
    s = plan_session(monkeypatch, tmp_path, [OPEN_FIRST, {'plan': [step], 'finish': 'Complete'}, VERIFY], shows=True)
    if shown:
        s.ax['e9'] = {'id': 'e9', 'enabled': True, **shown}
    asyncio.run(run(s, 'complete the task'))
    assert len(s.model.calls) == calls
    assert sent(s, 'agent.message')[-1]['text'] == ('Complete' if calls == 2 else 'Verified result')
    assert not s.model.cache


def test_later_finish_is_not_used_for_a_timed_group(monkeypatch, tmp_path):
    group = [{'action': 'key', 'keys': ['return'], 'at_ms': 0},
             {'action': 'key', 'keys': ['return'], 'at_ms': 100, 'check': {'appears': {'name': 'total.txt'}}}]
    s = plan_session(monkeypatch, tmp_path, [OPEN_FIRST, {'plan': group, 'finish': 'Complete'}, VERIFY])
    asyncio.run(run(s, 'complete the task'))
    assert [len(p['steps']) for p in sent(s, 'computer.plan')] == [1, 2]
    assert len(s.model.calls) == 3
    assert sent(s, 'agent.message')[-1]['text'] == 'Verified result'


def test_later_finish_is_not_used_when_its_check_fails(monkeypatch, tmp_path):
    s = plan_session(monkeypatch, tmp_path, [
        OPEN_FIRST,
        {'plan': [{'action': 'key', 'keys': ['return'], 'check': {'appears': {'name': 'total.txt'}}}], 'finish': 'Complete'},
        VERIFY,
    ], fail=('c2',))
    asyncio.run(run(s, 'complete the task'))
    assert len(s.model.calls) == 3
    assert sent(s, 'agent.message')[-1]['text'] == 'Verified result'


def test_own_text_in_focused_field_is_told_before_the_answer(monkeypatch, tmp_path):
    s = plan_session(monkeypatch, tmp_path, [
        {'plan': [{'action': 'type', 'text': 'new entry', 'check': {'contains': 'new entry'}}], 'finish': 'Added entry'},
        {'done': True, 'message': 'The entry is typed, not added yet', 'outcome': 'changed'},
    ])
    s.ax['e1'].update(name='Title', value='new entry', focused=True)
    asyncio.run(run(s, 'add an entry'))
    assert len(s.model.calls) == 2
    assert 'uncommitted' in turns(tmp_path)[1][1]
    assert [m['text'] for m in sent(s, 'agent.message')] == ['The entry is typed, not added yet']
    assert not s.model.cache
    assert [step['action'] for plan in sent(s, 'computer.plan') for step in plan['steps']] == ['type']


def test_document_typing_keeps_checked_fast_path(monkeypatch, tmp_path):
    s = plan_session(monkeypatch, tmp_path, [
        {'plan': [{'action': 'type', 'text': 'document text', 'check': {'contains': 'document text'}}], 'finish': 'Typed document text'},
    ])
    s.ax['e4'].update(name='document text', focused=True)
    asyncio.run(run(s, 'write document text'))
    assert len(s.model.calls) == 1
    assert sent(s, 'agent.message')[-1]['text'] == 'Typed document text'


def test_explicit_commit_can_finish_while_field_keeps_focus(monkeypatch, tmp_path):
    s = plan_session(monkeypatch, tmp_path, [
        {'plan': [{'action': 'type', 'text': 'new entry'}]},
        {'plan': [{'action': 'key', 'keys': ['return'], 'check': {'contains': 'new entry'}}], 'finish': 'Added entry'},
        {'done': True, 'message': 'Added entry', 'outcome': 'changed'},
    ])
    s.ax['e1'].update(name='Title', value='new entry', focused=True)
    asyncio.run(run(s, 'add an entry'))
    assert sent(s, 'agent.message')[-1]['text'] == 'Added entry'
    assert len(s.model.calls) == 3


def test_other_focused_field_does_not_block_done(monkeypatch, tmp_path):
    s = plan_session(monkeypatch, tmp_path, [
        {'plan': [{'action': 'type', 'text': 'new entry', 'check': {'contains': 'new entry'}}], 'finish': 'Added entry'},
    ])
    s.ax['e1'].update(name='Title', value='old entry', focused=True)
    asyncio.run(run(s, 'add an entry'))
    assert sent(s, 'agent.message')[-1]['text'] == 'Added entry'
    assert len(s.model.calls) == 1


def test_return_in_another_field_keeps_the_first_edit_pending():
    s = make_session(MAIL)
    s.model.edited_fields = {}
    s.ax['e1'].update(value='new entry', focused=True)
    s.model.entered_text({'action': 'type', 'text': 'new entry'})
    s.ax['e1']['focused'] = False
    s.ax['e2']['focused'] = True
    s.model.entered_text({'action': 'key', 'keys': ['return']})
    s.ax['e1']['focused'] = True
    s.ax['e2']['focused'] = False
    assert s.model.pending_edit() == 'e1'
