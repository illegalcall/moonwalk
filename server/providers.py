"""Which planner runs: the list of providers, detection of signed-in CLIs, API keys, and the HTTP routes the UI uses.

GET    /providers               every provider with its state, the current one, and "other": a ready one to go on with when
                                the current one has a problem. A provider's "problem" is null, "missing", "signed_out",
                                "limit" (until "until", s since 1970, if known), "not_running", "no_model" or "key"; "fix" says
                                it in one sentence, "get" is the Terminal line or link that ends it, "needs" the account it takes
POST   /providers/select        {"id", "model"?}: use it now, in open sessions too, and from now on
GET    /providers/{id}/models   {"models": the entries of models.py, "current": id of the one in use, "problem": why the
                                list is missing or old}
PUT    /providers/{id}/key      {"key", "base_url"?}: check the key with the service, then save it in the Keychain
DELETE /providers/{id}/key

Choices are kept in providers.json in home.HOME (MOONWALK_PROVIDERS_FILE)."""
import asyncio
import json
import os
import shutil
import time
from pathlib import Path
from urllib.parse import urlsplit

from aiohttp import web

import api
import claude_cli
import local
import models as model_lists
import pictures
from home import HOME
from rpc import child_env

KEYCHAIN_SERVICE = "moonwalk.api-keys"
CHECK_S = 10
CHECKING = "Checking its sign-in."
SOON_S = 15  # after which an agent that was not signed in is checked again
LIMIT_S = 600  # how long a problem counts that does not say when it ends
# A GUI app's PATH has only the system directories.
CLI_DIRS = ["~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "~/.opencode/bin"]

CLAUDE, CODEX = "claude-cli", "codex-cli"
# CLI commands for account status and sign-in.
CLIS = {
    CLAUDE: {"title": "Claude Code", "status": ["claude", "auth", "status"], "login": "claude auth login",
             "get": "Claude Code is not installed. Get it at claude.com/claude-code",
             "install": "curl -fsSL https://claude.ai/install.sh | bash && ~/.local/bin/claude auth login",
             "needs": "Needs a paid Claude plan or a Console account."},
    CODEX: {"title": "ChatGPT (Codex)", "status": ["codex", "login", "status"], "login": "codex login",
            "get": "Codex is not installed. Get it at openai.com/codex",
            "install": "curl -fsSL https://chatgpt.com/codex/install.sh | sh && ~/.local/bin/codex login",
            "needs": "Needs a ChatGPT Plus, Pro, Business, Edu or Enterprise account."},
}
# Programs that speak the Agent Client Protocol, run by acp_cli.py: the command, the sign-in command, the mode that keeps
# their own tools off, the model until the user picks one (without it the program's own), and how they get moonwalk's
# system prompt ("{system}"), through the session or the environment.
ACPS = {
    "agy": {"title": "Antigravity", "acp": ["agy", "acp"], "login": "agy login", "mode": "plan", "model": "gemini-helium",
            "install": "curl -fsSL https://antigravity.google/cli/install.sh | bash && ~/.local/bin/agy login",
            "needs": "Needs a Google account.",
            "meta": {"antigravity": {"systemPrompt": {"append": "{system}"}}}},
    "opencode": {"title": "OpenCode", "acp": ["opencode", "acp"], "login": "opencode auth login", "mode": "moonwalk",
                 "install": "curl -fsSL https://opencode.ai/v2/install | bash && ~/.opencode/bin/opencode auth login",
                 "env": {"OPENCODE_DISABLE_CLAUDE_CODE": "1", "OPENCODE_CONFIG_CONTENT": {
                     "default_agent": "moonwalk", "instructions": [], "mcp": {}, "share": "disabled", "autoupdate": False,
                     "agent": {"moonwalk": {"description": "moonwalk planner", "mode": "primary", "prompt": "{system}",
                                            "tools": {"*": False}, "permission": {"*": "deny"}}}}}},
}
AUTO = [CLAUDE, CODEX]
IDS = [*CLIS, *ACPS, *local.PROGRAMS, *api.APIS]


def add_cli_dirs():
    have = os.environ.get("PATH", "").split(":")
    os.environ["PATH"] = ":".join(have + [d for d in map(os.path.expanduser, CLI_DIRS) if d not in have])


def settings_file():
    return Path(os.environ.get("MOONWALK_PROVIDERS_FILE")
                or HOME / "providers.json")


def settings():
    try:
        s = json.loads(settings_file().read_text())
        return s if isinstance(s, dict) else {}
    except (OSError, ValueError):
        return {}


def save_settings(**changes):
    path = settings_file()
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps({**settings(), **changes}, indent=2))
    tmp.replace(path)


