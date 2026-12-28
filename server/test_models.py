"""The lists of models and a change of model or agent in a running conversation, against fake CLIs that answer the way
Claude Code 2.1.356 and Codex 0.167 do."""
import asyncio
import json
import sys

import pytest
from aiohttp.test_utils import TestClient, TestServer

import claude_cli
import codex_cli
import models
import pictures
import providers
import server
import test_codex_cli
from test_conversation import CLICK, DONE, log, replies, session, settled, setup  # noqa: F401 (setup is a fixture)

FAKE = r'''
import json, os, sys, time
full = {"default": "claude-opus-5-6", "opus": "claude-opus-5-6", "sonnet": "claude-sonnet-5-6", "haiku": "claude-haiku-5-5",
        "locked": "claude-locked-1"}
if "--version" in sys.argv: print(os.environ.get("FAKE_VERSION", "1")); sys.exit()
if "auth" in sys.argv: print(json.dumps({"loggedIn": True, "email": os.environ.get("FAKE_EMAIL", "a@b")})); sys.exit()
log = open(os.environ["FAKE_LOG"], "a")
def note(m): log.write(json.dumps({**m, "pid": os.getpid()}) + "\n"); log.flush()
note({"argv": sys.argv[1:]})
if os.environ.get("FAKE_BROKEN"): sys.exit(1)
model = sys.argv[sys.argv.index("--model") + 1] if "--model" in sys.argv else "default"
def out(m): print(json.dumps(m), flush=True)
def take():
    path = os.environ["FAKE_COUNTER"]
    i = int(open(path).read() or 0) if os.path.exists(path) else 0
    open(path, "w").write(str(i + 1))
    r = json.loads(os.environ["FAKE_REPLIES"])
    return r[i] if i < len(r) else '{"done":true,"outcome":"observed","message":"out of replies"}'
def entry(value, name, **more):
    return {"value": value, "resolvedModel": full.get(value, value), "displayName": name, "description": "About " + name, **more}
read = 0
def control(m):
    global model
    r, ok = m["request"], {"subtype": "success", "request_id": m["request_id"]}
    if r["subtype"] == "initialize":
        ok["response"] = {"models": [entry("default", "Default (recommended)"), entry("opus", "Opus 5.6"), entry("sonnet", "Sonnet 5.6"),
                                     entry("haiku", "Haiku 5.5"), entry("claude-opus-4-6", "Opus 4.6", overflow=True),
                                     entry("claude-opus-5-6", "Opus 5.6")] + json.loads(os.environ.get("FAKE_NEW", "[]"))}
    elif r["subtype"] == "set_model":
        if r["model"] in full or r["model"].startswith("claude-opus"):
            model = r["model"]
            ok["response"] = {"model": full.get(model, model)}
        else:
            ok = {"subtype": "error", "request_id": m["request_id"], "error": f"Model '{r['model']}' not found"}
    out({"type": "control_response", "response": ok})
for line in sys.stdin:
    m = json.loads(line)
    note(m)
    if m["type"] == "control_request":
        control(m)
        continue
    name = full.get(model, model)
    out({"type": "system", "subtype": "init", "model": name})
    content = m["message"]["content"]
    text = "".join(c.get("text", "") for c in content)
    read += 10 + (1637 if name == "claude-opus-4-6" else 4800) * sum(c["type"] == "image" for c in content)
    if name == "claude-locked-1":
        out({"type": "result", "is_error": True, "api_error_status": 404, "result": "There's an issue with the selected model."})
        continue
    reply = '{"noop":true}' if '{"noop":true}' in text or "Reply OK" in text else take()
    out({"type": "stream_event", "event": {"type": "content_block_delta", "delta": {"type": "text_delta", "text": reply[:4]}}})
    if reply.startswith("SLOW:"):  # the model is changed while this reply is written
        reply = reply[5:]
        n = json.loads(sys.stdin.readline()); note(n); control(n)
    out({"type": "stream_event", "event": {"type": "content_block_delta", "delta": {"type": "text_delta", "text": reply[4:]}}})
    out({"type": "result", "is_error": False, "result": reply, "usage": {"input_tokens": read, "output_tokens": 1},
         "modelUsage": {name: {"contextWindow": 200000 if name == "claude-opus-4-6" else 1000000}}})
'''


@pytest.fixture(autouse=True)
def fake(setup, monkeypatch, tmp_path):  # noqa: F811
    monkeypatch.setattr(claude_cli, "CLAUDE", [sys.executable, "-c", FAKE])
    monkeypatch.setattr(providers.LISTS, "problems", {})
    monkeypatch.setattr(providers.LISTS, "changed", lambda name: None)

    async def ready(name):
        return True, ""
    monkeypatch.setattr(providers, "signed_in", ready)
    replies(monkeypatch)


