"""Plans against the fake CLI and a fake client that runs computer.plan."""
import asyncio
import itertools
import json
import sys

import os
import re
import time
import types

import pytest

import claude_cli
import execution
import local_voice
import observation
import server
from claude_cli import parse_plan
from test_claude_cli import FAKE_CLI, INBOX, MAIL, FakeChannel, make_session, run

OBSERVED = {"frontmost_app": "Mail", "window": "New Message",
            "focused": {"role": "AXTextField", "name": "Cc:", "value": "bob@example.com"}}


def shown_by(check):
    """The element that makes a check for a text pass."""
    if check and "all" in check:
        return next(filter(None, map(shown_by, check["all"])), None)
    if check and "contains" in check:
        return {"role": "AXTextArea", "name": "", "focused": True, **(check.get("value_of") or {}), "value": check["contains"]}
    if check and "appears" in check:
        return {"role": "AXStaticText", "name": "", **check["appears"]}


class PlanClient(FakeChannel):
    """Answers each computer.plan with a plan.step_result per step, then plan.completed.

    At a step id in `fail` it sends an ax.diff and plan.check_failed with that observed state; in `nack` it sends that
    computer.input.nack; at `takeover` it sends user.takeover. `silent` answers nothing. `reveal` is (name, snapshot):
    a step or command whose target's name contains name delivers that ax.snapshot, like a new window opening.
    `shows`: the text a passed check looked for arrives as an ax.diff before its result.
    """

    def __init__(self, fail=(), nack=None, takeover=None, silent=False, reveal=None, shows=False):
        super().__init__()
        self.shows = shows
        self.fail, self.nack, self.takeover, self.silent, self.reveal = fail, nack or {}, takeover, silent, reveal

    def reveals(self, c):
        t = c.get("target")
        name = (t if isinstance(t, dict) else self.session.ax.get(t, {})).get("name", "")
        return self.reveal and self.reveal[0].lower() in str(name).lower()

    def send(self, raw):
        msg = json.loads(raw)
        if msg["type"] == "computer.commands" and self.reveals(msg["commands"][0]):
            self.session.on_message(json.dumps(self.reveal[1]))
        super().send(raw)
        if msg["type"] != "computer.plan" or self.silent:
            return
        pid, out = msg["plan_id"], []
        for st in msg["steps"]:
            if self.reveals(st):
                out.append(self.reveal[1])
            if st["id"] == self.takeover:
                out.append({"type": "user.takeover"})
                break
            if st["id"] in self.nack:
                out.append({"type": "computer.input.nack", "id": st["id"], **self.nack[st["id"]]})
                break
            if st["id"] in self.fail:
                out += [{"type": "ax.diff", "added": [], "removed": [],
                         "changed": [{"id": "e2", "role": "AXTextField", "name": "Cc: bob@example.com"}]},
                        {"type": "plan.check_failed", "plan_id": pid, "id": st["id"], "check": st["check"],
                         "observed": OBSERVED}]
                break
            if self.shows and (el := shown_by(st.get("check"))):
                out.append({"type": "ax.diff", "added": [{"id": f"shown-{st['id']}", **el}], "removed": [], "changed": []})
            out.append({"type": "plan.step_result", "plan_id": pid, "id": st["id"], "ok": True, "settle_ms": 310,
                        "check_ms": 40})
        else:
            out.append({"type": "plan.completed", "plan_id": pid})
        for m in out:
            asyncio.get_running_loop().call_soon(self.session.on_message, json.dumps(m))


@pytest.fixture(autouse=True)
def fast(monkeypatch):
    monkeypatch.setattr(claude_cli, "SETTLE_MAX_S", 0)
    monkeypatch.setattr(server, "SAFETY_HOLD_S", 0.01)


def plan_session(monkeypatch, tmp_path, replies, **client):
    monkeypatch.setattr(claude_cli, "CLAUDE", [sys.executable, "-c", FAKE_CLI])
    monkeypatch.setenv("FAKE_REPLIES", json.dumps([json.dumps(r) for r in replies]))
    monkeypatch.setenv("FAKE_LOG", str(tmp_path / "log.jsonl"))
    monkeypatch.setenv("MOONWALK_CLAUDE_FRAMES", "0")
    s = make_session(MAIL)
    s.channel = PlanClient(**client)
    s.channel.session = s
    return s


def turns(tmp_path):
    """argv of the fake CLI, and the text of each user turn it received."""
    lines = [json.loads(line) for line in (tmp_path / "log.jsonl").read_text().splitlines()]
    return lines[0]["argv"], [m["message"]["content"][0]["text"] for m in lines[1:]]


def sent(s, *kinds):
    return [m for m in s.channel.sent if m["type"] in kinds]


TO = {"appears": {"role": "AXTextField", "name": "to"}}
HAS_BOB = {"value_of": {"name": "To"}, "contains": "bob"}


def test_parse_plan():
    els = {e["id"]: e for e in MAIL["elements"]}
    text = json.dumps({"plan": [
        {"action": "click", "target": "e1", "check": TO, "why": "ignored"},
        {"action": "type", "text": "bob", "check": HAS_BOB, "timeout_ms": 500},
        {"action": "key", "keys": ["Tab"], "check": {"any": [{"contains": "x"}, {"all": [{"frontmost_app": "Mail"}]}]}},
        {"action": "click", "target": {"name": "Later"}, "check": None},
        {"action": "click", "target": "e3", "check": None},
    ]})
    assert parse_plan(text, els, 6) == {"plan": [
        {"action": "click", "target": "e1", "button": "left", "count": 1, "check": TO, "timeout_ms": 2000},
        {"action": "type", "text": "bob", "check": HAS_BOB, "timeout_ms": 500},
        {"action": "key", "keys": ["tab"], "check": {"any": [{"contains": "x"}, {"all": [{"frontmost_app": "Mail"}]}]},
         "timeout_ms": 2000},
        {"action": "click", "target": {"name": "Later"}, "button": "left", "count": 1, "check": None,
         "timeout_ms": 2000},
        {"action": "click", "target": {"role": "AXTextField", "name": "Subject:"}, "button": "left", "count": 1,
         "check": None, "timeout_ms": 2000},
    ]}
    assert parse_plan('{"done":true,"outcome":"observed","message":"ok"}', els, 6) == {"done": True, "message": "ok", "outcome": "observed"}
    wait = {"action": "wait", "ms": 1, "check": None}
    assert parse_plan('{"plan":[{"action":"wait","ms":1}]}', els, 6)["plan"] == [{**wait, "timeout_ms": 2000}]
    for bad in ([], [wait] * 13, [{"action": "click", "target": "e99", "check": None}], [{**wait, "timeout_ms": 0}],
                [{**wait, "timeout_ms": 20000}], [{**wait, "timeout_ms": True}], [{**wait, "check": {"appears": "To"}}],
                [{**wait, "check": {"appears": {"label": "To"}}}], [{**wait, "check": {"visible": {"name": "To"}}}],
                [{**wait, "check": {"any": []}}], [{**wait, "check": {"all": [None]}}],
                [{**wait, "check": {"value_of": {"name": "To"}}}],
                [{**wait, "check": {"frontmost_app": "Mail", "window_title_contains": "x"}}], ["wait"]):
        with pytest.raises(ValueError):
            parse_plan(json.dumps({"plan": bad}), els, 6)
    with pytest.raises(ValueError):
        parse_plan('Done.', els, 6)
    # After the first step an id needs a unique, non-empty name.
    dup = {**els, "e11": {"id": "e11", "role": "AXTextField", "name": "subject:"}, "e12": {"id": "e12", "role": "AXButton"}}
    for t in ("e3", "e12"):
        with pytest.raises(ValueError, match="no unique name"):
            parse_plan(json.dumps({"plan": [wait, {"action": "click", "target": t, "check": None}]}), dup, 6)
    assert parse_plan(json.dumps({"plan": [{"action": "click", "target": "e12", "check": None}]}), dup, 6)


@pytest.mark.parametrize("change, kept", [
    ({}, True),
    ({"e9": {"role": "AXButton", "name": "Cart (1)", "frame": [10, 0, 80, 20]}}, True),
    ({"e3": {"role": "AXStaticText", "name": "Tea", "frame": [10, 300, 80, 20]}}, False),  # the row is for something else now
    ({"e4": {"role": "AXButton", "name": "Add", "frame": [600, 340, 40, 20]}}, False),
    ({"e4": None}, False),
])
def test_a_repeated_name_after_the_first_step_is_used_while_its_rows_are_the_same(change, kept):
    was = {"e1": {"role": "AXStaticText", "name": "Milk", "frame": [10, 100, 80, 20]},
           "e2": {"role": "AXButton", "name": "Add", "frame": [600, 100, 40, 20]},
           "e3": {"role": "AXStaticText", "name": "Rice", "frame": [10, 300, 80, 20]},
           "e4": {"role": "AXButton", "name": "Add", "frame": [600, 300, 40, 20]},
           "e9": {"role": "AXButton", "name": "Cart (0)", "frame": [10, 0, 80, 20]}}
    now, step = {k: v for k, v in {**was, **change}.items() if v}, {"action": "click", "target": "e4"}
    if kept:
        assert claude_cli.parse_step(step, 2, was, now)["target"] == "e4"
    else:
        with pytest.raises(ValueError, match="no unique name"):
            claude_cli.parse_step(step, 2, was, now)


def test_unknown_target_on_a_type_step_is_refused():
    """Gemma 4 E2B typed into "e12" on a window with e1 to e10; the step must fail so the task escalates."""
    els = {e["id"]: e for e in MAIL["elements"]}
    with pytest.raises(ValueError, match="no element e12"):
        parse_plan(json.dumps({"plan": [{"action": "type", "target": "e12", "text": "To:"}]}), els, 6)
    # A listed element keeps working: type still goes to the keyboard focus.
    assert parse_plan(json.dumps({"plan": [{"action": "type", "target": "e3", "text": "hi"}]}), els, 6)["plan"] == [
        {"action": "type", "text": "hi", "check": None, "timeout_ms": 2000}]