async def run(argv, stdin=None):
    """(exit code, stdout). Exit code None if it could not run or took too long."""
    try:
        p = await asyncio.create_subprocess_exec(*argv, env=child_env(), stdin=asyncio.subprocess.PIPE,
                                                 stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL)
    except OSError:
        return None, ""
    try:
        out, _ = await asyncio.wait_for(p.communicate(stdin), CHECK_S)
    except TimeoutError:
        p.kill()
        await p.wait()
        return None, ""
    return p.returncode, out.decode(errors="replace")


async def load_key(name):
    code, out = await run(["security", "find-generic-password", "-s", KEYCHAIN_SERVICE, "-a", name, "-w"])
    return out.strip() if code == 0 else ""


async def save_key(name, key):
    # The command goes through stdin, since other processes can read arguments.
    command = f"add-generic-password -U -s {KEYCHAIN_SERVICE} -a {name} -X {key.encode().hex()}\n"
    await run(["security", "-i"], command.encode())
    if await load_key(name) != key:
        raise RuntimeError("The key could not be saved in the Keychain.")


async def delete_key(name):
    await run(["security", "delete-generic-password", "-s", KEYCHAIN_SERVICE, "-a", name])


async def read_api(name):
    if name in ACPS:
        import acp_cli
        return await acp_cli.read_models(name, ACPS[name])
    if name in local.PROGRAMS:
        if not (seen := await local.look(name)):
            raise RuntimeError(f"{title(name)} is not running")
        return [{k: m[k] for k in ("id", "name", "description")} for m in seen["models"]]
    return await api.list_models(api_spec(name), await load_key(name))


LISTS = model_lists.Lists(lambda: settings_file().with_name("models.json"), read_api, always=local.PROGRAMS)


def api_spec(name):
    spec = api.APIS[name]
    return {**spec, "base": settings().get("base_url", "")} if name == "openai-compatible" else spec


def default_model(name):
    chosen = settings().get("models", {}).get(name)
    if name == CLAUDE:
        return os.environ.get("MOONWALK_CLAUDE_MODEL") or chosen or claude_cli.MODEL
    if name == CODEX:
        import codex_cli
        listed = [m["id"] for m in (LISTS.saved(name) or {}).get("models", [])] or [codex_cli.MODEL]
        return os.environ.get("MOONWALK_CODEX_MODEL") or chosen or (codex_cli.MODEL if codex_cli.MODEL in listed else listed[0])
    if name in api.APIS:
        return os.environ.get("MOONWALK_API_MODEL") or chosen
    if name in local.PROGRAMS:
        return local.default_model(name, chosen)
    if name in ACPS:
        import acp_cli
        found = acp_cli.known(name)
        return chosen or acp_cli.first_model(ACPS[name], [m["id"] for m in found.get("models", [])], (found.get("current") or {}).get("id"))


def picked(name, model):
    """The user's pick, or None where the entry in ACPS names a model: that one is looked for at every start and never
    saved, because the program may stop offering it."""
    if "model" in ACPS.get(name, {}):
        return model or settings().get("models", {}).get(name)
    return model or default_model(name)


async def signed_in(name):
    """(True, "") or (False, why not)."""
    if name in ACPS:
        import acp_cli
        spec = ACPS[name]
        if not shutil.which(spec["acp"][0]):
            return False, f"{spec['acp'][0]} is not installed"
        found = acp_cli.known(name)
        if time.time() - found.get("at", 0) > (acp_cli.CHECK_S if found.get("signed_in") else SOON_S) and not (checking.get(name) and not checking[name].done()):
            checking[name] = asyncio.ensure_future(check_acp(name, found))
        return found.get("signed_in", False), found.get("reason", CHECKING)
    if name in local.PROGRAMS:
        problem, reason = await local.state(name)
        return problem == "ready", reason
    if name in CLIS:
        cli = CLIS[name]
        path = shutil.which(cli["status"][0])
        if not path:
            return False, f"{cli['get']}, then come back here and click Use."
        code, out = await run(cli["status"])
        # claude prints JSON.
        low = out.lower()
        signed_out = any(t in low for t in ("not logged in", "unauthenticated", "authentication required", '"loggedin": false'))
        return (True, "") if code == 0 and not signed_out else (
            False, f"Open Terminal, type {login_line(name)} and press Return. Then come back here and click Use.")
    if name == "openai-compatible":
        return (True, "") if api_spec(name)["base"] else (False, "Set the endpoint's base URL")
    return (True, "") if await load_key(name) else (False, "Add an API key")


