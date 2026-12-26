"""The models each provider offers, as its harness or service reports them. A list is kept in models.json beside the
other choices and read again in the background when the login or the version changed, or after a day.

An entry has "id" (what the provider is told), "name", "description", and where the provider says so "resolved" (the full
id behind a short one), "more" (an older model, shown apart). An API service's list also marks those "used" before."""
import asyncio
import hashlib
import json
import time

import claude_cli
from rpc import child_env

DAY_S = 86400
READ_S = 25
ALIASES = ("sonnet", "opus", "haiku", "fable")  # what Claude Code understands when it gives no list
PICTURE = (2576, 1448)  # takes 4784 tokens where it is read at full size
CLAUDE_ARGS = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--tools", "",
               "--strict-mcp-config", "--setting-sources", "", "--safe-mode", "--no-session-persistence"]


class Claude:
    """A Claude Code process without a conversation on disk."""

    def __init__(self, *args):
        self.args = args

    async def __aenter__(self):
        try:
            self.p = await asyncio.create_subprocess_exec(
                *claude_cli.CLAUDE, *CLAUDE_ARGS, *self.args, env=child_env("ANTHROPIC_API_KEY"), stdin=asyncio.subprocess.PIPE,
                stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL, limit=1 << 24)
        except OSError as e:
            raise RuntimeError(f"Claude Code did not start ({e.strerror}).") from None
        return self

    async def __aexit__(self, *_):
        if self.p.returncode is None:
            self.p.kill()
        await self.p.wait()

    async def ask(self, message, answer):
        """Sends a message and returns the next event of type `answer`."""
        try:
            async with asyncio.timeout(READ_S):
                self.p.stdin.write((json.dumps(message) + "\n").encode())
                await self.p.stdin.drain()
                while line := await self.p.stdout.readline():
                    if (e := json.loads(line)).get("type") == answer:
                        return e
        except (TimeoutError, OSError, ValueError):
            pass
        raise RuntimeError("Claude Code did not answer.")

    async def say(self, *content):
        e = await self.ask({"type": "user", "message": {"role": "user", "content": list(content)}}, "result")
        if e.get("is_error"):
            raise RuntimeError(str(e.get("result")))
        return e.get("usage") or {}


def claude_entries(listed):
    """Claude Code's models without those that are only the full id of another one."""
    # Some setups get "Opus" with "Opus 5.6 \u00b7 For complex work" as the description.
    split = lambda m: (m.get("description") or "").partition(" \u00b7 ")
    listed = [{**m, "displayName": split(m)[0], "description": split(m)[2]} if split(m)[0].startswith(m["displayName"] + " ") else m
              for m in listed]
    names = {}
    for m in listed:
        if m["value"] != "default":
            names.setdefault(m.get("resolvedModel") or m["value"], m)
    out = []
    for m in listed:
        full = m.get("resolvedModel") or m["value"]
        same = names.get(full, m)
        if m["value"] == full and same is not m:
            continue
        name = f"Default ({same['displayName']})" if m["value"] == "default" and same is not m else m["displayName"]
        out.append({"id": m["value"], "name": name, "description": same.get("description") or "", "resolved": full,
                    **({"more": True} if m.get("overflow") else {})})
    return out


async def read_claude():
    async with Claude() as c:
        e = await c.ask({"type": "control_request", "request_id": "models", "request": {"subtype": "initialize"}}, "control_response")
    listed = ((e.get("response") or {}).get("response") or {}).get("models")
    if not listed:
        raise RuntimeError("Claude Code gave no list of models.")
    return claude_entries(listed)


async def shrinks_pictures(model):
    """Whether Claude scales a full-size screenshot down for this model, which would shift the places it reads. The input
    tokens of a turn with such a picture show it."""
    from fractions import Fraction
    import base64

    import av
    import numpy as np
    w, h = PICTURE
    frame = av.VideoFrame.from_ndarray(np.full((h, w, 3), 128, np.uint8), format="rgb24").reformat(format="yuv420p")
    frame.time_base, frame.pts = Fraction(1, 1), 0
    data = base64.b64encode(claude_cli.jpeg(frame)).decode()
    text = {"type": "text", "text": "Reply OK"}

    def tokens(u):
        return sum(u.get(k) or 0 for k in ("input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"))
    async with Claude("--model", model, "--system-prompt", "Reply OK.", "--settings", '{"effortLevel":"low"}') as c:
        before = tokens(await c.say(text))
        after = tokens(await c.say({"type": "image", "source": {"type": "base64", "media_type": "image/jpeg", "data": data}}, text))
    return after - before < 0.75 * claude_cli.MAX_IMAGE_TOKENS


async def read_codex():
    import codex_cli
    catalog = await codex_cli.model_catalog(child_env("OPENAI_API_KEY", "CODEX_API_KEY"))
    return [{"id": m["slug"], "name": m.get("display_name") or m["slug"], "description": m.get("description") or ""}
            for m in catalog["models"] if m.get("visibility", "list") == "list"]


