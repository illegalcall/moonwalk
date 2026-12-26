"""API-key planners over streaming HTTP: OpenRouter, OpenAI, Anthropic, Gemini, Cerebras, OpenCode Go and any
OpenAI-compatible endpoint, and the programs of local.py, with claude_cli's prompts and parsing. Keys come from providers.py, which keeps them
in the Keychain."""
import asyncio
import json
import re
import time
import uuid
from datetime import datetime
from urllib.parse import urlsplit

import aiohttp

import local
from claude_cli import REFUSED, CallStalled, ClaudeCLI, Interrupted, agent_out, handover_text, still_writing

MAX_IMAGES = 12  # screenshots kept in the conversation; all but the newest turn's go at once, to keep the cache prefix
TIMEOUT = aiohttp.ClientTimeout(total=None, sock_connect=10, sock_read=40)
LOCAL_TIMEOUT = aiohttp.ClientTimeout(total=None, sock_connect=10, sock_read=local.LOAD_S)  # it may load the model first
FULL = 0.7  # part of a model's context after which the next turn starts a new conversation

# wire: request and stream format. base: endpoint. check: GET path that needs a valid key. models: GET path listing models.
APIS = {
    "openrouter": {"title": "OpenRouter", "wire": "openai", "base": "https://openrouter.ai/api/v1", "check": "/key",
                   "models": "/models?input_modalities=image&sort=newest", "prefix": "sk-or-",
                   "extra": {"reasoning": {"effort": "low"}}},
    "openai": {"title": "OpenAI API", "wire": "openai", "base": "https://api.openai.com/v1", "check": "/models",
               "models": "/models", "extra": {"reasoning_effort": "low"}},
    "anthropic": {"title": "Claude API", "wire": "anthropic", "base": "https://api.anthropic.com/v1",
                  "check": "/models?limit=1000", "models": "/models?limit=1000", "prefix": "sk-ant-"},
    "gemini": {"title": "Gemini API", "wire": "gemini", "base": "https://generativelanguage.googleapis.com/v1beta",
               "check": "/models?pageSize=1000", "models": "/models?pageSize=1000", "prefix": "AIza"},
    "cerebras": {"title": "Cerebras", "wire": "openai", "base": "https://api.cerebras.ai/v1", "check": "/models",
                 "models": "/models", "prefix": "csk-",
                 # Cerebras counts max_completion_tokens against the tokens-per-minute limit; without it a request
                 # reserves the model's whole output limit and the second call in a minute is refused.
                 "extra": {"reasoning_effort": "low", "max_completion_tokens": 2048}, "max_images": 10},
    "opencode-go": {"title": "OpenCode Go", "wire": "openai", "base": "https://opencode.ai/inference/go/openai/v1",
                    "check": "https://opencode.ai/inference/go/v1/usage", "models": "https://opencode.ai/inference/go/v1/models"},
    "openai-compatible": {"title": "OpenAI-compatible endpoint", "wire": "openai", "check": "/models",
                          "models": "/models", "key_optional": True},
}
# Settings some models refuse, and the word in the refusal that names each.
OPTIONAL = {"thinking": "thinking", "output_config": "effort", "thinkingConfig": "thinking", "reasoning_effort": "reasoning",
            "reasoning": "reasoning", "response_format": "response_format", "max_completion_tokens": "max_completion_tokens"}
LOCAL = ("localhost", "127.0.0.1", "::1")
refused = {}  # (endpoint, model) -> {setting: how many of its values the model refused, "images": 1}


def clean_key(name, key):
    """The key without surrounding space. Raises ValueError for one that cannot be this provider's."""
    key = (key or "").strip()
    if not key or not all(33 <= ord(c) <= 126 for c in key):
        raise ValueError("That does not look like an API key.")
    for other, api in APIS.items():
        if api.get("prefix") and key.startswith(api["prefix"]) and other != name and name != "openai-compatible":
            raise ValueError(f"That is a key for {api['title']}.")
    return key


def headers(api, key):
    if api["wire"] == "anthropic":
        return {"x-api-key": key, "anthropic-version": "2026-10-21"}
    if api["wire"] == "gemini":
        return {"x-goog-api-key": key}
    return {"Authorization": f"Bearer {key}"} if key else {}