checking = {}  # ACP program -> its background check
state_changed = lambda: None  # the server tells Settings to read the list again


async def check_acp(name, before):
    """Checks an ACP program in the background, so the list of agents never waits for one to start."""
    import acp_cli
    found = await acp_cli.check(name, ACPS[name])
    if any(found.get(k) != before.get(k) for k in ("signed_in", "reason", "current")):
        state_changed()


def trouble(name):
    """Why the agent could not answer the last time, or None once that is over."""
    e = claude_cli.outs.get(name)
    return e if e and time.time() < (e.until or e.at + LIMIT_S if e.problem == "limit" else e.at + LIMIT_S) else None


def clock(at):
    t, now = time.localtime(at), time.localtime()
    return time.strftime("%-d %b, %H:%M" if t[:3] != now[:3] else "%H:%M", t)


def what_is_wrong(name, problem, until=None):
    """One plain sentence."""
    if problem == "limit":
        return f"{title(name)} is at its limit" + (f" until {clock(until)}." if until else ".")
    if name in api.APIS:
        return f"{title(name)} does not accept the key." if problem == "signed_out" else "Add an API key."
    return f"{title(name)} is " + {"missing": "not installed.", "signed_out": "signed out."}.get(problem, "not running.")


def way_back(name, problem):
    """The Terminal line or link that ends the problem, or None."""
    spec = CLIS.get(name) or ACPS.get(name)
    if name in local.PROGRAMS:
        return local.PROGRAMS[name]["models" if problem == "no_model" else "page"] if problem in ("no_model", "missing") else None
    if not spec or problem not in ("missing", "signed_out"):
        return None
    return spec.get("install") if problem == "missing" else login_line(name)


def program(name):
    return (CLIS.get(name) or ACPS[name])["login"].split()[0]


def login_line(name):
    """With the program's path: Terminal may not find it by its name, as the installers do not change the PATH."""
    path = shutil.which(program(name)) or program(name)
    return path.replace(os.path.expanduser("~/"), "~/", 1) + (CLIS.get(name) or ACPS[name])["login"].removeprefix(program(name))


async def another(than):
    """A ready agent to go on with, or None: a signed-in program, else a service or local program the user has used."""
    used = settings().get("models", {})
    for name in IDS:
        if name == than or trouble(name) or name not in CLIS and name not in ACPS and not used.get(name):
            continue
        if (await signed_in(name))[0]:
            return name


def title(name):
    return (CLIS.get(name) or ACPS.get(name) or local.PROGRAMS.get(name) or api.APIS[name])["title"]


async def state(name):
    ok, reason = await signed_in(name)
    problem, until, e = None, None, trouble(name)
    if name in local.PROGRAMS:
        problem = None if ok else (await local.state(name))[0]
    elif name in api.APIS:
        problem = None if ok else "key"
    elif not ok:
        problem = "missing" if not shutil.which(program(name)) else None if reason == CHECKING else "signed_out"
    if ok and e and (e.problem == "limit" or e.problem == "signed_out" and name in api.APIS):
        problem, until = e.problem, e.until
    fix = "" if not problem else reason if name in local.PROGRAMS or problem == "key" else what_is_wrong(name, problem, until)
    return {"problem": problem, "until": until, "fix": fix, "get": way_back(name, problem),
            "needs": (CLIS.get(name) or ACPS.get(name) or {}).get("needs", ""), "id": name, "title": title(name), "kind": "api" if name in api.APIS else "local" if name in local.PROGRAMS else "subscription",
            "available": ok, "reason": reason, "model": default_model(name), "model_name": model_name(name, default_model(name))}


