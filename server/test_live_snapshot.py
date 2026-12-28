"""Current page and ink snapshots without desktop capture or model providers."""
import asyncio
import base64
import json
import os
from pathlib import Path

import av
import numpy as np
import pytest
from aiohttp.test_utils import TestClient, TestServer

import claude_cli
import live
import server
from test_claude_cli import MAIL, make_session
from test_still import decoded


@pytest.fixture
def snapshots():
    if path := os.environ.get("MOONWALK_TEST_PAGE_SNAPSHOTS"):
        return json.loads(Path(path).read_text())
    page = np.full((500, 1000, 3), (16, 48, 96), np.uint8)
    ink = np.zeros_like(page)
    ink[95:105, 200:500] = (0, 255, 0)
    marked = page.copy()
    marked[95:105, 200:500] = (0, 255, 0)

    def jpeg(array):
        return base64.b64encode(claude_cli.jpeg(av.VideoFrame.from_ndarray(array, format="rgb24"))).decode()

    base = {"status": "ok", "generation": "one", "size": [1000, 500], "corner": [0, 0], "revision": 0, "ink_epoch": 0}
    first = {**base, "marks": "visible", "jpeg": jpeg(marked), "ink": jpeg(ink)}
    return {"first": first, "later": {**first, "revision": 1},
            "empty": {**base, "marks": "empty", "jpeg": jpeg(page)},
            "cleared": {**base, "marks": "cleared", "jpeg": jpeg(page)}}


def active(s, generation):
    s.on_message(json.dumps({"type": "live.state", "on": True, "ready": True, "generation": generation}))
    s.live_page = {"html": "<p>Synthetic page</p>"}


async def requested(s):
    while not (ids := [m["id"] for m in s.channel.sent if m["type"] == "live.snapshot"]):
        await asyncio.sleep(0)
    return ids[-1]


def test_offline_page_to_planner_first_later_and_clear(snapshots, monkeypatch):
    monkeypatch.setenv("MOONWALK_TOKEN", "synthetic-token")

    async def use():
        app = server.make_app(server.ScriptedModel)
        s = make_session(MAIL)
        active(s, snapshots["first"]["generation"])
        s.frontmost_app = s.ax_app = "Synthetic Other App"
        s.sends_stills = False
        app[server.SESSIONS].add(s)
        async with TestClient(TestServer(app)) as client:
            content = []

            async def start_call(blocks, *args):
                content.append(blocks)
                return asyncio.create_task(asyncio.sleep(0, result="{}"))

            monkeypatch.setattr(s.model, "start_call", start_call)
            monkeypatch.setattr(s.model, "take_copy", lambda: None)
            monkeypatch.setattr(s.model, "budget_left", lambda: True)
            s.model.short = False
            s.model.look_note = ""
            for key in ("first", "later", "cleared", "empty"):
                s.channel.sent.clear()
                s.live["ink_epoch"] = snapshots[key].get("ink_epoch", 0)
                s.model.heard = ["Where are my marks?"]
                call = asyncio.create_task(s.model.begin("none", False, "plan"))
                id = await requested(s)
                response = await client.post(f"/live-snapshot?id={id}", json=snapshots[key],
                                             headers={"X-Moonwalk-Token": "synthetic-token"})
                assert response.status == 200
                await (await call).task
                blocks = content[-1]
                text = "\n".join(b["text"] for b in blocks if b["type"] == "text")
                pictures = [b["source"]["data"] for b in blocks if b["type"] == "image"]
                assert "Synthetic Other App" in text and "only Moonwalk's page" in text
                assert f"Drawing layer: {snapshots[key]['marks']}" in text
                assert snapshots[key]["jpeg"] == pictures[-2 if snapshots[key]["marks"] == "visible" else -1]
                if snapshots[key]["marks"] == "visible":
                    assert pictures[-1] == snapshots[key]["ink"]
                    ink = decoded(pictures[-1])
                    assert np.count_nonzero(ink.max(axis=2).astype(int) - ink.min(axis=2) > 80) > 100
                    assert "distinguish marks" in text and "Acknowledge" in text
                else:
                    assert snapshots["first"].get("ink") not in pictures
                    assert "drawing layer has no marks" in text
                assert not s.live_snapshots
                assert (await client.post(f"/live-snapshot?id={id}", json=snapshots[key],
                                         headers={"X-Moonwalk-Token": "synthetic-token"})).status == 404
        app[server.SESSIONS].clear()
    asyncio.run(use())