async def output(*argv):
    try:
        p = await asyncio.create_subprocess_exec(*argv, env=child_env(), stdin=asyncio.subprocess.DEVNULL,
                                                 stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL)
        return (await asyncio.wait_for(p.communicate(), READ_S))[0].decode(errors="replace")
    except (OSError, TimeoutError):
        return ""


async def cli_key(name):
    """Changes when another version of the CLI is installed or another account signs in."""
    if name == "claude-cli":
        version, login = await asyncio.gather(output(*claude_cli.CLAUDE, "--version"), output(*claude_cli.CLAUDE, "auth", "status"))
        try:
            d = json.loads(login)
            login = json.dumps([d.get(k) for k in ("loggedIn", "authMethod", "email", "orgId", "subscriptionType", "planTier")])
        except (ValueError, AttributeError):
            pass
    else:
        import codex_cli
        version, login = await asyncio.gather(output(*codex_cli.CODEX, "--version"), output(*codex_cli.CODEX, "login", "status"))
    return hashlib.sha256(f"{version}\n{login}".encode()).hexdigest()[:16]


class Lists:
    """`path()` is the file, `read(name)` loads the models of an API service, `changed(name)` hears of a new list. The lists
    of the providers in `always` are read each time."""

    def __init__(self, path, read, changed=lambda name: None, always=()):
        self.path, self.read_api, self.changed, self.always = path, read, changed, always
        self.reading = {}  # provider -> task
        self.problems = {}  # provider -> why its list could not be loaded

    def saved(self, name):
        try:
            d = json.loads(self.path().read_text())[name]
            return d if isinstance(d["models"], list) else None
        except (OSError, ValueError, KeyError, TypeError):
            return None

    def save(self, name, entry):
        path = self.path()
        try:
            all_ = json.loads(path.read_text())
        except (OSError, ValueError):
            all_ = {}
        all_.pop(name, None)
        if entry:
            all_[name] = entry
        path.parent.mkdir(parents=True, exist_ok=True)
        tmp = path.with_suffix(".tmp")
        tmp.write_text(json.dumps(all_, indent=1))
        tmp.replace(path)

    def forget(self, name):
        self.save(name, None)
        self.problems.pop(name, None)

    def entry(self, name, model):
        """The entry of a model, given by its id or by its full id."""
        models = (self.saved(name) or {}).get("models", [])
        return next((m for k in ("id", "resolved") for m in models if model and m.get(k) == model and m["id"] != "default"),
                    next((m for m in models if m["id"] == model), None))

    def refresh(self, name):
        """The task that brings the list up to date; one at a time for each provider."""
        if (t := self.reading.get(name)) is None or t.done():
            t = self.reading[name] = asyncio.ensure_future(self._refresh(name))
        return t

    async def _refresh(self, name):
        cli, old = name in ("claude-cli", "codex-cli"), self.saved(name)
        fresh = old and name not in self.always and time.time() - old.get("at", 0) < DAY_S
        try:
            key = await cli_key(name) if cli else ""
            if fresh and old.get("key", "") == key:
                return
            read = {"claude-cli": read_claude, "codex-cli": read_codex}.get(name) or (lambda: self.read_api(name))
            models = await read()
        except (RuntimeError, ValueError, KeyError, TypeError, OSError) as e:
            self.problems[name] = str(e) or type(e).__name__
            print(f"models of {name} not loaded: {self.problems[name]}", flush=True)
            return
        self.problems.pop(name, None)
        self.save(name, {**(old or {}), "key": key, "at": time.time(), "models": models})
        if not old or old["models"] != models:
            self.changed(name)

    async def get(self, name, current):
        """(entries, why the list is missing or old). A saved list is returned at once and brought up to date behind it."""
        task = self.refresh(name)
        if not self.saved(name):
            await asyncio.shield(task)
        models, problem = (self.saved(name) or {}).get("models"), self.problems.get(name, "")
        if models is None:
            ids = ALIASES if name == "claude-cli" else [current] if current else []
            models = [{"id": i, "name": claude_name(i) if name == "claude-cli" else i, "description": ""} for i in ids]
        return models, problem

    async def shrinks(self, model):
        """shrinks_pictures() of a Claude model, measured once for each full id."""
        full = (self.entry("claude-cli", model) or {}).get("resolved") or model
        known = (self.saved("claude-cli") or {}).get("shrinks", {})
        if full not in known:
            try:
                known = {**known, full: await shrinks_pictures(model)}
            except RuntimeError as e:
                print(f"picture size of {full} not measured: {e}", flush=True)
                return False
            if d := self.saved("claude-cli"):
                self.save("claude-cli", {**d, "shrinks": {**d.get("shrinks", {}), full: known[full]}})
        return known[full]


def claude_name(model):
    return model[:1].upper() + model[1:]
