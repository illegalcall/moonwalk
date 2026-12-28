"""Decides whether speech heard hands-free during a task is meant for moonwalk, and what it does to that task.

Each question goes to the chosen agent, but never to the task's conversation: a small process of its own with Claude, a
second planner with every other agent."""
import asyncio
import json
import os
import re
import subprocess
import time

import clock

ENABLED = os.environ.get("MOONWALK_JUDGE", "1") == "1"
MODEL = os.environ.get("MOONWALK_JUDGE_MODEL", "sonnet")  # bench/README.md has the comparison
RENEW_AFTER = 20  # questions one process answers before a new one replaces it, so its conversation stays short
CALL_S = 15  # a process that does not answer in this long is replaced
AGENT_S = 8  # longest wait for another agent: one that thinks first needs 3 to 6 s
END_S = 4  # longest wait for a dropped question to end
WARM_S = 30  # and for its start with a first question of our own
VERDICTS = ("no", "stop", "quit", "change", "add", "more", "instead", "between", "own", "ask", "after", "keep")

PROMPT = """moonwalk is a voice agent that is doing a task on the user's Mac right now, by clicking and typing. The \
microphone is open in the room, so it also hears people talking to each other, phone calls, videos, music, the user \
talking to someone else or to themselves, words dictated into another app, and noise that speech recognition turned \
into words nobody said. For each thing heard, decide:

1. Is it meant for moonwalk? Judge the meaning in this situation, not the topic or the grammar. It is meant for \
moonwalk when it makes sense as the user speaking to moonwalk now: an order for this Mac, a correction or an answer \
that fits the task or moonwalk's last message, a question or a remark to moonwalk about what it is doing. It is not \
when it fits better as talk with a person (things in the room, favours, plans, small talk), as part of a video, call \
or song, as a remark about moonwalk to someone else ("it is ..."), or when it has no sensible connection to the \
situation. The user speaks only the languages named with the situation, sometimes mixed or written in Latin \
letters. Words in another language are noise or somebody else.
A short order that the app in front or the task could carry out is for moonwalk unless something points to a person, a \
video or a call. A sigh, a swear word, a loose "I think" or talk about how the user feels is not for moonwalk.
2. If it is, what does it need?

Answer with one of these words and nothing else:
no - not meant for moonwalk
stop - stop or pause the running task
quit - stop everything, also what still waits ("stop everything", "cancel all of it")
change - correct the running task, or words that were added to it: something it was asked for, has done, does now or \
does next is wrong after these words. This interrupts it
add - these words belong to the running task and make nothing in it wrong: a detail it does not have yet, one more \
thing it has to include, or an answer to moonwalk's question
more - the rest of what was heard just before and was for moonwalk, such as "and ..." after a pause, or a correction to \
a request that still waits
instead - drop the running task and do this other thing now, because the words say or clearly mean that the running task \
is no longer wanted ("no, open the other one", "forget that, ..."). A new request alone does not mean that, nor \
does another way to treat the same things, which is change: when in doubt it is not instead
between - another request that needs clicks or typing of its own, while the running task has no end of its own: it goes on until the user \
stops it ("keep going", "every time ...", "whenever ...", a game to play). The request is done in between, then the task goes on
ask - a question of its own that needs no click and no typing: moonwalk can answer it from what the screen shows, from \
what it did or knows, or by thinking
own - another request with work of its own, that makes sense whatever comes of the running task, which will end by itself
after - a request that cannot be done before the running task is finished, because it uses its result or goes on where it \
ends, or because the words say so ("then send it to ...", "when that is done, ...", "after that ..."). Being said later \
is no reason, nor is the same app
keep - the running task needs nothing: go on, thanks, a comment, a complaint that it stopped or misheard. For a \
question whose answer you are sure of, from the situation or because it is common knowledge, write "keep: " and the \
answer in one sentence, in the language of the question. Never answer that it comes later: a request that was said \
before and still waits is own or ask."""


