"""The Orchestrator plug-in against a small stand-in for Orchestrator's local service. Nothing here reaches the real one."""
import asyncio
import json
import os
import time
from contextlib import asynccontextmanager
from datetime import datetime, timezone

import agents
from aiohttp import web

PLUGINS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "plugins")


def ago(minutes):
    return datetime.fromtimestamp(time.time() - 60 * minutes, timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")


class FakeOrchestrator:
    def __init__(self):
        self.found, self.said, self.pending, self.streams, self.calls, self.runner = {}, {}, {}, [], [], None

    def add(self, id, name, status="idle", minutes=5, said="", asks=None, kind="worker", project="shop", **more):
        """A session. `asks`: what it waits for, as an approval when it starts with "$ "."""
        state = {"working": "active", "needs_input": "waiting_input", "exited": "exited"}.get(status, "idle")
        self.found[id] = {"id": id, "projectId": project, "kind": kind, "displayName": name, "isTerminated": False, "status": status,
                          "activity": {"state": state, "lastActivityAt": ago(minutes)}, "updatedAt": ago(minutes), "replyAt": ago(minutes),
                          "latestMessage": said[:160], "unread": False, "prs": [], **more}
        self.said[id] = said
        self.pending[id] = [{"id": f"{id}-r", "requestId": f"{id}-r", "activityKind": "approval" if asks.startswith("$ ") else "user_input",
                             "status": "pending", "summary": asks.removeprefix("$ "), "detail": {}, "createdAt": ago(minutes)}] if asks else []
        self.changed(id)

    def finished(self, id, name, minutes=5, said="It is done.", by_user=True, **more):
        self.add(id, name, minutes=minutes, said=said, unread=True, lastUserMessageAt=ago(minutes + 9) if not by_user else (at := ago(minutes + 3)),
                 lastInteractionAt=ago(minutes + 3) if not by_user else at, **more)

    def changed(self, id):
        for q in self.streams:
            q.put_nowait(f'event: session_updated\ndata: {json.dumps({"seq": 1, "sessionId": id})}\n\n')

    async def sessions(self, request):
        kind, parent = request.query.get("kind"), request.query.get("parentSessionId")
        return web.json_response({"sessions": [s for s in self.found.values() if (s["kind"] == "subagent") == (kind == "subagent")
                                               and (not parent or s.get("parentSessionId") == parent)]})

    async def conversation(self, request):
        id = request.match_info["id"]
        return web.json_response({"messages": [{"role": "user", "text": "Please look at it."}, {"role": "assistant", "text": self.said[id]}],
                                  "activities": self.pending[id]})

    async def events(self, request):
        r = web.StreamResponse(headers={"Content-Type": "text/event-stream"})
        await r.prepare(request)
        q = asyncio.Queue()
        self.streams.append(q)
        try:
            await r.write(b"event: cursor\ndata: {}\n\n")
            while (line := await q.get()) is not None:
                await r.write(line.encode())
        except (ConnectionError, asyncio.CancelledError):
            pass
        finally:
            self.streams.remove(q)
        return r

    async def start(self, port=0):
        @web.middleware
        async def noted(request, handler):
            self.calls.append((request.method, request.path))
            return await handler(request)
        app = web.Application(middlewares=[noted])
        app.add_routes([web.get("/api/v1/sessions", self.sessions), web.get("/api/v1/events", self.events),
                        web.get("/api/v1/sessions/{id}/conversation", self.conversation)])
        self.runner = web.AppRunner(app, shutdown_timeout=0.1)
        await self.runner.setup()
        site = web.TCPSite(self.runner, "127.0.0.1", port)
        await site.start()
        self.port = site._server.sockets[0].getsockname()[1]
        return f"http://127.0.0.1:{self.port}"

    async def close(self):
        for q in list(self.streams):
            q.put_nowait(None)
        await self.runner.cleanup()


def shop():
    """Made-up sessions: five need the user."""
    it = FakeOrchestrator()
    it.add("shop-1", "Search page", "working")
    it.add("shop-2", "Old prices", said="Nothing left to do.")
    it.add("shop-3", "Checkout form", "needs_input", minutes=12, asks="Should the form keep the address?", said="The form is ready.")
    it.add("shop-4", "shop: Invoice export", lastTurnError="The usage limit is reached", minutes=50)
    it.add("shop-5", "Photo upload", prs=[{"number": 41, "state": "open", "mergeability": "mergeable", "ci": "passing", "updatedAt": ago(90)}])
    it.finished("shop-6", "Newsletter", minutes=30)
    it.add("shop-7", "Login with email", "needs_input", minutes=40, asks="$ npm run migrate")
    it.finished("shop-8", "Helper of another agent", by_user=False)
    it.add("shop-9", "Left long ago", "exited", minutes=9000)
    return it


def fake_open(folder, monkeypatch):
    """Puts an `open` on the PATH that only writes down what it was asked for. Returns that file."""
    log = folder / "opened.txt"
    (folder / "open").write_text(f'#!/bin/sh\necho "$1" >> "{log}"\n')
    (folder / "open").chmod(0o755)
    monkeypatch.setenv("PATH", f"{folder}:{os.environ['PATH']}")
    return log


@asynccontextmanager
async def running(it, monkeypatch, tmp_path):
    """The host with the real plug-in process, which reads the stand-in."""
    monkeypatch.setenv("MOONWALK_ORCHESTRATOR", await it.start() if it else "http://127.0.0.1:9")
    monkeypatch.setattr(agents, "FOLDER", PLUGINS)
    monkeypatch.setattr(agents, "HOME", tmp_path)
    a = agents.Agents()
    for p in a.plugins:
        p.needs = None
    a.start()
    try:
        yield a
    finally:
        await a.close()
        if it:
            await it.close()


async def until(fits, seconds=10):
    async with asyncio.timeout(seconds):
        while not fits():
            await asyncio.sleep(0.02)


def test_the_most_urgent_kind_comes_first_and_in_it_the_longest_wait(monkeypatch, tmp_path):
    async def go():
        async with running(shop(), monkeypatch, tmp_path) as a:
            await until(a.rows)
            assert [r["id"] for r in a.waiting()] == ["shop-7", "shop-3", "shop-4", "shop-5", "shop-6"]
            assert {i: r["state"] for i, r in a.rows().items()} == {
                "shop-1": "working", "shop-2": "idle", "shop-3": "asks", "shop-4": "failed", "shop-5": "ready", "shop-6": "finished",
                "shop-7": "asks", "shop-8": "idle"}
            rows = a.rows()
            assert rows["shop-7"]["text"] == "May it run: npm run migrate" and abs(time.time() - rows["shop-7"]["since"] - 2400) < 5
            assert rows["shop-4"]["title"] == "Invoice export"
    asyncio.run(go())


def test_a_change_arrives_by_itself_and_is_there_at_once_when_asked_for(monkeypatch, tmp_path):
    async def go():
        it = shop()
        async with running(it, monkeypatch, tmp_path) as a:
            await until(a.rows)
            it.add("shop-1", "Search page", "needs_input", minutes=60, asks="Which language?")
            await a.now()
            assert a.waiting()[0]["id"] == "shop-1"
            it.add("shop-1", "Search page", "working")
            await until(lambda: a.rows()["shop-1"]["state"] == "working")
    asyncio.run(go())


def test_reading_and_opening_change_nothing_there(monkeypatch, tmp_path):
    log = fake_open(tmp_path, monkeypatch)

    async def go():
        it = shop()
        it.add("shop-3-a", "Below", "needs_input", kind="subagent", parentSessionId="shop-3", asks="Which colour?")
        it.pending["shop-3"] = []
        async with running(it, monkeypatch, tmp_path) as a:
            await until(a.rows)
            assert "shop-3-a" not in a.rows() and a.rows()["shop-3"]["text"] == "Which colour?"
            assert await a.read("shop-3") == "The form is ready.\nIt waits for an answer: Which colour?"
            await a.open("shop-3")
            assert log.read_text() == "ao://sessions/shop/shop-3\n"
            assert {m for m, _ in it.calls} == {"GET"}
    asyncio.run(go())


def test_a_closed_orchestrator_has_no_sessions_and_comes_back(monkeypatch, tmp_path):
    async def go():
        it = shop()
        async with running(it, monkeypatch, tmp_path) as a:
            await until(a.rows)
            await it.close()
            await until(lambda: not a.rows())
            await it.start(it.port)
            await until(a.rows)
    asyncio.run(go())


def test_the_list_then_one_after_the_other_is_opened(monkeypatch, tmp_path):
    log = fake_open(tmp_path, monkeypatch)

    async def go():
        it = shop()
        async with running(it, monkeypatch, tmp_path) as a:
            await until(a.rows)
            assert "agents at work in Orchestrator." in a.prompt() and not a.take_note()
            card = await a.act("show")
            assert card["agents"]["title"] == "5 of 8 agents need you" and card["agents"]["more"] == 0
            assert [r["name"] for r in card["agents"]["rows"]][:2] == ["Login with email", "Checkout form"]
            assert "- Checkout form: Should the form keep the address?" in card["text"]
            assert 'shop-3 "Checkout form" (shop) asks for 12 min' in a.take_note()[0] and not a.take_note()
            # The photo upload has waited longer, but an approval comes first.
            assert await a.act("next") == {"text": "Opening Login with email. Next: Checkout form."}
            assert "Next is shop-3" in a.take_note()[0]
            it.add("shop-5", "Photo upload", "working")
            it.add("shop-4", "Invoice export", "working")
            assert await a.act("next") == {"text": "Opening Checkout form. Next: Newsletter."}
            it.add("shop-3", "Checkout form", "working")
            assert await a.act("next") == {"text": "Opening Newsletter."}
            assert await a.act("next") == {"text": "Opening Login with email. It has waited longest. Next: Newsletter."}
            assert await a.act({"open": "shop-1"}) == {"text": "Opening Search page. Next: Newsletter."}
            assert log.read_text().split() == [f"ao://sessions/shop/shop-{n}" for n in (7, 3, 6, 7, 1)]
    asyncio.run(go())


def test_the_planner_gets_the_last_message_the_whole_list_or_what_is_wrong(monkeypatch, tmp_path):
    log = fake_open(tmp_path, monkeypatch)

    async def go():
        it = shop()
        async with running(it, monkeypatch, tmp_path) as a:
            await until(a.rows)
            assert "It waits for an answer: Should the form keep the address?" in await a.act({"read": "shop-3"})
            assert (every := await a.act("list")).startswith("all agents") and 'shop-1 "Search page" (shop) working' in every
            for wrong in ({"open": "shop-77"}, {"open": ["shop-1"]}, {"answer": "shop-3"}, {}, 7, None):
                assert (await a.act(wrong)).startswith("there is no such agent or request. all agents"), wrong
            for id in list(it.found):
                it.add(id, "Quiet", "working")
            assert await a.act("show") == await a.act("next") == {"text": "No agent needs you."}
            assert not log.exists()
        assert (await a.act("show"))["text"] == "No agents are at work in Orchestrator, or it is not open."
    asyncio.run(go())
