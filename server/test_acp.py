"""The Agent Client Protocol planner against a fake agent: tools off, one session across tasks and restarts, cancel,
streamed steps, models and thinking levels, text-only models, usage and the handover when the context is full."""
import asyncio
import json
import sys
import time

import pytest
from aiohttp.test_utils import TestClient, TestServer

import acp_cli
import claude_cli
import home
import judge
import providers
import server
from server import Frame
from test_claude_cli import MAIL, red_frame
from test_conversation import FAKE as CLAUDE_FAKE, messages as said, replies
from test_plan import LONG_PAGE, PlanClient, whole

FAKE = r'''
import json, os, sys, time
replies = json.loads(os.environ["FAKE_REPLIES"])
log = open(os.environ["FAKE_LOG"], "a")
known = os.environ["FAKE_SESSIONS"]
def note(**m):
    log.write(json.dumps({"pid": os.getpid(), **m}) + "\n"); log.flush()
note(argv=sys.argv[1:], cwd=os.getcwd(), env={k: os.environ.get(k) for k in ("FAKE_PROMPTED",)})
def send(m):
    print(json.dumps({"jsonrpc": "2.0", **m}), flush=True)
def take():
    path = os.environ["FAKE_COUNTER"]
    i = int(open(path).read() or 0) if os.path.exists(path) else 0
    open(path, "w").write(str(i + 1))
    return replies[i] if i < len(replies) else '{"done":true,"outcome":"observed","message":"out of replies"}'
LEVELS = {"m-fast": ["low", "medium", "high"], "m-plain": ["medium", "high"]}
state = {"model": "m-fast", "level": "high", "mode": "default"}
def options():
    return [{"id": "model", "category": "model", "currentValue": state["model"],
             "options": [{"value": "m-fast", "name": "Fast"}, {"value": "m-plain", "name": "Plain"}]},
            {"id": "effort", "category": "thought_level", "currentValue": state["level"],
             "options": [{"value": v, "name": v} for v in LEVELS[state["model"]]]},
            {"id": "mode", "category": "mode", "currentValue": state["mode"],
             "options": [{"value": "default", "name": "Default"}, {"value": "plan", "name": "Plan"}]}]
def update(sid, u):
    send({"method": "session/update", "params": {"sessionId": sid, "update": u}})
pending = {}
for line in sys.stdin:
    m = json.loads(line)
    note(msg=m)
    method, params, i = m.get("method"), m.get("params") or {}, m.get("id")
    if method is None and i == 900 and "tool" in pending:  # the answer to the permission request
        note(permission=m.get("result"))
        i, sid = pending.pop("tool")
        send({"id": i, "result": {"stopReason": "end_turn", "usage": {"inputTokens": 10, "outputTokens": 1}}})
        continue
    if method is None:
        continue
    if method == "initialize":
        time.sleep(float(os.environ.get("FAKE_START_S", "0")))
        send({"id": i, "result": {"protocolVersion": 1, "agentCapabilities": {"loadSession": True, "sessionCapabilities": {"resume": {}, "close": {}},
              "promptCapabilities": {"image": True}}}})
    elif method == "session/new":
        sid = f"s{os.getpid()}-{time.time()}"
        open(known, "a").write(sid + "\n")
        send({"id": i, "result": {"sessionId": sid, "configOptions": options()}})
    elif method == "session/resume":
        ok = params["sessionId"] in open(known).read().split()
        send({"id": i, "result": {"configOptions": options()}} if ok else {"id": i, "error": {"code": -32002, "message": "unknown session"}})
    elif method == "session/close":
        send({"id": i, "result": {}})
    elif method == "session/set_config_option":
        key = {"model": "model", "effort": "level", "mode": "mode"}[params["configId"]]
        state[key] = params["value"]
        if key == "model" and state["level"] not in LEVELS[state["model"]]:
            state["level"] = LEVELS[state["model"]][-1]
        send({"id": i, "result": {"configOptions": options()}})
    elif method == "session/prompt":
        sid, reply = params["sessionId"], take()
        if reply == "LIMIT":
            send({"id": i, "error": {"code": -32603, "message": "Internal error: Free usage limit reached. Connect a provider.",
                  "data": {"errorName": "provider.free-limit", "status": 429, "retryAfterMs": 3840000}}})
            continue
        if reply == "NOIMAGE" and any(b["type"] == "image" for b in params["prompt"]):
            send({"id": i, "error": {"code": -32603, "message": "Internal error: this model does not support image input"}})
            continue
        if reply == "NOIMAGE":
            reply = take()
        if reply == "TOOL":
            update(sid, {"sessionUpdate": "tool_call", "toolCallId": "t1", "title": "Write note.txt", "kind": "edit"})
            send({"id": 900, "method": "session/request_permission", "params": {"sessionId": sid, "toolCall": {"toolCallId": "t1"},
                  "options": [{"optionId": "yes", "kind": "allow_once", "name": "Allow"}, {"optionId": "no", "kind": "reject_once", "name": "Reject"}]}})
            pending["tool"] = (i, sid)
            continue
        if reply == "HANG":
            update(sid, {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "{"}})
            pending["hang"] = (i, sid)
            continue
        for chunk in (reply[:6], reply[6:]):
            update(sid, {"sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": "thinking"}})
            update(sid, {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": chunk}})
        used = int(os.environ.get("FAKE_USED", "100"))
        update(sid, {"sessionUpdate": "usage_update", "used": used, "size": 1000})
        send({"id": i, "result": {"stopReason": "end_turn", "usage": {"inputTokens": used, "outputTokens": 9, "thoughtTokens": 3,
              "cachedReadTokens": 40}}})
    elif method == "session/cancel" and "hang" in pending:
        i, sid = pending.pop("hang")
        send({"id": i, "result": {"stopReason": "cancelled"}})
'''
SPEC = {"title": "Fake", "acp": [sys.executable, "-c", FAKE], "login": "fake login", "mode": "plan",
        "meta": {"fake": {"systemPrompt": "{system}"}}, "env": {"FAKE_PROMPTED": {"agent": {"prompt": "{system}"}}}}