def describe(goal="", steps=(), said="", said_ago=None, app="", window="", queue=(), playing=(), recent=(), sure=False,
             doubtful=False, languages=("en", "hi"), asked=None, also="", age=None):
    """The situation, as the judge reads it before the words that were heard. `age`: seconds since the running task began."""
    def earlier(ago, what):
        return what if age is not None and ago > age else ""
    lines = [f"The user speaks: {', '.join(languages)}", f"Running task: {json.dumps(goal, ensure_ascii=False)}"]
    lines += [f"Its last steps: {'; '.join(steps)}"] if steps else ["It has done no step yet."]
    if queue:
        lines.append(f"Requests that wait: {json.dumps(list(queue), ensure_ascii=False)}")
    if said:
        lines.append(f"moonwalk last said {said_ago:.0f} s ago{earlier(said_ago, ', before this task')}: {json.dumps(said, ensure_ascii=False)}")
    if asked:
        lines.append(f"moonwalk asked {asked[0]:.0f} s ago and waits for the answer: {json.dumps(asked[1], ensure_ascii=False)}, "
                     f"with the choices {json.dumps(asked[2], ensure_ascii=False)}")
    lines.append(f"In front: {app or 'unknown'}" + (f", window {json.dumps(window, ensure_ascii=False)}" if window else ""))
    if playing:
        lines.append(f"Other apps with sound: {'; '.join(playing)}")
    for ago, text, verdict in recent:
        lines.append(f"Heard {ago:.0f} s before{earlier(ago, ', during an earlier task')}: {json.dumps(text, ensure_ascii=False)} ({verdict})")
    if sure:
        lines.append("The user pressed the talk button for this, so it is certainly meant for moonwalk; do not answer no.")
    if doubtful:
        lines.append("Speech recognition took this for a language the user does not speak, so the words may be somebody "
                     "else's, translated. It is often wrong about single words.")
    if also:
        lines.append(f"About the words heard now: {also}")
    lines.append(f"Now: {clock.day(time.time())}")
    return "\n".join(lines)


def sound_users(assertions, name, own=()):
    """Which other apps play sound or use the microphone, from the output of `pmset -g assertions`."""
    found = []
    for pid, device in re.findall(r"Created for PID: (\d+)\.\s*\n\s*Resources: (.+)", assertions):
        if int(pid) not in own and (app := name(int(pid))):
            found.append(f"{app} {'plays sound' if 'audio-out' in device else 'uses the microphone'}")
    return list(dict.fromkeys(found))


def playing():
    """sound_users now, without moonwalk itself. Takes about 20 ms."""
    def name(pid):
        return os.path.basename(subprocess.run(["ps", "-o", "comm=", "-p", str(pid)], capture_output=True, text=True,
                                               timeout=1).stdout.strip())
    try:
        out = subprocess.run(["pmset", "-g", "assertions"], capture_output=True, text=True, timeout=1).stdout
        return sound_users(out, name, own={os.getpid(), os.getppid()})
    except (OSError, subprocess.SubprocessError):
        return []


async def launch(model, prompt):
    """A Claude process without tools, thinking or a conversation on disk."""
    import claude_cli  # it imports server, which imports this module
    env = {k: v for k, v in os.environ.items() if k != "ANTHROPIC_API_KEY"}  # the CLI's own login, as in claude_cli
    env.update(MAX_THINKING_TOKENS="0", CLAUDE_CODE_DISABLE_ADAPTIVE_THINKING="1")
    return await asyncio.create_subprocess_exec(
        *claude_cli.CLAUDE, "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
        "--include-partial-messages",
        "--model", model, "--system-prompt", prompt, "--tools", "", "--strict-mcp-config",
        "--setting-sources", "", "--no-session-persistence", "--safe-mode",
        "--settings", '{"alwaysThinkingEnabled":false,"effortLevel":"low"}',
        env=env, stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL,
        limit=1 << 22)


