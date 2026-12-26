"""api.py and providers.py against a local HTTP server, fake CLIs and a fake Keychain. No network and no real keys.

MOONWALK_REAL_KEYCHAIN=1 also saves, reads and deletes one test item in the login Keychain."""
import asyncio
import json
import os
import sys
import time

import pytest
from aiohttp import web
from aiohttp.test_utils import TestClient, TestServer

import api
import claude_cli
import local
import providers
import server
from test_claude_cli import MAIL, FakeChannel, make_session, run
from test_plan import PlanClient

KEY = "test-key-123"
CLICK, DONE = '{"plan":[{"action":"click","target":"e1"}]}', '{"done":true,"message":"ok"}'


def events(wire, text):
    """A streamed reply in the service's format, with reasoning and usage."""
    obj = json.loads(text)
    if obj.get("done"):
        text = json.dumps({"outcome": "observed", **obj})
    a, b = text[:6], text[6:]
    if wire == "anthropic":
        return [{"type": "message_start", "message": {"usage": {"input_tokens": 3, "cache_read_input_tokens": 90,
                                                                "cache_creation_input_tokens": 7, "output_tokens": 1}}},
                {"type": "content_block_delta", "delta": {"type": "thinking_delta", "thinking": "{hmm}"}},
                {"type": "content_block_delta", "delta": {"type": "text_delta", "text": a}},
                {"type": "content_block_delta", "delta": {"type": "text_delta", "text": b}},
                {"type": "message_delta", "delta": {"stop_reason": "end_turn"}, "usage": {"output_tokens": 9}}]
    if wire == "gemini":
        return [{"candidates": [{"content": {"parts": [{"text": "{hmm}", "thought": True}, {"text": a}]}}]},
                {"candidates": [{"content": {"parts": [{"text": b}]}}],
                 "usageMetadata": {"promptTokenCount": 100, "candidatesTokenCount": 9}}]
    return [{"choices": [{"delta": {"role": "assistant", "content": None, "reasoning": "{hmm}"}}]},
            {"choices": [{"delta": {"content": a}}]}, *({"choices": [{"delta": {"content": b[i:i + 900]}}]} for i in range(0, len(b), 900)),
            {"choices": [], "usage": {"prompt_tokens": 100, "completion_tokens": 9}}]


class Service:
    """A fake API. `replies` are reply texts, (status, body) errors, or "hang"."""

    def __init__(self, wire, replies):
        self.wire, self.replies, self.requests, self.dropped = wire, list(replies), [], False

    async def handle(self, request):
        self.requests.append({"path": request.path_qs, "headers": dict(request.headers),
                              "body": await request.json() if request.method == "POST" else None})
        if request.method == "GET":
            if KEY not in "".join(request.headers.values()):
                return web.json_response({"error": {"message": "bad key sk-abc123"}}, status=401)
            return web.json_response({"data": [{"id": "m2"}, {"id": "m1"}, {"id": "text-only", "architecture": {
                "input_modalities": ["text"]}}]})
        reply = self.replies.pop(0)
        if isinstance(reply, tuple):
            return web.Response(status=reply[0], text=reply[1], headers={"Location": "http://127.0.0.1:9/"})
        r = web.StreamResponse(headers={"Content-Type": "text/event-stream"})
        await r.prepare(request)
        if reply == "hang":
            try:
                for _ in range(500):
                    await r.write(b": ping\n\n")
                    await asyncio.sleep(0.01)
            except (ConnectionError, asyncio.CancelledError):
                self.dropped = True
            return r
        data = "".join(f"event: x\r\ndata: {json.dumps(e)}\r\n\r\n" for e in events(self.wire, reply)) + "data: [DONE]\n\n"
        for i in range(0, len(data), 50):  # chunk borders fall inside lines
            await r.write(data[i:i + 50].encode())
        return r


async def serve(service):
    app = web.Application()
    app.router.add_route("*", "/{tail:.*}", service.handle)
    s = TestServer(app)
    await s.start_server()
    return s


@pytest.fixture(autouse=True)
def env(monkeypatch, tmp_path):
    async def observed(*args):
        return True
    monkeypatch.setattr(claude_cli.ClaudeCLI, "observe_after", observed)
    monkeypatch.setattr(claude_cli, "SETTLE_MAX_S", 0)
    monkeypatch.setenv("MOONWALK_CLAUDE_FRAMES", "1")
    for k in ("MOONWALK_CLAUDE_MODEL", "MOONWALK_CODEX_MODEL"):
        monkeypatch.delenv(k, raising=False)