def test_view_token_goes_back_on_each_plan(monkeypatch, tmp_path):
    s = plan_session(monkeypatch, tmp_path, [
        {"plan": [{"action": "click", "target": "e1", "check": None}]}, {"done": True, "message": "ok"}])
    s.on_message(json.dumps({"type": "state_snapshot", "screen": {"width": 1440, "height": 900}, "view": 7}))
    assert s.view == 7
    s.on_message(json.dumps({**MAIL, "view": 8}))
    s.on_message(json.dumps({"type": "ax.diff", "added": [], "removed": [], "changed": [], "view": 99}))  # diffs carry none
    asyncio.run(run(s, "click To"))
    assert [m["view"] for m in sent(s, "computer.plan")] == [8]


def test_guard_aborts_are_described():
    sent_steps = [{"id": "c1", "action": "click", "target": "e1"}, {"id": "c2", "action": "type", "text": "x"}]
    ok = [{"type": "plan.step_result", "id": "c1", "ok": True}]
    modal = {"type": "plan.check_failed", "id": "c2", "reason": "unexpected_modal", "detail": "Save sheet", "check": None}
    assert claude_cli.describe_plan("p1", sent_steps, ok, modal) == (
        "p1 (2 steps), passed: c1; c2 type: not run, an unexpected dialog or sheet appeared (Save sheet); "
        "later steps did not run")
    moved = {"type": "computer.input.nack", "id": "c1", "reason": "window_changed"}
    assert claude_cli.describe_plan("p2", sent_steps, [], moved) == (
        "p2 (2 steps), passed: none; c1 click: not run, the target window moved, closed or lost focus; "
        "later steps did not run")


def test_plan_passes(monkeypatch, tmp_path):
    s = plan_session(monkeypatch, tmp_path, [
        {"plan": [{"action": "click", "target": "e1", "check": TO},
                  {"action": "type", "text": "bob@example.com", "check": HAS_BOB},
                  {"action": "click", "target": "e3", "check": None, "timeout_ms": 300}]},
        {"done": True, "message": "filled To"}])
    asyncio.run(run(s, "put bob in To"))
    # Each step goes out as its own one-step plan as soon as the reply stream completes it.
    assert sent(s, "computer.plan") == [
        {"type": "computer.plan", "plan_id": "p1", "steps": [
            {"id": "c1", "action": "click", "target": "e1", "button": "left", "count": 1, "check": TO,
             "timeout_ms": 2000}]},
        {"type": "computer.plan", "plan_id": "p2", "steps": [
            {"id": "c2", "action": "type", "text": "bob@example.com", "check": HAS_BOB, "timeout_ms": 2000}]},
        {"type": "computer.plan", "plan_id": "p3", "steps": [
            {"id": "c3", "action": "click", "target": {"role": "AXTextField", "name": "Subject:"}, "button": "left",
             "count": 1, "check": None, "timeout_ms": 300}]},
    ]
    assert not sent(s, "plan.cancel", "computer.commands")
    argv, texts = turns(tmp_path)
    assert "1 to 6 steps" in argv[argv.index("--system-prompt") + 1]
    assert "Last plan: none" in texts[0]
    assert "Last plan: reply streamed as p1-p3 (3 steps): all steps ran and passed their checks" in texts[1]
    assert "nothing checked c3 click; it was done, so do not do it again to make sure" in texts[1]
    assert sent(s, "agent.message")[-1]["text"] == "filled To"
    t = s.model.task_log[0]
    assert (t["mode"], t["planner_calls"], t["plans"], t["check_failures"], t["commands"]) == ("plan", 2, [3], 0, 0)


def test_the_task_lines_have_the_form_the_benchmarks_read(monkeypatch, tmp_path, capsys):
    s = plan_session(monkeypatch, tmp_path, [{"plan": [{"action": "click", "target": "e1"}]}, {"done": True, "message": "ok"}])
    log_ttfc, printed = s.model.log_ttfc, []

    def slow(marks):  # the log's reader is behind
        printed.append(time.monotonic())
        log_ttfc(marks)
        time.sleep(0.3)
    s.model.log_ttfc = slow
    asyncio.run(run(s, "click To"))
    t, out = s.model.task_log[0], capsys.readouterr().out
    assert t["wall_ms"] <= (printed[0] - s.model.marks["start"]) * 1000 + 1 and out.index(" ttfc stages ms:") < out.index(" task: mode=plan")
    assert (f"claude-cli task: mode=plan planner_calls=2 plans=1 steps_per_plan=1 check_failures=0 single_commands=0 noops=0 "
            f"first_command={t['first_command_ms']} ms actions=1 per_action={t['wall_ms']} ms corrections=0 deferred=0 "
            f"wall={t['wall_ms']} ms\n") in out
    assert re.search(r"claude-cli ttfc stages ms: received=0 start=\+\d+ request=\+\d+ token=\+\d+ json=\+\d+ sent=\+\d+ answered=\+\d+\n", out)
    assert s.active_ttfc_ms == t["first_command_ms"] >= 0 and t["actions"] == 1 and t["per_action_ms"] == t["wall_ms"]

    monkeypatch.setattr(server.time, "monotonic", lambda: 11.0)
    for s.local_actions, s.dispatched, first, each in ((2, [9.0, 10.25, 10.5], 250, 500), (0, [9.0], None, None)):
        s.handled("draw", "Drew it", 10.0, mode="annotate")
        assert (f"claude-cli task: mode=annotate planner_calls=0 plans=0 steps_per_plan=- check_failures=0 single_commands={s.local_actions} "
                f"noops=0 first_command={first} ms actions={s.local_actions} per_action={each} ms corrections=0 deferred=0 "
                "wall=1000 ms\n") in capsys.readouterr().out
    s.model.marks = {"received": 1.0, "start": 1.25, "token": 2.0, "sent": None}
    s.model.log_ttfc(s.model.marks)
    assert "ms: received=0 start=+250 request=- token=+750 json=- sent=- answered=-\n" in capsys.readouterr().out


def test_planner_hears_when_a_page_is_still_loading():
    steps = [{"id": "c1", "action": "open_url", "url": "https://example.com"}]
    done = {"type": "plan.completed"}

    def said(load, end=done):
        return claude_cli.describe_plan("p1", steps, [{"id": "c1", "ok": True, **load}] if end is done else [], end)
    assert said({"load": {"state": "loading", "ms": 5000}}).endswith("; the page was still loading after 5000 ms")
    assert said({"load": {"state": "done", "ms": 900}}) == said({}) == "p1 (1 steps): all steps ran and passed their checks"
    failed = {"type": "plan.check_failed", "id": "c1", "check": {"window_title_contains": "Example"}, "observed": {}}
    assert said({}, {**failed, "load": {"state": "loading", "ms": 5000}}).endswith("did not run; the page was still loading after 5000 ms")
    assert said({}, {**failed, "load": {"state": "done", "ms": 900}, "early": True}).endswith(
        "did not run; the page had finished loading")


def test_planner_hears_what_a_scroll_moved():
    steps = [{"id": "c1", "action": "scroll", "dx": 0, "dy": 900}]
    detail = {"detail": "nothing moved: it is at its end"}
    assert "c1: nothing moved: it is at its end" in claude_cli.describe_plan(
        "p1", steps, [{"id": "c1", "ok": True, **detail}], {"type": "plan.completed"})
    failed = {"type": "plan.check_failed", "id": "c1", "check": {"appears": {"name": "More"}}, "observed": {}}
    assert claude_cli.describe_plan("p1", steps, [], {**failed, **detail}).endswith(
        "observed {} (nothing moved: it is at its end); later steps did not run")


def test_prompt_leaves_page_loading_to_the_client():
    assert "never add a wait or screenshot step to let something load" in claude_cli.PLAN_PROMPT
    assert "Use wait only when the user asks for a delay or the content itself is timed" in claude_cli.PLAN_PROMPT
    assert "a form submit, a click by x,y or, in Safari, a slow link: give such a step a check on something the new page shows" in claude_cli.PLAN_PROMPT


def test_finish_ends_the_task_in_one_conversation(monkeypatch, tmp_path):
    """A plan with finish ends the task when it completes, with no done call. The next instruction goes to the same
    conversation, which already knows the first."""
    s = plan_session(monkeypatch, tmp_path, [{"plan": [{"action": "click", "target": "e1", "check": TO}], "finish": "clicked To"}] * 2)
    asyncio.run(run(s, "click To", "click To again"))
    lines = [json.loads(line) for line in (tmp_path / "log.jsonl").read_text().splitlines()]
    assert sum("argv" in m for m in lines) == 1
    texts = [m["message"]["content"][0]["text"] for m in lines if "message" in m]
    assert len(texts) == 2 and texts[0].startswith("Instruction: click To\n")
    assert texts[1].startswith("Instruction: click To again") and "already handled" not in texts[1]
    assert [m["text"] for m in sent(s, "agent.message")] == ["clicked To", "clicked To"]