def describe_error(api, status, body, key):
    why = {401: "check the API key", 402: "no access or not enough credit", 403: "the key has no access",
           404: "unknown model or endpoint", 429: "rate limit or quota reached"}.get(
               status, "the service is unavailable" if status >= 500 else f"request refused ({status})")
    try:
        error = json.loads(body)
        error = error[0] if isinstance(error, list) else error
        nested = error.get("error") if isinstance(error, dict) else None
        detail = str((nested if isinstance(nested, dict) else error)["message"])
    except (ValueError, KeyError, TypeError, IndexError):
        detail = ""
    if key:
        detail = detail.replace(key, "…")
    detail = re.sub(r"\S*(csk-|sk-|AIza)\S*", "…", detail)[:200]  # OpenAI repeats part of a wrong key
    return f"{api['title']}: {why}" + (f" ({detail})" if detail else "")


async def get(http, api, path, key):
    """GET a JSON document. Redirects are not followed, so the key never goes to another host."""
    url = path if path.startswith("http") else api["base"] + path
    try:
        async with http.get(url, headers=headers(api, key), allow_redirects=False) as r:
            body = await r.text()
            if r.status != 200:
                raise RuntimeError(describe_error(api, r.status, body, key))
            return json.loads(body)
    except (aiohttp.ClientError, TimeoutError, ValueError) as e:
        raise RuntimeError(f"{api['title']}: could not be reached ({type(e).__name__})") from None


async def check_key(api, key):
    """Raises RuntimeError unless the service accepts the key. Sends no prompt and no screenshot."""
    async with aiohttp.ClientSession(timeout=aiohttp.ClientTimeout(total=12)) as http:
        await get(http, api, api["check"], key)


# Models for something else than chat, by their ids: OpenAI, Gemini and Cerebras do not say what a model is for.
NOT_CHAT = re.compile(r"(^|[-/.])(embed\w*|whisper|tts|audio|speech|realtime|live|transcri\w*|moderation|dall|sora|image|imagen|veo|rerank\w*|decision)\b")
DATED = re.compile(r"-(\d{4}-\d\d-\d\d|\d{8})$")


def model_entry(m):
    """(entry, time it came out or 0) of a model in a service's list, None for one that cannot read pictures or chat."""
    name = m.get("displayName") or m.get("display_name") or ("" if "displayName" in m or "id" not in m else m.get("name"))
    model = m.get("id") or m["name"].removeprefix("models/")
    inputs = (m.get("architecture") or {}).get("input_modalities") or (m.get("modalities") or {}).get("input")
    pictures = ((m.get("capabilities") or {}).get("image_input") or {}).get("supported")
    if pictures is False or inputs and "image" not in inputs or not inputs and NOT_CHAT.search(model) \
            or "generateContent" not in m.get("supportedGenerationMethods", ["generateContent"]):
        return None
    at = m.get("created") or m.get("created_at") or 0
    if isinstance(at, str):
        at = datetime.fromisoformat(at).timestamp()
    description = re.split(r"(?<=[.!?])\s", (m.get("description") or "").strip())[0]
    return {"id": model, "name": name or model, "description": description if len(description) <= 100 else description[:99] + "…"}, at


async def list_models(api, key):
    """The service's models that take pictures, or do not say so, the newest first; in its own order where it gives no dates."""
    async with aiohttp.ClientSession(timeout=aiohttp.ClientTimeout(total=12)) as http:
        d = await get(http, api, api["models"], key)
    found = [e for m in d.get("models" if api["wire"] == "gemini" else "data") or [] if (e := model_entry(m))]
    if api["wire"] == "gemini":  # no dates, but versions
        found = [(e, float(v[0]) if (v := re.findall(r"-(\d+(?:\.\d+)?)(?=-|$)", e["id"])) else 0) for e, _ in found]
    ids = {e["id"] for e, _ in found}
    return [e for e, at in sorted(found, key=lambda f: -f[1]) if e["id"] == (short := DATED.sub("", e["id"])) or short not in ids]


IMAGE_REJECTED = re.compile(r"image_url|image.{0,40}not supported|does not support.{0,20}image|only 'text' content", re.I)


def strip_image_blocks(blocks):
    """Keep only text blocks, dropping the screenshot-count hint that accompanied stripped images."""
    out = [{"type": "text", "text": re.sub(r"\n\d+ screenshots follow[^\n]*", "", b["text"])}
           for b in blocks if b["type"] == "text"]
    return out or [{"type": "text", "text": ""}]