CLICK = {"plan": [{"action": "click", "target": "e1", "check": None}], "finish": "clicked To"}
DONE = {"done": True, "outcome": "observed", "message": "ok"}


@pytest.fixture(autouse=True)
def setup(monkeypatch, tmp_path):
    monkeypatch.setenv("FAKE_LOG", str(tmp_path / "log.jsonl"))
    monkeypatch.setenv("FAKE_COUNTER", str(tmp_path / "counter"))
    monkeypatch.setenv("FAKE_SESSIONS", str(tmp_path / "sessions"))
    monkeypatch.setenv("MOONWALK_CLAUDE_FRAMES", "1")
    monkeypatch.setattr(acp_cli, "FOLDER", tmp_path / "empty")
    monkeypatch.setattr(home, "HOME", tmp_path / "state")
    monkeypatch.setattr(claude_cli, "SETTLE_MAX_S", 0)
    monkeypatch.setattr(server, "SAFETY_HOLD_S", 0.01)
    monkeypatch.setattr(server, "DIRECTED", False)
    monkeypatch.setenv("FAKE_REPLIES", "[]")
    (tmp_path / "sessions").write_text("")


def session(client=None):
    s = server.Session(None, lambda session: acp_cli.AcpCLI(session, "fake", SPEC))

    async def observed(*args):
        return True
    s.model.observe_after = observed
    s.channel = client or PlanClient()
    s.channel.session = s
    s.on_message(json.dumps({"type": "state_snapshot", "screen": {"width": 1440, "height": 900, "scale": 2}, "frontmost_app": "Mail"}))
    s.on_message(json.dumps(MAIL))
    s.frame = Frame(red_frame(), time.monotonic(), 1)
    s.recent.append(s.frame)
    return s


def log(tmp_path):
    path = tmp_path / "log.jsonl"
    return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []


def requests(tmp_path, method):
    return [(e["pid"], e["msg"]["params"]) for e in log(tmp_path) if "msg" in e and e["msg"].get("method") == method]


async def ask(s, text):
    s.instruct(text)
    await asyncio.wait_for(s.model_task, 20)


def run(*texts, client=None):
    async def scenario():
        s = session(client)
        s.model.start(prime=False)
        for t in texts:
            await ask(s, t)
        await s.model.close()
        return s
    return asyncio.run(scenario())


