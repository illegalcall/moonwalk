"""An agent that is missing, signed out or at its limit: one sentence, the offer of another one, and the request goes on there."""
import asyncio
import json
import sys
import time

import pytest

import acp_cli
import claude_cli
import codex_cli
import parallel
import providers
import server
from test_acp import CLICK, DONE, SPEC, replies, requests, session, setup  # noqa: F401  setup is a fixture
from test_api import clis, env  # noqa: F401  fixtures
from test_codex_cli import fake  # noqa: F401  a fixture

LIMITED = "Fake is at its limit until "


@pytest.fixture
def two(monkeypatch):
    claude_cli.outs.clear()
    monkeypatch.setattr(providers, "IDS", ["fake", "other"])
    monkeypatch.setitem(providers.ACPS, "fake", SPEC)
    monkeypatch.setitem(providers.ACPS, "other", {**SPEC, "title": "Other"})
    acp_cli.save_state("other", check={"signed_in": True, "at": time.time()})
    yield
    claude_cli.outs.clear()


async def idle(s):
    while s.is_busy() or s.tasks and any(t.get_coro().__name__ == "take_agent" for t in s.tasks):
        await asyncio.sleep(0.01)


def messages(s):
    return [m for m in s.channel.sent if m["type"] == "agent.message"]


def play(*say):
    """Says each text once all before it has ended, but the first two at once."""
    async def scenario():
        s = session()

        async def use(name):
            await s.use_model(lambda x: acp_cli.AcpCLI(x, name, providers.ACPS[name]))
        s.use_agent = use
        s.model.start(prime=False)
        for i, text in enumerate(say):
            s.instruct(text, verdict="own" if i == 1 else None)
            if i:
                await idle(s)
        await s.model.close()
        return s
    return asyncio.run(asyncio.wait_for(scenario(), 20))


@pytest.mark.parametrize("answer", ["Use Other", "yes", "go on with other"])
def test_another_agent_goes_on_with_the_request_and_with_what_waited(monkeypatch, tmp_path, two, answer):
    replies(monkeypatch, CLICK, "LIMIT", DONE, {**DONE, "message": "told"})
    monkeypatch.setitem(CLICK["plan"][0], "check", {"contains": "nothing"})  # so the agent is asked again after the click
    s = play("click To", "and tell Tom", answer)
    limit, done, told = messages(s)
    assert limit["text"].startswith(LIMITED) and limit["text"].endswith(". Go on with Other?")
    assert limit["choices"] == ["Use Other"] and limit["problem"] == "limit"
    assert (done["text"], told["text"]) == ("ok", "told") and not s.kept and not s.queue
    turns = [json.dumps(p["prompt"]) for _, p in requests(tmp_path, "session/prompt")]
    assert len(turns) == 4 and "click To" in turns[2] and "Another agent began this request" in turns[2] and "and tell Tom" in turns[3]
    assert s.provider_name() == "other"


def test_a_stop_ends_the_request_too(monkeypatch, two):
    replies(monkeypatch, "LIMIT", DONE)

    async def scenario():
        s = session()
        for text in ("click To", "stop", "use other"):
            s.instruct(text)
            await idle(s)
            assert bool(s.kept) == (text == "click To")
        await s.model.close()
        return s
    assert asyncio.run(asyncio.wait_for(scenario(), 20)).provider_name() == "fake"


def playing(steps):
    """Runs `steps(s, say)` with a session; `say` gives it words and waits for the end."""
    async def scenario():
        s = session()

        async def use(name):
            await s.use_model(lambda x: acp_cli.AcpCLI(x, name, providers.ACPS[name]))
        s.use_agent = use

        async def say(*texts):
            for i, text in enumerate(texts):
                s.instruct(text, verdict="own" if i else None)
            await idle(s)
        s.model.start(prime=False)
        await steps(s, say)
        await s.model.close()
        return s
    return asyncio.run(asyncio.wait_for(scenario(), 20))


