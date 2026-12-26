"""Programs that run models on this Mac, against stand-ins: found by themselves, their context, pictures and long waits."""
import asyncio
import json

import pytest
from aiohttp import web
from aiohttp.test_utils import TestServer

import api
import claude_cli
import judge
import local
import providers
from test_api import env, events, run  # noqa: F401  env is a fixture
from test_claude_cli import MAIL, make_session
from test_plan import PlanClient

CLICK = '{"plan":[{"action":"click","target":"e1"}]}'
DONE = '{"done":true,"message":"ok"}'
SHOW = {"seer": {"capabilities": ["completion", "vision", "thinking"], "model_info": {"gemma4.context_length": 131072}},
        "reader": {"capabilities": ["completion"], "model_info": {"x.context_length": 20000}},
        "tiny": {"capabilities": ["completion"], "model_info": {"x.context_length": 8192}},
        "embed": {"capabilities": ["embedding"]}}


class Program:
    """Answers like the program `kind`; `replies` are the texts it writes."""

    def __init__(self, kind, *replies, **options):
        self.kind, self.replies, self.options, self.requests = kind, list(replies), options, []

    def get(self, path, body):
        if self.kind == "ollama":
            return {"/api/tags": {"models": [{"name": n, "digest": n} for n in self.options.get("models", ("reader", "tiny", "embed", "seer"))]},
                    "/api/show": SHOW[body["model"]] if path == "/api/show" else None}.get(path)
        if self.kind == "lmstudio":
            if path == "/api/v1/models/load":
                return {"status": "loaded"}
            loaded = [{"id": "a", "config": {"context_length": self.options["loaded"]}}] if self.options.get("loaded") else []
            return path == "/api/v1/models" and {"models": [
                {"type": "embedding", "key": "e"}, {"type": "llm", "key": "a", "display_name": "A", "max_context_length": 99999,
                                                    "loaded_instances": loaded, "capabilities": {"vision": True}}]}
        return {"/props": {"default_generation_settings": {"n_ctx": 40000}, "modalities": {"vision": False}},
                "/v1/models": {"data": [{"id": "/models/some.gguf"}]}}.get(path)

    async def handle(self, request):
        body = await request.json() if request.method == "POST" else None
        self.requests.append((request.path, body))
        if not request.path.endswith(("/api/chat", "/chat/completions")):
            d = self.get(request.path, body)
            return web.json_response(d or {"error": "no such path"}, status=200 if d else 404)
        r = web.StreamResponse()
        await r.prepare(request)
        text = self.replies.pop(0)
        if self.kind == "ollama":
            for part in ({"message": {"content": "", "thinking": "{hmm}"}}, {"message": {"content": text[:6]}}, {"message": {"content": text[6:]}},
                         {"message": {"content": ""}, "done": True, "prompt_eval_count": 100, "eval_count": 9}):
                await r.write((json.dumps(part) + "\n").encode())
        else:
            for e in events("openai", text) if text[0] == "{" else [{"choices": [{"delta": {"content": text}}]}]:
                await r.write(f"data: {json.dumps(e)}\n\n".encode())
        return r


def with_program(monkeypatch, program, scenario):
    async def main():
        app = web.Application(client_max_size=1 << 26)
        app.router.add_route("*", "/{tail:.*}", program.handle)
        s = TestServer(app)
        await s.start_server()
        for name in local.PROGRAMS:
            monkeypatch.setitem(local.PROGRAMS, name, {**local.PROGRAMS[name], "ports": (9, s.port) if name == program.kind else (9,)})
        try:
            return await scenario()
        finally:
            await s.close()
    local.shown.clear(), local.found.clear()
    return asyncio.run(asyncio.wait_for(main(), 20))


async def plan(name, model=None, text="click To"):
    s = make_session(MAIL)
    s.channel = PlanClient()
    s.channel.session = s
    s.model = (await providers.factory(name, model))(s)
    try:
        return s, await run(s, text)
    finally:
        await s.model.close()


def test_ollama_gets_a_context_that_holds_the_instructions(monkeypatch):
    p = Program("ollama", CLICK, '{"done":true,"outcome":"observed","message":"ok"}')

    async def scenario():
        state = await providers.state("ollama")
        assert (state["kind"], state["available"], state["model"]) == ("local", True, "seer")
        assert [m["id"] for m in local.found["ollama"]["models"]] == ["seer", "reader", "tiny"]
        return await plan("ollama")
    s, out = with_program(monkeypatch, p, scenario)
    assert out[-1] == {"type": "agent.message", "text": "ok"} and s.model.calls[0][2:] == (100, 9)
    first = next(b for path, b in p.requests if path == "/api/chat")
    assert first["options"]["num_ctx"] == local.CONTEXT and first["think"] is False and first["format"] == "json"
    assert first["messages"][0]["role"] == "system" and first["messages"][1]["images"]