def model_run(name, replies, model="m1", during=None, blind=None):
    """Run an instruction on provider `name` against a fake service; the model `blind` has refused pictures before. Returns (session, service, client messages)."""
    service = Service(api.APIS[name]["wire"], replies)
    s = make_session(MAIL)
    s.channel = PlanClient()
    s.channel.session = s

    async def scenario():
        http = await serve(service)
        spec = {**api.APIS[name], "base": f"http://127.0.0.1:{http.port}/v1"}
        api.refused[spec["base"], blind] = {"images": 1}
        s.model = api.APIModel(s, name, spec, model, KEY)
        try:
            return await (during(s, service) if during else run(s, "click To"))
        finally:
            await s.model.close()
            await http.close()
    return s, service, asyncio.run(scenario())


@pytest.mark.parametrize("name", list(api.APIS))
def test_streams_a_task(name):
    s, service, out = model_run(name, [CLICK, DONE])
    assert next(m for m in s.channel.sent if m["type"] == "computer.plan")["steps"][0]["target"] == "e1" and out[-1] == {"type": "agent.message", "text": "ok"}
    assert s.model.calls[0][2:] == (100, 9)
    first, second = service.requests
    body, wire = second["body"], api.APIS[name]["wire"]
    text = json.dumps(body)
    assert claude_cli.PLAN_PROMPT[:40] in text and "Last plan: p1 (1 steps): all steps ran and passed their checks" in text and "{hmm}" not in text
    if wire == "anthropic":
        assert second["headers"]["x-api-key"] == KEY and second["path"] == "/v1/messages"
        assert [m["role"] for m in body["messages"]] == ["user", "assistant", "user"]
        assert body["messages"][0]["content"][1]["source"]["media_type"] == "image/jpeg" and "temperature" not in body
    elif wire == "gemini":
        assert second["headers"]["x-goog-api-key"] == KEY and KEY not in second["path"]
        assert second["path"] == "/v1/models/m1:streamGenerateContent?alt=sse"
        assert [c["role"] for c in body["contents"]] == ["user", "model", "user"]
        assert body["contents"][0]["parts"][1]["inlineData"]["mimeType"] == "image/jpeg"
    else:
        assert second["headers"]["Authorization"] == f"Bearer {KEY}" and second["path"] == "/v1/chat/completions"
        assert [m["role"] for m in body["messages"]] == ["system", "user", "assistant", "user"] and body["stream"] is True
        assert body["messages"][1]["content"][1]["image_url"]["url"].startswith("data:image/jpeg;base64,")
        assert ("x-opencode-session" in second["headers"]) == (name == "opencode-go")


@pytest.mark.parametrize("name, says, key, sent", [
    ("anthropic", ["thinking.type.disabled is not supported for this model"], "thinking", [{"type": "disabled"}, {"type": "between_tools"}]),
    ("anthropic", ["thinking.type.disabled is not supported for this model", "thinking.type.between_tools is not supported"],
     "thinking", [{"type": "disabled"}, {"type": "between_tools"}, None]),
    ("anthropic", ["This model does not support the effort parameter."], "output_config", [{"effort": "low"}, None]),
    ("openai", ["Unrecognized request argument supplied: reasoning_effort"], "reasoning_effort", ["low", None]),
    ("gemini", ["Thinking level is not supported for this model."], "thinkingConfig", [{"thinkingLevel": "low"}, None])])
def test_a_setting_the_model_refuses_is_left_out_from_then_on(name, says, key, sent):
    async def during(s, service):
        await s.model.on_text("one")
        await s.model.on_text("two")
    replies = [(400, json.dumps({"error": {"message": m}})) for m in says]
    s, service, _ = model_run(name, [*replies, DONE, DONE], during=during)
    bodies = [r["body"].get("generationConfig", r["body"]) for r in service.requests]
    assert [b.get(key) for b in bodies] == [*sent, sent[-1]]
    assert s.channel.sent[-1] == {"type": "agent.message", "text": "ok"}


