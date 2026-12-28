"""Sends commands and plans to the client and waits for their results."""
import asyncio
import json
import time
import uuid

import live

RESULT_TIMEOUT_S = 10


class Execution:
    """The part of a Session that carries out commands and plans. The Session keeps the state."""

    async def run_command(self, cmd, frame, asked=False, via=None):
        """Check policy, send one command, return the client's result or nack message.

        `frame` is the Frame the model acted on, used for the latency log. `asked`: the user named this very action,
        so it is not held for review.
        """
        if self.takeover.is_set():
            return {"type": "computer.input.nack", "id": None, "reason": "user_takeover"}
        if cmd["action"] == "read_text":
            self.model.text_requested = True
            self.model._ax_cache = None
            self.ax_version += 1
        self.next_id += 1
        self.hide_typed([cmd])
        cmd = {"id": f"c{self.next_id}", **cmd}
        if self.runs_here(cmd):
            return self.run_local(cmd, via)
        async with self.hands_lock:  # one task's input at a time, in its own app
            await self.settled()
            if self.takeover.is_set():
                return {"type": "computer.input.nack", "id": cmd["id"], "reason": "user_takeover"}
            self.uses_hands([cmd])
            await self.raise_home()
            return await self._send_command(cmd, frame, asked, via)

    async def raise_home(self):
        """With the hands lock held: brings this task's app back to the front when another task sent input last."""
        home = self.home_app
        if home and self.last_hands not in (None, self.job_id) and (self.ax_app or self.frontmost_app or "").lower() != home.lower():
            self.next_id += 1
            await self._send_command({"id": f"c{self.next_id}", "action": "open_app", "app": home}, None, True, "restore")
            for _ in range(30):  # the client reports the new front app in a state_snapshot
                if (self.ax_app or self.frontmost_app or "").lower() == home.lower():
                    break
                await asyncio.sleep(0.05)
        self.last_hands = self.job_id

    async def _send_command(self, cmd, frame, asked=False, via=None):
        """run_command after its local actions, with the hands lock held."""
        t0 = time.monotonic()
        elements = dict(self.ax)
        act_app = cmd.get("app") or self.ax_app or self.frontmost_app or ""
        held = not asked and self.needs_review(cmd)
        if held and not await self.approved(cmd, elements, act_app, via, t0):
            return {"type": "computer.input.nack", "id": cmd["id"], "reason": "safety"}
        fut = asyncio.get_running_loop().create_future()
        self.pending[cmd["id"]] = fut
        self.activity_sent = self.activity
        self.runs(cmd)
        self.send({"type": "computer.commands", "commands": [cmd], **self.planned_on(via)})
        self.dispatched.append(time.monotonic())
        self.vlog("command", json.dumps(cmd))
        if frame and not held:
            self.latencies.append((time.monotonic() - frame.arrived) * 1000)
        try:
            res = await self.input_result(fut, {cmd["id"]}, RESULT_TIMEOUT_S + cmd.get("hold_ms", 0) / 1000)
        except TimeoutError:
            self.pending.pop(cmd["id"], None)
            res = {"type": "computer.command.results", "id": cmd["id"], "ok": False, "error": "timeout"}
        dur_ms = round((time.monotonic() - t0) * 1000)
        if res.get("ok"):
            outcome, err = ("held_allowed" if held else "ok"), ""
        elif res.get("reason") == "user_takeover":
            outcome, err = "takeover", "user_takeover"
        elif res.get("error") == "timeout":
            outcome, err = "timeout", "timeout"
        elif res.get("type") == "computer.input.nack":
            detail = res.get("detail")
            outcome = "refused"
            err = f"{res.get('reason') or 'nack'}: {detail}" if detail else str(res.get("reason") or "nack")
        else:
            outcome, err = "failed", str(res.get("error") or res.get("reason") or "failed")
        self.record_action_event(
            cmd, outcome=outcome, error=err, duration_ms=dur_ms, settle_ms=res.get("settle_ms"),
            via=via, elements=elements, app=act_app, delivery=res.get("delivery"),
        )
        return res

    def planned_on(self, via):
        """The picture the planner wrote a step on: the client refuses the step when the screen was gone since."""
        return {"still": self.still_id} if via == "plan" and self.still_id else {}

    async def input_result(self, awaitable, ids, timeout):
        result = asyncio.ensure_future(awaitable)
        remaining = timeout
        try:
            while True:
                paused = bool(ids & self.input_waiting)
                changed = asyncio.create_task(self.input_changed.wait())
                started = time.monotonic()
                try:
                    done, _ = await asyncio.wait(
                        {result, changed}, timeout=None if paused else max(0, remaining),
                        return_when=asyncio.FIRST_COMPLETED,
                    )
                finally:
                    changed.cancel()
                if result in done:
                    return result.result()
                if not paused:
                    remaining -= time.monotonic() - started
                if not done:
                    raise TimeoutError
        finally:
            if not result.done():
                result.cancel()
            self.input_waiting.difference_update(ids)

    async def run_plan(self, steps, frame=None, via=None, follow=None):
        """_run_plan, and whether the plan ended with a screenshot of the screen: the planner's next picture is then the
        whole display, also where pictures show only the front window."""
        self.whole_screen = False
        if not steps:
            return None, [], [], {"type": "plan.completed", "plan_id": None}
        plan_id, sent, results, end = out = await self._run_plan_locked(steps, frame, via, follow)
        last = sent[-1] if sent else {}
        self.whole_screen = (last.get("action") == "screenshot" and last.get("scope", "screen") == "screen"
                             and not last.get("region") and not last.get("earlier") and len(results) == len(sent)
                             and (end or {}).get("type") == "plan.completed")
        return out

    async def _run_plan_locked(self, steps, frame, via, follow):
        """_run_plan with the hands lock held, unless every step runs on the server."""
        if self.takeover.is_set() or all(self.runs_here(st) for st in steps):
            return await self._run_plan(steps, frame, via, follow)
        async with self.hands_lock:
            await self.settled()
            if self.takeover.is_set():
                return None, [], [], {"type": "user.takeover"}
            self.uses_hands(steps)
            await self.raise_home()
            return await self._run_plan(steps, frame, via, follow)

    async def append_step(self, plan_id, sent, follow):
        """Adds the step `follow` returns, if any, to a plan that still runs."""
        step = await follow()
        if step and plan_id in self.plans:
            self.next_id += 1
            sent.append({"id": f"c{self.next_id}", **step})
            self.plans[plan_id][1].add(sent[-1]["id"])
            self.send({"type": "plan.append", "plan_id": plan_id, "steps": sent[-1:]})

    async def _run_plan(self, steps, frame=None, via=None, follow=None):
        """Send steps (with check and timeout_ms) as one computer.plan.

        Returns (plan_id, sent steps, plan.step_result messages, end), where end is the plan.completed,
        plan.check_failed, plan.stopped, computer.input.nack, user.takeover or failed plan.step_result message, or
        {"type": "timeout"}. Sends plan.cancel unless the client ended the plan itself. `follow` may return one more
        step while the plan runs; it is left out of the sent steps when the plan had ended before the client got it.
        """
        if self.takeover.is_set():
            return None, [], [], {"type": "user.takeover"}
        self.before_plan(steps)
        self.next_plan += 1
        plan_id = f"p{self.next_plan}"
        elements = dict(self.ax)
        sent = []
        for step in steps:
            self.next_id += 1
            sent.append({"id": f"c{self.next_id}", **{k: v for k, v in step.items() if step["action"] != "live" or k not in live.OWN}})
            if step["action"] == "watch":
                sent[-1]["watch_id"] = uuid.uuid4().hex
                self.watching[sent[-1]["watch_id"]] = (step.get("region"), [])
        if local := [st for st in sent if self.runs_here(st)]:
            results = []
            for st in local:
                res = {**self.run_local(st, via or "plan"), "type": "plan.step_result", "plan_id": plan_id}
                if not res["ok"]:
                    return plan_id, sent, results, res
                results.append(res)
            if len(local) == len(sent):
                return plan_id, sent, results, {"type": "plan.completed", "plan_id": plan_id}
            # ponytail: local steps in a mixed plan run first, out of order; plans stream one step at a time anyway.
            sent = [st for st in sent if not self.runs_here(st)]
        for st in sent:  # what the task is about, for the texts that come and go near it
            target = elements.get(t) if isinstance(t := st.get("target"), str) else next(
                (e for e in elements.values() if isinstance(t, dict) and t.get("name") and e.get("name") == t["name"]), None)
            if place := st.get("region") or (target or {}).get("frame") or ([st["x"], st["y"], 0, 0] if "x" in st and "y" in st else None):
                self.flashes.places.append(place)
        self.flashes.ran(time.monotonic())
        q = asyncio.Queue()
        self.plans[plan_id] = (q, {s["id"] for s in sent})
        self.send({"type": "computer.plan", "plan_id": plan_id, "steps": sent,
                   **({"view": self.view} if self.view is not None else {}), **self.planned_on(via)})
        more = follow and self.spawn(self.append_step(plan_id, sent, follow))
        step_t0 = time.monotonic()
        self.dispatched.append(step_t0)
        self.vlog("command", json.dumps(sent[0]))
        if frame:
            self.latencies.append((step_t0 - frame.arrived) * 1000)
        results, end = [], None
        try:
            while end is None:
                step_idx = min(len(results), len(sent) - 1)
                step = sent[step_idx]
                if not self.at_step or self.at_step[1] is not step:
                    self.runs(step)
                self.at_step = plan_id, step, step_t0, sent[step_idx:]
                own_ms = step.get("timeout_ms", 2000) + step.get("ms", 0)
                own_ms += max(st.get("hold_ms", 0) for st in sent[:step_idx + 1])  # a step can wait for an earlier hold
                if "at_ms" in step and step_idx:
                    own_ms += step["at_ms"] - sent[step_idx - 1].get("at_ms", 0)
                own_ms += 3000 * step.get("at_interval", 0)  # the client knows how long an interval is
                try:
                    msg = await self.input_result(q.get(), {step["id"]}, RESULT_TIMEOUT_S + own_ms / 1000)
                except TimeoutError:
                    end = {"type": "timeout"}
                    self.record_action_event(
                        step, outcome="timeout", error="timeout",
                        duration_ms=round((time.monotonic() - step_t0) * 1000),
                        via=via or "plan", elements=elements,
                    )
                    continue
                now = time.monotonic()
                dur_ms = round((now - step_t0) * 1000)
                if msg["type"] == "plan.step_result" and msg.get("ok"):
                    results.append(msg)
                    self.step_done()
                    if step["action"] == "read_text":
                        self.model.texts.append((self.ax_app or self.frontmost_app, self.ax_window, self.window_text))
                    self.record_action_event(
                        step, outcome="ok", duration_ms=dur_ms, settle_ms=msg.get("settle_ms"),
                        via=via or "plan", elements=elements, delivery=msg.get("delivery"),
                        load_ms=(msg.get("load") or {}).get("ms"), frame_ms=msg.get("frame_ms"),
                    )
                    step_t0 = now
                else:
                    end = msg
                    mtype = msg["type"]
                    if mtype == "plan.check_failed":
                        self.record_action_event(
                            step, outcome="failed",
                            error=f"check_failed: {msg.get('reason') or ('ended early' if msg.get('early') else '')}".strip(": "),
                            duration_ms=dur_ms, settle_ms=msg.get("settle_ms"),
                            via=via or "plan", elements=elements, check_failed=True,
                            load_ms=(msg.get("load") or {}).get("ms"), frame_ms=msg.get("frame_ms"),
                        )
                    elif mtype == "plan.step_result":
                        self.record_action_event(
                            step, outcome="failed", error=str(msg.get("error") or "failed"),
                            duration_ms=dur_ms, settle_ms=msg.get("settle_ms"),
                            via=via or "plan", elements=elements,
                        )
                    elif mtype == "computer.input.nack":
                        reason = msg.get("reason") or "nack"
                        detail = msg.get("detail")
                        err = f"{reason}: {detail}" if detail else str(reason)
                        self.record_action_event(
                            step, outcome={"user_takeover": "takeover", "replaced": "replaced"}.get(reason, "refused"),
                            error=err, duration_ms=dur_ms, via=via or "plan", elements=elements,
                        )
                    elif mtype == "plan.backgrounded":
                        self.record_action_event(step, outcome="background", duration_ms=dur_ms, via=via or "plan", elements=elements)
                    elif mtype == "user.takeover" and len(results) < len(sent):
                        self.record_action_event(
                            step, outcome="takeover", error="user_takeover",
                            duration_ms=dur_ms, via=via or "plan", elements=elements,
                        )
            if follow and end["type"] == "plan.completed":
                del sent[len(results):]
            return plan_id, sent, results, end
        finally:
            if more:
                more.cancel()
            self.at_step = None
            del self.plans[plan_id]
            for step in sent:
                if watched := self.watching.pop(step.get("watch_id"), None):
                    self.watched.append(watched)
            if end is None or end["type"] in ("user.takeover", "timeout", "plan.step_result"):
                self.send({"type": "plan.cancel", "plan_id": plan_id})