def read(said):
    """(verdict, answer to a question) in what the model wrote."""
    said, word = said.strip(), ""
    for part in (said, said.splitlines()[-1] if said else ""):  # now and then it explains first
        word, _, answer = part.partition(":")
        word = word.strip(" .\n").lower()
        if word in VERDICTS:
            return word, answer.strip() if word == "keep" else ""
    raise ValueError(f"the judge answered {said!r}")


def tell_early(written, early):
    """Gives `early` the verdict once it is written."""
    word = written.strip(" .\n").lower()
    if word in VERDICTS and word != "keep" and not early.done():
        early.set_result((word, ""))


class Judge:
    """Answers one question at a time; `spare` further processes answer those asked meanwhile."""

    provider = "claude-cli"
    drops = False  # whether a question ends when nobody waits for its answer any more

    def __init__(self, model=None, spare=0):
        self.model = model or MODEL
        self.spare = Judge(model, spare - 1) if spare else None
        self.proc = None  # future of the running process
        self.asked = 0  # questions the current process has had
        self.lock = asyncio.Lock()
        self.usage = {}  # token counts of the last answer
        self.resolved_model = None  # model id the CLI reports in its init event
        self.tasks = set()

    def start(self):
        if self.spare:
            self.spare.start()
        if self.proc is None:
            self.asked, self.proc = 0, asyncio.ensure_future(launch(self.model, PROMPT))

    def free(self):
        """How many processes answer nothing now."""
        return (not self.lock.locked()) + (self.spare.free() if self.spare else 0)

    async def ask(self, situation, heard):
        """(verdict, answer to a question). A caller may stop waiting; the reply is still read, so the next question
        gets its own."""
        if self.spare and self.lock.locked():
            try:
                return await self.spare.ask(situation, heard)
            finally:
                self.usage = self.spare.usage
                self.resolved_model = self.spare.resolved_model or self.resolved_model
        early = asyncio.get_running_loop().create_future()
        task = asyncio.ensure_future(self._ask(f"{situation}\nHeard now: {json.dumps(heard, ensure_ascii=False)}", early))
        self.tasks.add(task)
        task.add_done_callback(self.tasks.discard)
        task.add_done_callback(lambda t: t.cancelled() or t.exception())
        try:
            await asyncio.wait({task, early}, return_when=asyncio.FIRST_COMPLETED)
        except asyncio.CancelledError:
            if self.drops:
                task.cancel()
            raise
        if task.cancelled() and not early.done():
            raise RuntimeError("the judge was closed")
        return early.result() if early.done() else task.result()

    async def _ask(self, text, early):
        """The same as ask. `early` gets the answer as soon as its word is written, before the turn has ended."""
        written = ""
        async with self.lock:
            self.start()
            try:
                async with asyncio.timeout(CALL_S):
                    p = await self.proc
                    p.stdin.write((json.dumps({"type": "user", "message": {"role": "user", "content": text}}) + "\n").encode())
                    await p.stdin.drain()
                    while True:
                        if not (line := await p.stdout.readline()):
                            raise RuntimeError(f"the judge's claude exited with code {await p.wait()}")
                        e = json.loads(line)
                        if e.get("type") == "result":
                            break
                        if e.get("subtype") == "init":
                            self.resolved_model = e.get("model")
                        event = e.get("event") or {}
                        if event.get("type") == "message_start":
                            self.usage = event["message"].get("usage") or {}
                        written += (event.get("delta") or {}).get("text") or ""
                        tell_early(written, early)
            except BaseException:
                self.renew()
                raise
            self.asked, self.usage = self.asked + 1, e.get("usage") or {}
            if self.asked >= RENEW_AFTER:
                self.renew()
        if e.get("is_error"):
            raise ValueError(f"the judge answered {e.get('result')!r}")
        return read(str(e.get("result") or ""))

    def renew(self):
        old, self.proc = self.proc, None
        self.start()
        import claude_cli
        t = asyncio.ensure_future(claude_cli.stop_process(old))
        self.tasks.add(t)
        t.add_done_callback(self.tasks.discard)

    async def close(self):
        if self.spare:
            await self.spare.close()
        for t in list(self.tasks):
            t.cancel()
        await asyncio.gather(*self.tasks, return_exceptions=True)
        if self.proc:
            import claude_cli
            await claude_cli.stop_process(self.proc)