def test_the_agent_runs_without_its_tools_in_an_empty_folder(monkeypatch, tmp_path):
    """A tool call is refused and ends the turn; the empty reply gets the correction turn."""
    replies(monkeypatch, "TOOL", DONE)
    s = run("write hello into note.txt")
    started = next(e for e in log(tmp_path) if "argv" in e)
    assert started["cwd"] == str(tmp_path / "empty") and not list((tmp_path / "empty").iterdir())
    assert claude_cli.PLAN_PROMPT[:40] in started["env"]["FAKE_PROMPTED"]  # the system prompt reached the agent's config
    new = requests(tmp_path, "session/new")[0][1]
    assert new["mcpServers"] == [] and claude_cli.PLAN_PROMPT[:40] in new["_meta"]["fake"]["systemPrompt"]
    assert ("mode", "plan") in [(p["configId"], p["value"]) for _, p in requests(tmp_path, "session/set_config_option")]
    assert [e["permission"] for e in log(tmp_path) if "permission" in e] == [{"outcome": {"outcome": "selected", "optionId": "no"}}]
    assert said(s)[-1] == "ok" and len(requests(tmp_path, "session/prompt")) == 2


def test_one_session_across_tasks_and_a_restart(monkeypatch, tmp_path):
    replies(monkeypatch, CLICK, DONE, DONE)
    run("click To", "and now?")
    run("what next?")  # the program started again
    prompts = requests(tmp_path, "session/prompt")
    first, resumed = prompts[0][1]["sessionId"], requests(tmp_path, "session/resume")
    assert {p["sessionId"] for _, p in prompts} == {first} and [p["sessionId"] for _, p in resumed] == [first]
    assert len({pid for pid, _ in prompts}) == 2


def test_stop_cancels_the_turn_at_once(monkeypatch, tmp_path):
    replies(monkeypatch, "HANG", DONE)

    async def scenario():
        s = session()
        s.model.start(prime=False)
        s.instruct("play the game")
        for _ in range(200):
            if requests(tmp_path, "session/prompt"):
                break
            await asyncio.sleep(0.02)
        await asyncio.sleep(0.1)
        t = time.monotonic()
        s.stop_task()
        try:
            await asyncio.wait_for(s.model_task, 5)
        except asyncio.CancelledError:
            pass
        for _ in range(50):
            if requests(tmp_path, "session/cancel"):
                break
            await asyncio.sleep(0.01)
        stopped = time.monotonic() - t
        await s.model.close()
        return stopped
    assert asyncio.run(scenario()) < 1
    assert requests(tmp_path, "session/cancel")


def test_steps_start_while_the_reply_streams(monkeypatch, tmp_path):
    replies(monkeypatch, CLICK, DONE)
    s = run("click To")
    plans = [m for m in s.channel.sent if m["type"] == "computer.plan"]
    assert plans and plans[0]["steps"][0]["action"] == "click" and said(s)[-1] == "ok"


def test_models_and_the_lowest_thinking_level(monkeypatch, tmp_path):
    entries = asyncio.run(acp_cli.read_models("fake", SPEC))
    assert entries == [{"id": "m-fast", "name": "Fast", "description": ""}, {"id": "m-plain", "name": "Plain", "description": ""}]
    assert acp_cli.known("fake")["current"] == {"id": "m-fast", "name": "Fast"}
    assert requests(tmp_path, "session/close")  # the check leaves no session behind
    replies(monkeypatch, DONE, DONE)

    async def scenario():
        s = session()
        s.model.start(prime=False)
        await ask(s, "what is open?")
        await s.model.change_model("m-plain")
        await ask(s, "and now?")
        await s.model.close()
    asyncio.run(scenario())
    sets = [(p["configId"], p["value"]) for _, p in requests(tmp_path, "session/set_config_option")]
    assert ("effort", "low") in sets  # m-fast has low
    assert sets[-2:] == [("model", "m-plain"), ("effort", "medium")]  # m-plain has no low, so its lowest
    assert len({p["sessionId"] for _, p in requests(tmp_path, "session/prompt")}) == 1