LISTS = {
    "openrouter": ({"data": [
        {"id": "a/old", "name": "A: Old", "created": 5, "description": "Reads pictures. And more.", "architecture": {"input_modalities": ["text", "image"]}},
        {"id": "a/blind", "name": "A: Blind", "created": 9, "architecture": {"input_modalities": ["text"]}},
        {"id": "a/new", "name": "A: New", "created": 7, "description": "x" * 200, "architecture": {"input_modalities": ["image"]}}]},
        [("a/new", "A: New", "x" * 99 + "…"), ("a/old", "A: Old", "Reads pictures.")]),
    "openai": ({"data": [{"id": "gpt-8", "created": 1}, {"id": "gpt-9-2027-01-02", "created": 8}, {"id": "gpt-9", "created": 7},
                         {"id": "text-embedding-9", "created": 9}, {"id": "gpt-9-realtime", "created": 9}, {"id": "gpt-image-3", "created": 9}]},
               [("gpt-9", "gpt-9", ""), ("gpt-8", "gpt-8", "")]),
    "anthropic": ({"data": [
        {"id": "claude-b-1", "display_name": "Claude B 1", "created_at": "2027-01-01T00:00:00Z", "capabilities": {"image_input": {"supported": True}}},
        {"id": "claude-b-2", "display_name": "Claude B 2", "created_at": "2027-02-01T00:00:00Z", "capabilities": None},
        {"id": "claude-t", "display_name": "Claude T", "created_at": "2027-03-01T00:00:00Z", "capabilities": {"image_input": {"supported": False}}}]},
        [("claude-b-2", "Claude B 2", ""), ("claude-b-1", "Claude B 1", "")]),
    "gemini": ({"models": [
        {"name": "models/gemini-7-a", "displayName": "Gemini 7 A", "supportedGenerationMethods": ["generateContent"]},
        {"name": "models/gemini-7.5-a", "displayName": "Gemini 7.5 A", "description": "Fast.", "supportedGenerationMethods": ["generateContent"]},
        {"name": "models/gemini-8-tts", "displayName": "Gemini 8 TTS", "supportedGenerationMethods": ["generateContent"]},
        {"name": "models/embed-9", "supportedGenerationMethods": ["embedContent"]}]},
        [("gemini-7.5-a", "Gemini 7.5 A", "Fast."), ("gemini-7-a", "Gemini 7 A", "")]),
    "cerebras": ({"data": [{"id": "z-1", "created": 0}, {"id": "a-9", "created": 0}]}, [("z-1", "z-1", ""), ("a-9", "a-9", "")])}


@pytest.mark.parametrize("name", LISTS)
def test_the_list_is_what_the_service_reports(name):
    answer, expect = LISTS[name]

    async def scenario():
        app = web.Application()

        async def reply(request):
            return web.json_response(answer)
        app.router.add_get("/{tail:.*}", reply)
        async with TestServer(app) as http:
            return await api.list_models({**api.APIS[name], "base": str(http.make_url("/v1"))}, KEY)
    assert [(m["id"], m["name"], m["description"]) for m in asyncio.run(scenario())] == expect


@pytest.mark.parametrize("reply, expect", [
    ((401, json.dumps({"error": {"message": f"Incorrect API key provided: {KEY} sk-ab***yz"}})), "check the API key"),
    ((429, "<html>"), "rate limit"), ((503, ""), "unavailable"), ((307, ""), "request refused (307)")])
def test_errors_do_not_show_the_key(reply, expect):
    _, service, out = model_run("openai", [reply])
    said = out[0].get("text") or out[0]["message"]
    assert len(out) == 1 and (out[0].get("problem") or out[0]["type"] == "error") and expect in said
    assert KEY not in said and "sk-" not in said and len(service.requests) == 1


def test_new_instruction_drops_the_request():
    async def during(s, service):
        s.instruct("first")
        while not service.requests:
            await asyncio.sleep(0.01)
        await asyncio.sleep(0.05)
        t0 = time.monotonic()
        s.instruct("forget this, second")
        await asyncio.wait_for(s.model_task, 3)
        took = time.monotonic() - t0
        while not service.dropped and time.monotonic() - t0 < 2:
            await asyncio.sleep(0.01)
        return took
    s, service, took = model_run("openai", ["hang", DONE], during=during)
    messages = service.requests[1]["body"]["messages"]
    assert took < 1 and service.dropped and [m["role"] for m in messages] == ["system", "user"]
    assert "Instruction: second" in messages[1]["content"][0]["text"] and '"Send"' in messages[1]["content"][0]["text"]
    assert s.channel.sent[-1] == {"type": "agent.message", "text": "ok"}


