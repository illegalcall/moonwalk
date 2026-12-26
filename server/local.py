"""Programs that run models on this Mac: which of them run, their models, and how api.py talks to each. No key."""
import asyncio
import os
import shutil

import aiohttp

LOOK_S = 2
CONTEXT = 32768  # tokens asked for; the planner's instructions take about 9000
LEAST = 16384  # fewer do not hold the instructions, a screen and a few turns
LOAD_S = 300

PROGRAMS = {
    "ollama": {"title": "Ollama", "ports": (11434,), "app": "Ollama", "cli": "ollama", "page": "https://ollama.com/download",
               "models": "https://ollama.com/search?c=vision"},
    "lmstudio": {"title": "LM Studio", "ports": (1234,), "app": "LM Studio", "cli": "lms", "page": "https://lmstudio.ai/download",
                 "models": "https://lmstudio.ai/models"},
    "llama-server": {"title": "llama.cpp", "ports": (8080, 9931), "app": None, "cli": "llama-server",
                     "page": "https://github.com/ggml-org/llama.cpp", "models": "https://github.com/ggml-org/llama.cpp"},
}
found = {}  # program -> what the last look() saw, for those that run
shown = {}  # (model, digest) -> Ollama's details of it


async def read_ollama(call):
    async def entry(m):
        key = m["name"], m.get("digest")
        d = shown[key] = shown.get(key) or await call("/api/show", {"model": m["name"]})
        can = d.get("capabilities") or ["completion"]
        context = next((v for k, v in (d.get("model_info") or {}).items() if k.endswith(".context_length")), None)
        quiet = "thinking" in can and False in ((d.get("thinking") or {}).get("values") or [False])
        return "completion" in can and {"id": m["name"], "pictures": "vision" in can, "context": min(CONTEXT, context or CONTEXT),
                                        "quiet": quiet}
    return [e for e in await asyncio.gather(*map(entry, (await call("/api/tags"))["models"])) if e]


async def read_lmstudio(call):
    d = await call("/api/v1/models")
    out = []
    for m in d.get("models") or d.get("data") or []:
        if m.get("type") == "llm":
            loaded = [(i.get("config") or {}).get("context_length") for i in m.get("loaded_instances") or []]
            out.append({"id": m["key"], "name": m.get("display_name") or m["key"], "loaded": bool(loaded),
                        "pictures": bool((m.get("capabilities") or {}).get("vision")),
                        "context": loaded[0] if loaded else min(CONTEXT, m.get("max_context_length") or CONTEXT)})
    return sorted(out, key=lambda m: not m["loaded"])


async def read_llama(call):
    props = await call("/props")
    if "default_generation_settings" not in props:
        raise ValueError("another program")
    pictures = bool((props.get("modalities") or {}).get("vision"))
    return [{"id": m["id"], "name": os.path.basename(m["id"]).removesuffix(".gguf"), "pictures": pictures,
             "context": props["default_generation_settings"].get("n_ctx")} for m in (await call("/v1/models"))["data"]]


READ = {"ollama": read_ollama, "lmstudio": read_lmstudio, "llama-server": read_llama}


async def look(name):
    """{"base", "models"} of the program when it runs, else None. A port nothing listens on answers at once."""
    async with aiohttp.ClientSession(timeout=aiohttp.ClientTimeout(total=LOOK_S)) as http:
        for port in PROGRAMS[name]["ports"]:
            base = f"http://127.0.0.1:{port}"

            async def call(path, body=None):
                async with http.request("POST" if body else "GET", base + path, json=body, allow_redirects=False) as r:
                    r.raise_for_status()
                    return await r.json()
            try:
                models = await READ[name](call)
            except (aiohttp.ClientError, TimeoutError, ValueError, KeyError, TypeError, AttributeError):
                continue
            # The models that take pictures first.
            models = [{"name": m["id"], **m, "description": "" if m["pictures"] else "no pictures"}
                      for m in sorted(models, key=lambda m: (not m["pictures"]))]
            found[name] = {"base": base, "models": models}
            return found[name]
    found.pop(name, None)
    return None


def installed(name):
    p = PROGRAMS[name]
    return bool(shutil.which(p["cli"]) or p["app"] and any(
        os.path.exists(f"{d}/{p['app']}.app") for d in ("/Applications", os.path.expanduser("~/Applications"))))


async def state(name):
    """(state, what the user can do about it)."""
    p = PROGRAMS[name]
    if seen := await look(name):
        return ("ready", "") if seen["models"] else ("no_model", f"{p['title']} has no model yet. Get one at {p['models'].removeprefix('https://')}")
    if installed(name):
        return "not_running", "Start llama-server with a model." if name == "llama-server" else f"Open {p['title']} and start its server." \
            if name == "lmstudio" else f"Open {p['title']}."
    return "missing", f"{p['title']} is not installed. It runs models on this Mac without an account."


def default_model(name, chosen=None):
    ids = [m["id"] for m in found.get(name, {}).get("models", [])]
    return chosen if chosen in ids or not ids else ids[0]


async def spec(name, model):
    """How api.py reaches `model`. Raises RuntimeError with one sentence for the user when it cannot be used."""
    p, seen = PROGRAMS[name], await look(name)
    if not seen:
        raise RuntimeError(f"{p['title']} is not running. {(await state(name))[1]}")
    m = next((m for m in seen["models"] if m["id"] == model), None)
    if not m:
        raise RuntimeError(f"{p['title']} does not have {model}.")
    if m["context"] and m["context"] < LEAST:
        raise RuntimeError(f"{m['name']} runs with a context of {m['context']} tokens in {p['title']}. Moonwalk needs {LEAST} or more.")
    out = {"title": p["title"], "wire": "openai", "base": f"{seen['base']}/v1", "context": m["context"] or CONTEXT, "pictures": m["pictures"],
           "extra": {"temperature": 0, "response_format": {"type": "json_object"}}}
    if name == "ollama":  # its OpenAI address cannot set the context, which is 4096 tokens on most Macs
        out.update(wire="ollama", base=seen["base"], extra={
            "options": {"num_ctx": out["context"], "temperature": 0}, "keep_alive": "30m", "format": "json",
            **({"think": False} if m["quiet"] else {})})
    elif name == "llama-server":
        out["extra"]["chat_template_kwargs"] = {"enable_thinking": False}
    elif not m["loaded"]:
        out["load"] = f"{seen['base']}/api/v1/models/load", {"model": model, "context_length": out["context"]}
    return out
