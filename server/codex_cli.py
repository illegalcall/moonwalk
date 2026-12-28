"""Codex CLI adapter: one `codex app-server` (JSON-RPC over stdio) thread on the CLI's ChatGPT login, with claude_cli's
prompts and parsing. If app-server does not start, each call runs `codex exec` instead."""
import asyncio
import base64
import json
import os
import tempfile
import time
import tomllib
from pathlib import Path

import claude_cli
from claude_cli import ARTIFACT_TIMEOUT_S, LONG_REPLIES, PRIME, CallStalled, ClaudeCLI, Interrupted, agent_out, still_writing
from rpc import RPC, child_env

CODEX = ["codex"]
MODEL = "gpt-6.2-sol"  # until the user chooses one
REFUSED = ("modelNotFound", "badRequest")  # codexErrorInfo of a model that does not exist or that the account may not use
# Codex's own tools, plugins, hooks and instructions, so each request carries little more than the system prompt.
OVERRIDES = ['notify=[]', 'otel.exporter="none"', 'otel.trace_exporter="none"', 'otel.metrics_exporter="none"',
             'web_search="disabled"', "include_permissions_instructions=false",
             "include_apps_instructions=false", "include_collaboration_mode_instructions=false",
             "include_environment_context=false", "skills.include_instructions=false"] + [
    f"features.{f}=false" for f in (
        "shell_tool", "unified_exec", "view_image", "image_generation", "multi_agent", "computer_use", "browser_use",
        "browser_use_external", "in_app_browser", "in_app_chat", "hooks", "goals", "sleep_tool", "tool_suggest",
        "skill_search", "shell_snapshot", "apps", "plugins", "workspace_dependencies", "code_mode_host")]

# The one tool Codex still lists, request_user_input, fails outside plan mode; the model calls it unless told not to.
NO_TOOLS = "You have no tools. Never call a tool or ask the user a question; reply with the JSON object only."
HANDSHAKE_S = 10
STALL_S = 8  # about 1 turn in 30 waited far longer for its first token than the usual 1 to 2 s
CANCEL_S = 2  # if app-server ignores turn/interrupt for this long, restart it
TEXT_ITEMS = ("userMessage", "agentMessage", "reasoning", "hookPrompt", "contextCompaction")


def problem_of(error):
    """The AgentOut problem a turn's error means, or None."""
    info = (error or {}).get("codexErrorInfo")
    status = next((v.get("httpStatusCode") for v in info.values() if isinstance(v, dict)), None) if isinstance(info, dict) else None
    return "limit" if info == "usageLimitExceeded" else "signed_out" if info == "unauthorized" or status == 401 else None


async def limit_ends(rpc):
    """When the account can go on, or None."""
    try:
        limits = (await rpc.request("account/rateLimits/read", {}, 3)).get("rateLimits") or {}
    except RuntimeError:
        return None
    windows = [w for w in (limits.get("primary"), limits.get("secondary")) if w and w.get("resetsAt")]
    full = [w for w in windows if (w.get("usedPercent") or 0) >= 100] or windows[:1]
    return max((w["resetsAt"] for w in full), default=None)


def mcp_servers():
    """MCP server names in the user's Codex config; `-c mcp_servers={}` does not remove them, so each is disabled."""
    home = Path(os.environ.get("CODEX_HOME") or Path.home() / ".codex")
    try:
        return list(tomllib.loads((home / "config.toml").read_text()).get("mcp_servers", {}))
    except (OSError, tomllib.TOMLDecodeError):
        return []


async def model_catalog(env):
    """The CLI's model catalog with code mode and extra tools off. In code_mode_only the models drive the Mac through
    a JavaScript exec tool, a model request per attempt; direct mode with these off leaves only request_user_input."""
    p = await asyncio.create_subprocess_exec(*CODEX, "debug", "models", env=env, stdout=asyncio.subprocess.PIPE)
    out, _ = await p.communicate()
    if p.returncode:
        raise RuntimeError(f"codex debug models exited with code {p.returncode}")
    catalog = json.loads(out)
    for m in catalog["models"]:
        m.update(tool_mode="direct", experimental_supported_tools=[], multi_agent_version=None,
                 apply_patch_tool_type=None)
    return catalog


