"""codex-cli adapter against a fake `codex app-server` and `codex exec`. bench/planner.py makes real calls."""
import asyncio
import json
import sys
import time
from pathlib import Path

import pytest

import claude_cli
import codex_cli
import server
from test_claude_cli import MAIL, make_session, run
from test_plan import LONG_PAGE, PlanClient, whole

# Each reply is the text of one turn's first agent message. A reply starting with "commentary:" is sent in the
# commentary phase, after which the fake waits for turn/interrupt the way the real server would start a second request.
FAKE_SERVER = r'''
import json, os, sys
if sys.argv[1:] == ["debug", "models"]:
    print(json.dumps({"models": [{"slug": "gpt-6-luna", "tool_mode": "code_mode_only", "multi_agent_version": "v2"}]}))
    sys.exit()
replies = json.loads(os.environ["FAKE_REPLIES"])
log = open(os.environ["FAKE_LOG"], "a")
log.write(json.dumps({"argv": sys.argv[1:], "api_key": "OPENAI_API_KEY" in os.environ}) + "\n")
def out(m):
    print(json.dumps(m), flush=True)
if sys.argv[1] == "exec":
    log.write(json.dumps({"stdin": sys.stdin.read()}) + "\n")
    path = os.environ["FAKE_LOG"] + ".count"
    n = int(open(path).read()) if os.path.exists(path) else 0
    open(path, "w").write(str(n + 1))
    out({"type": "thread.started", "thread_id": "x"})
    out({"type": "item.completed", "item": {"type": "agent_message", "text": replies[n]}})
    out({"type": "turn.completed", "usage": {"input_tokens": 100, "cached_input_tokens": 90, "output_tokens": 9}})
    sys.exit()
if os.environ.get("FAKE_NO_APP_SERVER"):
    sys.exit(2)
def note(method, **params):
    out({"method": method, "params": params})
n = 0
for line in sys.stdin:
    log.write(line)
    log.flush()
    m = json.loads(line)
    method, i = m.get("method"), m.get("id")
    if method == "initialize":
        out({"id": i, "result": {"userAgent": "fake"}})
    elif method == "thread/start":
        out({"id": i, "result": {"thread": {"id": "th1"}, "model": "fake-codex"}})
    elif method == "turn/start":
        text = replies[n]
        n += 1
        turn = {"id": f"t{n}", "status": "inProgress", "items": []}
        out({"id": i, "result": {"turn": turn}})
        note("turn/started", threadId="th1", turn=turn)
        if text == "fail":
            note("turn/completed", threadId="th1", turn={"id": f"t{n}", "status": "failed", "error": {"message": "usage limit"}})
            continue
        if text == "tool":
            note("item/started", threadId="th1", turnId=f"t{n}", item={"type": "dynamicToolCall", "id": "x1"})
            text = "hang"
        if text == "hang":  # streams nothing more until interrupted
            m = json.loads(sys.stdin.readline())
            log.write(json.dumps(m) + "\n")
            log.flush()
            assert m["method"] == "turn/interrupt", m
            out({"id": m["id"], "result": {}})
            note("turn/completed", threadId="th1", turn={"id": f"t{n}", "status": "interrupted"})
            continue
        phase = "commentary" if text.startswith("commentary:") else "final_answer"
        text = text.removeprefix("commentary:")
        try:
            obj = json.loads(text)
            if obj.get("done"):
                text = json.dumps({"outcome": "observed", **obj})
        except ValueError:
            pass
        for chunk in (text[:4], text[4:]):
            note("item/agentMessage/delta", threadId="th1", turnId=f"t{n}", itemId="m1", delta=chunk)
        note("item/completed", threadId="th1", turnId=f"t{n}", item={"type": "agentMessage", "id": "m1", "text": text, "phase": phase})
        note("thread/tokenUsage/updated", threadId="th1", turnId=f"t{n}", tokenUsage={"last": {
            "inputTokens": 100, "cachedInputTokens": 90, "outputTokens": 9, "reasoningOutputTokens": 0, "totalTokens": 109}})
        status = "completed"
        if phase == "commentary":
            m = json.loads(sys.stdin.readline())
            log.write(json.dumps(m) + "\n")
            assert m["method"] == "turn/interrupt" and m["params"] == {"threadId": "th1", "turnId": f"t{n}"}, m
            out({"id": m["id"], "result": {}})
            status = "interrupted"
        note("turn/completed", threadId="th1", turn={"id": f"t{n}", "status": status})
'''


@pytest.fixture(autouse=True)
def fake(monkeypatch, tmp_path):
    async def observed(*args):
        return True
    monkeypatch.setattr(claude_cli.ClaudeCLI, "observe_after", observed)
    monkeypatch.setattr(claude_cli, "SETTLE_MAX_S", 0)
    monkeypatch.setattr(codex_cli, "CODEX", [sys.executable, "-c", FAKE_SERVER])
    monkeypatch.setenv("FAKE_LOG", str(tmp_path / "log.jsonl"))
    monkeypatch.setenv("CODEX_HOME", str(tmp_path))
    (tmp_path / "config.toml").write_text('model = "x"\n[mcp_servers.node_repl]\ncommand = "node_repl"\n')
    return tmp_path / "log.jsonl"


