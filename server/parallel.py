"""Instructions that run beside the session's own task: each ParallelJob has its own planner and its own copy of the
session's per-task state (JobView); everything else, including the client, the screen state and the hands lock that
serializes input, is the session's.

An instruction runs beside the running ones only when every one of them, and it, works in an app of its own named in
its words (or makes a document and touches no app), so no two jobs type or click into the same window; the rest wait
in the session queue."""
import asyncio
import os
import re

MAX_PARALLEL_JOBS = 3  # the session's own task included
PARALLEL = os.environ.get("MOONWALK_PARALLEL", "1") == "1"
# Apps a request may name even when the client did not list them.
COMMON_APPS = ["Finder", "Calculator", "Notes", "TextEdit", "Mail", "Safari", "Google Chrome", "Messages", "Calendar",
               "Music", "Terminal", "System Settings", "Preview", "Reminders", "Slack", "Notion"]
# A request that makes a document and does not touch any app.
DELIVERABLE = re.compile(r"\b(slides?|deck|presentation|artifact|report|diagram|chart|mockup|html page|web ?page)\b", re.I)


def target_app_hint(text, apps):
    """The one app `text` names ("in Notes", "open Calculator", "Chrome" for Google Chrome), or None when it names none
    or several."""
    found = set()
    for app in {*apps, *COMMON_APPS}:
        short = re.sub(r"^(?:Google|Microsoft|Apple) ", "", app)
        for name in {app, short}:
            if re.search(rf"(?<!\w){re.escape(name)}(?!\w)", text, re.I):
                found.add(app)
    return found.pop() if len(found) == 1 else None


def ui_free(text, hint):
    """True for a request that makes a document without naming an app, so it needs no window of its own."""
    return hint is None and bool(DELIVERABLE.search(text))


# Per-task state a job keeps for itself; Session.__init__ sets the same names for the session's own task.
JOB_STATE = {
    "_mid_task_reply": lambda: False, "active_action_notes": list, "active_call": lambda: 0,
    "active_check_failures": lambda: 0, "active_detail": str, "active_did": str, "active_doing": lambda: None, "active_goal": str, "active_mode": str,
    "active_phase": lambda: "idle", "active_request_id": lambda: None, "active_request_t0": lambda: 0.0,
    "active_started_at": lambda: 0.0, "active_steps": list, "active_parts": list, "part_of": list,
    "active_ttfc_ms": lambda: None, "active_ttft_ms": lambda: None,
    "about": str, "at_step": lambda: None, "answers": lambda: False, "context": list, "instruction": str, "said_at": float, "local_actions": lambda: 0,
    "model": lambda: None, "model_task": lambda: None, "pending_transcript_id": lambda: None, "reply": lambda: None,
    "home_app": lambda: None, "ui_free": lambda: False, "job_id": str, "live_coming": lambda: False, "writing": dict,
    "still_id": lambda: None, "no_hands": lambda: False, "needs_hands": lambda: False, "aside": lambda: False,
    "looked": set, "memory_task": lambda: None, "watch_origin": lambda: None, "waits_named": list,
    "typing_into": lambda: None, "objection": lambda: None,
}


class JobView:
    """The session as one job sees it: JOB_STATE names are the job's own, every other attribute is the session's (read
    and written), and Session methods run with this view as self."""

    def __init__(self, session, job_id, home_app, free):
        for name, make in JOB_STATE.items():
            object.__setattr__(self, name, make())
        object.__setattr__(self, "_session", session)
        object.__setattr__(self, "job_id", job_id)
        object.__setattr__(self, "home_app", home_app)
        object.__setattr__(self, "ui_free", free)

    def __getattr__(self, name):
        session = object.__getattribute__(self, "_session")
        attr = getattr(type(session), name, None)
        if callable(attr) and not isinstance(attr, type):
            return attr.__get__(self)  # a Session method, run on this job's state
        return getattr(session, name)

    def __setattr__(self, name, value):
        if name in JOB_STATE:
            object.__setattr__(self, name, value)
        else:
            setattr(object.__getattribute__(self, "_session"), name, value)


class ParallelJob:
    """One instruction run beside the session's task, with a planner of its own that is closed when it ends."""
    count = 0

    def __init__(self, session, text, source, transcript_id, home_app, free, no_hands=False):
        """`no_hands`: it only answers; a request that turns out to need a step goes to the queue."""
        ParallelJob.count += 1
        self.id, self.session, self.text, self.source, self.transcript_id = (
            f"j{ParallelJob.count}", session, text, source, transcript_id)
        self.view = JobView(session, self.id, home_app, free)
        self.view.no_hands = no_hands
        self.view.model = session.make(self.view)
        self.task = None

    @property
    def home_app(self):
        return self.view.home_app

    def status(self):
        v = self.view
        return {"id": self.id, "goal": v.active_goal or self.text, "phase": v.active_phase, "detail": v.active_detail,
                "app": v.home_app}

    async def run(self):
        s, planner = self.session, self.view.model
        planner.start(prime=False)
        text, again = self.text, False
        try:
            while text:
                try:
                    text = await self.view.handle(text, source=self.source, transcript_id=self.transcript_id)
                except Exception as e:  # one failed job must not take the session or the other jobs with it
                    text, again = self.view.went_wrong(e, text, again), True
        finally:
            try:
                await asyncio.shield(planner.close())
            finally:
                if self in s.jobs:
                    s.jobs.remove(self)
                r = self.view.reply or {}
                if self.view.needs_hands and not s.takeover.is_set():
                    s.instruct(self.text, self.source, transcript_id=self.transcript_id, verdict="own")
                elif not self.view.aside:
                    s.job_done(self.text, self.view.ended(), r.get("text") or r.get("message") or "")
                print(f"session {s.id}: parallel job {self.id} ended ({len(s.jobs)} left): {self.text}", flush=True)
                if not s.closed:
                    s.emit_status()
                    s.kick_queue()