def test_a_model_without_pictures_gets_the_elements_only(monkeypatch, tmp_path):
    replies(monkeypatch, "NOIMAGE", DONE, DONE)
    run("what is open?", "and now?")
    prompts = [p["prompt"] for _, p in requests(tmp_path, "session/prompt")]
    assert any(b["type"] == "image" for b in prompts[0]) and not any(b["type"] == "image" for p in prompts[1:] for b in p)
    assert "e1 AXTextField" in prompts[-1][-1]["text"] or any("AXTextField" in b.get("text", "") for b in prompts[-1])
    assert acp_cli.load_state("fake")["text_only"] == ["m-fast"]
    acp_cli.save_state("fake", check={})
    assert asyncio.run(acp_cli.read_models("fake", SPEC))[0]["description"] == "no pictures"


def test_usage_goes_to_telemetry_and_a_full_context_hands_over(monkeypatch, tmp_path):
    monkeypatch.setenv("FAKE_USED", "800")  # of 1000
    replies(monkeypatch, DONE, DONE)
    s = run("what is open?", "and now?")
    rows = s.telemetry.db.execute("select provider, input_tokens, cached_input_tokens, output_tokens, thinking_tokens "
                                  "from model_calls order by id").fetchall()
    assert [tuple(r) for r in rows[:1]] == [("fake", 800, 40, 9, 3)]
    prompts = requests(tmp_path, "session/prompt")
    assert len({p["sessionId"] for _, p in prompts}) == 2  # the second turn went to a new session
    assert "what is open?" in prompts[1][1]["prompt"][0]["text"]  # told what happened before


def test_words_said_during_a_call_cut_it_and_join_the_instruction(monkeypatch, tmp_path):
    replies(monkeypatch, "HANG", {"done": True, "outcome": "observed", "message": "computed 3 times 5"})

    async def scenario():
        s = session()
        s.model.start(prime=False)
        s.on_final("3 multiplied by 4.")
        for _ in range(200):
            if requests(tmp_path, "session/prompt"):
                break
            await asyncio.sleep(0.02)
        await asyncio.sleep(0.05)
        s.on_final("No, not 4, 5.")
        await asyncio.wait_for(s.model_task, 10)
        await s.model.close()
        return s
    s = asyncio.run(scenario())
    prompts = [p["prompt"] for _, p in requests(tmp_path, "session/prompt")]
    assert requests(tmp_path, "session/cancel") and len(prompts) == 2
    assert any("3 multiplied by 4. No, not 4, 5." in b.get("text", "") for b in prompts[1])
    assert said(s) == ["computed 3 times 5"]


def use(model=None):
    """What runs after a click on "Use", with `model` or without."""
    ran = []

    async def scenario():
        async def switch(name, model, make):
            ran.append(model)
        await providers.use("fake", model, lambda: {"id": "claude-cli", "model": "sonnet"}, switch)
        await asyncio.gather(*providers.checking.values())
        providers.checking.clear()  # the next scenario has its own event loop
    asyncio.run(scenario())
    return ran[0]


def started():
    """The model a new planner runs with after one request."""
    async def scenario():
        s = session()
        s.model = (await providers.factory("fake"))(s)
        s.model.start(prime=False)
        await ask(s, "what is open?")
        await s.model.close()
        assert said(s) == ["ok"]
        return s.model.model
    return asyncio.run(scenario())


@pytest.mark.parametrize("ours, first", [("m-plain", "m-plain"), ("m-gone", "m-fast")])
def test_the_model_until_the_user_picks_one(monkeypatch, tmp_path, ours, first):
    """The entry's model if the program offers it, else the program's own. A click on "Use" does not make it a pick."""
    monkeypatch.setitem(providers.ACPS, "fake", {**SPEC, "model": ours})
    replies(monkeypatch, DONE, DONE)
    assert started() == first  # before any check
    asyncio.run(acp_cli.check("fake", providers.ACPS["fake"]))
    assert use() == first and "fake" not in providers.settings()["models"]
    assert use("m-fast") == use() == providers.settings()["models"]["fake"] == started() == "m-fast"