PAGE = "".join(f"<p id='p{i}'>{i * 7919 % 1000} trees</p>" for i in range(3000))  # about 75,000 characters
STEPS = [{"action": "click", "target": f"e{i}"} for i in range(3000)]


@pytest.mark.parametrize("steps", [
    [{"action": "say", "text": "Here it comes. " * 40}, {"action": "page", "title": "Trees", "how": "", "uses": [], "steps": [], "html": PAGE}],
    [{"action": "say", "text": "Here it comes. " * 40}, {"action": "create_artifact", "kind": "html", "title": "Trees", "content": PAGE}],
    [{"action": "clipboard_paste", "text": PAGE}],
    [{"action": "create_artifact", "kind": "html", "title": "Board", "content": PAGE[:6000] + '<div class="cell"></div>\n' * 225 + PAGE[:6000]}],
    [{"action": "page", "title": "Game", "how": "", "uses": [], "steps": [], "html": PAGE[:6000] + ("[" + "0," * 60 + "],\n") * 40 + PAGE[:6000]}]])
def test_a_long_page_or_text_is_not_cut(steps):
    reply = json.dumps({"plan": steps})

    async def during(s, service):
        return await s.model.call([{"type": "text", "text": "go"}])
    assert model_run("openai", [reply], during=during)[2] == reply and len(reply) > 10000


@pytest.mark.parametrize("reply", [
    {"plan": STEPS}, {"plan": [{"action": "say", "text": "and on " * 9000}]}, {"plan": [], "message": [" "] * 9000},
    {"message": PAGE[:1500] * 40},
    {"plan": [{"action": "page", "title": "", "how": "", "uses": [], "html": "<div class='c'></div>" * 4000}]}])
def test_a_reply_without_an_end_is_cut_and_asked_for_again(reply):
    async def during(s, service):
        with pytest.raises(claude_cli.CallStalled, match="no end after"):
            await s.model.call([{"type": "text", "text": "go"}])
        return await run(s, "click To")
    s, service, out = model_run("openai", [json.dumps(reply), DONE], during=during)
    assert out[-1] == {"type": "agent.message", "text": "ok"} and "no end after" not in json.dumps(service.requests[1]["body"])


def test_plan_mode_reuses_conversation():
    async def during(s, service):
        await s.model.on_text("one")
        await s.model.on_text("two")
    _, service, _ = model_run("openai", [DONE, DONE], during=during)
    messages = service.requests[1]["body"]["messages"]
    assert [m["role"] for m in messages] == ["system", "user", "assistant", "user"]
    text = messages[-1]["content"][0]["text"]
    assert "Instruction: two" in text and "unchanged" in text


@pytest.mark.parametrize("name", ["openai", "cerebras"])
def test_old_screenshots_are_dropped(monkeypatch, name):
    if name == "cerebras":  # its own cap: Cerebras refuses more than 10 images in a request
        assert api.APIS[name]["max_images"] == 10
        monkeypatch.setitem(api.APIS[name], "max_images", 2)
    else:
        monkeypatch.setattr(api, "MAX_IMAGES", 2)

    async def during(s, service):
        for i in range(4):
            s.frame = server.Frame(s.frame.image, time.monotonic(), s.frame.seq + 1)
            s.recent.append(s.frame)
            await s.model.on_text(f"go {i}")
    _, service, _ = model_run(name, [DONE] * 4, during=during)
    assert [json.dumps(r["body"]).count("image_url\":") for r in service.requests] == [1, 2, 1, 2]


def test_clean_key():
    assert api.clean_key("openai", " sk-proj-abc \n") == "sk-proj-abc"
    for name, bad in (("openai", ""), ("openai", "a b"), ("openai", "sk-ant-x"), ("anthropic", "AIzaX"), ("gemini", "sk-or-x")):
        with pytest.raises(ValueError):
            api.clean_key(name, bad)