class CodexExec:
    """Stands in for the app-server process when it does not start. `codex exec` runs once per call and keeps no
    conversation, so each call sends the system prompt and the text of the earlier turns again."""
    returncode = None

    def __init__(self, args, env, system):
        self.args, self.env, self.history = args, env, [system]
        self.proc = None

    def terminate(self):
        if self.proc and self.proc.returncode is None:
            self.proc.terminate()

    async def wait(self):
        pass

    async def call(self, content, *model):
        """Returns (reply, usage)."""
        text = "\n".join(c["text"] for c in content if c["type"] == "text")
        self.history.append(f"USER TURN\n{text}")
        with tempfile.TemporaryDirectory() as d:
            args = [*CODEX, "exec", "--json", "--ephemeral", "--skip-git-repo-check", "--ignore-user-config", "-s",
                    "read-only", "-C", d, *self.args, *model]
            for i, c in enumerate(c for c in content if c["type"] == "image"):
                path = Path(d) / f"{i}.jpg"
                path.write_bytes(base64.b64decode(c["source"]["data"]))
                args.append(f"--image={path}")
            self.proc = await asyncio.create_subprocess_exec(
                *args, "-", env=self.env, stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE)
            out, _ = await self.proc.communicate("\n\n".join(self.history).encode())
        reply, usage, error = None, {}, None
        for line in out.decode(errors="replace").splitlines():
            try:
                e = json.loads(line)
            except ValueError:
                continue
            if e.get("type") == "item.completed" and e["item"].get("type") == "agent_message" and reply is None:
                reply = e["item"].get("text") or ""
            elif e.get("type") == "turn.completed":
                usage = e.get("usage") or {}
            elif e.get("type") in ("error", "turn.failed"):
                error = e.get("message") or (e.get("error") or {}).get("message")
        if reply is None:
            raise RuntimeError(f"codex exec: {error or f'exited with code {self.proc.returncode}'}")
        self.history.append(f"YOUR REPLY\n{reply}")
        return reply, {"inputTokens": usage.get("input_tokens"), "cachedInputTokens": usage.get("cached_input_tokens"),
                       "outputTokens": usage.get("output_tokens"),
                       "reasoningOutputTokens": usage.get("reasoning_output_tokens")}