def test_a_check_from_before_the_entry_named_a_model(monkeypatch):
    """The program's own model in an old check does not win over the entry's."""
    monkeypatch.setitem(providers.ACPS, "fake", {**SPEC, "model": "m-plain"})
    names = {"m-fast": "Fast", "m-plain": "Plain"}
    acp_cli.save_state("fake", check={"signed_in": True, "reason": "", "models": [{"id": i, "name": n} for i, n in names.items()],
                                      "current": {"id": "m-fast", "name": "Fast"}, "at": 0})
    assert use() == "m-plain" and providers.model_name("fake", "m-plain") == "Plain"


def test_the_model_nobody_picked_is_gone(monkeypatch):
    """The last check still lists it, the program no longer does: its own model runs, without an error."""
    monkeypatch.setitem(providers.ACPS, "fake", {**SPEC, "model": "m-plain"})
    asyncio.run(acp_cli.check("fake", providers.ACPS["fake"]))
    assert use() == "m-plain"
    gone = FAKE.replace(', {"value": "m-plain", "name": "Plain"}', "")
    assert gone != FAKE
    monkeypatch.setitem(providers.ACPS, "fake", {**SPEC, "model": "m-plain", "acp": [sys.executable, "-c", gone]})
    replies(monkeypatch, DONE)
    assert started() == "m-fast"


@pytest.mark.parametrize("before, now, runs", [(["m-fast"], ["m-fast", "m-plain"], "m-plain"), (["m-fast", "m-plain"], ["m-fast"], "m-fast")])
def test_settings_marks_the_model_that_runs(monkeypatch, before, now, runs):
    """The program's list changed since the last check: the entry's model is new in it, or gone from it."""
    fake = FAKE if "m-plain" in now else FAKE.replace(', {"value": "m-plain", "name": "Plain"}', "")
    monkeypatch.setitem(providers.ACPS, "fake", {**SPEC, "model": "m-plain", "acp": [sys.executable, "-c", fake]})
    monkeypatch.setattr(providers, "IDS", ["fake"])  # GET /providers checks them all
    monkeypatch.delenv("MOONWALK_MODEL", raising=False)
    monkeypatch.delenv("MOONWALK_TOKEN", raising=False)
    acp_cli.save_state("fake", check={"signed_in": True, "reason": "", "models": [{"id": m, "name": m} for m in before],
                                      "current": {"id": "m-fast", "name": "m-fast"}, "at": 0})
    providers.save_settings(provider="fake", models={})
    replies(monkeypatch, DONE)
    app = server.make_app()
    providers.checking.clear()  # its check ends with this event loop

    async def scenario():
        async with TestClient(TestServer(app)) as c:
            s = session()
            s.model, s.provider_name = app[server.MODEL]["make"](s), lambda: "fake"
            app[server.SESSIONS].add(s)
            s.model.start(prime=False)
            await ask(s, "what is open?")
            await acp_cli.check("fake", providers.ACPS["fake"])
            shown = (await (await c.get("/providers")).json())["current"]["model"], (await (await c.get("/providers/fake/models")).json())["current"]
            app[server.SESSIONS].clear()
            await s.model.close()
            return s.model.model, *shown
    assert asyncio.run(scenario()) == (runs, runs, runs)


def test_the_agent_list_does_not_wait_for_the_program(monkeypatch, tmp_path):
    """agy takes about 3 s to open a session; the list of agents answers at once from what was found last time, and
    Settings hears of a change when the check in the background is done."""
    monkeypatch.setitem(providers.ACPS, "fake", SPEC)
    monkeypatch.setattr(providers.shutil, "which", lambda cmd: cmd)
    monkeypatch.setenv("FAKE_START_S", "1")
    told = []
    monkeypatch.setattr(providers, "state_changed", lambda: told.append(1))

    async def scenario():
        t = time.monotonic()
        first = await providers.signed_in("fake")
        took = time.monotonic() - t
        await providers.checking["fake"]
        return first, took, await providers.signed_in("fake")
    first, took, after = asyncio.run(scenario())
    assert took < 0.2 and first == (False, providers.CHECKING) and after == (True, "")
    assert told == [1]  # nothing was known before, so the first check is news
    assert providers.default_model("fake") == "m-fast" and providers.model_name("fake", "m-fast") == "Fast"
    assert requests(tmp_path, "session/close")


def test_a_long_page_is_not_cut(monkeypatch):
    replies(monkeypatch, LONG_PAGE)
    assert whole(session())