@pytest.fixture
def clis(monkeypatch, tmp_path):
    """A PATH with only fake CLIs: claude signed out, codex signed in. The fake `security`
    keeps items in a file and logs its arguments."""
    d = tmp_path / "bin"
    d.mkdir()
    store = tmp_path / "keychain.json"

    def cli(name, code):
        (d / name).write_text(f"#!{sys.executable}\nimport json, os, sys\n{code}\n")
        (d / name).chmod(0o755)
    cli("claude", "print('{\"loggedIn\": false}'); sys.exit(1)")
    cli("codex", "print('Logged in using ChatGPT')")
    cli("security", f'''
p = {str(store)!r}
d = json.load(open(p)) if os.path.exists(p) else {{}}
open(p + ".argv", "a").write(" ".join(sys.argv) + "\\n")
a = sys.stdin.read().split() if sys.argv[1] == "-i" else sys.argv[1:]
name = a[a.index("-a") + 1]
if a[0] == "add-generic-password": d[name] = bytes.fromhex(a[a.index("-X") + 1]).decode()
elif name not in d: sys.exit(44)
elif a[0] == "find-generic-password": print(d[name])
else: del d[name]
json.dump(d, open(p, "w"))''')
    monkeypatch.setenv("PATH", str(d))
    monkeypatch.setattr(providers, "CLI_DIRS", [])
    return store


def test_detection_picks_the_first_signed_in(clis, monkeypatch):
    name, make = asyncio.run(providers.choose())
    assert name == "codex-cli" and make(make_session(MAIL)).model == "gpt-6.2-sol"
    states = {p: asyncio.run(providers.state(p)) for p in providers.IDS}
    assert [p for p, s in states.items() if s["available"]] == ["codex-cli"]
    assert states["claude-cli"]["reason"] == f"Open Terminal, type {clis.parent}/bin/claude auth login and press Return. Then come back here and click Use."
    assert states["openai"]["reason"] == "Add an API key"
    monkeypatch.setenv("MOONWALK_MODEL", "claude-cli")  # an explicit choice is not checked
    assert server.load_model()[0] == "claude-cli"


def test_starts_without_a_signed_in_planner(clis, monkeypatch):
    (clis.parent / "bin" / "codex").unlink()
    monkeypatch.delenv("MOONWALK_MODEL", raising=False)
    app = server.make_app()  # runs its own event loop

    async def scenario():
        async with TestClient(TestServer(app)) as c:
            assert (await (await c.get("/providers")).json())["current"]["id"] is None
            s = server.Session(None, app[server.MODEL]["make"])
            s.channel = FakeChannel()
            s.instruct("open Notes")
            await s.model_task
            return [m for m in s.channel.sent if m["type"] not in ("agent.status", "telemetry.updated")]
    said = "moonwalk needs an agent that does the thinking, such as Claude. Choose one in Settings, under Agent."
    assert asyncio.run(scenario()) == [{"type": "agent.message", "text": said}]


def test_the_sign_in_command_has_a_short_path(clis, monkeypatch):
    monkeypatch.setenv("HOME", str(clis.parent))
    assert "type ~/bin/claude auth login and" in asyncio.run(providers.state("claude-cli"))["reason"]


def test_says_how_to_get_an_agent_that_is_missing(clis):
    (clis.parent / "bin" / "claude").unlink()
    reason = asyncio.run(providers.state("claude-cli"))["reason"]
    assert reason == "Claude Code is not installed. Get it at claude.com/claude-code, then come back here and click Use."


class Planner(server.ScriptedModel):
    closed = 0

    async def close(self):
        self.closed += 1