def test_claudes_list_comes_from_claude_code(monkeypatch, tmp_path):
    async def ids():
        listed, problem = await providers.LISTS.get("claude-cli", "sonnet")
        await providers.LISTS.reading["claude-cli"]
        return [m["id"] for m in listed], problem

    async def scenario():
        listed, problem = await providers.LISTS.get("claude-cli", "sonnet")
        # The full id of a model that is already in the list is left out.
        assert [(m["id"], m["name"], m.get("more", False)) for m in listed] == [
            ("default", "Default (Opus 5.6)", False), ("opus", "Opus 5.6", False), ("sonnet", "Sonnet 5.6", False),
            ("haiku", "Haiku 5.5", False), ("claude-opus-4-6", "Opus 4.6", True)]
        assert listed[0]["description"] == "About Opus 5.6" and not problem
        await ids()
        assert len(log(tmp_path)[0]) == 1  # kept while the version and the login stay
        monkeypatch.setenv("FAKE_NEW", json.dumps([{"value": "saga", "resolvedModel": "claude-saga-1", "displayName": "Saga 1", "description": ""}]))
        heard = []
        monkeypatch.setattr(providers.LISTS, "changed", heard.append)
        monkeypatch.setenv("FAKE_VERSION", "2")
        assert "saga" not in (await ids())[0]  # the old list came at once
        assert "saga" in (await ids())[0] and heard == ["claude-cli"]
        monkeypatch.setenv("FAKE_VERSION", "3")
        monkeypatch.setenv("FAKE_BROKEN", "1")
        await ids()
        listed, problem = await ids()
        assert "saga" in listed and problem
        assert "a@b" not in (tmp_path / "conf" / "models.json").read_text()
    asyncio.run(scenario())


def test_without_a_list_the_short_names_are_offered(monkeypatch):
    monkeypatch.setenv("FAKE_BROKEN", "1")
    listed, problem = asyncio.run(providers.LISTS.get("claude-cli", "sonnet"))
    assert [(m["id"], m["name"]) for m in listed] == [("sonnet", "Sonnet"), ("opus", "Opus"), ("haiku", "Haiku"), ("fable", "Fable")] and problem


