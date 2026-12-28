import asyncio
import json
import time

import av
import numpy as np

import directed
import local_voice
from server import Frame
from observation import Observation
from test_claude_cli import MAIL, make_session
from test_directed import talk


def test_fastpath_no_effect_never_claims_done_or_repeats(monkeypatch):
    monkeypatch.setattr(local_voice, 'LOCAL_CHANGE_TIMEOUT_S', 0.06)
    s = make_session(MAIL)
    s.channel.no_effect = True
    async def scenario():
        start = time.monotonic()
        s.on_final('Open a new tab.')
        await s.model.local_task
        return time.monotonic() - start
    elapsed = asyncio.run(scenario())
    commands = [m for m in s.channel.sent if m['type'] == 'computer.commands']
    replies = [m['text'] for m in s.channel.sent if m['type'] == 'agent.message']
    assert len(commands) == 1
    assert 'could not confirm' in replies[-1] and not replies[-1].startswith('Done:')
    assert elapsed >= 0.05


def test_directed_activity_without_content_change_is_not_success(monkeypatch):
    monkeypatch.setattr(directed, 'CHANGE_TIMEOUT_S', 0.02)
    s, commands, said = talk('press enter', answer=lambda c: {'activity_only': True})
    assert len(commands) == 1
    assert 'could not confirm' in said[-1]


def frame(value, seq):
    image = np.zeros((80, 128), np.uint8)
    image[16:64, 16:80] = value
    return Frame(av.VideoFrame.from_ndarray(image, format='gray'), time.monotonic(), seq)


def test_activity_counters_and_identical_frames_do_not_count():
    s = make_session(MAIL)
    watch = Observation(s)
    s.on_message(json.dumps({'type': 'ax.activity'}))
    s.on_message(json.dumps(MAIL))
    s.frame = Frame(s.frame.image, time.monotonic(), 2)
    assert not watch.changed(s)
    s.ax['e1']['name'] = 'Updated content'
    assert watch.changed(s)


def test_preexisting_video_motion_is_ignored_but_new_stable_area_change_counts():
    s = make_session(MAIL)
    s.recent.clear()
    s.recent.extend([frame(60, 1), frame(120, 2)])
    s.frame = s.recent[-1]
    watch = Observation(s)
    s.frame = frame(180, 3)
    assert not watch.changed(s)
    image = s.frame.image.to_ndarray(format='gray')
    image[8:32, 96:120] = 255
    s.frame = Frame(av.VideoFrame.from_ndarray(image, format='gray'), time.monotonic(), 4)
    assert watch.changed(s)


def test_screen_change_outside_active_window_is_ignored():
    s = make_session(MAIL)
    s.screen = {'width': 128, 'height': 80}
    s.window_frame = [0, 0, 80, 80]
    s.recent.clear()
    s.recent.extend([frame(0, 1), frame(0, 2)])
    s.frame = s.recent[-1]
    watch = Observation(s)
    image = np.zeros((80, 128), np.uint8)
    image[:, 96:] = 255
    s.frame = Frame(av.VideoFrame.from_ndarray(image, format='gray'), time.monotonic(), 3)
    assert not watch.changed(s)


def test_fastpath_waits_for_ax_change_without_delaying_or_repeating_action(monkeypatch):
    monkeypatch.setattr(local_voice, 'LOCAL_CHANGE_TIMEOUT_S', 0.2)
    s = make_session(MAIL)
    s.channel.no_effect = True
    dispatch = []
    send = s.channel.send
    def record(raw):
        if json.loads(raw)['type'] == 'computer.commands':
            dispatch.append(time.monotonic())
        send(raw)
    s.channel.send = record
    async def scenario():
        start = time.monotonic()
        s.on_final('Open a new tab.')
        await asyncio.sleep(0.02)
        assert any(m['type'] == 'computer.commands' for m in s.channel.sent)
        assert not any(m['type'] == 'agent.message' for m in s.channel.sent)
        s.ax['e1']['name'] = 'New tab content'
        await s.model.local_task
        reply_ms = (time.monotonic() - start) * 1000
        dispatch_ms = (dispatch[0] - start) * 1000
        assert dispatch_ms < 20
        assert reply_ms < 200
        print(f'local dispatch {dispatch_ms:.2f} ms; reply {reply_ms:.2f} ms after AX change at +20 ms')
    asyncio.run(scenario())
    assert [m for m in s.channel.sent if m['type'] == 'agent.message'][-1]['text'].startswith('Done:')


def test_directed_copy_and_save_without_observable_change_are_neutral(monkeypatch):
    monkeypatch.setattr(directed, 'CHANGE_TIMEOUT_S', 0.01)
    for text in ['copy', 'save']:
        s, commands, said = talk(text, answer=lambda c: {'quiet': True})
        assert len(commands) == 1 and not s.model.asked
        assert said == [f'Pressed the {text} shortcut, but I could not confirm the result.']


def test_fastpath_uses_video_when_ax_does_not_change(monkeypatch):
    monkeypatch.setattr(local_voice, 'LOCAL_CHANGE_TIMEOUT_S', 0.2)
    s = make_session(MAIL)
    s.channel.no_effect = True
    s.recent.clear()
    s.recent.extend([frame(0, 1), frame(0, 2)])
    s.frame = s.recent[-1]
    version = s.ax_version

    async def scenario():
        s.on_final('Open a new tab.')
        await asyncio.sleep(0.02)
        s.frame = frame(180, 3)
        await s.model.local_task

    asyncio.run(scenario())
    assert s.ax_version == version
    assert len([m for m in s.channel.sent if m['type'] == 'computer.commands']) == 1
    assert [m for m in s.channel.sent if m['type'] == 'agent.message'][-1]['text'].startswith('Done:')