def request(api, model, system, history):
    """(path, JSON body) for one streamed reply. `history` is [(role, [Anthropic content blocks])]."""
    no = refused.get((api["base"], model), {})

    def setting(key, *values):
        """The first value the model did not refuse, if there is one."""
        return {key: values[no.get(key, 0)]} if no.get(key, 0) < len(values) else {}
    if no.get("images"):
        history = [(role, blocks if role == "assistant" else strip_image_blocks(blocks)) for role, blocks in history]
    if api["wire"] == "anthropic":
        body = {"model": model, "max_tokens": 16000, "stream": True, "cache_control": {"type": "ephemeral"},
                "system": [{"type": "text", "text": system, "cache_control": {"type": "ephemeral"}}],
                **setting("output_config", {"effort": "low"}),
                **setting("thinking", {"type": "disabled"}, {"type": "between_tools"}),  # both mean none here; else it thinks
                "messages": [{"role": role, "content": blocks} for role, blocks in history]}
        return "/messages", body
    if api["wire"] == "gemini":
        def part(b):
            return {"text": b["text"]} if b["type"] == "text" else {
                "inlineData": {"mimeType": b["source"]["media_type"], "data": b["source"]["data"]}}
        return f"/models/{model}:streamGenerateContent?alt=sse", {
            "systemInstruction": {"parts": [{"text": system}]},
            "contents": [{"role": "model" if role == "assistant" else "user", "parts": [part(b) for b in blocks]}
                         for role, blocks in history],
            "generationConfig": setting("thinkingConfig", {"thinkingLevel": "low"})}

    if api["wire"] == "ollama":
        def message(role, blocks):
            pictures = [b["source"]["data"] for b in blocks if b["type"] == "image"]
            return {"role": role, "content": "\n".join(b["text"] for b in blocks if b["type"] == "text"),
                    **({"images": pictures} if pictures else {})}
        return "/api/chat", {"model": model, "stream": True, **api["extra"],
                             "messages": [{"role": "system", "content": system}] + [message(*m) for m in history]}

    def content(role, blocks):
        if role == "assistant":
            return blocks[0]["text"]
        return [{"type": "text", "text": b["text"]} if b["type"] == "text" else {"type": "image_url", "image_url": {
            "url": f"data:{b['source']['media_type']};base64,{b['source']['data']}"}} for b in blocks]
    extra = {k: v for key, value in api.get("extra", {}).items() for k, v in setting(key, value).items()}
    return "/chat/completions", {
        "model": model, "stream": True, "stream_options": {"include_usage": True}, **extra,
        "messages": [{"role": "system", "content": system}] + [{"role": r, "content": content(r, b)} for r, b in history]}


def read_event(wire, e, usage):
    """Text in one stream event; token counts go into `usage`. Raises RuntimeError if the service reports an error."""
    if e.get("error"):
        raise RuntimeError(str(e["error"].get("message") if isinstance(e["error"], dict) else e["error"])[:200])
    if wire == "anthropic":
        u = (e.get("message") or {}).get("usage") or e.get("usage") or {}
        if "input_tokens" in u:
            cached = u.get("cache_read_input_tokens") or 0
            usage["cachedInputTokens"] = cached
            usage["inputTokens"] = (u["input_tokens"] or 0) + cached + (u.get("cache_creation_input_tokens") or 0)
        if "output_tokens" in u:
            usage["outputTokens"] = u["output_tokens"]
        delta = e.get("delta") or {}
        if delta.get("stop_reason") == "refusal":
            raise RuntimeError("the model declined this request")
        return delta.get("text", "") if delta.get("type") == "text_delta" else ""
    if wire == "gemini":
        if u := e.get("usageMetadata"):
            usage.update(inputTokens=u.get("promptTokenCount"), cachedInputTokens=u.get("cachedContentTokenCount", 0),
                         outputTokens=u.get("candidatesTokenCount"), reasoningOutputTokens=u.get("thoughtsTokenCount", 0))
        if reason := (e.get("promptFeedback") or {}).get("blockReason"):
            raise RuntimeError(f"the model declined this request ({reason})")
        parts = [p for c in (e.get("candidates") or [])[:1] for p in (c.get("content") or {}).get("parts") or []]
        return "".join(p.get("text", "") for p in parts if not p.get("thought"))
    if wire == "ollama":
        if e.get("done"):
            usage.update(inputTokens=e.get("prompt_eval_count"), outputTokens=e.get("eval_count"))
        return (e.get("message") or {}).get("content") or ""
    if u := e.get("usage"):
        usage.update(inputTokens=u.get("prompt_tokens"), outputTokens=u.get("completion_tokens"),
                     cachedInputTokens=(u.get("prompt_tokens_details") or {}).get("cached_tokens", 0),
                     reasoningOutputTokens=(u.get("completion_tokens_details") or {}).get("reasoning_tokens", 0))
    return "".join((c.get("delta") or {}).get("content") or "" for c in (e.get("choices") or [])[:1])