def session(monkeypatch, replies, snapshot=MAIL):
    monkeypatch.setenv("FAKE_REPLIES", json.dumps(replies))
    return make_session(snapshot)


def logged(log):
    lines = [json.loads(line) for line in log.read_text().splitlines()]
    return lines[0], lines[1:]




def test_a_long_page_is_not_cut(monkeypatch):
    s = session(monkeypatch, [LONG_PAGE])
    s.model = codex_cli.CodexCLI(s)
    assert whole(s)


def test_plan_mode_streams_steps(monkeypatch, fake):
    plan = {"plan": [{"action": "click", "target": "e1", "check": None},
                     {"action": "type", "text": "bob", "check": None}]}
    s = session(monkeypatch, [json.dumps(plan)] + ['{"done":true,"message":"ok"}'] * 2)
    s.model = codex_cli.CodexCLI(s)
    s.channel = PlanClient()
    s.channel.session = s
    out = asyncio.run(run(s, "put bob in To", "now Cc"))
    _, reqs = logged(fake)
    assert [r["method"] for r in reqs].count("thread/start") == 1  # kept, since a new thread is slow to start
    assert "MAX_STEPS" not in next(r for r in reqs if r["method"] == "thread/start")["params"]["baseInstructions"] and "{\"plan\":[steps]," in \
        next(r for r in reqs if r["method"] == "thread/start")["params"]["baseInstructions"]
    plans = [m for m in s.channel.sent if m["type"] == "computer.plan"]
    assert [p["steps"][0]["action"] for p in plans] == ["click", "type"] and len(plans[0]["steps"]) == 1
    assert out[-1] == {"type": "agent.message", "text": "ok"}


def test_two_servers_keep_their_own_model_lists(monkeypatch, fake):
    async def go():
        models = []
        for slug in ("gpt-a", "gpt-b"):
            monkeypatch.setattr(codex_cli, "CODEX", [sys.executable, "-c", FAKE_SERVER.replace("gpt-6-luna", slug)])
            models.append(codex_cli.CodexCLI(session(monkeypatch, [])))
            models[-1].proc = asyncio.ensure_future(models[-1].launch())
            await models[-1].proc
        argv = [e["argv"] for e in map(json.loads, fake.read_text().splitlines()) if "argv" in e]
        files = [Path(json.loads(a.split("=", 1)[1])) for args in argv for a in args if a.startswith("model_catalog_json=")]
        assert [[m["slug"] for m in json.loads(f.read_text())["models"]] for f in files] == [["gpt-a"], ["gpt-b"]]
        await models[1].close()
        assert files[0].exists() and not files[1].exists()
        await models[0].close()
        assert not files[0].exists()
    asyncio.run(go())


def test_failed_turn(monkeypatch, fake):
    s = session(monkeypatch, ["fail"])
    s.model = codex_cli.CodexCLI(s)
    out = asyncio.run(run(s, "send it"))
    assert out == [{"type": "error", "message": "codex turn failed: usage limit"}]


def interrupted_run(monkeypatch, fake, replies, then):
    """Start an instruction whose turn never replies, call then(session), and return (client messages, requests)."""
    s = session(monkeypatch, replies)
    s.model = codex_cli.CodexCLI(s)

    async def scenario():
        s.model.start()
        s.instruct("first")
        while not (fake.exists() and "turn/start" in fake.read_text()):
            await asyncio.sleep(0.01)
        await asyncio.sleep(0.1)
        then(s)
        await asyncio.wait_for(s.model_task, 5)
        await s.model.close()

    asyncio.run(scenario())
    return s.channel.sent, logged(fake)[1]


def test_new_instruction_interrupts_the_turn(monkeypatch, fake, caplog):
    sent, reqs = interrupted_run(monkeypatch, fake, ["hang", '{"done":true,"message":"ok"}'],
                                 lambda s: s.instruct("forget this, second"))
    turns = [r for r in reqs if r["method"].startswith("turn/")]
    assert [r["method"] for r in turns] == ["turn/start", "turn/interrupt", "turn/start"]
    text = turns[2]["params"]["input"][0]["text"]
    # The replaced first instruction is offered, then the whole state again.
    assert text.startswith("Stopped before finishing") and "replaced by a newer request" in text
    assert "Instruction: second" in text and 'e5 AXButton "Send"' in text
    assert sent[-1] == {"type": "agent.message", "text": "ok"} and not caplog.records


def test_stalled_turn_is_sent_again(monkeypatch, fake):
    monkeypatch.setattr(codex_cli, "STALL_S", 0.2)
    s = session(monkeypatch, ["hang", '{"done":true,"message":"ok"}'])
    s.model = codex_cli.CodexCLI(s)
    out = asyncio.run(run(s, "go"))
    turns = [r for r in logged(fake)[1] if r["method"].startswith("turn/")]
    assert [r["method"] for r in turns] == ["turn/start", "turn/interrupt", "turn/start"]
    assert turns[0]["params"]["input"] == turns[2]["params"]["input"] and out == [{"type": "agent.message", "text": "ok"}]