def turns(tmp_path):
    return [json.dumps(p["prompt"]) for _, p in requests(tmp_path, "session/prompt")]


def test_an_agent_that_works_again_ends_the_offer_and_does_what_was_left(monkeypatch, tmp_path, two):
    replies(monkeypatch, "LIMIT", DONE, {**DONE, "message": "clicked"}, {**DONE, "message": "told"})

    async def steps(s, say):
        await say("click To", "and tell Tom")
        assert providers.trouble("fake").problem == "limit" and s.kept and s.offer
        await say("open Mail")
        assert not s.kept and not s.offer and not s.queue and providers.trouble("fake") is None
    s = playing(steps)
    assert [m["text"] for m in messages(s)][1:] == ["ok", "clicked", "told"]
    assert "click To" in turns(tmp_path)[2] and "without undoing or repeating" in turns(tmp_path)[2]


def test_the_agent_selected_again_leaves_a_running_request_alone(monkeypatch, tmp_path, two):
    replies(monkeypatch, "LIMIT", "HANG")
    acp_cli.save_state("fake", check={"signed_in": True, "at": time.time()})

    async def steps(s, say):
        app = server.make_app(lambda session: None)
        app[server.MODEL].update(id="fake")
        app[server.SESSIONS].add(s)
        await say("open Mail")
        claude_cli.outs["fake"].until = time.time() - 1  # over, and no answer has come yet
        s.instruct("click To")
        while len(turns(tmp_path)) < 2:
            await asyncio.sleep(0.01)
        task, planner = s.model_task, s.model
        await app[server.USE]("fake")
        assert s.model is planner and s.model_task is task and not task.cancelling() and s.is_busy()
        assert [k[1] for k in s.kept] == ["open Mail"]  # starts with the next answer
        task.cancel()
        await idle(s)
        claude_cli.agent_out("fake", "signed_out")
        await app[server.USE]("fake")
        assert s.model is not planner
        app[server.SESSIONS].clear()
    playing(steps)


def test_the_same_words_again_run_once(monkeypatch, tmp_path, two):
    replies(monkeypatch, "LIMIT", DONE)

    async def steps(s, say):
        await say("click To")
        await say("Click to")
        assert not s.kept and not s.offer and not s.queue
    playing(steps)
    assert len(turns(tmp_path)) == 2


def test_the_same_words_again_forget_that_it_had_begun(monkeypatch, two):
    replies(monkeypatch, CLICK, "LIMIT", DONE)
    monkeypatch.setitem(CLICK["plan"][0], "check", {"contains": "nothing"})

    async def steps(s, say):
        await say("click To")
        assert s.begun
        await say("Click to")
        assert not s.begun
    playing(steps)


def test_an_answer_beside_starts_it_with_the_planner_that_stays(monkeypatch, two):
    replies(monkeypatch, "LIMIT", DONE, {**DONE, "message": "clicked"})

    async def steps(s, say):
        await say("click To")
        job = parallel.ParallelJob(s, "which app is open?", "typed", None, None, True, no_hands=True)
        s.jobs.append(job)
        job.task = s.spawn(job.run())
        await job.task
        await idle(s)
    assert [m["text"] for m in messages(playing(steps))][1:] == ["ok", "clicked"]


def test_what_waited_behind_stays_behind_after_a_request_without_the_agent(monkeypatch, two):
    monkeypatch.setattr(providers, "IDS", ["fake"])
    replies(monkeypatch, "LIMIT", DONE, {**DONE, "message": "clicked"}, {**DONE, "message": "told"})

    async def taken(self, scope):
        return "Taken."
    monkeypatch.setattr(server.Session, "screenshot_locally", taken)

    async def steps(s, say):
        await say("click To", "and tell Tom")
        await say("take a screenshot")
        assert len(s.kept) == len(s.queue) == 1
        await say("open Mail")
    assert [m["text"] for m in messages(playing(steps))][1:] == ["Taken.", "ok", "clicked", "told"]