class Connection:
    """The HTTP session, standing in for the CLI process ClaudeCLI keeps. Its connections stay open between calls."""
    returncode = None

    def __init__(self, timeout=TIMEOUT):
        self.http = aiohttp.ClientSession(timeout=timeout)

    def terminate(self):
        pass

    async def wait(self):
        await self.http.close()


class APIModel(ClaudeCLI):
    persists = False  # the messages are kept in this process
    long_edge = 1568
    webp = False
    api = {"base": ""}  # until __init__ sets it
    json_only = True  # the judge's planner answers in words

    def __init__(self, session, name, api, model, key):
        super().__init__(session)
        self.name, self.api, self.model, self.key = name, api, model, key
        self.resolved_model = model
        self.session_id = str(uuid.uuid4())
        self.messages, self.turn_task, self.aborted = [], None, False
        if api.get("context"):
            self.handover_chars = api["context"] // 3
        if api.get("pictures") is False:
            refused.setdefault((api["base"], model), {})["images"] = 1

    @property
    def spare_judges(self):
        """Further questions of the judge may run at once, but not on this Mac, where they would slow the plan."""
        return 0 if self.on_this_mac else 2

    @property
    def on_this_mac(self):
        return urlsplit(self.api["base"]).hostname in LOCAL

    @property
    def text_only(self):
        """Read from the model in use, however it was set."""
        return bool(self.refused_by(self.model).get("images"))

    @property
    def frames(self):
        return 0 if self.text_only else self.all_frames

    @frames.setter
    def frames(self, n):
        if not self.text_only:
            self.all_frames = n

    def refused_by(self, model):
        return refused.get((self.api["base"], model), {}) if model else {}

    async def change_model(self, model):
        """The next request names `model`, and takes the conversation along."""
        self.fallback, self.model = self.fallback or self.model, model
        if not (self.inflight and not self.inflight.done()):
            self.resolved_model = model
        self.cache.clear()  # plans another model wrote

    async def launch(self):
        connection = Connection(LOCAL_TIMEOUT if self.on_this_mac else TIMEOUT)
        if load := self.api.get("load"):
            try:
                async with connection.http.post(load[0], json=load[1]) as r:
                    if r.status != 200:
                        raise RuntimeError(describe_error(self.api, r.status, await r.text(), ""))
            except BaseException as e:
                await connection.wait()
                if isinstance(e, (aiohttp.ClientError, TimeoutError)):
                    raise RuntimeError(f"{self.api['title']}: {self.model} could not be loaded ({type(e).__name__})") from None
                raise
        return connection

    def abort(self):
        self.aborted = True
        if self.turn_task:
            self.turn_task.cancel()

    async def call(self, content, on_delta=None):
        self.aborted = False
        if self.proc is None:
            self.start(prime=False)
        connection = await self.proc
        images = sum(b["type"] == "image" for _, blocks in self.messages + [("user", content)] for b in blocks)
        if images > self.api.get("max_images", MAX_IMAGES):
            self.messages = [(role, [b for b in blocks if b["type"] != "image"]) for role, blocks in self.messages]
        self.messages.append(("user", content))
        self.marks.setdefault("request", time.monotonic())
        self.s.vlog("call")
        if self.aborted:
            self.messages.pop()
            raise Interrupted(f"{self.name} request cancelled")
        self.turn_task = asyncio.ensure_future(self.stream(connection.http, on_delta))
        try:
            reply = await self.turn_task
        except BaseException as e:
            self.messages.pop()  # two user turns in a row are an error for some of the services
            if self.aborted and isinstance(e, asyncio.CancelledError):
                raise Interrupted(f"{self.name} request cancelled") from None
            raise
        finally:
            self.turn_task = None
        self.unsent, self.fallback = None, self.resolved_model
        self.messages.append(("assistant", [{"type": "text", "text": reply or "(empty)"}]))
        if self.api.get("context") and self.size() > FULL * self.api["context"]:
            print(f"{self.name} context: about {self.size()} of {self.api['context']} tokens, the next turn starts a new conversation", flush=True)
            self.messages, self.handover = [], self.cut_handover(handover_text(self.log))
            self.sent_ax_version, self.sent_hotkeys, self.sent_windows = None, [], []
        return reply

    def size(self):
        """The conversation in tokens, about: the programs count differently, and some leave out what they had cached."""
        blocks = [b for _, bs in self.messages for b in bs]
        return (len(self.system_prompt()) + sum(len(b.get("text", "")) for b in blocks)) // 3 + 1500 * sum(b["type"] == "image" for b in blocks)

    def refusal(self, answer, body):
        """What a request was refused for, if the model can do without it."""
        sent = {**body, **body.get("generationConfig", {})}
        if IMAGE_REJECTED.search(answer) and not self.refused_by(self.resolved_model).get("images") \
                and any(b["type"] == "image" for _, bs in self.messages for b in bs):
            return "images"
        return next((k for k, word in OPTIONAL.items() if k in sent and word in answer.lower()), None)

    async def stream(self, http, on_delta):
        extra = {"x-opencode-session": self.session_id} if self.name == "opencode-go" else {}
        t0, token_at, reply, usage = time.monotonic(), None, "", {}
        try:
            while True:
                self.resolved_model = self.model
                path, body = request(self.api, self.model, self.system_prompt(), self.messages)
                if not self.json_only:
                    body.pop("format", None), body.pop("response_format", None)
                async with http.post(self.api["base"] + path, json=body, headers=headers(self.api, self.key) | extra,
                                     allow_redirects=False) as r:
                    if r.status != 200:
                        text_body = await r.text()
                        if r.status == 400 and (no := self.refusal(text_body, body)):
                            known = refused.setdefault((self.api["base"], self.resolved_model), {})
                            known[no] = known.get(no, 0) + 1
                            print(f"{self.name} {self.resolved_model}: {no} refused, trying without", flush=True)
                            continue
                        err = describe_error(self.api, r.status, text_body, self.key)
                        self.record_call_error(t0, "error", err)
                        if r.status in REFUSED and self.resolved_model == self.model and self.go_back(err):
                            raise CallStalled("the model was refused")
                        if r.status == 401:
                            raise agent_out(self.name, "signed_out", err)
                        if r.status in (402, 429):
                            wait = r.headers.get("Retry-After", "")
                            raise agent_out(self.name, "limit", err, time.time() + int(wait) if wait.isdigit() else None)
                        raise RuntimeError(err)
                    async for line in lines(r.content):
                        if self.api["wire"] == "ollama":  # one JSON object in each line
                            line = f"data:{line}" if line else ""
                        if not line.startswith("data:") or line[5:].strip() == "[DONE]":
                            continue
                        try:
                            text = read_event(self.api["wire"], json.loads(line[5:]), usage)
                        except RuntimeError as e:
                            err = f"{self.api['title']}: {e}"
                            self.record_call_error(t0, "error", err)
                            raise RuntimeError(err) from None
                        if text:
                            token_at = token_at or time.monotonic()
                            self.marks.setdefault("token", token_at)
                            reply += text
                            try:
                                still_writing(reply, text)
                            except CallStalled as e:
                                self.record_call_error(t0, "stalled", str(e))
                                raise
                            if on_delta:
                                on_delta(text)
                    break
        except asyncio.CancelledError:
            self.record_call_error(t0, "interrupted", f"{self.name} request cancelled")
            raise
        except (aiohttp.ClientError, TimeoutError) as e:
            err = f"{self.api['title']}: connection failed ({type(e).__name__})"
            self.record_call_error(t0, "error", err)
            if self.on_this_mac and isinstance(e, aiohttp.ClientConnectorError):
                raise agent_out(self.name, "not_running", err) from None
            raise RuntimeError(err) from None
        self.log_call(t0, token_at, time.monotonic(), reply, usage)
        return reply


async def lines(content):
    """Lines of a response of any length; StreamReader.readline refuses those over its buffer limit."""
    buf = b""
    async for chunk in content.iter_any():
        *full, buf = (buf + chunk).split(b"\n")
        for line in full:
            yield line.decode(errors="replace").rstrip("\r")
    if buf:
        yield buf.decode(errors="replace")