def test_a_usage_limit_is_said_once_and_the_planner_stays(monkeypatch, tmp_path):
    monkeypatch.setitem(providers.ACPS, "fake", SPEC)
    replies(monkeypatch, "LIMIT", DONE, {**DONE, "message": "Mail"})
    s = run("what is open?", "and now?")
    first, *rest = said(s)
    assert first.startswith("Fake is at its limit until ") and rest == ["ok", "Mail"]
    prompts = [json.dumps(p["prompt"]) for _, p in requests(tmp_path, "session/prompt")]
    assert len(prompts) == 3 and "and now?" in prompts[1]  # no retry; once a request works, the first is done too


def test_the_conversation_goes_along_to_the_agent_and_back(monkeypatch, tmp_path):
    monkeypatch.setattr(claude_cli, "CLAUDE", [sys.executable, "-c", CLAUDE_FAKE])
    replies(monkeypatch, {"done": True, "outcome": "observed", "message": "Mail is open"},
            {"done": True, "outcome": "observed", "message": "the To field is empty"},
            {"done": True, "outcome": "observed", "message": "Cc is empty too"})

    async def scenario():
        s = session()
        s.model = claude_cli.ClaudeCLI(s)
        s.model.start(prime=False)
        await ask(s, "which app is open?")
        await s.use_model(lambda session: acp_cli.AcpCLI(session, "fake", SPEC))
        await ask(s, "is the To field empty?")
        await s.use_model(lambda session: claude_cli.ClaudeCLI(session))
        await ask(s, "and Cc?")
        await s.model.close()
        return s
    asyncio.run(scenario())
    to_agent = requests(tmp_path, "session/prompt")[0][1]["prompt"][0]["text"]
    assert "which app is open?" in to_agent and "Mail is open" in to_agent
    back = [json.loads(l) for l in (tmp_path / "log.jsonl").read_text().splitlines()]
    claude_turns = [m["message"]["content"][0]["text"] for m in back if m.get("type") == "user"]
    assert any("is the To field empty?" in t and "the To field is empty" in t for t in claude_turns)


def test_the_judge_asks_the_chosen_agent_in_a_session_of_its_own(monkeypatch, tmp_path):
    replies(monkeypatch, "no", "change", "keep: two are left", "HANG", "stop", "own", "add")
    monkeypatch.setattr(judge, "AGENT_S", 0.5)
    make = lambda s: acp_cli.AcpCLI(s, "fake", SPEC)
    acp_cli.save_state("fake", session="the conversation", prompt="p")

    async def scenario():
        s = server.Session(None, make)
        j = s.judge
        assert isinstance(j, judge.AgentJudge) and j.spare is None
        j.start()
        out = [await j.ask("", "blue"), await j.ask("", "how many are left")]
        with pytest.raises(TimeoutError):
            await j.ask("", "slow")
        out.append(await j.ask("", "stop"))  # the slow one was stopped first
        await s.change_model("m-plain", make)
        await asyncio.gather(*j.tasks)
        out.append(await j.ask("", "and this"))
        assert (j.provider, j.resolved_model, j.usage["output_tokens"]) == ("fake", "m-fast", 9)
        await j.close()
        await s.model.close()
        return out
    out = asyncio.run(asyncio.wait_for(scenario(), 15))
    assert out == [("change", ""), ("keep", "two are left"), ("stop", ""), ("add", "")]
    assert acp_cli.load_state("fake")["session"] == "the conversation"
    assert all(p["_meta"]["fake"]["systemPrompt"] == judge.PROMPT for _, p in requests(tmp_path, "session/new"))
    assert not requests(tmp_path, "session/resume")


def test_the_judge_starts_an_agent_that_ended_again(monkeypatch):
    async def scenario():
        spec = {**SPEC, "acp": [sys.executable, "-c", "import sys; sys.exit(3)"]}
        j = judge.AgentJudge(lambda s: acp_cli.AcpCLI(s, "fake", spec))
        with pytest.raises((RuntimeError, OSError)):
            await j.ask("", "blue")
        spec.update(SPEC)
        replies(monkeypatch, *["stop"] * 4)
        assert await j.ask("", "blue") == ("stop", "")
        await j.close()
    asyncio.run(asyncio.wait_for(scenario(), 15))