def test_fast_path(monkeypatch, tmp_path):
    """Plan mode: spoken instructions the fast path understands run without a model call. Partials only open the app;
    the numbers wait for the final transcript, which already has the correction. Anything else goes to the planner."""
    s = plan_session(monkeypatch, tmp_path, [{"done": True, "message": "planner"}])
    s.allowed_apps, s.frontmost_app = ["Calculator", "TextEdit"], "Finder"
    monkeypatch.setattr(local_voice, "CALC_WAIT_S", 0.1)
    calc = {"type": "ax.snapshot", "app": "Calculator", "window": "Calculator", "elements": [
        {"id": "e1", "role": "AXButton", "name": "Swap", "frame": [0, 0, 9, 9], "enabled": True}]}

    async def scenario():
        s.model.start()
        s.on_partial("Okay, open the")
        s.on_partial("Okay, open the calculator")
        await asyncio.sleep(0.1)
        s.on_message(json.dumps(calc))
        s.on_final("Okay, open the calculator.")
        s.on_partial("3 multiplied by 4")
        await asyncio.sleep(0.2)
        s.on_final("3 multiplied by 4, but no, not 4, 5.")
        await asyncio.sleep(0.3)
        s.model.heard_at -= claude_cli.DICTATION_GAP_S + 1
        s.model.spoke_at -= claude_cli.DICTATION_GAP_S + 1
        s.on_final("Follow the link.")
        await asyncio.wait_for(s.model_task, 10)
        await s.model.close()
    asyncio.run(scenario())
    cmds = [m["commands"][0] for m in sent(s, "computer.commands")]
    got = [c.get("app") or c.get("text") or "+".join(c.get("keys", [])) for c in cmds]
    assert got == ["Calculator", "escape", "3", "return", "5", "*"], got
    assert [m["text"] for m in sent(s, "agent.message")] == [
        "Done: opened Calculator, entered 3 * 5 in Calculator.", "planner"]


def test_repeated_instruction_replays_its_plan(monkeypatch, tmp_path):
    """The second "click To" replays the cached steps, with the element id as role and name, and calls no model."""
    s = plan_session(monkeypatch, tmp_path, [{"plan": [{"action": "click", "target": "e1", "check": TO}], "finish": "clicked To"}])
    asyncio.run(run(s, "click To", "Click To."))
    assert len(turns(tmp_path)[1]) == 1
    plans = sent(s, "computer.plan")
    assert plans[1]["steps"][0]["target"] == {"role": "AXTextField", "name": "To:"} and plans[1]["steps"][0]["check"] == TO
    assert [m["text"] for m in sent(s, "agent.message")] == ["clicked To", "clicked To"]


@pytest.mark.parametrize("first,second", [("Open that one.", "Open that one."), ("Carry on.", "Carry on."),
                                          ("To खोलो", "To हटाओ")])
def test_a_plan_with_steps_the_request_did_not_name_is_planned_again(monkeypatch, tmp_path, first, second):
    """A second "Open that one." does not replay the first click without a model call: "that one" can be new."""
    click = {"plan": [{"action": "click", "target": "e1", "check": TO}], "finish": "clicked it"}
    s = plan_session(monkeypatch, tmp_path, [click, click])
    asyncio.run(run(s, first, second))
    assert len(turns(tmp_path)[1]) == 2
    assert claude_cli.plan_key("Open that one.") is None and claude_cli.plan_key("do that again") is None
    assert claude_cli.plan_key("Click To.") == "click to"


def test_opening_the_mic_after_a_task_shows_no_old_goal(monkeypatch, tmp_path):
    """A mic opened after a task has ended sends "listening" without that task's goal."""
    s = plan_session(monkeypatch, tmp_path, [{"plan": [{"action": "click", "target": "e1", "check": TO}], "finish": "clicked To"}])
    asyncio.run(run(s, "click To"))
    assert sent(s, "agent.status")[-1]["goal"] == "click To"  # the finished task still shows until something else
    s.on_message(json.dumps({"type": "voice.listening", "on": True}))
    st = sent(s, "agent.status")[-1]
    assert st["phase"] == "listening" and not {"goal", "steps"} & set(st)


def test_fast_path_dictation(monkeypatch, tmp_path):
    """Dictated typing: TextEdit's Open panel gets New Document, and "not alpha, beta" 4 s later deletes alpha and types
    beta. Words that only follow (a question, talk in the room) are not typed: the planner gets them."""
    s = plan_session(monkeypatch, tmp_path, [{"done": True, "outcome": "observed", "message": "I hear you"}])
    s.allowed_apps, s.frontmost_app = ["Calculator", "TextEdit"], "Finder"
    panel = {"type": "ax.snapshot", "app": "TextEdit", "window": "Open", "elements": [
        {"id": "e1", "role": "AXButton", "name": "New Document", "frame": [0, 0, 9, 9], "enabled": True}]}
    doc = {"type": "ax.snapshot", "app": "TextEdit", "window": "Untitled", "elements": [
        {"id": "e1", "role": "AXTextArea", "name": "", "frame": [0, 0, 99, 99], "enabled": True}]}

    async def scenario():
        s.on_partial("Okay, open text edit and")
        await asyncio.sleep(0.05)
        s.on_message(json.dumps(panel))
        s.on_message(json.dumps({"type": "state_snapshot", "frontmost_app": "TextEdit"}))
        s.on_partial("Okay, open text edit and type moon")
        await asyncio.sleep(0.05)
        s.on_final("Okay, open text edit and type moonwalk test alpha.")
        await asyncio.sleep(0.05)
        s.on_message(json.dumps(doc))  # New Document was clicked
        await asyncio.sleep(0.1)
        s.model.heard_at -= 4
        s.model.spoke_at -= 4
        s.on_final("Not alpha, beta.")
        await asyncio.sleep(1.2)
        said = sent(s, "agent.message")[-1]["text"]
        s.on_final("What day is it?")
        await s.model_task
        await s.model.close()
        return said
    said = asyncio.run(scenario())
    got = [c.get("app") or (c.get("target") or {}).get("name") or c.get("text") or "+".join(c.get("keys", []))
           for c in (m["commands"][0] for m in sent(s, "computer.commands"))]
    assert got == ["TextEdit", "New Document", "moonwalk test alpha"] + ["delete"] * 5 + ["beta"], got
    assert said == 'Done: opened TextEdit, typed "moonwalk test beta".'
    assert sent(s, "agent.message")[-1]["text"] == "I hear you"
    turn = [json.loads(line) for line in open(tmp_path / "log.jsonl")][-1]
    assert '"moonwalk test beta" was typed without a call to you' in json.dumps(turn, ensure_ascii=False).replace('\\"', '"')


def test_dictated_pieces_join_the_running_decision(monkeypatch, tmp_path):
    """A piece that comes while the planner decides about the one before goes into the same instruction, in order and
    without the judge, also when it sounds like a command. A step that is not typing ends that."""
    s = plan_session(monkeypatch, tmp_path, [{"plan": [{"action": "type", "text": " pears"}]},
                                             {"plan": [{"action": "type", "text": " close the lid"}]},
                                             {"done": True, "outcome": "changed", "message": "typed"},
                                             {"plan": [{"action": "key", "keys": ["return"]}]},
                                             {"done": True, "outcome": "changed", "message": "sent"}])
    monkeypatch.setattr(server.judge, "ENABLED", True)
    monkeypatch.setattr(s, "judge_heard", lambda *a, **k: pytest.fail("asked the judge"))
    s.stt = types.SimpleNamespace(last_dbfs=None, last_decode_ms=None, final_ptt=False, ptt=False)

    async def scenario():
        s.on_final("Type apples")
        await asyncio.sleep(1.2)
        s.on_final("pears")
        await asyncio.sleep(0)
        assert s.model.dictating and not s.judges("close the lid")
        s.on_final("close the lid")
        await s.model_task
        assert not s.model.dictating and s.model.dictated_at and not s.queue
        s.on_final("Send it")
        await s.model_task
        assert not s.model.dictated_at
        await s.model.close()
    asyncio.run(scenario())
    turns = [t for line in open(tmp_path / "log.jsonl") for t in re.findall(r"Instruction: ([^\\\n]*)", line)]
    assert "pears close the lid" in turns and "close the lid" not in turns, turns


def test_finish_after_only_opening_an_app_is_ignored(monkeypatch, tmp_path):
    s = plan_session(monkeypatch, tmp_path, [
        {"plan": [{"action": "open_app", "app": "TextEdit"}], "finish": "TextEdit opens"},
        {"plan": [{"action": "type", "text": "hi", "check": {"contains": "hi"}}], "finish": "typed hi"}], shows=True)
    asyncio.run(run(s, "open TextEdit and type hi"))
    assert len(turns(tmp_path)[1]) == 2 and [m["text"] for m in sent(s, "agent.message")] == ["typed hi"]


def test_an_empty_finish_does_not_end_the_task(monkeypatch, tmp_path):
    s = plan_session(monkeypatch, tmp_path, [
        {"plan": [{"action": "click", "target": "e1", "check": TO}], "finish": ""}, {"done": True, "message": "sent it"}])
    asyncio.run(run(s, "send it"))
    assert [m["text"] for m in sent(s, "agent.message")] == ["sent it"]


def test_invalid_plan_gets_one_correction(monkeypatch, tmp_path, capsys):
    s = plan_session(monkeypatch, tmp_path, [
        {"plan": [{"action": "click", "target": "e99", "check": None}]},
        {"plan": [{"action": "click", "target": "e1", "check": TO}]},
        {"done": True, "message": "clicked To"}])
    asyncio.run(run(s, "click To"))
    _, texts = turns(tmp_path)
    assert texts[1].startswith("That reply was invalid: step 1: no element e99 on screen now")
    assert "claude-cli invalid reply: step 1: no element e99 on screen now" in capsys.readouterr().out
    assert [p["steps"][0]["target"] for p in sent(s, "computer.plan")] == ["e1"]
    assert sent(s, "agent.message")[-1]["text"] == "clicked To"
    assert s.model.task_log[0]["planner_calls"] == 3