@pytest.mark.parametrize("change", ["replace", "close", "generation"])
def test_pending_snapshot_does_not_survive_page_lifecycle(snapshots, change):
    async def use():
        s = make_session(MAIL)
        active(s, snapshots["first"]["generation"])
        task = asyncio.create_task(s.page_snapshot())
        id = await requested(s)
        result = snapshots["first"]
        if change == "close":
            s.on_message(json.dumps({"type": "live.state", "on": False}))
        elif change == "replace":
            active(s, "replacement")
        else:
            result = {**result, "generation": "old"}
        s.live_snapshots[id].set_result(result)
        assert (await task)["status"] in ("closed", "changed")
        assert not s.live_snapshots
    asyncio.run(use())


def test_missing_old_client_and_cancelled_snapshots_are_not_cached(snapshots, monkeypatch):
    async def use():
        s = make_session(MAIL)
        active(s, None)
        assert (await s.page_snapshot())["status"] == "unavailable"
        assert not [m for m in s.channel.sent if m["type"] == "live.snapshot"]
        active(s, "one")
        task = asyncio.create_task(s.page_snapshot())
        await requested(s)
        task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await task
        assert not s.live_snapshots
        s.live["on"] = False
        assert (await s.page_snapshot())["status"] == "closed"
    asyncio.run(use())


@pytest.mark.parametrize("status", ["unavailable", "changed", "closed"])
def test_missing_snapshot_has_an_explicit_limit(status):
    blocks = live.snapshot_content({"status": status}, {"on": status != "closed"})
    assert len(blocks) == 1 and "No current page pixels" in blocks[0]["text"]
    assert "earlier images" in blocks[0]["text"]


def test_snapshot_endpoint_checks_token_id_and_payload(snapshots, monkeypatch):
    monkeypatch.setenv("MOONWALK_TOKEN", "synthetic-token")

    async def use():
        app = server.make_app(server.ScriptedModel)
        s = make_session(MAIL)
        active(s, snapshots["first"]["generation"])
        app[server.SESSIONS].add(s)
        async with TestClient(TestServer(app)) as client:
            task = asyncio.create_task(s.page_snapshot())
            id = await requested(s)
            path = f"/live-snapshot?id={id}"
            assert (await client.post(path, json=snapshots["first"])).status == 403
            headers = {"X-Moonwalk-Token": "synthetic-token"}
            assert (await client.post("/live-snapshot?id=unasked", json=snapshots["first"], headers=headers)).status == 404
            for bad in ({}, [], {**snapshots["first"], "jpeg": "not an image"},
                        {**snapshots["first"], "size": [float("nan"), 500]}, {**snapshots["first"], "marks": "visible", "ink": None}):
                assert (await client.post(path, json=bad, headers=headers)).status == 400
            assert not task.done()
            assert (await client.post(path, json=snapshots["first"], headers=headers)).status == 200
            assert (await task)["marks"] == snapshots["first"]["marks"]
        app[server.SESSIONS].clear()
    asyncio.run(use())


def test_planner_clear_keeps_the_running_page(monkeypatch, tmp_path):
    from test_live import ON, PAGE
    from test_judge import listening

    s, _ = listening(monkeypatch, tmp_path, [], {})
    s.live, s.live_page = ON, PAGE
    action = claude_cli.parse_action({"action": "page", "clear": True})
    assert live.fill(action, PAGE, claude_cli.View(), {}, {}) == action
    asyncio.run(s.run_plan([action]))
    assert s.live_page == PAGE and s.live == ON
    step = next(m for m in s.channel.sent if m["type"] == "computer.plan")["steps"][0]
    assert step["clear"] is True