def test_a_correction_goes_along(monkeypatch, tmp_path, two):
    replies(monkeypatch, "LIMIT", DONE)

    async def steps(s, say):
        s.instruct("alarm at seven")
        while not s.model.planning:
            await asyncio.sleep(0)
        assert s.model.hear("no, at eight")
        await idle(s)
        await say("yes")
    playing(steps)
    assert "alarm at seven" in turns(tmp_path)[-1] and "no, at eight" in turns(tmp_path)[-1]


def test_after_ten_minutes_nothing_goes_on(monkeypatch, tmp_path, two):
    replies(monkeypatch, "LIMIT", DONE)

    async def steps(s, say):
        await say("click To", "and tell Tom")
        s.kept = [(k[0] - server.KEPT_S, *k[1:]) for k in s.kept]
        await s.use_agent("other")
        await idle(s)
        assert not s.kept and not s.queue
        await say("open Mail")
    s = playing(steps)
    assert len(turns(tmp_path)) == 2 and messages(s)[1]["text"] == 'Not done: "click To" and 1 more'


def test_escape_ends_what_was_kept(monkeypatch, tmp_path, two):
    replies(monkeypatch, "LIMIT", DONE)

    async def steps(s, say):
        await say("click To", "and tell Tom")
        s.on_message(json.dumps({"type": "user.takeover"}))
        assert not s.kept and not s.queue and not s.offer and not s.asked
        await s.use_agent("other")
        await say("open Mail")
    playing(steps)
    assert len(turns(tmp_path)) == 2 and "click To" not in turns(tmp_path)[1].split("Instruction: ")[-1]


def test_a_stop_forgets_that_it_had_begun(monkeypatch, tmp_path, two):
    replies(monkeypatch, CLICK, "LIMIT", DONE)
    monkeypatch.setitem(CLICK["plan"][0], "check", {"contains": "nothing"})

    async def steps(s, say):
        await say("click To")
        assert s.begun
        await say("stop")
        assert not s.begun
        await say("click To")
    playing(steps)
    assert "Another agent began" not in turns(tmp_path)[-1]


def test_what_came_of_a_wait_goes_on_too(monkeypatch, tmp_path, two):
    replies(monkeypatch, "LIMIT", {**DONE, "message": "Neha says yes."})

    async def steps(s, say):
        s.queue.append(("ask Neha", "watch", {"note": "Neha's chat changed.", "wait": {"task": "ask Neha"}}))
        s.kick_queue()
        while not s.model.planning:
            await asyncio.sleep(0)
        s.model.hear("and thank her")
        await idle(s)
        assert s.kept and s.offer
        await say("yes")
    s = playing(steps)
    assert messages(s)[-1]["text"] == "Neha says yes." and s.provider_name() == "other"
    assert "Neha's chat changed." in turns(tmp_path)[1] and "and thank her" in turns(tmp_path)[1]


def test_without_another_agent_it_only_says_so(monkeypatch, two):
    monkeypatch.setattr(providers, "IDS", ["fake"])
    replies(monkeypatch, "LIMIT")


    async def scenario():
        s = session()
        s.use_agent = lambda name: None
        s.instruct("click To")
        await idle(s)
        await s.model.close()
        return messages(s)
    (m,) = asyncio.run(asyncio.wait_for(scenario(), 20))
    assert m["text"].startswith(LIMITED) and "Go on" not in m["text"] and "choices" not in m


CLAUDE_OUT = r'''
import json, sys
for line in sys.stdin:
    if json.loads(line).get("type") != "user":
        continue
    for e in json.loads(sys.argv[1]):
        print(json.dumps(e), flush=True)
'''
# As Claude Code 2.1.358 writes it without a sign-in; the limit as its stream-json describes it.
SIGNED_OUT = [{"type": "assistant", "error": "authentication_failed", "message": {}},
              {"type": "result", "subtype": "success", "is_error": True, "api_error_status": None, "result": "Not logged in · Please run /login"}]
