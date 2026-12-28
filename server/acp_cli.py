"""Planner for programs that speak the Agent Client Protocol (JSON-RPC over stdio), such as Antigravity (`agy acp`) and
OpenCode (`opencode acp`), with claude_cli's prompts and parsing. Each program is an entry in providers.ACPS: its
command, how it is told moonwalk's system prompt, and the mode in which its own tools stay off.

The agent only plans: it runs in an empty folder, every permission it asks for is refused, and a tool call ends the turn.
One session stays across tasks and restarts of the program; when its context is 70% full, the next turn starts a new
session told what happened."""
import asyncio
import json
import os
import re
import shutil
import tempfile
import time
from pathlib import Path

import claude_cli
import home
from api import strip_image_blocks
from claude_cli import ARTIFACT_TIMEOUT_S, LONG_REPLIES, CallStalled, ClaudeCLI, Interrupted, agent_out, handover_text, still_writing
from rpc import RPC, RPCError, child_env

HANDSHAKE_S = 30  # agy takes about 3 s for a new session
CANCEL_S = 3  # if the program ignores session/cancel for this long, it is restarted
FULL = 0.7  # part of the context window after which the next turn starts a new session
FOLDER = Path(tempfile.gettempdir()) / "moonwalk-acp"  # empty: the agent has nothing to read or change
SIGNED_OUT = re.compile(r"\bauth(entication)?[ _]?required|not (logged|signed) in|log ?in again|unauthorized")
CHECK_S = 120  # how long a check of sign-in and models is taken as current


def state_file(name):
    return Path(home.HOME) / f"acp-{name}.json"


def load_state(name):
    try:
        d = json.loads(state_file(name).read_text())
        return d if isinstance(d, dict) else {}
    except (OSError, ValueError):
        return {}


def save_state(name, **changes):
    path = state_file(name)
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps({**load_state(name), **changes}))
    tmp.replace(path)


def fill(value, system):
    """`value` with every string "{system}" replaced by the system prompt; a dict or list under an environment variable
    goes to the program as JSON."""
    if value == "{system}":
        return system
    if isinstance(value, dict):
        return {k: fill(v, system) for k, v in value.items()}
    if isinstance(value, list):
        return [fill(v, system) for v in value]
    return value


def refuse(method, params):
    """Every request of the agent is turned down: permissions with a reject option, anything else unsupported."""
    if method == "session/request_permission":
        options = params.get("options") or []
        reject = next((o["optionId"] for o in options if str(o.get("kind", "")).startswith("reject")), None)
        return {"outcome": {"outcome": "selected", "optionId": reject} if reject else {"outcome": "cancelled"}}
    return None


def option(options, category):
    return next((o for o in options or [] if o.get("category") == category), None)


def lowest(levels):
    """The low thinking level if the model has one, else its first named level."""
    values = [o["value"] for o in levels.get("options", [])]
    return "low" if "low" in values else next((v for v in values if v not in ("default", "none")), None)


async def start_program(spec, system):
    """(RPC, initialize result) of a new process of the program, in an empty folder, with no file or terminal access."""
    FOLDER.mkdir(exist_ok=True)
    env = {**child_env(*spec.get("drop_env", ())), **{k: v if isinstance(v, str) else json.dumps(fill(v, system))
                                                      for k, v in spec.get("env", {}).items()}}
    try:
        rpc = await RPC.launch(spec["acp"], env, spec["title"], on_request=refuse, cwd=FOLDER)
    except OSError as e:
        raise RuntimeError(f"{spec['title']} did not start ({e.strerror})") from None
    try:
        init = await rpc.request("initialize", {"protocolVersion": 1, "clientInfo": {"name": "moonwalk", "version": "0"},
                                                "clientCapabilities": {"fs": {"readTextFile": False, "writeTextFile": False},
                                                                       "terminal": False}}, HANDSHAKE_S)
    except BaseException:
        rpc.terminate()
        raise
    return rpc, init


async def new_session(rpc, spec, system):
    """session/new: its id and configOptions."""
    return await rpc.request("session/new", {"cwd": str(FOLDER), "mcpServers": [],
                                             **({"_meta": fill(spec["meta"], system)} if spec.get("meta") else {})}, HANDSHAKE_S)


def known(name):
    """What the last check found: {"signed_in", "reason", "models", "current": {"id", "name"}, "at"}, or {}."""
    return load_state(name).get("check") or {}