def test_check_failure_recovery(monkeypatch, tmp_path):
    s = plan_session(monkeypatch, tmp_path, [
        {"plan": [{"action": "click", "target": "e1", "check": TO},
                  {"action": "type", "text": "bob@example.com", "check": HAS_BOB},
                  {"action": "key", "keys": ["tab"], "check": None}]},
        {"plan": [{"action": "click", "target": "e1", "check": None},
                  {"action": "type", "text": "bob@example.com", "check": HAS_BOB}]},
        {"done": True, "message": "filled To"}], fail={"c2"})
    asyncio.run(run(s, "put bob in To"))
    plans = sent(s, "computer.plan")
    # c3 never goes out: dispatch stops at the failed check.
    assert [(p["plan_id"], p["steps"][0]["id"]) for p in plans] == [("p1", "c1"), ("p2", "c2"), ("p3", "c3"),
                                                                     ("p4", "c4")]
    _, texts = turns(tmp_path)
    assert (f'Last plan: reply streamed as p1-p2 (2 steps), passed: c1; c2 type: check {json.dumps(HAS_BOB)} failed, '
            f'observed {json.dumps(OBSERVED)}; later steps did not run') in texts[1]
    assert 'e2 AXTextField "Cc: bob@example.com"' in texts[1]  # the ax.diff before plan.check_failed
    assert "Last plan: reply streamed as p3-p4 (2 steps): all steps ran" in texts[2]
    assert not sent(s, "plan.cancel")
    t = s.model.task_log[0]
    assert (t["planner_calls"], t["plans"], t["check_failures"]) == (3, [2, 2], 1)


def test_safety_split(monkeypatch, tmp_path):
    monkeypatch.setenv("MOONWALK_PLAN_MAX_STEPS", "4")
    send = {"action": "click", "target": "e5", "check": {"disappears": {"name": "New Message"}}}
    s = plan_session(monkeypatch, tmp_path, [
        {"plan": [{"action": "click", "target": "e3", "check": None},
                  {"action": "type", "text": "Lunch", "check": None}, send, {"action": "wait", "ms": 100, "check": None}]},
        {"plan": [send]},
        {"done": True, "message": "sent"}])
    asyncio.run(run(s, "subject Lunch, then send"))
    out = sent(s, "computer.plan", "computer.commands", "computer.safety.started", "computer.safety.finished")
    assert [m["type"] for m in out] == ["computer.plan"] * 2 + ["computer.safety.started", "computer.safety.finished",
                                                                "computer.commands"] * 2
    assert [p["steps"][0]["id"] for p in out[:2]] == ["c1", "c2"]
    # e5 as a third step became role and name, which the policy holds the same way.
    assert out[4]["commands"] == [{"id": "c3", "action": "click", "target": {"role": "AXButton", "name": "Send"},
                                   "button": "left", "count": 1}]
    assert out[3]["allowed"] and out[7]["commands"][0]["id"] == "c4"
    argv, texts = turns(tmp_path)
    assert ("Last plan: reply streamed as p1-p2 (2 steps): all steps ran and passed their checks; then c3 click: ok "
            "(held for review, sent alone); steps after it not run: 1") in texts[1]
    assert "Last plan: c4 click: ok (held for review, sent alone)" in texts[2]
    assert "1 to 4 steps" in argv[argv.index("--system-prompt") + 1]
    t = s.model.task_log[0]
    assert (t["plans"], t["commands"]) == ([2], 2)


def test_takeover_cancels(monkeypatch, tmp_path):
    s = plan_session(monkeypatch, tmp_path, [
        {"plan": [{"action": "click", "target": "e1", "check": TO}, {"action": "type", "text": "x", "check": None}]}],
        takeover="c2")
    asyncio.run(run(s, "put x in To"))
    assert sent(s, "plan.cancel") == [{"type": "plan.cancel", "plan_id": "p2"}]
    assert sent(s, "agent.message") == [{"type": "agent.message", "text": "stopped: user takeover"}]
    assert len(s.model.calls) == 1 and s.model.task_log[0]["plans"] == []


def test_guard_nack_ends_plan(monkeypatch, tmp_path):
    s = plan_session(monkeypatch, tmp_path, [
        {"plan": [{"action": "click", "target": "e1", "check": TO}, {"action": "type", "text": "x", "check": None}]},
        {"done": True, "message": "Mail is not allowed"}], nack={"c2": {"reason": "safety", "detail": "app_not_allowed"}})
    asyncio.run(run(s, "put x in To"))
    _, texts = turns(tmp_path)
    assert ("Last plan: reply streamed as p1-p2 (2 steps), passed: c1; c2 type: refused, safety (app_not_allowed); "
            "later steps did not run" in texts[1])
    assert not sent(s, "plan.cancel")


def test_silent_client_cancels(monkeypatch, tmp_path):
    monkeypatch.setattr(execution, "RESULT_TIMEOUT_S", 0.05)
    s = plan_session(monkeypatch, tmp_path, [{"plan": [{"action": "wait", "ms": 1, "check": None, "timeout_ms": 1}]},
                                             {"done": True, "message": "gave up"}], silent=True)
    asyncio.run(run(s, "wait"))
    assert sent(s, "plan.cancel") == [{"type": "plan.cancel", "plan_id": "p1"}]
    _, texts = turns(tmp_path)
    assert "Last plan: p1 (1 steps), passed: none; no reply from the client, plan cancelled" in texts[1]


# Fake CLI for hang/runaway tests: consumes FAKE_REPLIES across restarts.
# "RUNAWAY" streams <invoke> chunks forever without a result; "HANG" never replies.
FAKE_HANG_CLI = r'''
import fcntl, json, os, sys, time
replies = json.loads(os.environ["FAKE_REPLIES"])
step_path, log_path = os.environ["FAKE_STEP"], os.environ["FAKE_LOG"]
def next_reply():
    with open(step_path, "a+") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        f.seek(0)
        n = int(f.read() or "0")
        f.seek(0); f.truncate(); f.write(str(n + 1)); f.flush()
    return replies[min(n, len(replies) - 1)]
def emit(text):
    for chunk in (text[:4], text[4:]):
        delta = {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": chunk}}
        print(json.dumps({"type": "stream_event", "event": delta}), flush=True)
    print(json.dumps({"type": "result", "subtype": "success", "is_error": False, "result": text,
                      "duration_api_ms": 1, "usage": {"input_tokens": 1, "output_tokens": 1}}), flush=True)
print(json.dumps({"type": "system", "subtype": "init", "model": "fake-model"}), flush=True)
for line in sys.stdin:
    if json.loads(line).get("type") == "control_request":  # an interrupt: the CLI acknowledges it
        print(json.dumps({"type": "control_response", "response": {"subtype": "success"}}), flush=True)
        continue
    msg = json.loads(line)
    text_in = msg["message"]["content"][0]["text"]
    with open(log_path, "a") as log:
        log.write(json.dumps({"pid": os.getpid(), "text": text_in}) + "\n")
    rep = next_reply()
    if rep == "RUNAWAY":
        while True:
            delta = {"type": "content_block_delta", "index": 0,
                     "delta": {"type": "text_delta", "text": '<invoke name="x">\n</invoke>\n'}}
            print(json.dumps({"type": "stream_event", "event": delta}), flush=True)
            time.sleep(0.005)
    if rep == "HANG":
        time.sleep(60)
    emit(rep)
'''


def hang_session(monkeypatch, tmp_path, replies):
    monkeypatch.setattr(claude_cli, "CLAUDE", [sys.executable, "-c", FAKE_HANG_CLI])
    monkeypatch.setenv("FAKE_REPLIES", json.dumps(replies))
    monkeypatch.setenv("FAKE_STEP", str(tmp_path / "step"))
    monkeypatch.setenv("FAKE_LOG", str(tmp_path / "turns.jsonl"))
    monkeypatch.setenv("MOONWALK_CLAUDE_FRAMES", "0")
    s = make_session(MAIL)
    s.channel = PlanClient()
    s.channel.session = s
    return s


def test_plan_loop_recovers_from_runaway_reply_after_done_false(monkeypatch, tmp_path):
    """Reproduces the general-t1-typed hang: after {"done":false,"plan":[{"action":"wait","ms":800}]} completes,
    the next call streams runaway <invoke> tags forever; the server drops that process and recovers on the spare."""
    monkeypatch.setattr(claude_cli, "MAX_REPLY_CHARS", 200)
    s = hang_session(monkeypatch, tmp_path, [
        '{"done":false,"plan":[{"action":"wait","ms":800}]}',
        "RUNAWAY",
        '{"done":true,"outcome":"observed","message":"Dock is on the bottom"}',
        '{"done":true,"outcome":"observed","message":"next ok"}',
    ])
    asyncio.run(run(s, "check Dock position", "next task"))
    logged = [json.loads(line) for line in (tmp_path / "turns.jsonl").read_text().splitlines()]
    assert len(logged) == 4
    assert logged[0]["pid"] == logged[1]["pid"] != logged[2]["pid"]  # runaway process was replaced
    assert "p1 (1 steps): all steps ran and passed their checks" in logged[2]["text"]
    assert "Your last reply was cut off (no end after " in logged[2]["text"]
    assert 'e5 AXButton "Send"' in logged[2]["text"]  # full AX snapshot resent to fresh process
    assert [m["text"] for m in sent(s, "agent.message")] == ["Dock is on the bottom", "next ok"]


LONG_PAGE = json.dumps({"plan": [{"action": "say", "text": "Here it comes. " * 40}, {"action": "page", "title": "Trees", "how": "", "uses": [], "steps": [],
                                  "html": "".join(f"<p id='p{i}'>{i * 7919 % 1000} trees</p>" for i in range(1500))}]})


def whole(s, reply=LONG_PAGE):
    """Whether a page of about 40,000 characters comes whole, and is asked for once."""
    async def go():
        try:
            return await s.model.call([{"type": "text", "text": "go"}])
        finally:
            await s.model.close()
    return asyncio.run(asyncio.wait_for(go(), 20)) == reply