def test_http(clis, tmp_path, monkeypatch):
    monkeypatch.setattr(local, "installed", lambda name: False)
    service = Service("openai", [DONE])

    async def scenario():
        remote = await serve(service)
        base = f"http://127.0.0.1:{remote.port}/v1"
        monkeypatch.setitem(api.APIS, "openai", {**api.APIS["openai"], "base": base})
        app = server.make_app(Planner)
        async with TestClient(TestServer(app)) as c:
            async def ask(method, path, status=200, **kw):
                r = await c.request(method, path, **kw)
                assert r.status == status, await r.text()
                return await r.json()
            s = server.Session(None, Planner)  # an open session
            s.channel, old = FakeChannel(), s.model
            app[server.SESSIONS].add(s)

            d = await ask("GET", "/providers")
            assert (d["current"]["id"], d["current"]["model"]) == ("test", None) and [p["id"] for p in d["providers"]] == [
                i for i in providers.IDS if i != "llama-server"]
            await ask("GET", "/providers", 403, headers={"Origin": "https://evil.example"})
            await ask("GET", "/providers", 403, headers={"Host": "evil.example:8765"})
            assert "sk-" not in (await ask("PUT", "/providers/openai/key", 409, json={"key": "wrong"}))["message"]
            assert not clis.exists() or "openai" not in json.loads(clis.read_text())
            await ask("POST", "/providers/select", 409, json={"id": "openai"})
            for bad in ({"id": "nope"}, {"id": 3}, []):
                await ask("POST", "/providers/select", 400, json=bad)
            await ask("PUT", "/providers/codex-cli/key", 400, json={"key": KEY})
            await ask("PUT", "/providers/nope/key", 404, json={"key": KEY})

            assert (await ask("PUT", "/providers/openai/key", json={"key": KEY}))["available"]
            assert [m["id"] for m in (await ask("GET", "/providers/openai/models"))["models"]] == ["m2", "m1"]
            assert (await ask("POST", "/providers/select", json={"id": "openai", "model": "m1"}))["model"] == "m1"
            assert [(m["id"], m.get("used")) for m in (await ask("GET", "/providers/openai/models"))["models"]] == [("m1", True), ("m2", None)]
            assert (await ask("POST", "/providers/select", json={"id": "openai", "model": "m2"}))["model"] == "m2"
            assert old.closed == 1 and isinstance(s.model, api.APIModel) and s.model.key == KEY
            assert s.channel.sent[-1] == {"type": "provider.changed", "id": "openai", "model": "m2"}
            await s.model.on_text("go")
            assert s.channel.sent[-1] == {"type": "agent.message", "text": "ok"}
            assert (await providers.choose())[0] == "openai" and providers.default_model("openai") == "m2"

            await ask("PUT", "/providers/openai-compatible/key", 400, json={"base_url": "http://example.com/v1"})
            await ask("PUT", "/providers/openai-compatible/key", 409, json={"base_url": base})
            await ask("PUT", "/providers/openai-compatible/key", json={"base_url": base + "/", "key": KEY})
            assert providers.api_spec("openai-compatible")["base"] == base
            assert not (await ask("DELETE", "/providers/openai/key"))["available"]
            await s.model.close()
            app[server.SESSIONS].clear()
        await remote.close()
    asyncio.run(scenario())
    assert KEY not in (clis.parent / "keychain.json.argv").read_text()  # arguments are visible to other processes
    assert KEY not in (tmp_path / "conf" / "providers.json").read_text()


@pytest.mark.skipif(not os.environ.get("MOONWALK_REAL_KEYCHAIN"), reason="set MOONWALK_REAL_KEYCHAIN=1 to use the Keychain")
def test_real_keychain(monkeypatch):
    monkeypatch.setattr(providers, "KEYCHAIN_SERVICE", "moonwalk.test")

    async def scenario():
        await providers.save_key("openai", "sk-test \"'$\\")
        await providers.save_key("openai", KEY)
        assert await providers.load_key("openai") == KEY
        await providers.delete_key("openai")
        assert await providers.load_key("openai") == ""
    asyncio.run(scenario())


def test_cerebras_config_and_key():
    spec = api.APIS["cerebras"]
    assert (spec["wire"], spec["base"]) == ("openai", "https://api.cerebras.ai/v1")
    assert api.clean_key("cerebras", " csk-abc \n") == "csk-abc"
    for name in ("openai", "anthropic"):
        with pytest.raises(ValueError, match="Cerebras"):
            api.clean_key(name, "csk-abc")
    with pytest.raises(ValueError):
        api.clean_key("cerebras", "sk-ant-abc")
    body = api.request(spec, "inkling-2-small", "s", [])[1]
    assert body["reasoning_effort"] == "low" and body["max_completion_tokens"] and body["stream_options"]["include_usage"]


def test_text_only_model_gets_no_images():
    _, service, out = model_run("cerebras", [CLICK, DONE], model="blind", blind="blind")
    assert out[-1] == {"type": "agent.message", "text": "ok"}
    text = json.dumps([r["body"] for r in service.requests])
    assert "image_url" not in text and "screenshots follow" not in text and "Instruction: click To" in text


def test_image_rejection_retries_text_only():
    rejected = (400, json.dumps({"message": "Content type 'image_url' is not supported by selected model. Only 'text' "
                                            "content type can be used.", "type": "invalid_request_error"}))

    async def during(s, service):
        await s.model.on_text("one")
        await s.model.on_text("two")  # the conversation goes on
    s, service, _ = model_run("cerebras", [rejected, DONE, DONE], during=during)
    bodies = [json.dumps(r["body"]) for r in service.requests]
    assert len(bodies) == 3 and "image_url" in bodies[0] and not any("image_url" in b for b in bodies[1:])
    assert s.model.text_only and s.channel.sent[-1] == {"type": "agent.message", "text": "ok"}