def test_takeover_interrupts_the_turn(monkeypatch, fake):
    sent, reqs = interrupted_run(monkeypatch, fake, ["hang"], lambda s: s.on_message('{"type":"user.takeover"}'))
    assert [r["method"] for r in reqs if r["method"].startswith("turn/")] == ["turn/start", "turn/interrupt"]
    assert sent[-1] == {"type": "agent.message", "text": "stopped: user takeover"}


def test_exec_fallback(monkeypatch, fake):
    monkeypatch.setenv("FAKE_NO_APP_SERVER", "1")
    s = session(monkeypatch, ['{"plan":[{"action":"click","target":"e1"}]}', '{"done":true,"message":"ok"}'])
    s.channel = PlanClient()
    s.channel.session = s
    s.model = codex_cli.CodexCLI(s)
    out = asyncio.run(run(s, "click To"))
    lines = [json.loads(line) for line in fake.read_text().splitlines()]
    execs = [m["argv"] for m in lines if m.get("argv", [""])[0] == "exec"]
    assert len(execs) == 2 and "--ignore-user-config" in execs[0] and any(a.startswith("--image=") for a in execs[0])
    second = [m["stdin"] for m in lines if "stdin" in m][1]
    assert second.startswith(claude_cli.PLAN_PROMPT.replace("MAX_STEPS", "6").split("\n\nChecks:\n")[0]) and "Instruction: click To" in second
    assert 'YOUR REPLY\n{"plan":[{"action":"click","target":"e1"}]}' in second and "Last plan: p1" in second
    assert out[-1] == {"type": "agent.message", "text": "ok"} and s.model.calls[0][2:] == (100, 9)


def test_tool_call_is_interrupted(monkeypatch, fake):
    s = session(monkeypatch, ["tool", '{"done":true,"message":"ok"}'])
    s.model = codex_cli.CodexCLI(s)
    out = asyncio.run(run(s, "send it"))
    _, reqs = logged(fake)
    assert [r["method"] for r in reqs if r["method"].startswith("turn/")] == ["turn/start", "turn/interrupt", "turn/start"]
    assert reqs[-1]["params"]["input"][0]["text"].startswith("That reply was invalid:")
    assert next(r for r in reqs if r["method"] == "thread/start")["params"]["developerInstructions"] == codex_cli.NO_TOOLS
    assert out == [{"type": "agent.message", "text": "ok"}]


def test_load_model(monkeypatch):
    monkeypatch.setenv("MOONWALK_MODEL", "codex-cli")
    name, make = server.load_model()
    assert name == "codex-cli" and isinstance(make(make_session(MAIL)), codex_cli.CodexCLI)


def test_background_priming_and_interrupt(monkeypatch, fake):
    """CodexCLI primes in the background on startup without waiting 5 s for screenshots, and interrupts cleanly."""
    monkeypatch.setenv("MOONWALK_PRIME", "1")
    s = session(monkeypatch, ['{"noop":true}', '{"done":true,"message":"fast reply"}'])
    s.frame = None  # no frame yet: CodexCLI.prime_turn should not block 5 s waiting for screenshots!
    s.ax_version = 0
    s.model = codex_cli.CodexCLI(s)

    async def scenario():
        t0 = time.monotonic()
        s.model.start(prime=True)
        await asyncio.wait_for(s.model.prime_task, 3)
        prime_elapsed = time.monotonic() - t0
        assert prime_elapsed < 2.0
        s.instruct("say hi")
        await asyncio.wait_for(s.model_task, 5)
        await s.model.close()

    asyncio.run(scenario())
    _, reqs = logged(fake)
    turns = [r for r in reqs if r["method"] == "turn/start"]
    assert len(turns) == 2
    assert claude_cli.PRIME in turns[0]["params"]["input"][0]["text"]
    assert "Instruction: say hi" in turns[1]["params"]["input"][0]["text"]


def test_double_stall_resets_and_recovers(monkeypatch, fake):
    """When Codex stalls on both attempts, it terminates/resets app-server and raises CallStalled cleanly."""
    monkeypatch.setattr(codex_cli, "STALL_S", 0.12)
    monkeypatch.setattr(claude_cli, "CALL_TIMEOUT_S", 0.18)
    monkeypatch.setattr(codex_cli, "CANCEL_S", 0.25)
    # 2 stalls on first plan call -> reset -> retry call succeeds!
    s = session(monkeypatch, ["hang", "hang"])
    s.model = codex_cli.CodexCLI(s)

    async def scenario():
        s.model.start()
        s.instruct("try again")
        # Once the first two hung turns finish and Codex restarts, serve a valid reply on the restarted process.
        while not (fake.exists() and fake.read_text().count("turn/interrupt") >= 2):
            await asyncio.sleep(0.02)
        monkeypatch.setenv("FAKE_REPLIES", json.dumps(['{"done":true,"message":"recovered"}']))
        await asyncio.wait_for(s.model_task, 5)
        await s.model.close()

    asyncio.run(scenario())
    msgs = [m["text"] for m in s.channel.sent if m["type"] == "agent.message"]
    assert msgs == ["recovered"]