def test_a_long_page_is_not_cut(monkeypatch, tmp_path):
    s = hang_session(monkeypatch, tmp_path, [LONG_PAGE, '{"done":true,"outcome":"observed","message":"ok"}'])
    asyncio.run(asyncio.wait_for(run(s, "show trees"), 20))
    turns = (tmp_path / "turns.jsonl").read_text()
    assert len(turns.splitlines()) == 2 and "cut off" not in turns


def test_a_page_has_more_time_than_a_plan():
    def deadline(reply, chunk):
        return claude_cli.still_writing(reply, chunk, 100.0, 145.0)
    page = LONG_PAGE[:2500]
    assert deadline(page, page[-10:]) == 145.0  # looks again only at 4000 characters
    assert deadline(page, page[-600:]) == 280.0 and deadline(page.replace('"page"', '"type"'), page[-600:]) == 145.0


def test_plan_loop_recovers_from_stalled_call_timeout(monkeypatch, tmp_path):
    """A silently stalled call after {"done":false,"plan":[...]} times out, swaps to the spare, and finishes."""
    monkeypatch.setattr(claude_cli, "CALL_TIMEOUT_S", 0.2)
    s = hang_session(monkeypatch, tmp_path, [
        '{"done":false,"plan":[{"action":"wait","ms":800}]}',
        "HANG",
        '{"done":true,"outcome":"observed","message":"recovered"}',
    ])
    asyncio.run(run(s, "check Dock position"))
    logged = [json.loads(line) for line in (tmp_path / "turns.jsonl").read_text().splitlines()]
    assert len(logged) == 3 and logged[1]["pid"] != logged[2]["pid"]
    assert "timed out after 0.2 s" in logged[2]["text"]
    assert [m["text"] for m in sent(s, "agent.message")] == ["recovered"]


def test_a_repeated_call_after_a_screenshot_still_shows_the_whole_display(monkeypatch, tmp_path):
    monkeypatch.setattr(claude_cli, "CALL_TIMEOUT_S", 0.2)
    s = hang_session(monkeypatch, tmp_path, [
        '{"done":false,"plan":[{"action":"screenshot","scope":"screen"}]}',
        "HANG",
        '{"done":true,"outcome":"observed","message":"recovered"}',
    ])
    s.whole_screen, whole, turn = False, [], s.model.turn

    def seen(*a, **k):
        if not s.model.quiet:
            whole.append(s.whole_screen)
        return turn(*a, **k)
    monkeypatch.setattr(s.model, "turn", seen)
    asyncio.run(run(s, "check Dock position"))
    assert whole == [False, True, True]


def test_new_instruction_unblocks_stuck_plan_call(monkeypatch, tmp_path):
    """If a call hangs in plan_loop, an explicit pivot aborts it immediately and runs on the spare without waiting."""
    monkeypatch.setattr(claude_cli, "CALL_TIMEOUT_S", 30)
    s = hang_session(monkeypatch, tmp_path, [
        '{"done":false,"plan":[{"action":"wait","ms":1}]}',
        "HANG",
        '{"done":true,"outcome":"observed","message":"second ok"}',
    ])
    log_path = tmp_path / "turns.jsonl"

    async def scenario():
        s.model.start()
        s.instruct("first task")
        while not (log_path.exists() and len(log_path.read_text().splitlines()) >= 2):
            await asyncio.sleep(0.02)
        await asyncio.sleep(0.05)
        s.instruct("forget this, second task")
        await asyncio.wait_for(s.model_task, 5)
        await s.model.close()

    asyncio.run(scenario())
    logged = [json.loads(line) for line in log_path.read_text().splitlines()]
    assert logged[1]["pid"] != logged[2]["pid"] and "Instruction: second task\n" in logged[2]["text"]
    assert [m["text"] for m in sent(s, "agent.message")] == ["second ok"]
    assert len(s.model.task_log) == 1  # cancelled first task did not log a bogus entry


def test_repeated_stalls_give_up(monkeypatch, tmp_path):
    """If the CLI keeps stalling past MAX_STALLS, plan_loop stops with an error instead of looping forever."""
    monkeypatch.setattr(claude_cli, "CALL_TIMEOUT_S", 0.1)
    monkeypatch.setattr(claude_cli, "MAX_STALLS", 1)
    s = hang_session(monkeypatch, tmp_path, ["HANG"])
    out = asyncio.run(run(s, "do it"))
    assert len(out) == 1 and out[0]["type"] == "error" and "timed out" in out[0]["message"]


def test_takeover_interrupts_inflight_claude_call(monkeypatch, tmp_path):
    """user.takeover during a hung claude-cli call stops it immediately and leaves the session usable."""
    monkeypatch.setattr(claude_cli, "CALL_TIMEOUT_S", 30)
    s = hang_session(monkeypatch, tmp_path, ["HANG", '{"done":true,"outcome":"observed","message":"after takeover"}'])
    log_path = tmp_path / "turns.jsonl"

    async def scenario():
        s.model.start()
        s.instruct("first task")
        while not (log_path.exists() and len(log_path.read_text().splitlines()) >= 1):
            await asyncio.sleep(0.02)
        await asyncio.sleep(0.05)
        s.on_message('{"type":"user.takeover"}')
        await asyncio.wait_for(s.model_task, 5)
        s.instruct("second task")
        await asyncio.wait_for(s.model_task, 5)
        await s.model.close()

    asyncio.run(scenario())
    assert [m["text"] for m in sent(s, "agent.message")] == ["stopped: user takeover", "after takeover"]


def test_canvas_12_step_batch_and_fast_drags(monkeypatch, tmp_path):
    """Pure drag/click canvas plans allow up to 12 steps and tag consecutive non-Finder drags fast=True (not Finder)."""
    strokes = [{"action": "drag", "x": 300 + i * 20, "y": 200, "to_x": 300 + i * 20, "to_y": 350, "check": None}
               for i in range(10)]
    # 1. Non-Finder canvas app (Excalidraw): 10-step plan streams & tags fast=True on drags
    s = plan_session(monkeypatch, tmp_path, [{"plan": strokes, "finish": "drew 10 strokes"}, {"done": True, "message": "drew 10 strokes"}])
    s.on_message(json.dumps({"type": "ax.snapshot", "app": "Google Chrome", "window": "Excalidraw", "elements": []}))
    asyncio.run(run(s, "draw a grid"))
    plans = sent(s, "computer.plan")
    assert len(plans) == 10
    assert all(p["steps"][0].get("fast") is True for p in plans)
    assert sent(s, "agent.message")[-1]["text"] == "drew 10 strokes"

    # 2. Finder: drags are NEVER tagged fast=True
    s_finder = plan_session(monkeypatch, tmp_path, [{"plan": strokes[:3], "finish": "dragged in Finder"}, {"done": True, "message": "dragged in Finder"}])
    s_finder.on_message(json.dumps({"type": "ax.snapshot", "app": "Finder", "window": "Desktop", "elements": []}))
    asyncio.run(run(s_finder, "move files"))
    finder_plans = sent(s_finder, "computer.plan")
    assert len(finder_plans) == 3
    assert all("fast" not in p["steps"][0] for p in finder_plans)

    # 3. parse_plan accepts 10 canvas strokes and 7 other steps (when max_steps=6), but not 13
    parsed = claude_cli.parse_plan(json.dumps({"plan": strokes}), {}, 6)
    assert len(parsed["plan"]) == 10
    non_canvas = [{"action": "type", "text": f"line {i}"} for i in range(13)]
    assert len(claude_cli.parse_plan(json.dumps({"plan": non_canvas[:7]}), {}, 6)["plan"]) == 7
    with pytest.raises(ValueError, match="1 to 12 steps"):
        claude_cli.parse_plan(json.dumps({"plan": non_canvas}), {}, 6)


@pytest.mark.skipif(not os.environ.get("MOONWALK_REAL_CLAUDE"), reason="set MOONWALK_REAL_CLAUDE=1 to call the real CLI")
def test_real_plans(monkeypatch):
    """At most 10 real calls (Sonnet, no screenshots) on the fixture snapshots; prints each plan for review."""
    monkeypatch.setattr(claude_cli, "MODEL", os.environ.get("MOONWALK_CLAUDE_MODEL", "sonnet"))
    monkeypatch.setenv("MOONWALK_CLAUDE_FRAMES", "0")
    scenarios = [  # (snapshot, instruction, max planner calls, fake client options)
        (MAIL, "Write an email to alice@example.com, subject Lunch, body: See you at noon. Then send it.", 4,
         {"reveal": ("Send", INBOX)}),
        (MAIL, "Put bob@example.com in To and carol@example.com in Cc.", 3, {"fail": {"c2"}}),
        (INBOX, "Start a new message to dave@example.com with subject Hi.", 3, {"reveal": ("New Message", MAIL)}),
    ]
    for snapshot, text, calls, client in scenarios:
        monkeypatch.setattr(claude_cli, "MAX_CALLS", calls)
        s = make_session(snapshot)
        s.channel = PlanClient(**client)
        s.channel.session = s
        asyncio.run(run(s, text))
        print(f"--- {text}")
        for m in s.channel.sent:
            if m["type"] in ("computer.plan", "computer.commands", "agent.message", "error", "plan.cancel"):
                print(json.dumps(m))