def test_a_model_without_pictures_gets_none_from_the_start(monkeypatch):
    p = Program("ollama", '{"done":true,"outcome":"observed","message":"ok"}')
    s, out = with_program(monkeypatch, p, lambda: plan("ollama", "reader"))
    body = next(b for path, b in p.requests if path == "/api/chat")
    assert not any("images" in m for m in body["messages"]) and body["options"]["num_ctx"] == 20000 and "think" not in body


@pytest.mark.parametrize("program, name, model, says", [
    (Program("ollama"), "ollama", "tiny", "tiny runs with a context of 8192 tokens in Ollama. Moonwalk needs 16384 or more."),
    (Program("lmstudio", loaded=4096), "lmstudio", "a", "A runs with a context of 4096 tokens in LM Studio. Moonwalk needs 16384 or more."),
    (Program("ollama"), "ollama", "gone", "Ollama does not have gone."),
    (Program("ollama"), "lmstudio", "a", "LM Studio is not running. ")])
def test_says_why_a_model_cannot_be_used(monkeypatch, program, name, model, says):
    with pytest.raises(RuntimeError) as e:
        with_program(monkeypatch, program, lambda: providers.factory(name, model))
    assert str(e.value).startswith(says)


def test_lm_studio_loads_the_model_with_enough_context(monkeypatch):
    p = Program("lmstudio", '{"done":true,"outcome":"observed","message":"ok"}')
    s, out = with_program(monkeypatch, p, lambda: plan("lmstudio"))
    paths = [path for path, _ in p.requests]
    assert paths.index("/api/v1/models/load") < paths.index("/v1/chat/completions") and out[-1]["text"] == "ok"
    assert next(b for path, b in p.requests if path.endswith("load")) == {"model": "a", "context_length": local.CONTEXT}


def test_llama_server_and_its_judge(monkeypatch):
    p = Program("llama-server", '{"done":true,"outcome":"observed","message":"ok"}', "stop")

    async def scenario():
        s, out = await plan("llama-server")
        assert s.model.spare_judges == 0 and out[-1]["text"] == "ok"
        j = judge.AgentJudge(await providers.factory("llama-server"))
        assert await j.ask("", "stop") == ("stop", "")
        await j.close()
    with_program(monkeypatch, p, scenario)
    planned, judged = [b for path, b in p.requests if path == "/v1/chat/completions"]
    assert planned["response_format"] == {"type": "json_object"} and "response_format" not in judged
    assert judged["messages"][0]["content"] == judge.PROMPT


def test_a_full_context_starts_a_new_conversation_that_knows_the_old_one(monkeypatch):
    p = Program("llama-server", *['{"done":true,"outcome":"observed","message":"ok"}'] * 2)
    monkeypatch.setattr(api, "FULL", 0.01)

    async def scenario():
        s = make_session(MAIL)
        s.channel = PlanClient()
        s.channel.session = s
        s.model = (await providers.factory("llama-server"))(s)
        await run(s, "click To")
        await run(s, "click Send")
        await s.model.close()
    with_program(monkeypatch, p, scenario)
    second = [b for path, b in p.requests if path == "/v1/chat/completions"][1]["messages"]
    text = json.dumps(second[1]["content"])
    assert len(second) == 2 and claude_cli.HANDOVER[:40] in text and "click To" in text and "Send" in text


def test_a_program_that_does_not_run_or_has_no_model(monkeypatch):
    monkeypatch.setattr(local, "installed", lambda name: name == "ollama")

    async def scenario():
        return [(await providers.state(n))["reason"] for n in local.PROGRAMS]
    assert with_program(monkeypatch, Program("llama-server"), scenario)[:2] == [
        "Open Ollama.", "LM Studio is not installed. It runs models on this Mac without an account."]
    assert with_program(monkeypatch, Program("ollama", models=()), scenario)[0].startswith("Ollama has no model yet.")


def test_only_a_model_on_this_mac_may_take_minutes_for_its_first_word():
    async def scenario():
        out = []
        for base in ("http://localhost:5000/v1", "https://example.com/v1"):
            m = api.APIModel(make_session(MAIL), "openai-compatible", {**api.APIS["openai-compatible"], "base": base}, "m", "")
            c = await m.launch()
            out.append(c.http.timeout.sock_read)
            await c.wait()
        return out
    assert asyncio.run(scenario()) == [local.LOAD_S, 40]