def test_cerebras_error_body_is_read():
    body = json.dumps({"message": "Tokens per minute limit exceeded csk-abc123", "type": "too_many_tokens_error"})
    _, _, out = model_run("cerebras", [(429, body)])
    assert out[0]["problem"] == "limit" and "Tokens per minute limit exceeded" in out[0]["text"]
    assert "csk-" not in out[0]["text"]


def test_change_of_model_in_the_same_conversation():
    async def during(s, service):
        await s.model.on_text("one")
        await s.change_model("m2", None)
        await s.model.on_text("two")
    s, service, _ = model_run("openai", [DONE, DONE], during=during)
    first, second = [r["body"] for r in service.requests]
    assert (first["model"], second["model"]) == ("m1", "m2") and s.model.resolved_model == "m2"
    assert second["messages"][:2] == first["messages"]


def test_a_change_from_a_text_only_model_sends_pictures_again():
    async def during(s, service):
        await s.model.on_text("one")
        await s.change_model("inkling-2-small", None)
        await s.model.on_text("two")
    _, service, _ = model_run("cerebras", [DONE, DONE], model="blind", blind="blind", during=during)
    assert ["image_url" in json.dumps(r["body"]) for r in service.requests] == [False, True]


def pictures(service):
    return [(r["body"]["model"], "image_url" in json.dumps(r["body"])) for r in service.requests]


def test_a_refused_text_only_model_leaves_the_old_one_its_pictures():
    async def during(s, service):
        s.on_refused = lambda *a: None
        await s.model.on_text("one")
        await s.change_model("blind", None)
        await s.model.on_text("two")
    _, service, _ = model_run("cerebras", [DONE, (404, '{"error":{"message":"no such model"}}'), DONE], model="inkling-2-small", blind="blind", during=during)
    assert pictures(service) == [("inkling-2-small", True), ("blind", False), ("inkling-2-small", True)]


def test_a_new_planner_for_the_kept_model_sends_pictures():
    """New jobs and sessions after a refusal: made for the refused text-only model, then given the kept one."""
    async def during(s, service):
        s.model = s.with_model(api.APIModel(s, s.model.name, s.model.api, "blind", KEY), "inkling-2-small")
        await s.model.on_text("one")
    _, service, _ = model_run("cerebras", [DONE], blind="blind", during=during)
    assert pictures(service) == [("inkling-2-small", True)]


def test_a_model_learned_to_be_text_only_stays_so_and_no_other():
    rejected = (400, '{"message":"Content type \'image_url\' is not supported by selected model."}')

    async def during(s, service):
        for model in ("m1", "m2", "m1"):
            await s.change_model(model, None)
            await s.model.on_text("go")
    _, service, _ = model_run("cerebras", [rejected, DONE, DONE, DONE], during=during)
    assert pictures(service) == [("m1", True), ("m1", False), ("m2", True), ("m1", False)]


def test_a_refused_model_goes_back_to_the_one_before():
    said = []

    async def during(s, service):
        s.on_refused = lambda *a: said.append(a[:3])
        await s.model.on_text("one")
        await s.change_model("gone", None)
        await s.model.on_text("two")
    s, service, out = model_run("openai", [DONE, (404, '{"error":{"message":"no such model"}}'), DONE], during=during)
    assert [r["body"]["model"] for r in service.requests] == ["m1", "gone", "m1"]
    assert said == [("openai", "gone", "m1")] and s.channel.sent[-1] == {"type": "agent.message", "text": "ok"}