async def check(name, spec):
    """Starts the program once: whether it opens a session (signed in), its models and the one it would use. The
    session is deleted or closed again. Saves and returns what it found."""
    try:
        rpc, init = await start_program(spec, "Reply with one word.")
    except (RuntimeError, OSError) as e:
        print(f"{spec['title']}: {e}", flush=True)
        found = {"signed_in": False, "reason": f"{spec['title']} did not start"}
    else:
        try:
            new = await new_session(rpc, spec, "Reply with one word.")
        except (RuntimeError, OSError) as e:
            print(f"{spec['title']}: {e}", flush=True)
            found = {"signed_in": False, "reason": f"Run {spec['login']}"}
        else:
            models = option(new.get("configOptions"), "model") or {}
            names = {o["value"]: o.get("name") or o["value"] for o in models.get("options", [])}
            text_only = load_state(name).get("text_only", [])
            found = {"signed_in": True, "reason": "",
                     "models": [{"id": v, "name": n, "description": "no pictures" if v in text_only else ""} for v, n in names.items()],
                     "current": {"id": models.get("currentValue"), "name": names.get(models.get("currentValue"))}}
            caps = (init.get("agentCapabilities") or {}).get("sessionCapabilities") or {}
            for method in ("delete", "close"):  # leaves no empty session in the program's own list
                if method in caps:
                    try:
                        await rpc.request(f"session/{method}", {"sessionId": new["sessionId"]}, HANDSHAKE_S)
                    except RPCError:
                        pass
                    break
        finally:
            rpc.terminate()
    found["at"] = time.time()
    save_state(name, check=found)
    return found


def first_model(spec, offered, own):
    """The model until the user picks one: the entry's, if the program offers it, else the program's own."""
    return spec["model"] if spec.get("model") in offered else own


async def read_models(name, spec):
    """One entry per model the program offers, in models.py's shape: from a current check, else from a new one."""
    found = known(name)
    if not found.get("models") or time.time() - found.get("at", 0) > CHECK_S:
        found = await check(name, spec)
    if not found.get("signed_in"):
        raise RuntimeError(found.get("reason") or f"{spec['title']} could not be checked")
    return found["models"]


def trouble(name, e):
    """An AgentOut for a refusal because of a usage limit or a missing sign-in, or the error itself."""
    data, text = e.data or {}, str(e).lower()
    if data.get("status") == 429 or "limit" in (data.get("errorName") or "") or "usage limit" in text:
        wait = data.get("retryAfterMs")
        return agent_out(name, "limit", str(e), time.time() + wait / 1000 if wait else None)
    if data.get("status") == 401 or SIGNED_OUT.search(text):
        return agent_out(name, "signed_out", str(e))
    return RuntimeError(str(e))


