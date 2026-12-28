import asyncio
import json
import time

import pytest
import execution
from test_claude_cli import MAIL, make_session


@pytest.mark.parametrize("plan", [False, True])
def test_input_wait_suspends_result_timeout(monkeypatch, plan):
    asyncio.run(input_wait_scenario(monkeypatch, plan))


async def input_wait_scenario(monkeypatch, plan):
    monkeypatch.setattr(execution, "RESULT_TIMEOUT_S", 0.04)
    s = make_session(MAIL)
    messages = []
    s.send = messages.append
    if plan:
        task = asyncio.create_task(s._run_plan([{"action": "click", "target": "e1", "timeout_ms": 0}]))
    else:
        task = asyncio.create_task(s._send_command({"id": "c1", "action": "click", "target": "e1"}, None, True))
    await asyncio.sleep(0)
    s.on_message(json.dumps({"type": "computer.input.waiting", "id": "c1", "waiting": True}))
    await asyncio.sleep(0.12)
    assert not task.done()
    assert any(m.get("detail") == "Waiting for you" for m in messages)
    s.on_message(json.dumps({"type": "computer.input.waiting", "id": "c1", "waiting": False}))
    if plan:
        s.on_message(json.dumps({"type": "plan.step_result", "plan_id": "p1", "id": "c1", "ok": True}))
        s.on_message(json.dumps({"type": "plan.completed", "plan_id": "p1"}))
        assert (await task)[3]["type"] == "plan.completed"
    else:
        s.on_message(json.dumps({"type": "computer.command.results", "id": "c1", "ok": True}))
        assert (await task)["ok"]


def test_unrelated_wait_does_not_suspend_timeout(monkeypatch):
    asyncio.run(unrelated_wait_scenario(monkeypatch))


async def unrelated_wait_scenario(monkeypatch):
    monkeypatch.setattr(execution, "RESULT_TIMEOUT_S", 0.02)
    s = make_session(MAIL)
    s.send = lambda msg: None
    task = asyncio.create_task(s._send_command({"id": "c1", "action": "click", "target": "e1"}, None, True))
    await asyncio.sleep(0)
    s.on_message(json.dumps({"type": "computer.input.waiting", "id": "c2", "waiting": True}))
    assert (await task)["error"] == "timeout"


def test_input_wait_preserves_remaining_timeout():
    async def scenario():
        s = make_session(MAIL)
        future = asyncio.get_running_loop().create_future()
        task = asyncio.create_task(s.input_result(future, {"c1"}, 1))
        await asyncio.sleep(0.4)
        s.input_waiting.add("c1")
        s.input_changed.set()
        s.input_changed = asyncio.Event()
        await asyncio.sleep(1.1)
        assert not task.done()
        s.input_waiting.clear()
        s.input_changed.set()
        s.input_changed = asyncio.Event()
        resumed = time.monotonic()
        await asyncio.sleep(0.2)
        assert not task.done()
        await asyncio.wait({task}, timeout=5)
        assert time.monotonic() - resumed < 0.95  # 0.6 s were left of 1 s
        with pytest.raises(TimeoutError):
            await task
        assert future.cancelled()
    asyncio.run(scenario())


def test_cancel_during_input_wait_releases_wait_state():
    async def scenario():
        s = make_session(MAIL)
        s.input_waiting.add("c1")
        future = asyncio.get_running_loop().create_future()
        task = asyncio.create_task(s.input_result(future, {"c1"}, 0.01))
        await asyncio.sleep(0.03)
        assert not task.done()
        task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await task
        assert not s.input_waiting and future.cancelled()
    asyncio.run(scenario())