def test_open_url_parses_and_is_in_the_prompts():
    assert claude_cli.parse_action({"action": "open_url", "url": "https://www.youtube.com"}) == {
        "action": "open_url", "url": "https://www.youtube.com"}
    assert claude_cli.parse_action({"action": "open_url", "url": "https://x.com", "app": "Safari"})["app"] == "Safari"
    with pytest.raises(ValueError):
        claude_cli.parse_action({"action": "open_url", "url": "https://x.com", "app": "-a"})
    for bad in ("youtube.com", "https://", 5, None):
        with pytest.raises(ValueError):
            claude_cli.parse_action({"action": "open_url", "url": bad})
    for held in ("ftp://x.com/f", "javascript:alert(1)"):  # they parse, and wait for the user's approval
        assert server.needs_review(claude_cli.parse_action({"action": "open_url", "url": held}))
    assert server.step_label({"action": "open_url", "url": "https://www.youtube.com/watch?v=1"}) == "Open youtube.com"
    for prompt in (claude_cli.PLAN_PROMPT,):
        assert '{"action":"open_url","url":"https://www.youtube.com","app":"Google Chrome"}' in prompt
        assert "prefer it to typing in the address bar" in prompt and "cmd+9 to the last tab" in prompt


def test_failed_steps_say_why():
    yt = {"window_title_contains": "YouTube"}
    check = {"type": "plan.check_failed", "id": "c1", "check": yt, "observed": {"frontmost_app": "Google Chrome",
                                                                                "window": "New Tab"}}
    assert claude_cli.failure_note(check, "Open youtube.com") == "Still on New Tab (expected YouTube)"
    gone = {**check, "check": {"disappears": {"name": "Save"}}, "observed": {}}
    assert claude_cli.failure_note(gone, "Click Save") == "Click Save: the expected change did not happen (Save gone)"
    nack = {"type": "computer.input.nack", "id": "c1", "reason": "target_not_found", "detail": "no Play button"}
    assert claude_cli.failure_note(nack, "Click Play") == "Click Play: refused (target_not_found, no Play button)"
    err = {"type": "computer.command.results", "ok": False, "error": "timeout"}
    assert claude_cli.failure_note(err, "Type \"hi\"") == 'Type "hi": failed (timeout)'
    steps = [{"label": f"s{i}", "status": "running"} for i in range(3)]
    claude_cli.mark_plan(steps, [{"ok": True}], check)
    assert [(st["status"], st.get("detail")) for st in steps] == [
        ("done", None), ("failed", "Still on New Tab (expected YouTube)"), ("skipped", None)]


def test_a_failed_check_is_told_and_leaves_no_failed_step(monkeypatch, tmp_path):
    s = plan_session(monkeypatch, tmp_path, [
        {"plan": [{"action": "click", "target": "e1", "check": {"window_title_contains": "YouTube"}}]},
        {"done": True, "message": "gave up"}], fail={"c1"})
    asyncio.run(run(s, "open youtube"))
    status = [m for m in sent(s, "agent.status") if m.get("detail", "").endswith("retrying…")]
    assert status and status[0]["detail"] == "Still on New Message (expected YouTube), retrying…"
    assert s.active_steps[-1]["status"] == "failed"
    assert not any(st["status"] == "failed" for m in sent(s, "agent.status") for st in m.get("steps", []))
    s.emit_status("error", "gave up")
    assert sent(s, "agent.status")[-1]["steps"][-1]["status"] == "failed"


def test_every_cli_process_starts_without_thinking(monkeypatch):
    seen = []

    async def exited():
        return 0

    async def fake_exec(*args, **kwargs):
        seen.append((args, kwargs["env"]))
        return type("P", (), {"wait": staticmethod(exited), "returncode": 0})()
    monkeypatch.setattr(claude_cli.asyncio, "create_subprocess_exec", fake_exec)
    m = claude_cli.ClaudeCLI(make_session(MAIL))
    asyncio.run(m.launch())  # every CLI process starts here
    args, env = seen[0]
    assert env["MAX_THINKING_TOKENS"] == "0" and env["CLAUDE_CODE_DISABLE_ADAPTIVE_THINKING"] == "1"
    assert '{"alwaysThinkingEnabled":false,"effortLevel":"low"}' in args
    monkeypatch.setenv("MOONWALK_CLAUDE_EFFORT", "high")  # an explicit level turns thinking on
    asyncio.run(m.launch())
    assert "MAX_THINKING_TOKENS" not in seen[1][1] and "--effort" in seen[1][0]


def test_a_finished_voice_task_does_not_take_the_next_utterance(monkeypatch, tmp_path):
    """A new utterance is not joined to the earlier ones, or "mark the two buttons" would run again."""
    s = plan_session(monkeypatch, tmp_path, [
        {"done": True, "message": "Doing well."},
        {"plan": [{"action": "click", "target": "e4", "check": {"contains": "drawing"}}], "finish": "drew them"},
        {"done": True, "message": "Yes, the calendar is open."}])
    monkeypatch.setattr(server, "DIRECTED", False)

    async def scenario():
        s.model.start()
        try:
            for text in ("Hey, how was your day?", "Um, okay, mark the two buttons.", "Uh, is the calendar open?"):
                s.model.heard_at -= 2  # spoken 2 s after the last one ended
                s.on_final(text)
                await asyncio.wait_for(s.model_task, 30)
                assert s.model.heard == []  # a finished task keeps nothing for the next one
        finally:
            await s.model.close()
    asyncio.run(scenario())
    _, texts = turns(tmp_path)
    instructions = [t.split("\n")[0] for t in texts]
    assert instructions == ["Instruction: Hey, how was your day?", "Instruction: Um, okay, mark the two buttons.",
                            "Instruction: Uh, is the calendar open?"]
    assert [m["text"] for m in sent(s, "agent.message")] == ["Doing well.", "drew them", "Yes, the calendar is open."]



# A window with many elements: dense AX (not a canvas), with a splitter between the main pane and the right sidebar.
SPLIT = {"type": "ax.snapshot", "app": "Workspace", "window": "Workspace", "elements": [
    {"id": "e1", "role": "AXSplitter", "name": "", "frame": [1250, 60, 6, 1300], "enabled": True},
    {"id": "e2", "role": "AXGroup", "name": "Right sidebar", "frame": [1256, 60, 600, 1300], "enabled": True}] + [
    {"id": f"e{i}", "role": "AXButton", "name": f"Session {i}", "frame": [20, 40 * i, 200, 30], "enabled": True}
    for i in range(3, 24)]}
RAW_DRAG = {"action": "drag", "x": 1253, "y": 700, "to_x": 1000, "to_y": 700}


def test_unchecked_drag():
    unchecked = claude_cli.unchecked_drag
    assert unchecked([{**RAW_DRAG, "check": None}])
    assert not unchecked([{**RAW_DRAG, "check": {"appears": {"name": "Sidebar"}}}])  # checked
    assert not unchecked([{"action": "drag", "target": "e1", "to_x": 1000, "to_y": 700, "check": None}])  # an element
    assert not unchecked([{**RAW_DRAG, "check": None, "fast": True}])  # a drawing stroke
    assert not unchecked([{**RAW_DRAG, "check": None}] * 3)  # a drawing batch
    assert not unchecked([{"action": "drag", "files": ["/tmp/a.png"], "target": "e2", "check": None}])
    assert not unchecked([{"action": "open_app", "app": "Workspace", "check": None}])


def test_a_raw_divider_drag_does_not_finish_blindly(monkeypatch, tmp_path):
    """A drag that misses a thin divider moves nothing, so its "finish" does not end the task."""
    s = plan_session(monkeypatch, tmp_path, [
        {"plan": [RAW_DRAG], "finish": "Right sidebar resized"},
        {"plan": [{"action": "drag", "target": "e1", "to_x": 1000, "to_y": 700}], "finish": "Moved the divider"},
        {"done": True, "message": "Sidebar is narrower now"}])
    s.on_message(json.dumps(SPLIT))
    asyncio.run(run(s, "make the right sidebar wider"))
    _, texts = turns(tmp_path)
    assert len(texts) == 3  # both unchecked drags need a later observation
    assert "the drag used raw x,y and nothing checked it: look at the screen now" in texts[1]
    assert sent(s, "agent.message")[-1]["text"] == "Sidebar is narrower now"
    assert [m["steps"][0].get("target") for m in sent(s, "computer.plan")] == [None, "e1"]


def test_a_checked_drag_still_finishes(monkeypatch, tmp_path):
    s = plan_session(monkeypatch, tmp_path, [
        {"plan": [{**RAW_DRAG, "check": {"appears": {"name": "Right sidebar"}}}], "finish": "Resized"}])
    s.on_message(json.dumps(SPLIT))
    asyncio.run(run(s, "make the right sidebar wider"))
    assert len(turns(tmp_path)[1]) == 1 and sent(s, "agent.message")[-1]["text"] == "Resized"


def test_a_splitter_can_be_dragged_by_its_element():
    els = {e["id"]: e for e in SPLIT["elements"]}
    assert parse_plan(json.dumps({"plan": [{"action": "drag", "target": "e1", "to_x": 1600, "to_y": 700}]}), els, 6) == {
        "plan": [{"action": "drag", "target": "e1", "to_x": 1600, "to_y": 700, "check": None, "timeout_ms": 2000}]}
    assert parse_plan(json.dumps({"plan": [{"action": "drag", "target": "e1", "to_target": "e3"}]}), els, 6)["plan"][0] == {
        "action": "drag", "target": "e1", "to_target": "e3", "check": None, "timeout_ms": 2000}
    for prompt in (claude_cli.PLAN_PROMPT,):
        assert "drag an AXSplitter, AXHandle or AXGrowArea when one is listed" in prompt
        assert 'leave out "finish" and look at the screen afterwards' in prompt


def test_the_picture_is_as_large_as_the_planner_wants():
    s = make_session(SPLIT)
    s.model.frames = 1
    s.model.turn("open notes", "none")
    assert s.model.view.sx == 1440 / 1280
    s.model.long_edge = 1568
    s.model.turn("open notes", "none")
    assert s.model.view.sx == 1440 / 1568
    for words in ("resize the window", "widen the panel", "narrow the split pane", "drag the border"):
        assert claude_cli.SHARP.search(words)
    assert not claude_cli.SHARP.search("open notes and type hello")


