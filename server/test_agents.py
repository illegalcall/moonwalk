"""The host of the plug-ins, with small plug-ins written here."""
import asyncio
import json
import time

import pytest
from aiohttp import web

import agents
import server
from test_queue import CLICK, LAMP, desk, drive, quiet, until  # noqa: F401

PLUGIN = """
import json, sys
for line in sys.stdin:
    m = json.loads(line)
    if m.get("method") == "tools/call":
        after = m["params"]["arguments"].get("after")
        if after: continue
        found = {"version": "1", "sessions": SESSIONS}
        r = {"content": [{"type": "text", "text": json.dumps(found)}]}
    else:
        r = {}
    if "id" in m: print(json.dumps({"jsonrpc": "2.0", "id": m["id"], "result": r}), flush=True)
"""


def plug_in(home, name, sessions, **about):
    folder = home / "plugins" / name
    folder.mkdir(parents=True)
    (folder / "plugin.json").write_text(json.dumps({"name": name, "command": ["python3", "it.py"], **about}))
    (folder / "it.py").write_text(PLUGIN.replace("SESSIONS", repr(sessions)))


def started(monkeypatch, tmp_path):
    (tmp_path / "own").mkdir()
    monkeypatch.setattr(agents, "FOLDER", str(tmp_path / "own"))
    monkeypatch.setattr(agents, "HOME", tmp_path)
    return agents.Agents()


def test_a_folder_adds_a_product_and_two_products_may_use_the_same_ids(monkeypatch, tmp_path):
    plug_in(tmp_path, "one", [{"id": "7", "title": "First", "state": "finished", "since": 5}, {"id": "8"}, "x", {"id": "9", "title": "?", "state": "new"}])
    plug_in(tmp_path, "two", [{"id": "7", "title": "Second", "state": "asks"}])
    plug_in(tmp_path, "gone", [{"id": "1", "title": "Never", "state": "asks"}], needs=str(tmp_path / "missing"))
    (tmp_path / "plugins" / "broken").mkdir()
    (tmp_path / "plugins" / "broken" / "plugin.json").write_text("{")

    async def go():
        a = started(monkeypatch, tmp_path)
        assert [p.name for p in a.plugins] == ["gone", "one", "two"]
        a.start()
        try:
            async with asyncio.timeout(10):
                while len(a.rows()) < 2:
                    await asyncio.sleep(0.02)
            assert [(r["id"], r["title"]) for r in a.waiting()] == [("two/7", "Second"), ("7", "First")]
            assert a.plugins[0].rpc is None
        finally:
            await a.close()
        assert all(p.rpc is None for p in a.plugins)
    asyncio.run(go())


def test_without_plug_ins_nothing_starts_and_nothing_is_waited_for(monkeypatch, tmp_path):
    async def go():
        monkeypatch.setattr(agents, "HOME", tmp_path)
        plug_in(tmp_path, "one", [])
        assert not agents.Agents().plugins, "only the app turns plug-ins on"
        monkeypatch.setattr(agents, "FOLDER", str(tmp_path / "own"))
        monkeypatch.setattr(agents, "HOME", tmp_path / "other")
        a, t = agents.Agents(), time.monotonic()
        a.start()
        await a.now()
        assert not a.waiting() and time.monotonic() - t < 0.1
        await a.close()
    asyncio.run(go())


def test_the_server_starts_and_ends_the_plug_ins(monkeypatch, tmp_path):
    plug_in(tmp_path, "one", [{"id": "7", "title": "First", "state": "asks"}])
    started(monkeypatch, tmp_path)

    async def go():
        app = server.make_app(object)
        runner = web.AppRunner(app)
        await runner.setup()
        await until(lambda: app[server.AGENTS].rows(), 10)
        process = app[server.AGENTS].plugins[0].rpc.proc
        await runner.cleanup()
        await asyncio.wait_for(process.wait(), 5)
    asyncio.run(go())


class Shop(agents.Agents):
    """Two made-up agents, without a plug-in."""

    def __init__(self):
        super().__init__()
        self.went, now = [], time.time()
        self.found = {r["id"]: r for r in (
            {"id": "a1", "title": "Garden page", "state": "asks", "text": "Which roses?", "since": now - 600},
            {"id": "a2", "title": "Shop page", "state": "failed", "text": "It ran out of time", "since": now - 60},
            {"id": "a3", "title": "Search", "state": "working"})}

    def prompt(self):
        return agents.PROMPT.replace("NAMES", "Shop")

    def rows(self):
        return self.found

    async def read(self, id):
        return "I need to know which roses you like."

    async def open(self, id):
        self.went.append(id)


WHO, GO, WANTS = "Who needs me?", "Take me there.", "What does the garden agent want?"
CARD = {WHO: {"replies": [{"agents": "show"}]}, GO: {"replies": [{"agents": "next"}]}}


def spoken(s, *requests):
    s.agents = Shop()

    async def scenario():
        for r in requests:
            s.instruct(r)
            await quiet(s)
    drive(s, scenario)
    return [m for m in s.channel.sent if m["type"] == "agent.message"]


def test_the_planner_shows_the_card_opens_the_next_and_knows_what_was_seen(desk, monkeypatch):
    s = desk(CARD)
    heard, take = [], s.take_context
    monkeypatch.setattr(s, "take_context", lambda: heard.append(take()) or heard[-1])
    card, opening = spoken(s, WHO, GO)
    assert card["agents"]["title"] == "2 of 3 agents need you" and card["text"].startswith("2 of 3 agents need you\n- Garden page: Which roses?")
    assert opening["text"] == "Opening Garden page. It has waited longest. Next: Shop page." and "agents" not in opening
    assert s.agents.went == ["a1"] and not s.channel.ran
    assert "a1 \"Garden page\" asks for 10 min \"Which roses?\"" in "".join(heard[-1]) and not heard[0]


def test_the_planner_answers_from_what_an_agent_said_and_tells_what_it_did_not_do(desk):
    yes = "Tell the garden agent yes."
    s = desk({WANTS: {"replies": [{"agents": {"read": "a1"}}, {"done": True, "message": "It asks which roses you like."}]},
              yes: {"replies": [{"agents": {"open": "a1"}, "message": "Nothing was sent."}]}})
    assert [m["text"] for m in spoken(s, WANTS, yes)] == [
        "It asks which roses you like.", "Nothing was sent. Opening Garden page. It has waited longest. Next: Shop page."]
    assert s.agents.went == ["a1"]


@pytest.mark.parametrize("ask", [WHO, GO])
def test_beside_a_running_task_the_list_shows_at_once_and_opening_waits(desk, ask):
    s = desk({LAMP: {"replies": [{"plan": [{**CLICK, "check": {"appears": {"name": "x"}}}] * 6}, {"done": True, "message": "The lamp is blue."}]},
              **CARD}, {ask: "ask"})
    s.channel.slow, s.agents = 0.25, Shop()

    async def scenario():
        s.instruct(LAMP)
        await until(lambda: s.channel.ran)
        s.on_final(ask)
        await quiet(s)
    drive(s, scenario)
    texts = [m["text"].split("\n")[0][:12] for m in s.channel.sent if m["type"] == "agent.message"]
    assert texts == (["2 of 3 agent", "The lamp is "] if ask == WHO else ["The lamp is ", "Opening Gard"])


def test_a_mac_without_such_a_product_has_the_prompt_it_had(desk):
    s = desk({})
    assert not s.agents.plugins and "agents\":" not in s.model.system_prompt()
    s.agents = Shop()
    assert '{"agents":"show"}' in s.model.system_prompt()