class CodexCLI(ClaudeCLI):
    name = "codex-cli"
    rules = NO_TOOLS
    persists = False  # app-server threads; app-server takes about 2.6 s before the first request of a new one
    long_edge = 1568
    webp = False

    def __init__(self, session, model=None):
        super().__init__(session)
        self.model = model or os.environ.get("MOONWALK_CODEX_MODEL", MODEL)
        self.catalog = {}  # what the CLI says about each model
        self.listed = None  # the file with it for the running app-server
        self.turn_id = None
        self.aborted = False

    @property
    def effort(self):
        """The least effort the model lists, "low" for one the catalog does not know."""
        levels = [r["effort"] for r in self.catalog.get(self.model, {}).get("supported_reasoning_levels") or []]
        return os.environ.get("MOONWALK_CODEX_EFFORT") or ("low" if "low" in levels or not levels else levels[0])

    @property
    def tier(self):
        """The fastest service tier the model lists."""
        tiers = [t["id"] for t in self.catalog.get(self.model, {}).get("service_tiers") or []]
        return os.environ.get("MOONWALK_CODEX_TIER") or ("ultrafast" if "ultrafast" in tiers else "priority")

    async def change_model(self, model):
        """The next turn goes to `model`, in the same thread; turn/start takes one."""
        self.fallback, self.model = self.fallback or self.model, model
        if not (self.inflight and not self.inflight.done()):
            self.resolved_model = model
        self.cache.clear()  # plans another model wrote
        print(f"{self.name} model: {model} effort {self.effort} tier {self.tier}", flush=True)

    async def launch(self):
        # Uses the CLI's own login, so an API key in this environment must not leak into it.
        env = child_env("OPENAI_API_KEY", "CODEX_API_KEY")
        args = [a for o in OVERRIDES for a in ("-c", o)]
        servers = [a for n in mcp_servers() for a in ("-c", f"mcp_servers.{n}.enabled=false")]
        self.thread, rpc, t0 = None, None, time.monotonic()
        try:
            listed = await model_catalog(env)
            self.catalog = {m["slug"]: m for m in listed["models"]}
            # Codex reads it again at every turn; closing it deletes it.
            self.listed = tempfile.NamedTemporaryFile("w", prefix="moonwalk-codex-models-", suffix=".json")
            self.listed.write(json.dumps(listed))
            self.listed.flush()
            rpc = await RPC.launch([*CODEX, "app-server", *args, *servers, "-c",
                                    f'model_catalog_json="{self.listed.name}"'], env, "codex app-server")
            await rpc.request("initialize", {"clientInfo": {"name": "moonwalk", "version": "0"}}, HANDSHAKE_S)
            rpc.notify("initialized", {})
            await self.start_thread(rpc)
        except FileNotFoundError:
            raise agent_out(self.name, "missing") from None
        except (RuntimeError, ValueError) as e:
            if rpc:
                rpc.terminate()
            print(f"{self.name} app-server did not start, using codex exec: {e}", flush=True)
            self.resolved_model = self.model
            return CodexExec(args, env, f"{self.system_prompt()}\n{self.rules}")
        except asyncio.CancelledError:
            if rpc:
                rpc.terminate()
            raise
        print(f"{self.name} model: {self.resolved_model} effort {self.effort} tier {self.tier}, ready in "
              f"{(time.monotonic() - t0) * 1000:.0f} ms", flush=True)
        return rpc

    async def start_thread(self, rpc):
        r = await rpc.request("thread/start", {
            "model": self.model, "baseInstructions": self.system_prompt(), "developerInstructions": self.rules,
            "serviceTier": self.tier, "ephemeral": True, "sandbox": "read-only", "approvalPolicy": "never",
            "cwd": tempfile.gettempdir()}, HANDSHAKE_S)
        self.thread = r["thread"]["id"]
        self.resolved_model, self.thread_model = r.get("model") or self.model, self.model

    def abort(self):
        self.aborted = True
        p = self.proc and self.proc.done() and not self.proc.cancelled() and not self.proc.exception() and self.proc.result()
        if isinstance(p, CodexExec):
            p.terminate()
        elif p and self.turn_id:
            self.stop_turn(p)

    def interrupt(self):
        """Stop an in-flight call — including a background prime turn — so a new user instruction starts promptly."""
        if self.s.takeover.is_set() or self.inflight and not self.inflight.done():
            self.invalidate_completion()
            self.sent_ax_version, self.sent_hotkeys = None, []
            self.abort()

    async def prime_turn(self):
        """Warm the codex app-server thread in the background on startup without waiting 5 s for screenshots."""
        if self.proc is None:
            return
        try:
            rpc = await asyncio.shield(self.proc)
        except (RuntimeError, ValueError, OSError, asyncio.CancelledError):
            return
        if isinstance(rpc, CodexExec):
            return  # codex exec keeps no server-side thread, so priming would only waste a process
        t0 = time.monotonic()
        prev_purpose, self.call_purpose = self.call_purpose, "prime"
        told, self.handover = self.handover, ""
        try:
            reply = await (await self.start_call([{"type": "text", "text": f"{told}\n\n{PRIME}" if told else PRIME}]))
        except (RuntimeError, ValueError, OSError, Interrupted, CallStalled) as e:
            self.handover = told
            print(f"{self.name} priming failed: {e}", flush=True)
            return
        finally:
            self.call_purpose = prev_purpose
        print(f"{self.name} primed in {(time.monotonic() - t0) * 1000:.0f} ms: {reply[:60]!r}", flush=True)

    async def reset_rpc(self, rpc):
        """Terminate a stuck or runaway app-server process so the next call starts clean."""
        rpc.terminate()
        await rpc.wait()
        if (self.proc and self.proc.done() and not self.proc.cancelled() and not self.proc.exception()
                and self.proc.result() is rpc):
            self.proc = None
        self.thread, self.turn_id = None, None
        self.sent_ax_version, self.sent_hotkeys = None, []

    async def close(self):
        if self.proc:
            self.proc.cancel()  # launch() ends the process if it is still starting
        await super().close()
        if self.listed:
            self.listed.close()

    def stop_turn(self, rpc):
        # The answer is not awaited: the turn ends with turn/completed either way.
        rpc.next_id += 1
        rpc.write({"id": rpc.next_id, "method": "turn/interrupt",
                   "params": {"threadId": self.thread, "turnId": self.turn_id}})

    async def call(self, content, on_delta=None):
        """One turn; returns the text of its first agent message. Logs time to first token, total time and tokens.
        `on_delta` gets each text chunk of that message as it streams."""
        self.aborted, self.turn_id = False, None
        if self.proc is None:
            self.start(prime=False)
        rpc = await self.proc
        self.marks.setdefault("request", t0 := time.monotonic())
        self.s.vlog("call")
        call_timeout = claude_cli.CALL_TIMEOUT_S
        if isinstance(rpc, CodexExec):
            try:
                reply, usage = await asyncio.wait_for(rpc.call(
                    content, "-m", self.model, "-c", f'model_reasoning_effort="{self.effort}"', "-c",
                    f'service_tier="{self.tier}"'), call_timeout)
            except TimeoutError:
                rpc.terminate()
                self.record_call_error(t0, "stalled", f"codex exec timed out after {call_timeout} s")
                raise CallStalled(f"codex exec timed out after {call_timeout} s") from None
            except RuntimeError as e:
                if self.aborted:
                    self.record_call_error(t0, "interrupted", "codex exec stopped")
                    raise Interrupted("codex exec stopped") from None
                self.record_call_error(t0, "error", str(e))
                raise
            self.log_call(t0, None, time.monotonic(), reply, usage)
            if on_delta:
                on_delta(reply)
            return reply
        if self.thread is None:
            await self.start_thread(rpc)
        inputs = [{"type": "text", "text": c["text"]} if c["type"] == "text" else
                  {"type": "image", "url": f"data:{c['source']['media_type']};base64,{c['source']['data']}"}
                  for c in content]
        while not rpc.events.empty():  # left over from the handshake or an earlier turn
            rpc.events.get_nowait()
        answering, self.unsent = self.model, None
        if answering != self.thread_model:
            self.resolved_model = self.thread_model = answering
        for attempt, stall_s in enumerate((STALL_S, call_timeout)):
            turn, reply, token_at, done, usage = await self.run_turn(rpc, inputs, on_delta, stall_s, call_timeout)
            if self.aborted:
                self.record_call_error(t0, "interrupted", "codex turn interrupted")
                raise Interrupted("codex turn interrupted")
            if turn:
                break
            self.record_call_error(t0, "stalled", f"no reply within {stall_s} s")
            if attempt == 0 and self.proc is not None and self.thread is not None:
                print(f"{self.name} no reply within {stall_s} s, sending the turn again", flush=True)
                continue
            if self.proc is not None:
                await self.reset_rpc(rpc)
            raise CallStalled(f"codex stalled after {stall_s} s")
        if reply is None:
            error = turn.get("error") or {}
            err = f"codex turn {turn.get('status')}: {error.get('message')}"
            self.record_call_error(t0, "error", err)
            if problem := problem_of(error):
                until = await limit_ends(rpc) if problem == "limit" else None
                if problem == "signed_out":
                    await self.reset_rpc(rpc)  # the next one reads the new sign-in
                raise agent_out(self.name, problem, error.get("message") or "", until)
            if error.get("codexErrorInfo") in REFUSED and answering == self.model and self.go_back(err):
                raise CallStalled("the model was refused")
            raise RuntimeError(err)
        self.fallback = answering
        self.log_call(t0, token_at, done, reply, usage)
        return reply

    async def run_turn(self, rpc, inputs, on_delta, stall_s, timeout_s):
        """(the finished turn, reply, time of the first token, time of the whole reply, usage). The turn is None if it
        was stopped because nothing came within stall_s."""
        r = await rpc.request("turn/start", {"threadId": self.thread, "input": inputs, "model": self.model, "effort": self.effort,
                                             "serviceTier": self.tier, "summary": "none"})
        self.turn_id = r["turn"]["id"]
        if self.aborted:
            self.stop_turn(rpc)
        t_start = time.monotonic()
        deadline = t_start + timeout_s
        token_at, reply, done, usage, stalled, stopped_at, written = None, None, None, {}, False, None, ""
        head = ""  # the reply's start: a create_artifact reply may be longer and slower
        while True:
            now = time.monotonic()
            if self.aborted or stalled:
                stopped_at = stopped_at or now
            if stopped_at is not None:
                wait = max(0.01, CANCEL_S - (now - stopped_at))
                if now - stopped_at >= CANCEL_S:
                    print(f"{self.name} did not stop after turn/interrupt; restarting it", flush=True)
                    await self.reset_rpc(rpc)
                    return None, None, token_at, None, usage
            else:
                remaining = deadline - now
                if remaining <= 0:
                    stalled = True
                    self.stop_turn(rpc)
                    continue
                waiting = not (token_at or reply is not None)
                wait = min(stall_s, remaining) if waiting else remaining
            try:
                m = await asyncio.wait_for(rpc.events.get(), wait)
            except TimeoutError:
                if stopped_at is not None:
                    continue
                stalled = True
                self.stop_turn(rpc)
                continue
            if m is None:
                if self.aborted:
                    return None, None, token_at, None, usage
                raise RuntimeError(f"codex app-server exited with code {rpc.returncode}")
            method, params = m["method"], m.get("params") or {}
            if (params.get("turnId") or (params.get("turn") or {}).get("id")) != self.turn_id:
                continue
            if method == "error" and problem_of(params.get("error")) == "signed_out":  # it would try again for 30 s
                return {"status": "failed", "error": params["error"]}, None, token_at, done, usage
            if method == "turn/completed":
                return None if stalled else params["turn"], reply, token_at, done, usage
            if stalled:
                continue
            if method == "item/agentMessage/delta" and reply is None:
                token_at = token_at or time.monotonic()
                self.marks.setdefault("token", token_at)
                chunk = params.get("delta", "")
                written += chunk
                if len(head) < 400:
                    head += chunk
                    if any(k in head for k in LONG_REPLIES):
                        if not self.s.at_step:
                            self.s.runs({"action": LONG_REPLIES[0]})
                        deadline = max(deadline, t_start + ARTIFACT_TIMEOUT_S)
                try:
                    deadline = still_writing(written, chunk, t_start, deadline)
                except CallStalled as e:
                    print(f"{self.name} call aborted: {e}; restarting", flush=True)
                    await self.reset_rpc(rpc)
                    raise
                if on_delta and not self.aborted:
                    on_delta(chunk)
            elif method == "item/completed" and params["item"]["type"] == "agentMessage" and reply is None:
                reply, done = params["item"].get("text") or "", time.monotonic()
                if params["item"].get("phase") != "final_answer":
                    # After a commentary message the turn would make another model request; the reply is this one.
                    self.stop_turn(rpc)
            elif method == "item/started" and reply is None and params["item"]["type"] not in TEXT_ITEMS:
                # A tool call would cost another model request; the empty reply gets the correction turn.
                print(f"{self.name} tool call: {json.dumps(params['item'])[:200]}", flush=True)
                reply, done = "", time.monotonic()
                self.stop_turn(rpc)
            elif method == "thread/tokenUsage/updated" and not usage:
                usage = params["tokenUsage"]["last"]  # the request that wrote the reply