def test_prompt_keeps_going():
    prompt = claude_cli.PLAN_PROMPT
    assert "Keep going until what the user wants is reached or nothing is left to try." in prompt
    assert "Never ask the user to press, type or start something a step can do" in prompt
    assert "A screen that waits for a button such as Start, Ready or Continue is not the end" in prompt
    assert "Only what sends, posts, buys or deletes needs the user to have asked for it." in prompt
    assert prompt.index('"outcome":"changed"') < prompt.index('"message":"what')


def test_done_after_a_step_whose_check_failed_says_the_answer(monkeypatch, tmp_path):
    """A link can open a page with another title than the guessed check. When Claude reads it and replies done, that reply
    is said, not 'No actions ran for this instruction.'"""
    s = plan_session(monkeypatch, tmp_path, [
        {"plan": [{"action": "click", "target": "e1", "check": {"window_title_contains": "Third"}}, {"action": "read_text"}]},
        {"done": True, "message": "The third quarter report shows total sales of 60,268.", "outcome": "changed"}],
        fail={"c1"})
    asyncio.run(run(s, "open the third quarter report and tell me the total sales"))
    assert sent(s, "agent.message")[-1]["text"] == "The third quarter report shows total sales of 60,268."
    assert s.model.ran is None  # a failed check is never cached


def test_done_with_no_step_is_asked_about_once_and_then_said(monkeypatch, tmp_path):
    s = plan_session(monkeypatch, tmp_path, [{"done": True, "message": "sent it", "outcome": "changed"},
                                             {"done": True, "message": "The email is open, not sent.", "outcome": "unable"}])
    asyncio.run(run(s, "send the email"))
    assert [m["text"] for m in sent(s, "agent.message")] == ["The email is open, not sent."]
    assert "no step ran" in turns(tmp_path)[1][1]
    s = plan_session(monkeypatch, tmp_path, [{"done": True, "message": "It was on already.", "outcome": "changed"}] * 2)
    asyncio.run(run(s, "turn it on"))
    assert [m["text"] for m in sent(s, "agent.message")] == ["It was on already."] and len(s.model.calls) == 2


def test_an_answer_while_text_is_still_in_a_field_is_said(monkeypatch, tmp_path):
    """A full answer is not replaced with a sentence about an edit that is not committed."""
    answer = {"done": True, "message": "The report has three parts.", "outcome": "observed"}
    s = plan_session(monkeypatch, tmp_path, [{"plan": [{"action": "type", "text": "report"}]}, answer])
    s.ax["e1"].update(value="report", focused=True)
    asyncio.run(run(s, "look up the report and tell me what is in it"))
    assert [m["text"] for m in sent(s, "agent.message")] == [answer["message"]]
    assert len(s.model.calls) == 2 and "still in a focused field" in turns(tmp_path)[1][1]  # it knew, so it is not asked again


def test_an_answer_that_did_not_know_of_the_text_in_a_field_is_asked_about(monkeypatch, tmp_path):
    answer = {"done": True, "message": "Entered the title.", "outcome": "changed"}
    s = plan_session(monkeypatch, tmp_path, [{"plan": [{"action": "type", "text": "report"}]}, answer, answer])
    turn = s.model.turn

    def late(*args):  # the field's value arrives after the turn is written
        out = turn(*args)
        if s.model.edited_fields:
            s.ax["e1"].update(value="report")
        return out
    s.ax["e1"].update(value="", name="Title", focused=True)
    s.model.turn = late
    asyncio.run(run(s, "enter the title"))
    assert [m["text"] for m in sent(s, "agent.message")] == [answer["message"]]
    assert len(s.model.calls) == 3 and "still in a focused field" in turns(tmp_path)[1][2]


def test_a_refused_step_is_not_an_action(monkeypatch, tmp_path):
    s = plan_session(monkeypatch, tmp_path, [
        {"plan": [{"action": "click", "target": "e1", "check": None}]},
        {"done": True, "message": "sent it", "outcome": "changed"},
        {"done": True, "message": "There is no To field.", "outcome": "unable"}],
        nack={"c1": {"reason": "target_not_found", "detail": "no To field"}})
    asyncio.run(run(s, "send the email"))
    assert [m["text"] for m in sent(s, "agent.message")] == ["There is no To field."]


def test_a_still_screen_after_ok_steps_goes_on(monkeypatch, tmp_path):
    """When nothing moves after the steps, no new frame comes. The task does not end with 'Cannot verify the result: no new
    screen state arrived.'"""
    monkeypatch.setattr(claude_cli, "OBSERVATION_TIMEOUT_S", 0.05)
    s = plan_session(monkeypatch, tmp_path, [
        {"plan": [{"action": "click", "target": "e1", "check": None}, {"action": "wait", "ms": 10},
                  {"action": "screenshot"}]},
        {"done": True, "message": "played the round", "outcome": "changed"}])
    s.model.observe_after = lambda *args: claude_cli.ClaudeCLI.observe_after(s.model, *args)  # make_session stubs it
    asyncio.run(run(s, "play the round"))
    assert len(turns(tmp_path)[1]) == 2
    assert sent(s, "agent.message")[-1]["text"] == "played the round" and not sent(s, "error")


def test_a_lost_connection_after_a_step_says_so(monkeypatch, tmp_path):
    monkeypatch.setattr(claude_cli, "OBSERVATION_TIMEOUT_S", 0.05)
    s = plan_session(monkeypatch, tmp_path, [
        {"plan": [{"action": "click", "target": "e1", "check": None}]},
        {"done": True, "message": "never asked", "outcome": "changed"}])

    class Gone(type(s.channel)):
        def send(self, raw):
            super().send(raw)
            if json.loads(raw)["type"] == "computer.plan":
                asyncio.get_running_loop().call_later(0.01, setattr, self, "readyState", "closed")
    s.channel.__class__ = Gone
    s.model.observe_after = lambda *args: claude_cli.ClaudeCLI.observe_after(s.model, *args)
    asyncio.run(run(s, "play the round"))
    assert len(turns(tmp_path)[1]) == 1
    assert s.reply["text"].startswith("stopped: the connection to the Mac was lost"), s.reply


def text(id, name, y=0, role="AXStaticText"):
    return {"id": id, "role": role, "name": name, "frame": [0, y, 200, 20]}


SUBS = {"appears": {"name": "Subtitles: Danish"}}
AUTO = "Subtitles: Danish (automatic)"


@pytest.mark.parametrize("before,after,check,typed,ends", [
    ([text("e1", "Subtitles: Off")], [text("e1", "Subtitles: Danish")], SUBS, [], True),
    ([text("e1", "Subtitles: Off")], [text("e1", AUTO)], SUBS, [], False),
    ([text("e1", "Speed 100 %, key G")], [text("e1", "Speed 75 %, key D")], {"appears": {"name": "Speed 75 %"}}, [], False),
    ([text("e1", "Target: 18 °C")], [text("e1", "Target: 19 °C")], {"appears": {"name": "Target: 19"}}, [], True),
    ([], [text("e1", "To Lin: Thank you, Mia!")], {"appears": {"name": "To Lin"}}, ["Thank you, Mia!"], True),
    ([], [text("e1", "Water the plants. Rings: never")], {"appears": {"name": "Water the plants"}}, ["Water the plants"], False),
    # new text right beside it counts, new text further away does not
    ([text("e1", "Subtitles: Off")], [text("e1", AUTO), text("e2", "0 lines", 22)], {"appears": {"name": AUTO}}, [], False),
    ([text("e1", "Subtitles: Off")], [text("e1", AUTO), text("e2", "0 lines", 90)], {"appears": {"name": AUTO}}, [], True),
    ([text("e1", "Subtitles: Off"), text("e2", "0 lines", 22)], [text("e1", AUTO), text("e2", "0 lines", 22)], {"appears": {"name": AUTO}}, [], True),
    # every part of a check counts, and one that has not arrived shows nothing
    ([text("e1", "Subtitles: Off")], [text("e1", AUTO), text("e3", "Saved", 90)], {"all": [{"appears": {"name": "Saved"}}, SUBS]}, [], False),
    ([text("e1", "Subtitles: Off")], [text("e1", "Subtitles: Off")], SUBS, [], False)])
def test_a_passed_check_ends_the_task_only_when_nothing_unknown_came_with_it(before, after, check, typed, ends):
    by_id = lambda els: {el["id"]: el for el in els}
    assert claude_cli.shows_result({"action": "click", "check": check}, by_id(before), by_id(after), typed) is ends


@pytest.mark.parametrize("seen, done", [({}, True), ({"changed": False, "detail": observation.UNCHANGED}, False)])
def test_a_last_click_without_a_check_counts_as_done_unless_the_client_saw_no_change(monkeypatch, tmp_path, seen, done):
    s = plan_session(monkeypatch, tmp_path, [{"plan": [{"action": "click", "target": "e1"}]}, {"done": True, "message": "ok"}])
    hear = s.on_message
    s.on_message = lambda raw: hear(json.dumps({**(m := json.loads(raw)), **(seen if m["type"] == "plan.step_result" else {})}))
    asyncio.run(run(s, "play it"))
    told = turns(tmp_path)[1][1]
    assert ("it was done, so do not do it again" in told) is done and (observation.UNCHANGED in told.split("Elements")[0]) is not done


NOT_SENT, SEND = "Not sent. Please press Send again.", {"role": "AXButton", "name": "Send"}
GONE, SENT, THANK = {"disappears": SEND}, {"appears": {"name": "sent"}}, {"appears": {"name": "Thank"}}