class AcpCLI(ClaudeCLI):
    persists = False  # the program keeps the session; see call() and new_session()
    long_edge = 1568
    webp = False

    def __init__(self, session, name, spec, model=None):
        super().__init__(session)
        self.name, self.spec = name, spec
        self.main = self.keeps_log  # the only planner whose session is saved and resumed
        self.model = model  # None: first_model, once the session is open
        saved = load_state(name)
        self.text_only_models = set(saved.get("text_only", []))
        self.acp_session = None  # the program's session id
        self.options = []  # configOptions of the session
        self.window = None
        self.aborted = False

    @property
    def text_only(self):
        return self.model in self.text_only_models

    @property
    def frames(self):
        return 0 if getattr(self, "text_only_models", None) and self.text_only else self.all_frames

    @frames.setter
    def frames(self, n):
        self.all_frames = n

    async def launch(self):
        t0 = time.monotonic()
        if not shutil.which(self.spec["acp"][0]):
            raise agent_out(self.name, "missing")
        rpc, init = await start_program(self.spec, self.system_prompt())
        try:
            self.capabilities = init.get("agentCapabilities") or {}
            saved = load_state(self.name)
            self.acp_session = None
            if self.main and saved.get("session") and saved.get("prompt") == self.prompt_key():
                self.acp_session = await self.resume(rpc, saved["session"])
            if self.acp_session is None:
                await self.start_session(rpc)
                if any(e.get("kind") == "end" for e in self.log):  # the program lost what came before
                    self.handover = handover_text(self.log)
            await self.configure(rpc)
        except BaseException as e:
            rpc.terminate()
            raise trouble(self.name, e) if isinstance(e, RPCError) else e
        self.resolved_model = self.model
        print(f"{self.name} model: {self.model} session {self.acp_session}, ready in "
              f"{(time.monotonic() - t0) * 1000:.0f} ms", flush=True)
        return rpc

    async def resume(self, rpc, session_id):
        """The saved session, or None when the program cannot take it up."""
        caps = self.capabilities.get("sessionCapabilities") or {}
        method = "session/resume" if "resume" in caps else "session/load" if self.capabilities.get("loadSession") else None
        if not method:
            return None
        try:
            r = await rpc.request(method, {"sessionId": session_id, "cwd": str(FOLDER), "mcpServers": []}, HANDSHAKE_S)
        except RPCError as e:
            print(f"{self.name} could not resume {session_id}: {e}", flush=True)
            return None
        while not rpc.events.empty():  # session/load replays the conversation as updates
            rpc.events.get_nowait()
        self.options = r.get("configOptions") or self.options
        return session_id

    async def set_option(self, rpc, category, value):
        o = option(self.options, category)
        if not o or value is None or o.get("currentValue") == value:
            return
        r = await rpc.request("session/set_config_option", {"sessionId": self.acp_session, "configId": o["id"],
                                                             "value": value}, HANDSHAKE_S)
        self.options = r.get("configOptions") or self.options

    async def configure(self, rpc):
        """The chosen model, its lowest thinking level, and the mode in which the agent's tools stay off."""
        models = option(self.options, "model")
        if self.model is None:
            self.model = models and first_model(self.spec, [o["value"] for o in models.get("options", [])], models.get("currentValue"))
        await self.set_option(rpc, "model", self.model)
        if levels := option(self.options, "thought_level"):
            await self.set_option(rpc, "thought_level", os.environ.get("MOONWALK_ACP_EFFORT") or lowest(levels))
        await self.set_option(rpc, "mode", self.spec.get("mode"))

    async def change_model(self, model):
        """The next turn goes to `model`, in the same session."""
        self.fallback, self.model = self.fallback or self.model, model
        self.cache.clear()  # plans another model wrote
        try:
            rpc = self.proc and await asyncio.shield(self.proc)
        except (RuntimeError, ValueError, OSError):
            rpc = None
        if rpc and rpc.returncode is None:
            try:
                await self.set_option(rpc, "model", model)
                if levels := option(self.options, "thought_level"):
                    await self.set_option(rpc, "thought_level", os.environ.get("MOONWALK_ACP_EFFORT") or lowest(levels))
            except RPCError as e:
                self.model = self.fallback
                raise RuntimeError(str(e)) from None
        if not (self.inflight and not self.inflight.done()):
            self.resolved_model = model
        print(f"{self.name} model: {model}", flush=True)

    def abort(self):
        self.aborted = True
        p = self.proc and self.proc.done() and not self.proc.cancelled() and not self.proc.exception() and self.proc.result()
        if p and self.acp_session:
            p.notify("session/cancel", {"sessionId": self.acp_session})

    def interrupt(self):
        """Stop the call in flight, a background prime turn too, so a new instruction starts at once."""
        if self.s.takeover.is_set() or self.inflight and not self.inflight.done():
            self.invalidate_completion()
            self.sent_ax_version, self.sent_hotkeys = None, []
            self.abort()

    def stop_reply(self):
        self.abort()

    async def start_session(self, rpc):
        r = await new_session(rpc, self.spec, self.system_prompt())
        self.acp_session, self.options = r["sessionId"], r.get("configOptions") or []
        if self.main:
            save_state(self.name, session=self.acp_session, prompt=self.prompt_key())

    async def close(self):
        if self.proc:
            self.proc.cancel()
            if self.proc.done() and not self.proc.cancelled() and not self.proc.exception():
                self.proc.result().terminate()
        await super().close()

    def new_session(self, handover=""):
        """The next turn starts a session of its own, told `handover`."""
        self.acp_session, self.handover = None, handover
        if self.main:
            save_state(self.name, session=None)
        self.sent_ax_version, self.sent_hotkeys, self.sent_windows = None, [], []

    def blocks(self, content):
        if self.text_only:
            content = strip_image_blocks(content)
        return [{"type": "text", "text": c["text"]} if c["type"] == "text" else
                {"type": "image", "mimeType": c["source"]["media_type"], "data": c["source"]["data"]} for c in content]

    async def call(self, content, on_delta=None):
        """One turn; returns the reply text. Logs time to first token, total time and tokens."""
        self.aborted = False
        if self.proc is None:
            self.start(prime=False)
        rpc = await self.proc
        if self.acp_session is None:
            await self.start_session(rpc)
            await self.configure(rpc)
        if self.handover:
            content = [{"type": "text", "text": self.handover}, *content]
            self.handover = ""
        t0 = time.monotonic()
        self.marks.setdefault("request", t0)
        try:
            reply, token_at, usage = await self.run_turn(rpc, self.blocks(content), on_delta, t0)
        except RPCError as e:
            images = any(c["type"] == "image" for c in content)
            if images and not self.text_only and any(w in str(e).lower() for w in ("image", "vision", "modalit", "multimodal")):
                print(f"{self.name} {self.model}: pictures refused, retrying text-only: {e}", flush=True)
                self.text_only_models.add(self.model)
                save_state(self.name, text_only=sorted(self.text_only_models))
                reply, token_at, usage = await self.run_turn(rpc, self.blocks(content), on_delta, t0)
            else:
                self.record_call_error(t0, "error", str(e))
                raise trouble(self.name, e) from None
        self.log_call(t0, token_at, time.monotonic(), reply, usage)
        if self.window and (usage.get("used") or 0) >= FULL * self.window:
            print(f"{self.name} context {usage['used']} of {self.window}: the next turn starts a new session", flush=True)
            self.new_session(handover_text(self.log))
        return reply

    async def run_turn(self, rpc, blocks, on_delta, t0):
        """(reply, time of the first token, usage) of one session/prompt."""
        while not rpc.events.empty():  # left over from an earlier turn
            rpc.events.get_nowait()
        prompt = asyncio.ensure_future(rpc.request("session/prompt", {"sessionId": self.acp_session, "prompt": blocks}))
        turn = {"reply": "", "token_at": None, "usage": {}, "tool": False, "deadline": t0 + claude_cli.CALL_TIMEOUT_S}
        stopped_at = None
        events = asyncio.ensure_future(rpc.events.get())
        try:
            while True:
                if self.aborted and stopped_at is None:
                    stopped_at = time.monotonic()
                    rpc.notify("session/cancel", {"sessionId": self.acp_session})
                limit = (stopped_at + CANCEL_S) if stopped_at else turn["deadline"]
                if time.monotonic() >= limit:
                    rpc.terminate()
                    self.proc = None
                    if self.aborted:
                        raise Interrupted(f"{self.name} did not stop")
                    self.record_call_error(t0, "stalled", f"no reply within {claude_cli.CALL_TIMEOUT_S} s")
                    raise CallStalled(f"{self.name} stalled")
                done, _ = await asyncio.wait({prompt, events}, timeout=min(0.5, limit - time.monotonic()),
                                             return_when=asyncio.FIRST_COMPLETED)
                if events in done:
                    m = events.result()
                    if m is None and not prompt.done():
                        await asyncio.wait({prompt}, timeout=1)
                        if not prompt.done():
                            raise RuntimeError(f"{self.name} exited with code {rpc.returncode}")
                    if m is not None:
                        self.on_update(rpc, m, turn, on_delta, t0)
                        events = asyncio.ensure_future(rpc.events.get())
                if prompt.done():
                    r = prompt.result()  # raises RPCError for an error answer
                    if events.done() and events.result() is not None:
                        self.on_update(rpc, events.result(), turn, on_delta, t0)
                    while not rpc.events.empty():  # updates sent before the answer are queued in order
                        if (m := rpc.events.get_nowait()) is not None:
                            self.on_update(rpc, m, turn, on_delta, t0)
                    break
        finally:
            events.cancel()
            if not prompt.done():  # the task was stopped: the agent stops writing too
                prompt.cancel()
                if rpc.returncode is None:
                    rpc.notify("session/cancel", {"sessionId": self.acp_session})
        if self.aborted:
            self.record_call_error(t0, "interrupted", f"{self.name} turn cancelled")
            raise Interrupted(f"{self.name} turn cancelled")
        u, usage = r.get("usage") or {}, turn["usage"]
        usage.update(inputTokens=u.get("inputTokens"), cachedInputTokens=u.get("cachedReadTokens"),
                     outputTokens=u.get("outputTokens"), reasoningOutputTokens=u.get("thoughtTokens"))
        return turn["reply"], turn["token_at"], usage

    def on_update(self, rpc, m, turn, on_delta, t0):
        """One session/update of the turn: a piece of the reply, a tool call, or the size of the context."""
        params = m.get("params") or {}
        if m.get("method") != "session/update" or params.get("sessionId") != self.acp_session:
            return
        u = params.get("update") or {}
        kind = u.get("sessionUpdate")
        if kind == "agent_message_chunk" and not turn["tool"]:
            chunk = (u.get("content") or {}).get("text") or ""
            turn["token_at"] = turn["token_at"] or time.monotonic()
            self.marks.setdefault("token", turn["token_at"])
            turn["reply"] += chunk
            if any(k in turn["reply"][:400] for k in LONG_REPLIES):
                if not self.s.at_step:
                    self.s.runs({"action": LONG_REPLIES[0]})
                turn["deadline"] = max(turn["deadline"], t0 + ARTIFACT_TIMEOUT_S)
            try:
                turn["deadline"] = still_writing(turn["reply"], chunk, t0, turn["deadline"])
            except CallStalled:
                self.abort()
                raise
            if on_delta and not self.aborted:
                on_delta(chunk)
        elif kind in ("tool_call", "tool_call_update") and not turn["tool"]:
            # The agent's own tools are off; a call of one gets the correction turn with an empty reply.
            print(f"{self.name} tool call: {json.dumps(u)[:200]}", flush=True)
            turn["tool"], turn["reply"] = True, ""
            rpc.notify("session/cancel", {"sessionId": self.acp_session})
        elif kind == "usage_update":
            self.window = u.get("size") or self.window
            turn["usage"]["used"] = u.get("used")