class Room:
    """What a planner uses of its session, for one that only judges."""
    job_id = at_step = "judge"
    active_request_id, ax = None, {}

    def __init__(self):
        self.takeover, self.usage, self.tasks = asyncio.Event(), {}, set()

    def spawn(self, coro):
        t = asyncio.ensure_future(coro)
        self.tasks.add(t)
        t.add_done_callback(self.tasks.discard)
        return t

    def vlog(self, *_):
        pass

    def hide_typed(self, *_, **__):
        return []

    def record_model_call(self, input_tokens=0, cached_input_tokens=0, output_tokens=0, **_):
        self.usage = {"input_tokens": input_tokens - cached_input_tokens, "cache_read_input_tokens": cached_input_tokens,
                      "output_tokens": output_tokens}


def helper(make, prompt):
    """A further planner of the chosen agent, started, that has `prompt` in place of the planner's instructions."""
    p = make(Room())
    p.system_prompt, p.rules, p.json_only = lambda: prompt, "You have no tools.", False
    p.start(prime=False)
    return p


class AgentJudge(Judge):
    """The same with any other agent: `make` makes its planner, which gets PROMPT in place of the planner's instructions."""
    drops, wait_s = True, AGENT_S

    def __init__(self, make, spare=0):
        super().__init__()
        self.make, self.spare, self.planner = make, AgentJudge(make, spare - 1) if spare else None, None
        self.closing = set()

    def start(self):
        if self.spare:
            self.spare.start()
        if self.planner is None:
            self.asked, self.planner = 0, helper(self.make, PROMPT)
            self.provider, self.model = self.planner.name, self.planner.model
            if not hasattr(self.planner, "api"):  # a program's first answer takes seconds longer
                t = asyncio.ensure_future(self._ask(f"{describe()}\nHeard now: \"\"", asyncio.Future(), WARM_S))
                self.tasks.add(t)
                t.add_done_callback(self.tasks.discard)
                t.add_done_callback(lambda t: t.cancelled() or t.exception())

    async def _ask(self, text, early, limit=AGENT_S):
        written = ""

        def on_delta(chunk):
            nonlocal written
            written += chunk
            tell_early(written, early)
        async with self.lock:
            self.start()
            planner, call = self.planner, None
            try:
                async with asyncio.timeout(limit):
                    if planner.proc:
                        await asyncio.shield(planner.proc)  # a start that takes longer goes on for the next question
                    call = asyncio.ensure_future(planner.call([{"type": "text", "text": text}], on_delta))
                    await asyncio.wait({call})
                    said = call.result()
            except BaseException:
                planner.abort()
                if call and not call.done():  # the program takes no other question before this one has ended
                    await asyncio.wait({call}, timeout=END_S)
                    call.cancel()
                if planner.proc and planner.proc.done() and not planner.current():
                    self.renew()
                raise
            self.asked, self.usage, self.resolved_model = self.asked + 1, planner.s.usage, planner.resolved_model
            if self.asked >= RENEW_AFTER:
                self.renew()
                self.start()
        return read(said)

    def use(self, make):
        """From now on another model of the same agent."""
        self.make = make
        if self.spare:
            self.spare.use(make)
        if self.planner and not self.lock.locked():
            self.renew()
        self.asked = RENEW_AFTER  # after the answer it is giving

    def renew(self):
        old, self.planner = self.planner, None
        t = asyncio.ensure_future(old.close())
        self.closing.add(t)
        t.add_done_callback(self.closing.discard)

    async def close(self):
        if self.spare:
            await self.spare.close()
        for t in list(self.tasks):
            t.cancel()
        await asyncio.gather(*self.tasks, return_exceptions=True)
        if self.planner:
            self.renew()
        await asyncio.gather(*self.closing, return_exceptions=True)