AT_LIMIT = [{"type": "rate_limit_event", "rate_limit_info": {"status": "rejected", "resetsAt": time.time() + 60}},
            {"type": "assistant", "error": "rate_limit", "message": {}},
            {"type": "result", "subtype": "success", "is_error": True, "api_error_status": 429, "result": "You've hit your limit"}]


@pytest.mark.parametrize("argv, problem, says", [
    (["/nowhere/claude"], "missing", "Claude Code is not installed. Settings, under Agent, shows what to do."),
    ([sys.executable, "-c", CLAUDE_OUT, json.dumps(SIGNED_OUT)], "signed_out", "Claude Code is signed out. Settings, under Agent, shows what to do."),
    ([sys.executable, "-c", CLAUDE_OUT, json.dumps(AT_LIMIT)], "limit", "Claude Code is at its limit until ")])
def test_claude_says_what_is_wrong(monkeypatch, tmp_path, argv, problem, says):
    monkeypatch.setattr(claude_cli, "CLAUDE", argv[:3])
    if len(argv) > 3:
        monkeypatch.setattr(claude_cli, "CLAUDE", [*argv[:2], argv[2].replace("sys.argv[1]", repr(argv[3]))])

    async def scenario():
        s = session()
        s.model = claude_cli.ClaudeCLI(s)
        s.instruct("click To")
        await idle(s)
        await s.model.close()
        return s
    s = asyncio.run(asyncio.wait_for(scenario(), 20))
    (m,) = messages(s)
    assert m["text"].startswith(says) and m["problem"] == problem and [k[1] for k in s.kept] == ["click To"]
    assert claude_cli.outs.pop("claude-cli").problem == problem


@pytest.mark.parametrize("info, problem", [
    ("usageLimitExceeded", "limit"), ("unauthorized", "signed_out"), ({"httpConnectionFailed": {"httpStatusCode": 401}}, "signed_out"),
    ({"responseStreamDisconnected": {"httpStatusCode": 502}}, None), ("badRequest", None), (None, None)])
def test_what_codex_errors_mean(info, problem):
    assert codex_cli.problem_of({"message": "x", "codexErrorInfo": info}) == problem


def test_the_list_says_what_ends_the_problem(clis, monkeypatch):
    claude_cli.outs.clear()
    state = lambda name: asyncio.run(providers.state(name))
    claude = state("claude-cli")
    assert (claude["problem"], claude["fix"], claude["available"]) == ("signed_out", "Claude Code is signed out.", False)
    assert claude["get"] == f"{clis.parent}/bin/claude auth login" and claude["needs"].startswith("Needs a paid Claude plan")
    assert (state("codex-cli")["problem"], state("codex-cli")["get"]) == (None, None)
    claude_cli.agent_out("codex-cli", "limit", until=time.time() + 60)
    codex = state("codex-cli")
    assert codex["problem"] == "limit" and codex["until"] and codex["fix"].startswith("ChatGPT (Codex) is at its limit until ") and codex["available"]
    claude_cli.outs["codex-cli"].until = time.time() - 1
    assert state("codex-cli")["problem"] is None
    (clis.parent / "bin" / "claude").unlink()
    assert state("claude-cli")["problem"] == "missing" and state("claude-cli")["get"].startswith("curl -fsSL https://claude.ai/install.sh | bash && ")
    assert state("openai")["problem"] == "key"
    claude_cli.outs.clear()


def test_the_start_says_that_another_agent_answers(clis, monkeypatch):
    providers.save_settings(provider="claude-cli")
    assert asyncio.run(providers.choose())[0] == "codex-cli"
    assert providers.instead == "Claude Code is signed out, so ChatGPT (Codex) answers now."
    providers.save_settings(provider="codex-cli")
    asyncio.run(providers.choose())
    assert providers.instead is None