def test_the_routes_change_the_model_and_say_when_it_is_refused(clis, monkeypatch):
    service = Service("openai", [DONE, DONE, (404, '{"error":{"message":"no such model"}}'), DONE])

    async def scenario():
        remote = await serve(service)
        monkeypatch.setitem(api.APIS, "openai", {**api.APIS["openai"], "base": f"http://127.0.0.1:{remote.port}/v1"})
        app = server.make_app(Planner)
        async with TestClient(TestServer(app)) as c:
            async def select(model):
                r = await c.post("/providers/select", json={"id": "openai", "model": model})
                assert r.status == 200, await r.text()
            await providers.save_key("openai", KEY)
            s = make_session(MAIL)
            s.model, s.channel, s.on_refused = Planner(s), PlanClient(), app[server.REFUSED]
            s.channel.session = s
            app[server.SESSIONS].add(s)
            await select("m1")
            planner = s.model
            await s.model.on_text("one")
            await select("m2")
            await s.model.on_text("two")
            await select("gone")
            await s.model.on_text("three")
            current = (await (await c.get("/providers")).json())["current"]
            app[server.SESSIONS].clear()
            await s.model.close()
        await remote.close()
        return s, planner, current
    s, planner, current = asyncio.run(scenario())
    bodies = [r["body"] for r in service.requests if r["body"]]
    assert [b["model"] for b in bodies] == ["m1", "m2", "gone", "m2"] and s.model is planner
    assert "Instruction: one" in bodies[-1]["messages"][1]["content"][0]["text"]
    assert [m["problem"] for m in s.channel.sent if m.get("problem")] == ["OpenAI API did not accept gone, so m2 stays in use."]
    assert (current["model"], current["resolved"], providers.default_model("openai")) == ("m2", "m2", "m2")


def test_a_service_goes_into_use_when_a_model_is_picked(clis, monkeypatch):
    service = Service("openai", [])

    async def scenario():
        remote = await serve(service)
        monkeypatch.setitem(api.APIS, "openai", {**api.APIS["openai"], "base": f"http://127.0.0.1:{remote.port}/v1"})
        app = server.make_app(Planner)
        async with TestClient(TestServer(app)) as c:
            async def ask(method, path, **kw):
                r = await c.request(method, path, **kw)
                return r.status, await r.json()

            async def select(**body):
                status, d = await ask("POST", "/providers/select", json={"id": "openai", **body})
                return status, d.get("model"), d.get("message")

            def problem(answer):
                return next(p for p in answer[1]["providers"] if p["id"] == "openai")["problem"]
            s = server.Session(None, Planner)
            s.channel, old = FakeChannel(), s.model
            app[server.SESSIONS].add(s)
            status, d = await ask("PUT", "/providers/openai/key", json={"key": KEY})
            assert (status, d["available"], d["model"]) == (200, True, None)
            status, d = await ask("GET", "/providers/openai/models")
            assert ([m["id"] for m in d["models"]], d["current"], d["problem"]) == (["m2", "m1"], None, "")
            assert await select() == (409, None, "Choose a model.")
            assert (await ask("GET", "/providers"))[1]["current"]["id"] == "test" and s.model is old and not old.closed
            assert await select(model="m1") == (200, "m1", None)
            assert isinstance(s.model, api.APIModel) and old.closed
            assert await select() == (200, "m1", None)  # saved: needs no pick
            claude_cli.outs["openai"] = claude_cli.AgentOut("openai", "signed_out", "key refused")
            assert problem(await ask("GET", "/providers")) == "signed_out"
            old = s.model
            await ask("PUT", "/providers/openai/key", json={"key": KEY + "2"})
            assert problem(await ask("GET", "/providers")) is None
            assert s.model is not old and (s.model.key, s.model.model) == (KEY + "2", "m1")
            await s.model.close()
            app[server.SESSIONS].clear()
        await remote.close()
    asyncio.run(scenario())


def test_a_service_whose_models_cannot_be_loaded_says_so(clis, monkeypatch):
    async def scenario():
        remote = await serve(Service("openai", []))
        monkeypatch.setitem(api.APIS, "openai", {**api.APIS["openai"], "base": f"http://127.0.0.1:{remote.port}/v1"})
        await providers.save_key("openai", "refused")
        async with TestClient(TestServer(server.make_app(Planner))) as c:
            says = "The models of OpenAI API could not be loaded. Try again."
            r = await c.post("/providers/select", json={"id": "openai"})
            assert (r.status, (await r.json())["message"]) == (409, says)
            assert await (await c.get("/providers/openai/models")).json() == {"models": [], "current": None, "problem": says}
        await remote.close()
    asyncio.run(scenario())


def test_a_saved_service_without_a_model_does_not_stop_the_start(clis):
    async def scenario():
        await providers.save_key("openai", KEY)
        providers.save_settings(provider="openai")
        return (await providers.choose())[0]
    assert asyncio.run(scenario()) == "codex-cli"