def model_name(name, model):
    """The name to show for a model, given by its id or its full id."""
    if entry := LISTS.entry(name, model):
        return entry["name"]
    if name in ACPS:
        import acp_cli
        if entry := next((m for m in acp_cli.known(name).get("models", []) if m["id"] == model), None):
            return entry["name"]
    return model_lists.claude_name(model) if name == CLAUDE and model in model_lists.ALIASES else model


async def fit_pictures(name, model):
    """Screenshots go at the size the Claude model in use reads them."""
    if name == CLAUDE:
        await LISTS.get(name, model)
    pictures.small_pictures = name == CLAUDE and await LISTS.shrinks(model)


def refusal(name, model, kept):
    return f"{title(name)} did not accept {model_name(name, model)}, so {model_name(name, kept)} stays in use."


def not_loaded(name):
    return f"The models of {title(name)} could not be loaded. Try again."


def keep_model(name, model):
    used = settings().get("used", {})
    if name in api.APIS and model:
        used = {**used, name: [model, *(m for m in used.get(name, []) if m != model)][:5]}
    save_settings(provider=name, models={**settings().get("models", {}), **({name: model} if model else {})}, used=used)


async def factory(name, model=None):
    """A function from a Session to its planner."""
    if name in local.PROGRAMS and not model:
        await local.look(name)
    model = picked(name, model)
    if name == CLAUDE:
        return lambda session: claude_cli.ClaudeCLI(session, model)
    if name == CODEX:
        import codex_cli
        return lambda session: codex_cli.CodexCLI(session, model)
    if name in ACPS:
        import acp_cli
        return lambda session: acp_cli.AcpCLI(session, name, ACPS[name], model)
    if name in local.PROGRAMS:
        spec = await local.spec(name, model)
        return lambda session: api.APIModel(session, name, spec, model, "")
    if name in api.APIS:
        if not model:
            listed, _ = await LISTS.get(name, None)
            raise RuntimeError("Choose a model." if listed else not_loaded(name))
        spec, key = api_spec(name), await load_key(name)
        return lambda session: api.APIModel(session, name, spec, model, key)
    raise ValueError(f"unknown provider {name}")


class NoPlanner:
    """Runs until the user chooses a provider, when none is signed in."""

    def __init__(self, session):
        self.s = session

    def start(self):
        pass

    async def close(self):
        pass

    async def on_text(self, text):
        self.s.send({"type": "agent.message", "text": "moonwalk needs an agent that does the thinking, such as Claude. Choose one in Settings, under Agent."})


instead = None  # the sentence that says that choose() took another agent than the saved one


async def choose():
    """The provider saved by the UI if it is usable, else the first signed-in CLI, Claude Code first, as (id, factory).
    The id is None if there is none."""
    global instead
    saved, instead = settings().get("provider"), None
    for name in ([saved] if saved in IDS else []) + AUTO:
        ok, reason = await signed_in(name)
        if ok and name in api.APIS and not default_model(name):
            ok, reason = False, "Choose a model."
        if ok:
            if saved in IDS and name != saved:
                p = await state(saved)
                instead = f"{(p['fix'] or p['reason']).rstrip('.')}, so {title(name)} answers now."
            return name, await factory(name)
        print(f"provider {name}: {reason}", flush=True)
    print("no signed-in planner", flush=True)
    return None, NoPlanner


def check_base_url(url):
    u = urlsplit(url or "")
    if not u.hostname or not (u.scheme == "https" or u.scheme == "http" and u.hostname in api.LOCAL):
        raise ValueError("The base URL must be https, or http on this Mac.")
    return url.rstrip("/")


@web.middleware
async def local_only(request, handler):
    """Refuse web pages: they send Origin on writes, and a rebound DNS name shows in Host."""
    if "Origin" in request.headers or urlsplit(f"//{request.host}").hostname not in ("127.0.0.1", "localhost"):
        return web.json_response({"type": "error", "message": "local clients only"}, status=403)
    return await handler(request)


fitting = set()  # tasks, kept from garbage collection