def test_a_model_that_shrinks_pictures_gets_smaller_ones(tmp_path):
    async def scenario():
        for model, small in (("opus", False), ("claude-opus-4-6", True), ("claude-opus-4-6", True)):
            await providers.fit_pictures("claude-cli", model)
            assert pictures.small_pictures is small
        assert pictures.fit(3024, 1964, 2576)[0] <= 1568
        w, h = pictures.fit(3024, 1964, 2576)
        assert -(-w // 28) * -(-h // 28) <= 1568
        assert len(log(tmp_path)[0]) == 3  # the list, and each model measured once
        await providers.fit_pictures("codex-cli", "x")
        assert pictures.fit(3024, 1964, 2576)[0] > 2000
    asyncio.run(scenario())


def app_with(monkeypatch, name):
    monkeypatch.setenv("MOONWALK_MODEL", name)
    return server.make_app()


async def select(c, status=200, **body):
    r = await c.post("/providers/select", json=body)
    assert r.status == status, await r.text()
    return await r.json()


def join(app, s):
    s.make, s.on_refused = app[server.MODEL]["make"], app[server.REFUSED]
    app[server.SESSIONS].add(s)


async def say(s, text):
    s.instruct(text)
    await asyncio.wait_for(s.model_task, 10)


async def nothing(*args):
    pass


def test_a_change_of_model_keeps_the_conversation(monkeypatch, tmp_path):
    """The running task goes on with the new model from its next step, and a restart keeps the choice."""
    replies(monkeypatch, "SLOW:" + json.dumps({"plan": CLICK["plan"]}), DONE, DONE)
    monkeypatch.setattr(claude_cli.ClaudeCLI, "compact", nothing)  # it starts another process
    app = app_with(monkeypatch, "claude-cli")

    async def scenario():
        async with TestClient(TestServer(app)) as c:
            await c.get("/providers/claude-cli/models")  # the names come from the list
            s = session()
            join(app, s)
            s.model.start(prime=False)
            s.instruct("click To")
            while not s.model.owed:
                await asyncio.sleep(0.01)
            await asyncio.sleep(0.1)  # the reply is being written
            assert (await select(c, id="claude-cli", model="opus"))["model"] == "opus"
            await asyncio.wait_for(s.model_task, 10)
            await say(s, "and now?")
            d = await (await c.get("/providers")).json()
            assert (d["current"]["resolved"], d["current"]["name"]) == ("claude-opus-5-6", "Opus 5.6")
            assert (await (await c.get("/providers/claude-cli/models")).json())["current"] == "opus"
            app[server.SESSIONS].clear()
            await s.model.close()
            return s
    s = asyncio.run(scenario())
    procs = [p for p in log(tmp_path)[0] if "--model" in p["argv"] and "Reply OK." not in p["argv"]]
    assert len(procs) == 1 and "set_model" in log(tmp_path)[2]  # one process, one conversation
    assert not any(claude_cli.HANDOVER in t for _, t in log(tmp_path)[1])
    assert [m["text"] for m in s.channel.sent if m["type"] == "agent.message"] == ["ok", "ok"]
    used = [r[0] for r in s.telemetry.db.execute("SELECT model FROM model_calls ORDER BY id")]
    assert used == ["claude-sonnet-5-6", "claude-opus-5-6", "claude-opus-5-6"]
    assert providers.default_model("claude-cli") == "opus"

    async def again():
        t = session()
        t.model = claude_cli.ClaudeCLI(t, providers.default_model("claude-cli"))
        t.model.start(prime=False)
        assert t.model.session_id == s.model.session_id and t.model.can_resume and not t.model.handover
        await t.model.close()
    asyncio.run(again())


def test_a_model_changed_while_the_shorter_copy_starts_is_used_in_it(monkeypatch, tmp_path):
    replies(monkeypatch, DONE, DONE)
    start = asyncio.create_subprocess_exec

    async def scenario():
        s = session()
        s.model.start(prime=False)
        await say(s, "click To")
        s.model.settle_in = nothing  # its turn would keep the copy waiting

        async def changed_meanwhile(*args, **kw):
            p = await start(*args, **kw)
            await s.model.change_model("opus")
            return p
        monkeypatch.setattr(asyncio, "create_subprocess_exec", changed_meanwhile)
        await settled(s)
        monkeypatch.setattr(asyncio, "create_subprocess_exec", start)
        assert s.model.log[0]["kind"] == "handover"  # the copy is in use
        await say(s, "and now?")
        await s.model.close()
        return s.model.resolved_model
    assert asyncio.run(scenario()) == "claude-opus-5-6"


def test_a_shorter_copy_taken_up_during_a_change_of_model_gets_the_new_one(monkeypatch, tmp_path):
    replies(monkeypatch, DONE, DONE)

    async def scenario():
        s = session()
        s.model.start(prime=False)
        await say(s, "click To")
        control, take_copy = s.model.control, s.model.take_copy
        s.model.take_copy = lambda: None
        await settled(s)

        async def taken_meanwhile(p, request):
            answer = await control(p, request)
            take_copy()
            return answer
        s.model.control = taken_meanwhile
        await s.model.change_model("opus")
        s.model.control = control
        assert s.model.log[0]["kind"] == "handover"  # the copy is in use
        await say(s, "and now?")
        await s.model.close()
        return s.model.resolved_model
    assert asyncio.run(scenario()) == "claude-opus-5-6"


def test_a_refused_model_keeps_the_old_one(monkeypatch, tmp_path):
    replies(monkeypatch, DONE, DONE, DONE)
    app = app_with(monkeypatch, "claude-cli")

    async def scenario():
        async with TestClient(TestServer(app)) as c:
            await providers.LISTS.get("claude-cli", "sonnet")
            s = session()
            join(app, s)
            s.model.start(prime=False)
            await say(s, "hello")
            assert (await select(c, 409, id="claude-cli", model="nope"))["message"] == \
                "Claude Code did not accept nope, so Sonnet 5.6 stays in use."
            said = [m for m in s.channel.sent if m["type"] == "provider.changed"]
            assert said == [{"type": "provider.changed", "id": "claude-cli", "model": "sonnet",
                             "problem": "Claude Code did not accept nope, so Sonnet 5.6 stays in use."}]
            s.channel.sent.remove(said[0])
            await say(s, "still there?")
            # This one is accepted by name, and refused by the first turn: the short one that follows a change.
            await select(c, id="claude-cli", model="locked")
            for _ in range(300):
                if said := [m for m in s.channel.sent if m["type"] == "provider.changed" and m.get("problem")]:
                    break
                await asyncio.sleep(0.01)
            assert said[0]["problem"] == "Claude Code did not accept locked, so Sonnet 5.6 stays in use."
            await say(s, "go on")
            d = (await (await c.get("/providers")).json())["current"]
            assert (d["model"], d["resolved"]) == ("sonnet", "claude-sonnet-5-6") and providers.default_model("claude-cli") == "sonnet"
            app[server.SESSIONS].clear()
            await s.model.close()
            return [m["text"] for m in s.channel.sent if m["type"] == "agent.message"]
    assert asyncio.run(scenario()) == ["ok", "ok", "ok"]


def test_the_conversation_is_shortened_before_a_smaller_context_is_full():
    m = session().model
    assert m.compact_at() == claude_cli.COMPACT_AT
    m.window = 200000
    assert m.compact_at() == 140000
    m.window = 1000000
    assert m.compact_at() == claude_cli.COMPACT_AT


CATALOG = [{"slug": "gpt-9-sol", "display_name": "GPT-9-Sol", "description": "Fast.", "service_tiers": [{"id": "priority"}, {"id": "ultrafast"}],
            "supported_reasoning_levels": [{"effort": "low"}, {"effort": "high"}]},
           {"slug": "gpt-9-luna", "display_name": "GPT-9-Luna", "description": "Small.", "service_tiers": [{"id": "priority"}],
            "supported_reasoning_levels": [{"effort": "medium"}]},
           {"slug": "gpt-old", "display_name": "Old", "visibility": "hide"}]


@pytest.fixture
def codex(monkeypatch, tmp_path):
    fake = test_codex_cli.FAKE_SERVER.replace('[{"slug": "gpt-6-luna", "tool_mode": "code_mode_only", "multi_agent_version": "v2"}]',
                                              f"json.loads({json.dumps(json.dumps(CATALOG))})")
    assert "gpt-9-sol" in fake
    monkeypatch.setattr(codex_cli, "CODEX", [sys.executable, "-c", fake])
    monkeypatch.setenv("CODEX_HOME", str(tmp_path))


def codex_requests(tmp_path, method):
    return [m["params"] for line in (tmp_path / "log.jsonl").read_text().splitlines() if (m := json.loads(line)).get("method") == method]


def test_codex_list_tier_and_change_in_the_same_thread(codex, monkeypatch, tmp_path):
    replies(monkeypatch, DONE, DONE)

    async def scenario():
        listed, _ = await providers.LISTS.get("codex-cli", None)
        assert [(m["id"], m["name"], m["description"]) for m in listed] == [
            ("gpt-9-sol", "GPT-9-Sol", "Fast."), ("gpt-9-luna", "GPT-9-Luna", "Small.")]
        assert providers.default_model("codex-cli") == "gpt-9-sol"  # ours is not listed any more
        s = session()
        s.model = codex_cli.CodexCLI(s, "gpt-9-sol")
        s.model.start(prime=False)
        await say(s, "one")
        await s.change_model("gpt-9-luna", None)
        await say(s, "two")
        await s.model.close()
        return s
    s = asyncio.run(scenario())
    turns = codex_requests(tmp_path, "turn/start")
    assert [(t["model"], t["serviceTier"], t["effort"]) for t in turns] == [("gpt-9-sol", "ultrafast", "low"), ("gpt-9-luna", "priority", "medium")]
    assert len(codex_requests(tmp_path, "thread/start")) == 1 and s.model.resolved_model == "gpt-9-luna"


def test_another_agent_goes_on_with_the_conversation(codex, monkeypatch, tmp_path):
    """Claude to Codex and back: what was said and the task that the change stopped are told to the next one."""
    replies(monkeypatch, {"done": True, "outcome": "observed", "message": "Your dentist is Dr. Hale."}, "SLOW:never")
    app = app_with(monkeypatch, "claude-cli")

    async def scenario():
        async with TestClient(TestServer(app)) as c:
            s = session()
            join(app, s)
            s.model.start(prime=False)
            await say(s, "remember my dentist")
            s.instruct("rename the long report")
            await asyncio.sleep(0.3)
            monkeypatch.setenv("FAKE_REPLIES", json.dumps(['{"done":true,"message":"Codex says hello."}']))
            await select(c, id="codex-cli", model="gpt-9-sol")
            await say(s, "who are you now?")
            replies(monkeypatch, *["unused"] * 2, DONE)
            await select(c, id="claude-cli", model="sonnet")
            await say(s, "go on")
            app[server.SESSIONS].clear()
            await s.model.close()
    asyncio.run(scenario())
    first = codex_requests(tmp_path, "turn/start")[0]["input"][0]["text"]
    assert "remember my dentist" in first and "Dr. Hale" in first
    assert "Stopped before finishing" in first and "rename the long report" in first
    last = log(tmp_path)[1][-1][1]
    assert "Dr. Hale" in last and "who are you now?" in last and "Codex says hello." in last and "rename the long report" in last


def test_a_version_in_the_description_belongs_to_the_name():
    listed = models.claude_entries([
        {"value": "default", "resolvedModel": "claude-opus-5-6", "displayName": "Default (recommended)", "description": "Opus 5.6 · For complex work"},
        {"value": "opus", "resolvedModel": "claude-opus-5-6", "displayName": "Opus", "description": "Opus 5.6 · For complex work"}])
    assert [(m["name"], m["description"]) for m in listed] == [("Default (Opus 5.6)", "For complex work"), ("Opus 5.6", "For complex work")]