def test_snapshot_timeout_does_not_reuse_previous_pixels(snapshots, monkeypatch):
    monkeypatch.setattr(live, "SNAPSHOT_TIMEOUT", 0.01)

    async def use():
        s = make_session(MAIL)
        active(s, snapshots["first"]["generation"])
        assert await s.page_snapshot() == {"status": "unavailable"}
        assert not s.live_snapshots
        content = s.model.turn("Where did I mark?", "none")
        assert "No current page pixels" in content[-1]["text"]
        assert snapshots["first"]["jpeg"] not in [b["source"]["data"] for b in content if b["type"] == "image"]
    asyncio.run(use())


def test_clear_invalidates_a_snapshot_already_in_flight(snapshots):
    async def use():
        s = make_session(MAIL)
        active(s, snapshots["first"]["generation"])
        task = asyncio.create_task(s.page_snapshot())
        id = await requested(s)
        s.live["ink_epoch"] = snapshots["first"].get("ink_epoch", 0) + 1
        s.live_snapshots[id].set_result(snapshots["first"])
        assert await task == {"status": "changed"}
    asyncio.run(use())


def test_closed_page_is_explicit_on_later_questions():
    s = make_session(MAIL)
    active(s, "one")
    s.on_message(json.dumps({"type": "live.state", "on": False}))
    content = s.model.turn("Where are my marks?", "none")
    assert "snapshot: closed" in content[-1]["text"]
    assert "No current page pixels" in content[-1]["text"]


def test_live_questions_bypass_text_only_judge_answers(monkeypatch, tmp_path, snapshots):
    from test_judge import listening
    from test_multitask import FAKE_PACED_CLI, read_turns
    import sys

    monkeypatch.setattr(server.judge, "ENABLED", True)
    monkeypatch.setattr(server.judge, "playing", lambda: [])
    questions = ["Where did I mark?", "Can you see my drawing now?"]
    s, log = listening(monkeypatch, tmp_path, ['{"done":true,"message":"current page seen"}'] * 2,
                       {q: ("keep", "unseen stale answer") for q in questions})
    active(s, snapshots["first"]["generation"])
    s.sends_stills = False
    s.model.frames = 1
    script = FAKE_PACED_CLI.replace('"text": text_in}',
        '"text": "\\n".join(c.get("text", "") for c in msg["message"]["content"]), '
        '"images": [c["source"]["data"] for c in msg["message"]["content"] if c["type"] == "image"]}')
    monkeypatch.setattr(claude_cli, "CLAUDE", [sys.executable, "-c", script])

    async def use():
        app = server.make_app(server.ScriptedModel)
        app[server.SESSIONS].add(s)
        async with TestClient(TestServer(app)) as client:
            try:
                for q in questions:
                    s.channel.sent.clear()
                    s.on_final(q)
                    id = await asyncio.wait_for(requested(s), 5)
                    assert (await client.post(f"/live-snapshot?id={id}", json=snapshots["first"])).status == 200
                    while s.is_busy() or s.judged:
                        await asyncio.sleep(0.01)
                    messages = [m["text"] for m in s.channel.sent if m["type"] == "agent.message"]
                    assert messages == ["current page seen"]
                    assert not [m for m in s.channel.sent if m["type"] == "live.stop"]
            finally:
                await s.model.close()
                app[server.SESSIONS].clear()
    asyncio.run(asyncio.wait_for(use(), 15))
    turns = read_turns(log)
    assert len(turns) == 2
    assert all("Current live page with its drawing layer" in t["text"] for t in turns)
    assert all(snapshots["first"]["jpeg"] in t["images"] for t in turns)
