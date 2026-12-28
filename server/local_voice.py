"""Spoken instructions that fastpath.py understands run without a model call."""
import asyncio
import json
import os
import time

import fastpath
import voice
from observation import CHANGE_TIMEOUT_S as LOCAL_CHANGE_TIMEOUT_S, Observation, no_change
from server import step_label

# A final within this long of the previous one, or of the voice task ending, continues that instruction.
DICTATION_GAP_S = 5
# Spoken instructions fastpath.py understands run without a model call.
FAST_PATH = os.environ.get("MOONWALK_FAST_PATH", "1") == "1"
CALC_WAIT_S = 0.8  # fast path: silence after a final before the operation key completes a calculation


class LocalStop(Exception):
    """The fast path met a refusal or takeover; the planner gets the next instruction."""


def new_local():
    return {"opened": set(), "keys": [], "cmds": [], "typed": "", "calc": []}


class LocalVoice:
    """The words of a spoken instruction, and the ones that run without a model call. ClaudeCLI, which is one, keeps the state."""

    def clear_heard(self):
        self.heard = []
        self.heard_at = self.spoke_at = 0.0
        self.heard_event.clear()

    def reset_local(self):
        if self.local_req_id is not None:
            self.s.end_telemetry_request(status="interrupted", mode="fast_path", request_id=self.local_req_id)
            self.local_req_id = None
        self.local, self.local_want, self.local_final, self.local_transcript_id = new_local(), None, False, None

    def prepare_queued(self, text, source):
        """Reset per-utterance spoken buffers before starting a queued follow-up instruction."""
        self.reset_local()
        self.clear_heard()
        if source == "voice":
            now = time.monotonic()
            self.heard = [text]
            self.heard_at = self.spoke_at = now

    def spoken_so_far(self, partial=None):
        """The spoken instruction so far, starting afresh after a pause of DICTATION_GAP_S."""
        now = time.monotonic()
        if not self.voice_running and now - max(self.heard_at, self.spoke_at) > DICTATION_GAP_S:
            self.heard, self.local, self.local_final = [], new_local(), False
            self.s.takeover.clear()  # a new spoken instruction, like a typed one, ends a takeover
        self.spoke_at = now
        return " ".join(self.heard + ([partial] if partial else []))

    def local_feed(self, text, final):
        """Hands the newest transcript to the local fast path; one worker applies only the newest."""
        self.local_want = (text, final)
        if self.local_task is None or self.local_task.done():
            self.local_task = self.s.spawn(self.local_run())

    async def local_run(self):
        s = self.s
        try:
            while self.local_want:
                (text, final), self.local_want = self.local_want, None
                ops = fastpath.parse(text, s.allowed_apps or s.installed_apps, s.frontmost_app, final)
                if ops and not final:
                    # Before the final transcript only setup runs; typed text and numbers wait until they are complete.
                    ops = [o for o in ops if o[0] == "open" or o == ("keys", fastpath.COMMANDS["new document"])]
                if not ops:
                    continue
                if s.active_mode != "fast_path" or not s.active_started_at:
                    s.reset_active(goal=text, mode="fast_path")
                else:
                    s.active_goal = text
                if self.local_req_id is None:
                    self.local_req_id = s.begin_telemetry_request(
                        text, source="voice", transcript_raw=text, mode="fast_path",
                        transcript_id=self.local_transcript_id,
                    )
                    self.local_transcript_id = None
                else:
                    s.telemetry.update_request(self.local_req_id, instruction=text, transcript_raw=text)
                    if self.local_transcript_id:
                        s.telemetry.link_transcript(self.local_transcript_id, self.local_req_id)
                        self.local_transcript_id = None
                # The user may still correct the second number: the operation key ends a calculation only after
                # CALC_WAIT_S without a newer transcript.
                complete = any(o[0] == "calc" and o[4] for o in ops)
                try:
                    for op in ops:
                        await self.local_apply(op[:4] + (False,) if op[0] == "calc" else op)
                    if complete:
                        s.emit_status("waiting", "Waiting to see if you correct the number…")
                        await asyncio.sleep(CALC_WAIT_S)
                        if self.local_want:
                            continue
                        await self.local_apply(next(o for o in ops if o[0] == "calc"))
                except LocalStop as e:
                    print(f"{self.name} fast path stopped: {e}", flush=True)
                    if self.local_req_id is not None:
                        st = "interrupted" if s.takeover.is_set() else "failed"
                        s.end_telemetry_request(status=st, reply=str(e), mode="fast_path", request_id=self.local_req_id)
                        self.local_req_id = None
                    self.local, self.local_final = new_local(), False
                    if final and ("key_not_allowed" in str(e) or str(e).startswith("find ")) and not s.takeover.is_set():
                        s.instruct(text, source="voice")
                    return
                if final:
                    done = [f"opened {o[1]}" for o in ops if o[0] == "open"]
                    done += [f'typed "{self.local["typed"]}"' for o in ops if o[0] == "type"]
                    done += [f"entered {o[1]} {o[2]} {o[3]} in Calculator" for o in ops if o[0] == "calc"]
                    done += [f"pressed {'+'.join(o[1])}" for o in ops if o[0] == "keys"]
                    done += [step_label(o[1], s.ax) for o in ops if o[0] == "cmd"]
                    changed = await self.confirm_local()
                    if s.takeover.is_set():
                        if self.local_req_id is not None:
                            s.end_telemetry_request(status="interrupted", mode="fast_path", request_id=self.local_req_id)
                            self.local_req_id = None
                        return
                    if self.local_want:
                        continue
                    msg = "Done: " + ", ".join(done) + "." if changed else no_change(self.local.get("last_command", {"action": "command"}))
                    print(f"{self.name} fast path reply: {msg}", flush=True)
                    for st in s.active_steps:
                        st["status"] = "done"
                    if self.local_req_id is not None:
                        s.end_telemetry_request(status="done", reply=msg, mode="fast_path", request_id=self.local_req_id)
                        self.local_req_id = None
                    self.say(msg)
                    self.history.append((text, msg))
                    s.recent_done.append((text, msg))
                    if hasattr(s, "record_task_summary"):
                        s.record_task_summary(text, msg, local=True)
                    self.local_final = False
        finally:
            if asyncio.current_task().cancelling():
                if self.local_req_id is not None:
                    s.end_telemetry_request(status="interrupted", mode="fast_path", request_id=self.local_req_id)
                    self.local_req_id = None
            else:
                self.local_final = False
                if s.queue:
                    s.kick_queue()

    async def confirm_local(self):
        observation = self.local.get("observation")
        return observation is not None and await observation.wait(self.s, LOCAL_CHANGE_TIMEOUT_S)

    async def local_do(self, cmd):
        s = self.s
        s.hide_typed([cmd])
        label = step_label(cmd, s.ax)
        s.active_steps.append({"label": label, "status": "running"})
        s.emit_status("acting", label)
        self.local["observation"] = Observation(s)
        self.local["last_command"] = dict(cmd)
        res = await s.run_command(cmd, None, via="fast_path")
        print(f"{self.name} fast path: {json.dumps(cmd)} -> {res.get('ok', res.get('reason'))}", flush=True)
        if not res.get("ok"):
            raise LocalStop(f"{cmd['action']} {res.get('reason') or res.get('error')}")
        s.active_steps[-1]["status"] = "done"

    async def wait_for(self, ok, s=3):
        for _ in range(int(s / 0.05)):
            if ok():
                return True
            await asyncio.sleep(0.05)
        return False

    async def local_apply(self, op):
        """Brings the screen to what op asks for, given what the fast path already did (self.local)."""
        s, L = self.s, self.local
        names = lambda: {(e.get("role"), e.get("name")) for e in s.ax.values()}
        if op[0] == "open":
            if op[1] not in L["opened"]:
                L["opened"].add(op[1])
                await self.local_do({"action": "open_app", "app": op[1]})
                await self.wait_for(lambda: s.ax_app == op[1])
        elif op[0] == "keys":
            if op not in L["keys"]:
                L["keys"].append(op)
                await self.local_do({"action": "key", "keys": op[1]})
        elif op[0] == "cmd":
            key_sig = json.dumps(op[1], sort_keys=True)
            if key_sig not in L["cmds"]:
                L["cmds"].append(key_sig)
                await self.local_do(op[1])
        elif op[0] == "type":
            if ("AXButton", "New Document") in names() and not L["typed"]:
                await self.local_do({"action": "click", "target": {"role": "AXButton", "name": "New Document"}})
                await self.wait_for(lambda: any(r == "AXTextArea" for r, _ in names()))
            remove, add = fastpath.diff(L["typed"], op[1])
            for _ in range(remove):
                await self.local_do({"action": "key", "keys": ["delete"]})
            if add:
                await self.local_do({"action": "type", "text": "".join(add)})
            L["typed"] = op[1]
        elif op[0] == "calc":
            await self.wait_for(lambda: s.ax_app == "Calculator")
            rpn = ("AXButton", "Swap") in names()
            want = fastpath.calc_keys(*op[1:], rpn=rpn)
            remove, add = fastpath.diff(L["calc"], want)
            if not L["calc"] or not all(k.isdigit() for k in L["calc"][len(L["calc"]) - remove:]):
                # Only digits can be taken back one at a time; otherwise clear and enter it all again.
                await self.local_do({"action": "key", "keys": ["escape"]})
                remove, add = 0, want
            for _ in range(remove):
                await self.local_do({"action": "key", "keys": ["delete"]})
            for k in add:
                await self.local_do({"action": "key", "keys": ["return"]} if k == "return" else {"action": "type", "text": k})
            L["calc"] = want

    def on_partial(self, text):
        s = self.s
        if time.monotonic() - self.dictated_at <= DICTATION_GAP_S:
            self.dictated_at = time.monotonic()
        if FAST_PATH and not s.asked and not self.voice_running and not (s.model_task and not s.model_task.done()):
            if self.local_final and self.local_task and not self.local_task.done() and voice.is_followup_task(text):
                return
            joined = self.spoken_so_far(text)
            if fastpath.parse(joined, s.allowed_apps or s.installed_apps, s.frontmost_app, False):
                self.local_feed(joined, final=False)

    def hear(self, text, wrong=False):
        """Adds words to the running instruction; the next call has them. Only when they make the running plan `wrong`
        does that end at the step it has reached. Returns whether an instruction is running that takes them."""
        if not self.planning or self.s.takeover.is_set():  # a stopped one only ends
            return False
        self.heard.append(text)
        self.heard_at, self.heard_version = time.monotonic(), self.heard_version + 1
        if wrong:
            self.changed = self.heard_version
            self.heard_event.set()
        return True

    def reread(self):
        """The context says something new about the words of the instruction: a reply begun without it is written anew."""
        if self.planning and not self.acted_steps:
            self.heard_version += 1
            self.changed = self.heard_version
            self.heard_event.set()

    def on_final(self, text):
        s = self.s
        if s.model_task and not s.model_task.done() and not self.voice_running:
            return False  # typed/directed/planner task is running; enqueue via Session
        if self.voice_running:
            if not self.dictating and not voice.is_correction(text) and voice.is_followup_task(text):
                return False  # enqueue on Session.queue instead of cutting or merging into Task 1
            return self.hear(text, voice.is_correction(text))
        # If fastpath is running on an earlier finalized utterance and this is a separate follow-up,
        # let Session enqueue it instead of dropping or colliding.
        if self.local_final and self.local_task and not self.local_task.done() and voice.is_followup_task(text):
            return False

        def typed(said):
            ops = fastpath.parse(said, s.allowed_apps or s.installed_apps, s.frontmost_app, True) or []
            return next((" ".join(op[1].split()) for op in ops if op[0] == "type"), "")
        gap = time.monotonic() - max(self.heard_at, self.spoke_at)
        said = " ".join(self.heard) if gap <= DICTATION_GAP_S else ""
        before = typed(said)
        # After a completed voice task, a new follow-up task within DICTATION_GAP_S must start fresh (no stale heard).
        if self.heard and not (self.local_task and not self.local_task.done()) and voice.is_followup_task(text):
            self.clear_heard()
        joined = self.spoken_so_far(text)
        # Words after "type hello" can be more to type, a question, or talk in the room: the planner decides. Only a
        # correction that adds nothing ("not alpha, beta") is typed here.
        added = before and self.heard and len(typed(joined).split()) > len(before.split())
        if FAST_PATH and not s.asked and text not in s.doubtful and not added \
                and fastpath.parse(joined, s.allowed_apps or s.installed_apps, s.frontmost_app, True):
            self.heard.append(text)
            self.heard_at, self.heard_version = time.monotonic(), self.heard_version + 1
            self.heard_event.set()
            self.local_transcript_id = getattr(s, "pending_transcript_id", None)
            self.local_final = True
            self.local_feed(joined, final=True)
            return True
        if before:
            self.dictated_at, self.dictated = time.monotonic(), (
                f"Seconds ago the user said {json.dumps(said, ensure_ascii=False)} and {json.dumps(before, ensure_ascii=False)} was "
                "typed without a call to you; the cursor is after it.")
        if self.local_task and not self.local_task.done():
            return False
        # Nothing is running, so this starts a new instruction for the planner. Words kept for fast-path
        # dictation ("type moonwalk" then "test alpha") belong to a finished task and must not be joined to it.
        self.heard = [text]
        self.heard_at, self.heard_version = time.monotonic(), self.heard_version + 1
        self.heard_event.set()
        return False