async def use(name, model, current, switch):
    """Puts a provider into use and keeps the choice. Raises RuntimeError with the reason when it cannot be used."""
    ok, reason = await signed_in(name)
    if not ok:
        raise RuntimeError(reason)
    make = await factory(name, model)
    keep, model, before = picked(name, model), model or default_model(name), current()
    try:
        await switch(name, model, make)
    except RuntimeError as e:
        print(f"provider {name}: {model} refused: {e}", flush=True)
        raise RuntimeError(refusal(name, model, before["model"])) from None
    keep_model(name, keep)
    fitting.add(t := asyncio.ensure_future(fit_pictures(name, model)))
    t.add_done_callback(fitting.discard)


def routes(current, switch):
    """`current()` returns {"id", "model", "resolved"}, where resolved is the full id of the model that answers;
    `switch(id, model, factory)` puts a planner into use and raises RuntimeError when the model is refused."""
    def in_use():
        c = current()
        return {**c, "name": model_name(c["id"], c.get("resolved") if LISTS.entry(c["id"], c.get("resolved")) else c["model"])}

    def handler(f):
        async def wrapped(request):
            name = request.match_info.get("id")
            if name is not None and name not in IDS:
                return web.json_response({"message": f"unknown provider {name}"}, status=404)
            try:
                body = {}
                if request.method in ("POST", "PUT"):
                    body = await request.json()
                    if not isinstance(body, dict) or not all(isinstance(v, str) for v in body.values()):
                        raise ValueError("expected a JSON object of strings")
                return web.json_response(await f(name, body))
            except ValueError as e:
                return web.json_response({"message": str(e)}, status=400)
            except RuntimeError as e:
                return web.json_response({"message": str(e)}, status=409)
        return wrapped

    async def index(_, body):
        now = in_use()
        all_ = [p for p in await asyncio.gather(*map(state, IDS))
                if p["kind"] != "local" or p["problem"] != "missing" or p["id"] in ("ollama", "lmstudio", now["id"])]  # these two are offered to everybody
        broken = any(p["id"] == now["id"] and p["problem"] for p in all_)
        return {"current": now, "other": await another(now["id"]) if broken else None, "providers": all_}

    async def select(_, body):
        if body.get("id") not in IDS:
            raise ValueError(f"unknown provider {body.get('id')}")
        await use(body["id"], body.get("model"), current, switch)
        return in_use()

    async def list_models(name, body):
        c = current()
        model = c["model"] if c["id"] == name else default_model(name)
        listed, problem = await LISTS.get(name, model)
        used = settings().get("used", {}).get(name, [])
        listed = sorted(({**m, "used": True} if m["id"] in used else m for m in listed),
                        key=lambda m: used.index(m["id"]) if m["id"] in used else len(used))
        if problem:
            problem = (f"The list of {title(name)} models could not be brought up to date. The model in use keeps working."
                       if listed else not_loaded(name))
        return {"models": listed, "current": (LISTS.entry(name, model) or {"id": model})["id"], "problem": problem}

    async def put_key(name, body):
        if name not in api.APIS:
            raise ValueError(f"{name} uses its CLI's own sign-in")
        spec, base = api.APIS[name], None
        if name == "openai-compatible":
            base = check_base_url(body.get("base_url"))
            spec = {**spec, "base": base}
        key = "" if spec.get("key_optional") and not body.get("key") else api.clean_key(name, body.get("key"))
        await api.check_key(spec, key)
        if key:
            await save_key(name, key)
        elif name == "openai-compatible":
            await delete_key(name)  # a key saved for another endpoint must not go to this one
        if base:
            save_settings(base_url=base)
        LISTS.forget(name)
        claude_cli.outs.pop(name, None)
        now = current()
        if now["id"] == name and now["model"]:  # it was started with the old key
            await switch(name, now["model"], await factory(name, now["model"]), anew=True)
        return await state(name)

    async def remove_key(name, body):
        if name not in api.APIS:
            raise ValueError(f"{name} uses its CLI's own sign-in")
        await delete_key(name)
        LISTS.forget(name)
        claude_cli.outs.pop(name, None)
        if name == "openai-compatible":
            save_settings(base_url="")
        return await state(name)

    return [web.get("/providers", handler(index)), web.post("/providers/select", handler(select)),
            web.get("/providers/{id}/models", handler(list_models)), web.put("/providers/{id}/key", handler(put_key)),
            web.delete("/providers/{id}/key", handler(remove_key))]