@pytest.mark.parametrize("check, shown, send_there, says", [
    *(({"any": list(parts)}, [NOT_SENT], there, True) for parts in itertools.permutations([GONE, SENT, THANK]) for there in (True, False)),
    *(({"any": list(parts)}, ["Sent"], there, False) for parts in itertools.permutations([GONE, SENT, THANK]) for there in (True, False)),
    ({"any": [GONE, SENT]}, [], False, False),  # met by the button that went
    ({"any": [GONE, SENT]}, [], True, "late"),  # it passed, and nothing here shows why
    *(({"all": list(parts)}, [NOT_SENT], False, True) for parts in itertools.permutations([GONE, SENT])),
    *(({"all": list(parts)}, ["Sent"], False, False) for parts in itertools.permutations([GONE, SENT])),
    ({"all": [GONE, SENT]}, ["Sent"], True, "late"),
    ({"any": [THANK, {"all": [{"window_title_contains": "x"}, SENT]}]}, [NOT_SENT], True, True),
    ({"all": [{"any": [GONE, THANK]}, SENT]}, [NOT_SENT], False, True),
    ({"any": [{"any": [GONE, SENT]}, THANK]}, ["Sent"], True, False),
    ({"any": [{"enabled": SEND}, SENT]}, [NOT_SENT], True, True),
    ({"window_title_contains": "x"}, [NOT_SENT], True, False),
    ({"any": [{"window_on_display": {"display": "main"}}, SENT]}, [NOT_SENT], True, True),
    ({"contains": "sent"}, [], True, False),
    (SENT, [], True, "late"),
])
def test_what_a_passed_check_was_met_by(check, shown, send_there, says):
    button = {"e1": text("e1", "Send", role="AXButton")}
    after = {**(button if send_there else {}), **{f"e{i}": text(f"e{i}", name) for i, name in enumerate(shown, 5)}}
    assert claude_cli.says_more({"action": "click", "check": check}, button, after) == says


@pytest.mark.parametrize("typed, check, shown, says", [
    ("I'm on my way", "on my way", "Me: I'm on my way", False), ("I'm on my way", "on my way", "me  I'M ON MY WAY 10:45 PM", False),
    ("I'm on my way", "on my way", "Not sent: on my way", True),  # only a part of it
    ("I'm on my way", "sent", "Not sent: I'm on my way", True),  # the check is about something else
    ("I'm on my way", "on my way", "Not delivered: I'm on my way", True),
    ("I'm on my way", "on my way", "Me, I'm on my way, 10:45, could not be sent", True),
    ("I'm on my way", "on my way", "Me: I'm on my way 10:45 PM Not delivered", True),  # words of two older texts
    ("hi", "hi", "Something went wrong, nothing was sent", True)])
def test_the_users_own_message_with_a_known_label_says_no_more(typed, check, shown, says):
    step = {"action": "click", "check": {"any": [GONE, {"appears": {"name": check}}]}}
    before = {"e1": text("e1", "Send", role="AXButton"), "e2": text("e2", "Me: see you 10:31 PM"),
              "e3": text("e3", "Delivered"), "e4": text("e4", "Ravi: why not today?")}
    assert claude_cli.says_more(step, before, {**before, "e5": text("e5", shown)}, ["Ravi", typed, None]) is says


@pytest.mark.parametrize("label", ["Me: ", ""])
@pytest.mark.parametrize("came, y, says", [
    ("Not delivered", 50, True), ("10:45 PM", 50, False),
    ("Delivered", 50, False),  # stood under an older message
    ("Seen by Ravi", 50, True), ("Not delivered", 400, False)])  # far away: about something else
def test_a_new_text_beside_the_sent_message_gets_a_look(label, came, y, says):
    before = {"e1": text("e1", "Send", 600, role="AXButton"), "e2": text("e2", "Me: see you 10:31 PM"), "e3": text("e3", "Delivered", 20)}
    after = {**before, "e5": text("e5", label + "I'm on my way", 30), "e6": text("e6", came, y)}
    assert claude_cli.says_more({"action": "click", "check": {"appears": {"name": "on my way"}}}, before, after, ["I'm on my way"]) is says


def test_the_emptied_message_box_beside_the_sent_message_needs_no_look():
    box = text("e4", "I'm on my way", 60, role="AXTextArea")  # without a label it is named by its text, then by its placeholder
    before = {"e1": text("e1", "Send", 600, role="AXButton"), "e4": box}
    after = {"e1": before["e1"], "e4": {**box, "name": "Write a message"}, "e5": text("e5", "I'm on my way", 30)}
    assert claude_cli.says_more({"action": "click", "check": {"appears": {"name": "on my way"}}}, before, after, ["I'm on my way"]) is False


class SettlingClient(PlanClient):
    """Its first plan settles for 0.1 s, so a wait that follows is appended to it."""
    def send(self, raw):
        msg = json.loads(raw)
        if msg["type"] == "computer.plan":
            self.steps, self.pid = msg["steps"], msg["plan_id"]
            asyncio.get_running_loop().call_later(0.1, self.finish)
        elif msg["type"] == "plan.append":
            self.steps = self.steps + msg["steps"]
        return FakeChannel.send(self, raw)

    def finish(self):
        self.session.on_message(json.dumps(self.reveal[1]))
        for st in self.steps:
            self.session.on_message(json.dumps(
                {"type": "plan.step_result", "plan_id": self.pid, "id": st["id"], "ok": True, "settle_ms": 100, "check_ms": 1}))
        self.session.on_message(json.dumps({"type": "plan.completed", "plan_id": self.pid}))


def test_a_marked_check_that_joins_the_running_press_gets_its_look(monkeypatch, tmp_path):
    monkeypatch.setattr(sys.modules[__name__], "PlanClient", SettlingClient)
    after = {**MAIL, "elements": MAIL["elements"] + [text("e90", "Not sent. Please press Send again.", 900)]}
    s = plan_session(monkeypatch, tmp_path, [
        {"plan": [{"action": "click", "target": "e2"},  # as short.lead hands on a quick step and the check of the plan
                  {"action": "wait", "ms": 1, "check": {"appears": {"name": "sent"}}, "once": True}], "finish": "Sent it."},
        {"done": True, "outcome": "unable", "message": "It was not sent."}], reveal=(MAIL["elements"][1]["name"], after))
    asyncio.run(run(s, "write to Bob"))
    assert sent(s, "plan.append") and [m["text"] for m in sent(s, "agent.message")] == ["It was not sent."]


def test_a_press_that_stays_in_the_page_ends_without_a_look(monkeypatch, tmp_path):
    after = {**MAIL, "elements": MAIL["elements"] + [text("e90", "Chosen: F3, F4, 560 rupees", 900)]}
    s = plan_session(monkeypatch, tmp_path, [
        {"plan": [{"action": "click", "target": "e2", "check": {"appears": {"name": "F3, F4"}}}], "finish": "Chose them."},
        {"done": True, "message": "looked"}], reveal=(MAIL["elements"][1]["name"], after))
    asyncio.run(run(s, "take F3 and F4"))
    assert [m["text"] for m in sent(s, "agent.message")] == ["Chose them."]


def test_a_text_that_was_there_before_says_no_more():
    was = {"e1": text("e1", "Not sent")}
    assert claude_cli.says_more({"action": "click", "check": SENT}, was, was) is False


def test_the_users_own_words_need_not_be_listed():
    """A window with many elements does not list a new message."""
    step = {"action": "key", "check": {"appears": {"name": "the draft is ready"}}}
    assert claude_cli.says_more(step, {}, {}, ["Hi Deb, the draft is ready."]) is False


@pytest.mark.parametrize("shown,typed,calls", [
    (["sent"], [], 1), (["Not sent. Please press Send again."], [], 2),
    (["Hi Bob, it is sent", "10:45"], ["Hi Bob, it is sent"], 1),  # what was typed, and the time beside it
    (["Sent", "Your last message was not sent"], [], 1)])
@pytest.mark.parametrize("late", [False, True])
def test_the_first_plan_ends_only_when_the_text_after_its_press_says_no_more(monkeypatch, tmp_path, shown, typed, calls, late):
    after = {**MAIL, "elements": MAIL["elements"] + [text(f"e{90 + i}", name, 900 + 60 * i) for i, name in enumerate(shown)]}
    steps = [{"action": "type", "text": w} for w in typed]
    s = plan_session(monkeypatch, tmp_path, [
        {"plan": steps + [{"action": "click", "target": "e2", "once": True, "check": {"appears": {"name": "sent"}}}], "finish": "Sent it."},
        {"done": True, "outcome": "unable", "message": "It was not sent."}], 
        reveal=None if late else (MAIL["elements"][1]["name"], after))
    if late:
        async def observe_after(*args):
            s.on_message(json.dumps(after))
            return True
        s.model.observe_after = observe_after
    asyncio.run(run(s, "write to Bob"))
    assert len(turns(tmp_path)[1]) == calls
    assert [m["text"] for m in sent(s, "agent.message")] == ["Sent it." if calls == 1 else "It was not sent."]


@pytest.mark.parametrize("shown,calls", [("Subtitles: Danish", 2), (AUTO, 3)])
def test_a_later_plan_gets_another_turn_when_the_text_it_checked_says_more(monkeypatch, tmp_path, shown, calls):
    after = {**MAIL, "elements": MAIL["elements"] + [text("e90", shown, 900)]}
    s = plan_session(monkeypatch, tmp_path, [
        {"plan": [{"action": "click", "target": "e1"}]},
        {"plan": [{"action": "click", "target": "e2", "check": SUBS}], "finish": "Danish subtitles are on."},
        {"done": True, "outcome": "unable", "message": "There are no Danish subtitles."}], reveal=(MAIL["elements"][1]["name"], after))
    monkeypatch.setattr(claude_cli, "OBSERVATION_TIMEOUT_S", 0.05)
    asyncio.run(run(s, "Danish subtitles please"))
    assert len(turns(tmp_path)[1]) == calls
    assert [m["text"] for m in sent(s, "agent.message")] == ["Danish subtitles are on." if calls == 2 else "There are no Danish subtitles."]
