"""A form filled in one step: every text only into the field it is for, and nothing sent when something is wrong."""
import asyncio
import json
import time
import types

import pytest

import judge
import server
from claude_cli import ReplyScanner, can_send, parse_plan, spread, written_in
from test_claude_cli import MAIL, make_session
from test_judge import FakeJudge
from test_plan import PlanClient, plan_session, run, sent, turns

ASHA = {"name": "Asha", "street": "12 Mill Road", "city": "Nashik"}
DONE = {"done": True, "message": "filled"}


class Form(PlanClient):
    """A form as the client shows and fills it: a text field holds the text of its step afterwards, and the filled fields are
    read again before the button is pressed. `parts`: (key, role) in order. `change`: what the page does once Street is filled."""

    def __init__(self, parts, change=None, readonly=(), values={}):
        super().__init__()
        self.parts, self.change, self.readonly = [*parts, ("next", "AXButton")], change, readonly
        self.ids = {key: f"f{i}" for i, (key, _) in enumerate(self.parts)}
        self.values, self.focus, self.pressed, self.filled = dict(values), None, [], {}

    def elements(self):
        return [{"id": self.ids[key], "role": role, "name": key.title(), "enabled": True, "frame": [0, 30 * i, 200, 20],
                 **({"focused": True} if key == self.focus else {}),
                 **({"value": self.values.get(key, "")} if role != "AXButton" else {})} for i, (key, role) in enumerate(self.parts)]

    def look(self):
        self.session.on_message(json.dumps({"type": "ax.snapshot", "app": "Safari", "window": "Form", "elements": self.elements()}))

    def add(self, key, before, role="AXTextField"):
        self.ids[key] = f"f{len(self.ids)}"
        self.parts.insert([k for k, _ in self.parts].index(before), (key, role))

    def wrong(self, looks=True):
        """What the client says when the form is not as filled. Before a press it looks for new inputs too."""
        shown = {self.ids[k]: k for k, _ in self.parts}
        out = [f'"{shown.get(i, i)}" holds "{self.values.get(shown.get(i))}" instead of "{v}"' for i, v in self.filled.items()
               if i not in shown or self.values.get(shown[i]) != v]
        new = [i for i in shown if i not in self.first] if self.filled and looks else []
        self.filled = {} if out or new else self.filled
        return "Nothing was pressed after the fields: " + "; ".join(out + [f"new ones appeared: {i}" for i in new]) if out or new else None

    def act(self, st):
        """None, or why the step failed."""
        t = st.get("target")
        key = next((k for k, _ in self.parts if t == self.ids[k] or isinstance(t, dict) and t.get("name") == k.title()), None)
        if key is None:
            return "target not found"
        if st["action"] == "click":
            if self.change == "blur" and self.focus == "city":
                self.values["city"] = ""
            if key == "next" and self.change == "late":
                self.add("agree", "next", "AXCheckBox")
            if key == "next" and (why := self.wrong()):
                return why
            self.focus, self.clicked = key, key
            if key == "next":
                self.pressed.append(dict(self.values))
            if self.change == "steals" and self.values.get("street"):
                self.focus = "news"
        elif self.focus != key or self.clicked != key:
            return "Nothing was typed: the focus is not in the clicked field."
        elif key in self.readonly:
            return "Nothing was typed: the field holds \"fixed\", which could not be selected."
        else:
            self.first = {self.ids[k] for k, _ in self.parts} if not self.filled else self.first
            self.filled[t] = self.values[key] = st["text"]
            if key == "street" and self.change == "pin":  # the page knows the city from the street
                self.values["city"] = "Nashik"
            if key == "street" and self.change in ("before", "after", "steals"):
                self.add("news", {"before": "city", "after": "next", "steals": "next"}[self.change])
            if key == "name" and self.change == "again":  # the page now asks for the name and city of another person
                self.ids = {**self.ids, "street": "f20", "city": "f21"}
            if key == "street" and self.change == "gone":
                self.parts = [p for p in self.parts if p[0] != "city"]
                self.add("nights", "next")

    def send(self, raw):
        msg = json.loads(raw)
        self.silent = True
        super().send(raw)
        if msg["type"] != "computer.plan":
            return
        tell = lambda kind, **k: self.session.on_message(json.dumps({"type": kind, "plan_id": msg["plan_id"], **k}))
        for i, st in enumerate(msg["steps"], 1):
            why = self.act(st) or (self.wrong(looks=False) if st["action"] == "type" and i == len(msg["steps"]) else None)
            self.look()
            tell("plan.step_result", id=st["id"], ok=not why, **({"error": why} if why else {"settle_ms": 100, "check_ms": 0}))
            if why:
                return
        tell("plan.completed")


TEXT = [(k, "AXTextField") for k in ASHA]


def fill(monkeypatch, tmp_path, parts=TEXT, **page):
    form = Form(parts, **page)
    plan = [{"action": "type", "fields": {form.ids[k]: v for k, v in ASHA.items()}}, {"action": "click", "target": form.ids["next"]}]
    s = plan_session(monkeypatch, tmp_path, [{"plan": plan}, DONE])
    form.session = s
    s.channel = form
    form.look()
    asyncio.run(run(s, "fill in the form"))
    return form, turns(tmp_path)[1]


@pytest.mark.parametrize("between", [None, "AXLink", "AXButton", "AXPopUpButton", "AXRadioButton", "AXDateField", "AXTextField"])
def test_what_stands_between_the_fields_gets_no_text(monkeypatch, tmp_path, between):
    form, _ = fill(monkeypatch, tmp_path, [TEXT[0], *([("other", between)] if between else []), *TEXT[1:]])
    assert form.values == ASHA
    assert form.pressed == [ASHA]
    assert len(sent(form.session, "computer.plan")) == 4, "each field and the button"


@pytest.mark.parametrize("change", ["before", "after"])
def test_a_new_field_shifts_no_text_and_nothing_is_sent(monkeypatch, tmp_path, change):
    form, told = fill(monkeypatch, tmp_path, change=change)
    assert form.values == ASHA
    assert form.pressed == []
    assert f'new ones appeared: {form.ids["news"]}' in told[1]


# The city can stand last: the client leaves it before it reads the fields.
@pytest.mark.parametrize("change, why", [("blur", 'holds ""'), ("late", "new ones appeared")])
def test_the_button_is_not_pressed_when_the_form_changed(monkeypatch, tmp_path, change, why):
    form, told = fill(monkeypatch, tmp_path, [TEXT[0], TEXT[2], TEXT[1]], change=change)
    assert form.pressed == [] and why in told[1]


@pytest.mark.parametrize("page", [{"change": "pin"}, {"values": {"city": "Pune"}}])
def test_a_field_that_held_something_holds_only_the_new_text(monkeypatch, tmp_path, page):
    form, _ = fill(monkeypatch, tmp_path, **page)
    assert form.pressed == [ASHA]


@pytest.mark.parametrize("page, why", [({"change": "steals"}, "Nothing was typed"), ({"change": "gone"}, "target not found"),
                                       ({"readonly": ("city",)}, "could not be selected")])
def test_when_a_field_cannot_be_filled_the_rest_does_not_run(monkeypatch, tmp_path, page, why):
    form, told = fill(monkeypatch, tmp_path, **page)
    assert form.values == {"name": "Asha", "street": "12 Mill Road"}
    assert form.pressed == []
    assert why in told[1]
    assert "12 Mill Road" in told[1], "it is told what is filled in"


def test_other_fields_with_the_same_names_get_nothing(monkeypatch, tmp_path):
    form, told = fill(monkeypatch, tmp_path, change="again")
    assert form.values == {"name": "Asha"} and form.pressed == []
    assert "target not found" in told[1]


def test_a_held_text_goes_field_by_field(monkeypatch, tmp_path):
    form = Form(TEXT)
    s = form.session = plan_session(monkeypatch, tmp_path, [])
    s.channel = form
    s.model.task, s.model.tried = {"commands": 0}, ([], None)
    form.look()
    ran = []

    async def command(cmd, frame=None, via=None):
        ran.append((cmd["action"], cmd["target"], cmd.get("text")))
        return {"ok": len(ran) < 3, "id": "c1", "error": "no"}

    s.run_command = command
    [step] = parse_plan(json.dumps({"plan": [{"action": "type", "fields": {"f0": "Asha", "f1": "Mill"}}]}), s.ax, 6)["plan"]
    asyncio.run(s.model.held_step(step, None, "", 0))
    assert ran == [("click", "f0", None), ("type", "f0", "Asha"), ("click", "f1", None)]


@pytest.mark.parametrize("fields", [{}, [], {"e1": ""}, {"e1": "a\tb"}, {"e1": "a\n"}, {"e5": "Asha"}, {"e99": "Asha"}, {"e7": "Asha"}])
def test_only_text_fields_on_screen_get_text(fields):
    s = make_session(MAIL)
    with pytest.raises(ValueError):
        parse_plan(json.dumps({"plan": [{"action": "type", "fields": fields}]}), s.ax, 6)


def test_a_tab_in_a_plain_text_stays_one():
    steps = spread(parse_plan(json.dumps({"plan": [{"action": "type", "text": "a\tb"}]}), {}, 6)["plan"])
    assert [(st["action"], st["text"]) for st in steps] == [("type", "a\tb")]


FILL = '{"plan":[{"action":"type","fields":{"f0":"Asha, \\"A\\"","f1":12,"f2":"Nashik"},"check":{"appears":{"name":"a","role":"b"}}},{"action":"click","target":"f3"}]}'


def test_each_field_comes_while_the_next_is_written():
    scan, came = ReplyScanner(), []
    for i, ch in enumerate(FILL):
        came += [(FILL[:i + 1], obj) for kind, obj in scan.feed(ch) if kind == "step"]
    assert [obj for _, obj in came] == [
        {"action": "type", "fields": {"f0": 'Asha, "A"'}}, {"action": "type", "fields": {"f1": 12}, "part": 1},
        {"action": "type", "fields": {"f2": "Nashik"}, "check": {"appears": {"name": "a", "role": "b"}}, "part": 2},
        {"action": "click", "target": "f3"}]
    assert "f1" not in came[0][0] and "f2" not in came[1][0]


@pytest.mark.parametrize("step", ['{"action":"type","fields":{"f0":"a"}}', '{"fields":{"f0":"a","f1":"b"},"action":"type"}',
                                  '{"action":"click","target":{"role":"AXButton","name":"a"}}', '{"action":"type","fields":["a","b"]}'])
def test_other_steps_come_whole(step):
    found = [obj for kind, obj in ReplyScanner().feed('{"plan":[' + step + "]}") if kind == "step"]
    assert found == [json.loads(step)]


def test_a_form_of_many_fields_is_one_step(monkeypatch, tmp_path):
    parts = [(f"part {i}", "AXTextField") for i in range(12)]
    form = Form(parts)
    want = {k: f"text {i}" for i, (k, _) in enumerate(parts)}
    plan = [{"action": "type", "fields": {form.ids[k]: v for k, v in want.items()}}, {"action": "click", "target": form.ids["next"]}]
    s = form.session = plan_session(monkeypatch, tmp_path, [{"plan": plan}, DONE])
    s.channel = form
    form.look()
    asyncio.run(run(s, "fill in the form"))
    assert form.pressed == [want]


PUNE = {**ASHA, "city": "Pune"}


HALF = "No, the town is not"


def talk(monkeypatch, tmp_path, said, answer="no", limit=30, steps=(), parts=TEXT, half="no", again=False):
    """Fills in the form and presses the button, with somebody in the room. `said(s, form)` runs when the last field has its
    text, before the press is sent. Returns the form and when the last text and the press came."""
    monkeypatch.setattr(judge, "ENABLED", True)
    monkeypatch.setattr(judge, "playing", lambda: [])
    monkeypatch.setattr(server, "SEND_S", limit)
    monkeypatch.setattr(server, "ASK_S", 0.2)
    form, at = Form(parts), {}
    fields = {"action": "type", "fields": {form.ids[k]: v for k, v in ASHA.items()}}
    press = {"action": "click", "target": form.ids["next"]}
    s = form.session = plan_session(monkeypatch, tmp_path, [
        {"plan": [fields, *steps, press]},
        {"plan": [{"action": "type", "fields": {form.ids["city"]: "Pune"}}, press]} if again or answer in ("change", "add", "more") else DONE, DONE])
    s.channel = form
    s.stt = types.SimpleNamespace(last_dbfs=-20.0, last_decode_ms=1.0, final_ptt=False, ptt=False, final_started=0.0, hearing=False, partial_text="")
    s.judge = FakeJudge({"No, the town is Pune.": answer, HALF: half}, 0.2)
    act = form.act

    def acted(st):
        why = act(st)
        if st.get("text") == ASHA["city"]:
            at["filled"] = time.monotonic()
            s.spawn(said(s, form))
        elif form.pressed:
            at.setdefault("pressed", time.monotonic())
        return why
    form.act = acted
    form.look()

    async def go():
        s.model.start()
        s.model_task = task = asyncio.ensure_future(s.model.on_text("fill in the form"))
        await asyncio.wait_for(asyncio.wait({task}), 20)
        at["ended"] = time.monotonic()
        await s.model.close()
    asyncio.run(go())
    return form, at


async def correction(s, form):
    s.stt.hearing = True
    await asyncio.sleep(0.3)
    s.on_final("No, the town is Pune.")
    s.stt.hearing = False


@pytest.mark.parametrize("answer, pressed", [("change", [PUNE]), ("stop", []), ("instead", []), ("add", [PUNE]), ("more", [PUNE]), ("no", [ASHA]), ("own", [ASHA])])
def test_a_press_waits_for_the_words_that_are_heard_and_judged(monkeypatch, tmp_path, answer, pressed):
    form, at = talk(monkeypatch, tmp_path, correction, answer)
    assert form.pressed == pressed
    if pressed:
        assert at["pressed"] - at["filled"] >= 0.5


def test_the_old_press_never_comes_between_the_verdict_and_the_new_plan(monkeypatch, tmp_path):
    """The text is there after 0.3 s, the verdict after 0.5 s and the new plan a second later. The old press is due all the time."""
    monkeypatch.setenv("FAKE_DELAY", "1")
    seen = []

    async def said(s, form):
        await correction(s, form)
        while not form.pressed:
            seen.append((bool(s.model.changed), len(turns(tmp_path)[1])))
            await asyncio.sleep(0.02)
    form, at = talk(monkeypatch, tmp_path, said, "change")
    assert form.pressed == [PUNE]
    assert (False, 1) in seen and sum(x == (True, 2) for x in seen) > 20, "it was judged, and then the new plan was written"
    assert [st["text"] for p in sent(form.session, "computer.plan") for st in p["steps"] if st["action"] == "type"] == [*ASHA.values(), "Pune"]


def test_words_that_begin_during_the_wait_count_too(monkeypatch, tmp_path):
    async def said(s, form):
        s.stt.hearing = True
        await asyncio.sleep(0.2)
        s.stt.hearing = False  # a noise without words, and the next one begins at once
        await correction(s, form)
    form, _ = talk(monkeypatch, tmp_path, said, "change")
    assert form.pressed == [PUNE]


def test_endless_talk_holds_a_press_only_so_long(monkeypatch, tmp_path):
    async def said(s, form):
        s.stt.hearing = True
    form, at = talk(monkeypatch, tmp_path, said, limit=0.4)
    assert form.pressed == [ASHA] and 0.4 <= at["pressed"] - at["filled"] < 1.5


def test_endless_talk_holds_a_task_only_once(monkeypatch, tmp_path):
    async def said(s, form):
        s.stt.hearing = True
    form, at = talk(monkeypatch, tmp_path, said, limit=0.6, steps=[{"action": "click", "target": f"f{i}"} for i in (3, 4, 5, 6)],
                    parts=[*TEXT, *((k, "AXButton") for k in "abcd")])
    assert form.pressed == [ASHA] and at["pressed"] - at["filled"] < 1.7


def test_after_a_quiet_moment_a_press_waits_again(monkeypatch, tmp_path):
    async def said(s, form):
        s.stt.hearing = True
        while form.clicked != "a":
            await asyncio.sleep(0.01)
        s.stt.hearing = False
        await asyncio.sleep(0.2)
        monkeypatch.setattr(server, "SEND_S", 30)
        await correction(s, form)
    wait = {"action": "wait", "ms": 400}
    form, _ = talk(monkeypatch, tmp_path, said, "change", limit=0.4, steps=[{"action": "click", "target": "f3"}, wait], parts=[*TEXT, ("a", "AXButton")])
    assert form.pressed == [PUNE]


@pytest.mark.parametrize("half", ["change", "stop", "instead", "add", "more"])
def test_a_long_correction_holds_the_press_past_the_limit(monkeypatch, tmp_path, half):
    async def said(s, form):
        s.stt.hearing, s.stt.partial_text = True, HALF
        await asyncio.sleep(2.1)
        assert form.pressed == [] and not s.heard_lately and not s.model.changed, "the first words decide only about the press"
        await correction(s, form)
    form, _ = talk(monkeypatch, tmp_path, said, "change", limit=1.5, half=half)
    assert form.pressed == [PUNE]


def test_long_talk_lets_the_press_go_at_the_verdict(monkeypatch, tmp_path):
    async def said(s, form):
        s.stt.hearing, s.stt.partial_text = True, HALF
    form, at = talk(monkeypatch, tmp_path, said, half="no")
    assert form.pressed == [ASHA] and at["pressed"] - at["filled"] < 3
    assert [q for q, _ in form.session.judge.asked] == [HALF]


@pytest.mark.parametrize("late", [False, True])
@pytest.mark.parametrize("half, answer, pressed", [
    ("change", "keep", [PUNE]), ("stop", "keep", [PUNE]), ("change", "ask", [PUNE]), ("own", "ask", [ASHA]), ("change", "no", [ASHA]), ("change", ("keep", "In Nashik."), [ASHA]), ("own", "keep", [ASHA])])
def test_a_keep_or_a_question_after_first_words_about_the_task_is_a_change(monkeypatch, tmp_path, half, answer, pressed, late):
    """`late`: the verdict on the first words comes after the one on all of them."""
    async def said(s, form):
        ask = s.judge.ask

        async def slow(situation, heard):
            await asyncio.sleep(0.8 if late and heard == HALF else 0)
            return await ask(situation, heard)
        s.judge.ask = slow
        s.stt.hearing, s.stt.partial_text = True, HALF
        await asyncio.sleep(0.3 if late else 0.6)
        s.on_final("No, the town is Pune.")
        s.stt.hearing = False
    form, _ = talk(monkeypatch, tmp_path, said, answer, half=half, again=pressed == [PUNE])
    assert form.pressed == pressed


def test_a_later_thanks_does_not_get_the_verdict_on_an_earlier_sentence(monkeypatch, tmp_path):
    async def said(s, form):
        s.judge.replies = {HALF: "change", "No, the town is not far from here.": "no", "Thanks.": "keep"}
        s.stt.hearing, s.stt.partial_text = True, HALF
        await asyncio.sleep(0.6)
        s.on_final("No, the town is not far from here.")  # the others talk on
        await asyncio.sleep(0.4)
        s.on_final("Thanks.")
        await asyncio.sleep(0.4)
        heard.extend(s.model.heard)
        s.stt.hearing = False
    heard = []
    form, _ = talk(monkeypatch, tmp_path, said, limit=5)
    assert form.pressed == [ASHA] and "Thanks." not in heard


@pytest.mark.parametrize("half", ["keep", "own", "ask", "after"])
def test_a_correction_later_in_a_sentence_for_moonwalk_counts(monkeypatch, tmp_path, half):
    async def said(s, form):
        s.stt.hearing, s.stt.partial_text = True, HALF
        await asyncio.sleep(0.9)
        await correction(s, form)
    form, _ = talk(monkeypatch, tmp_path, said, "change", half=half)
    assert form.pressed == [PUNE]


def test_a_finished_correction_holds_a_press_though_others_talk_on(monkeypatch, tmp_path):
    async def said(s, form):
        s.stt.hearing, act = True, form.act

        def acted(st):
            why = act(st)
            if form.clicked == "a" and st["action"] == "click":
                s.on_final("No, the town is Pune.")
            return why
        form.act = acted
    form, _ = talk(monkeypatch, tmp_path, said, "change", limit=0.4, steps=[{"action": "click", "target": "f3"}], parts=[*TEXT, ("a", "AXButton")])
    assert form.pressed == [PUNE]


@pytest.mark.parametrize("half", [OSError("gone"), None, "own"])
def test_without_a_verdict_on_the_first_words_the_limit_counts(monkeypatch, tmp_path, half):
    async def said(s, form):
        if half is None:
            s.judge.delay = 60
        s.stt.hearing, s.stt.partial_text = True, HALF
    form, at = talk(monkeypatch, tmp_path, said, limit=1, half=half)
    assert form.pressed == [ASHA] and 1 <= at["pressed"] - at["filled"] < 2
    assert len(form.session.judge.asked) == 1


@pytest.mark.parametrize("free, words", [(1, HALF), (3, "No, the")])
def test_the_first_words_are_judged_only_with_a_process_to_spare_and_enough_of_them(monkeypatch, tmp_path, free, words):
    async def said(s, form):
        s.judge.free = lambda: free
        s.stt.hearing, s.stt.partial_text = True, words
    form, _ = talk(monkeypatch, tmp_path, said, limit=0.5)
    assert form.pressed == [ASHA] and form.session.judge.asked == []


def test_after_the_verdict_on_all_the_words_the_usual_limit_counts_again(monkeypatch, tmp_path):
    async def said(s, form):
        s.stt.hearing, s.stt.partial_text = True, HALF
        await asyncio.sleep(2)
        s.on_final("No, the town is Pune.")  # the others talk on
    form, at = talk(monkeypatch, tmp_path, said, "no", limit=1.5, half="change")
    assert form.pressed == [ASHA] and 2.2 <= at["pressed"] - at["filled"] < 5


def test_typed_words_hold_a_press_without_a_microphone_too(monkeypatch, tmp_path):
    async def said(s, form):
        s.stt, s.judge.delay = None, 0.6
        s.instruct("No, the town is Pune.", source="typed")
    form, _ = talk(monkeypatch, tmp_path, said, "change")
    assert form.pressed == [PUNE]


def test_words_that_change_the_task_end_the_wait_though_others_talk_on(monkeypatch, tmp_path):
    async def said(s, form):
        s.stt.hearing = True
        await asyncio.sleep(0.2)
        assert s.model.hear("No, the town is Pune.", True)
        at_change.append(time.monotonic())
    at_change = []
    form, at = talk(monkeypatch, tmp_path, said, "change", limit=3)
    assert form.pressed == [PUNE]
    fills = [m for m in sent(form.session, "computer.plan")]
    assert len(fills) >= 2 and at["pressed"] - at_change[0] < 5.5, "one wait of 3 s for the new press, none for the old one"


def test_a_change_after_the_limit_while_words_like_stop_are_judged(monkeypatch, tmp_path):
    async def said(s, form):
        s.stt.hearing = True
        await asyncio.sleep(0.3)
        doubt = asyncio.get_running_loop().create_future()
        s.doubts.add(doubt)
        await asyncio.sleep(0.5)
        assert form.pressed == []
        assert s.model.hear("No, the town is Pune.", True)
        s.stt.hearing = False
        s.end_doubt(doubt)
    form, _ = talk(monkeypatch, tmp_path, said, "change", limit=0.4)
    assert form.pressed == [PUNE]


def test_a_detail_judged_before_the_press_was_due_is_not_left_out(monkeypatch, tmp_path):
    async def said(s, form):
        assert s.model.hear("And the town is Pune.", False)
    form, _ = talk(monkeypatch, tmp_path, said, "add")
    assert form.pressed == [PUNE]


def test_an_unnamed_field_on_a_later_page_is_not_the_filled_one(monkeypatch, tmp_path):
    elements = Form.elements
    monkeypatch.setattr(Form, "elements", lambda self: [{**e, "name": ""} if e["role"] == "AXTextField" else e for e in elements(self)])

    async def said(s, form):
        s.stt.hearing = True
        s.on_message(json.dumps({"type": "ax.snapshot", "app": "Safari", "window": "Another page", "elements": [
            {"id": "z1", "role": "AXTextField", "name": "", "enabled": True, "frame": [0, 0, 200, 20], "value": ""}, form.elements()[-1]]}))
    form, at = talk(monkeypatch, tmp_path, said, limit=5)
    assert at["pressed"] - at["filled"] < 2


def test_escape_ends_the_wait_and_nothing_is_sent(monkeypatch, tmp_path):
    async def said(s, form):
        s.stt.hearing = True
        await asyncio.sleep(0.3)
        s.on_message(json.dumps({"type": "user.takeover"}))
    form, at = talk(monkeypatch, tmp_path, said)
    assert form.pressed == [] and at["ended"] - at["filled"] < 5


@pytest.mark.parametrize("role", ["AXCheckBox", "AXPopUpButton", "AXTextField"])
def test_only_a_press_that_can_send_waits(monkeypatch, tmp_path, role):
    clicked = []

    async def said(s, form):
        s.stt.hearing = True
        act = form.act
        form.act = lambda st: clicked.append(st["target"]["name"]) or act(st)
        await asyncio.sleep(1)
        assert clicked == ["Other"], "the press waits, the step before it does not"
        s.stt.hearing = False
    form, _ = talk(monkeypatch, tmp_path, said, steps=[{"action": "click", "target": "f3"}], parts=[*TEXT, ("other", role)])
    assert clicked == ["Other", "Next"] and form.pressed == [ASHA]


def test_without_a_filled_field_nothing_waits(monkeypatch, tmp_path):
    monkeypatch.setattr(server, "SEND_S", 30)
    s = plan_session(monkeypatch, tmp_path, [{"plan": [{"action": "click", "target": "e6"}, {"action": "key", "keys": ["return"]}]}, DONE])
    s.stt = types.SimpleNamespace(hearing=True)
    t = time.monotonic()
    asyncio.run(run(s, "press it"))
    assert len(sent(s, "computer.plan")) == 2 and time.monotonic() - t < 15


def test_a_press_waits_only_while_a_filled_field_is_there(monkeypatch, tmp_path):
    """Clicks on the page after the form do not wait."""
    async def said(s, form):
        s.stt.hearing = True
        s.on_message(json.dumps({"type": "ax.snapshot", "app": "Safari", "window": "Sent", "elements": form.elements()[-1:]}))
    form, at = talk(monkeypatch, tmp_path, said, limit=5)
    assert at["pressed"] - at["filled"] < 2


@pytest.mark.parametrize("step, sends", [
    ({"action": "click", "target": "e6"}, True), ({"action": "click", "x": 5, "y": 5}, True), ({"action": "click", "target": ["e6"]}, True),
    ({"action": "key", "keys": ["cmd", "Return"]}, True), ({"action": "key", "keys": "enter"}, True), ({"action": "key", "keys": ["tab"]}, False),
    ({"action": "type", "text": "hi\n"}, True), ({"action": "type", "text": "hi"}, False), ({"action": "scroll", "dy": 3}, False), ({}, False)])
def test_which_steps_can_send(step, sends):
    assert can_send(step, {"e6": {"role": "AXButton"}}) is sends


def message(monkeypatch, tmp_path, steps, role="AXTextArea", focus=None):
    """Writes and sends "See you at six", and "No, at seven." is said once the text is there. `steps(text)`: the plan for a
    text. Returns what went out."""
    monkeypatch.setattr(judge, "ENABLED", True)
    monkeypatch.setattr(judge, "playing", lambda: [])
    form, went, heard = Form([("subject", "AXTextField"), ("message", role)]), [], []
    s = form.session = plan_session(monkeypatch, tmp_path, [{"plan": steps("See you at six")}, {"plan": steps("See you at seven")}, DONE])
    s.channel, form.focus = form, focus
    s.stt = types.SimpleNamespace(last_dbfs=-20.0, last_decode_ms=1.0, final_ptt=False, ptt=False, final_started=0.0, hearing=False, partial_text="")
    s.judge = FakeJudge({"No, at seven.": "change"}, 0.2)

    async def said():
        await asyncio.sleep(0.3)
        s.on_final("No, at seven.")
        s.stt.hearing = False

    def act(st):
        t, keys = st.get("target"), [k for k, _ in form.parts]
        if t or "x" in st:
            form.focus = next(k for k in keys if t == form.ids[k] or isinstance(t, dict) and t["name"] == k.title()) if t else keys[int(st["y"] // 30)]
        if st["action"] == "click":
            if form.focus == "next":
                went.append(form.values["message"])
        elif st["action"] == "key" and st["keys"] == ["return"] and form.focus == "message":
            went.append(form.values["message"])
        elif st["action"] == "key":
            form.focus = "message" if st["keys"] != ["cmd", "a"] else form.focus
        elif form.focus != "message":  # a search that opens the chat, ready to write
            form.focus = "message" if st["text"].endswith("\n") else form.focus
        else:
            form.values["message"] = st["text"].strip() or form.values["message"]
            if st["text"].endswith("\n"):
                went.append(form.values["message"])
            if not heard:
                heard.append(True)
                s.stt.hearing = True
                s.spawn(said())
    form.act = act
    form.look()

    async def go():
        s.model.start()
        s.model_task = task = asyncio.ensure_future(s.model.on_text("write the message"))
        await asyncio.wait_for(asyncio.wait({task}), 20)
        await s.model.close()
    asyncio.run(go())
    return went


BOX, PLACE, NAMED, PRESS = ({"action": "click", "target": "f1"}, {"action": "click", "x": 50, "y": 40},
                            {"action": "click", "target": {"role": "AXTextArea", "name": "Message"}}, {"action": "click", "target": "f2"})


FIRST, RETURN = {"action": "click", "target": "f0"}, {"action": "key", "keys": ["return"]}


def typed(text):
    return {"action": "type", "text": text}


def pasted(text):
    return {"action": "clipboard_paste", "text": text}


@pytest.mark.parametrize("steps", [
    lambda t: [{"action": "type", "fields": {"f1": t}}, PRESS], lambda t: [BOX, typed(t), PRESS], lambda t: [BOX, pasted(t), PRESS],
    lambda t: [PLACE, typed(t), PRESS], lambda t: [PLACE, pasted(t), PRESS], lambda t: [NAMED, pasted(t), PRESS],
    lambda t: [BOX, {"action": "key", "keys": ["cmd", "a"]}, pasted(t), RETURN],
    lambda t: [FIRST, typed("Dinner"), {"action": "key", "keys": ["tab"]}, typed(t), PRESS], lambda t: [FIRST, typed("Asha"), RETURN, typed(t), RETURN],
    lambda t: [FIRST, typed("Asha\n"), typed(t), RETURN], lambda t: [FIRST, typed("Asha"), RETURN, pasted(t), PRESS],
    lambda t: [FIRST, typed("Asha"), {"action": "key", "keys": ["cmd", "n"]}, typed(t), typed("\n")]],
    ids=["by id", "clicked, typed", "clicked, pasted", "place, typed", "place, pasted", "by name", "select all", "tab", "found by Return",
         "found by a line break", "found, pasted", "shortcut"])
def test_a_message_waits_for_its_correction(monkeypatch, tmp_path, steps):
    assert message(monkeypatch, tmp_path, steps) == ["See you at seven"]


@pytest.mark.parametrize("steps", [lambda t: [BOX, typed(t), typed("\n")], lambda t: [PLACE, pasted(t), typed("\n")],
                                   lambda t: [typed(t), PRESS]], ids=["Return", "pasted, Return", "focus only"])
def test_a_message_sent_by_a_line_break_waits_too(monkeypatch, tmp_path, steps):
    assert message(monkeypatch, tmp_path, steps, focus="message") == ["See you at seven"]


@pytest.mark.parametrize("click", [BOX, PLACE], ids=["by id", "by position"])
def test_a_line_break_in_the_text_itself_waits_for_words_already_being_said(monkeypatch, tmp_path, click):
    went = message(monkeypatch, tmp_path, lambda t: [click, typed(t[:-4]), typed(t + "\n")])
    assert went == ["See you at seven"]


@pytest.mark.parametrize("role", ["AXTextField", "AXSearchField", "AXComboBox"])
@pytest.mark.parametrize("steps", [lambda t: [{"action": "type", "fields": {"f1": t}}, PRESS], lambda t: [BOX, typed(t), PRESS], lambda t: [PLACE, pasted(t), PRESS],
                                   lambda t: [BOX, typed(t[:-4]), typed(t + "\n")]], ids=["by id", "clicked", "by position", "Return"])
def test_the_only_field_does_not_wait_when_it_has_one_line(monkeypatch, tmp_path, role, steps):
    assert message(monkeypatch, tmp_path, steps, role)[0] == "See you at six"


@pytest.mark.parametrize("steps", [
    lambda t: [{"action": "type", "fields": {"f0": "Dinner", "f1": t}}, PRESS], lambda t: [FIRST, typed("Dinner"), PLACE, pasted(t), PRESS],
    lambda t: [FIRST, typed("Asha"), RETURN, typed(t), RETURN], lambda t: [FIRST, typed("Asha\n"), BOX, typed(t), typed("\n")]],
    ids=["by id", "clicked", "person found, message", "all typed"])
def test_a_field_of_one_line_waits_once_another_field_is_written(monkeypatch, tmp_path, steps):
    assert message(monkeypatch, tmp_path, steps, "AXTextField") == ["See you at seven"]


@pytest.mark.parametrize("first, second, waits", [
    (["e1", "e2"], "e3", True), (["e1"], "e3", False), (["e1", "e2"], "e1", True)],
    ids=["two with one name", "one field", "same id"])
def test_a_field_with_a_new_id_counts_once_and_no_other_is_lost(monkeypatch, tmp_path, first, second, waits):
    s, held = plan_session(monkeypatch, tmp_path, [DONE]), []

    async def heard_out(_):
        held.append(True)
    s.heard_out = heard_out

    async def step(raw, *shown):
        s.ax = {i: {"role": "AXTextField", "name": "Guest"} for i in shown} | {"b": {"role": "AXButton", "name": "Send"}}
        queue = asyncio.Queue()
        queue.put_nowait(raw)
        await s.model.next_step(queue, 0, [])

    async def go():
        s.model.filled_fields, s.model.last_click, s.model.focus_moved = {}, None, False
        await step({"action": "type", "fields": dict.fromkeys(first, "Asha")}, *first)
        await step({"action": "type", "fields": {second: "Ravi"}}, second)
        await step({"action": "click", "target": "b"}, second)
    asyncio.run(go())
    assert bool(held) is waits


@pytest.mark.parametrize("again", [BOX, PLACE])
def test_a_second_search_in_the_same_field_does_not_wait(monkeypatch, tmp_path, again):
    went = message(monkeypatch, tmp_path, lambda t: [BOX, typed("Asha"), RETURN, again, typed(t), RETURN], "AXTextField")
    assert went[:2] == ["Asha", "See you at six"]


@pytest.mark.parametrize("click, field", [
    (None, "box"), ({"target": "search"}, "search"), ({"x": 20, "y": 20}, "search"), ({"x": 20, "y": 90}, "box"), ({"x": 900, "y": 900}, "box"),
    ({"target": {"name": "find"}}, "search"), ({"target": "send"}, "box"), ({"target": "gone"}, "box"), ({"x": "20", "y": None}, "box")])
def test_where_a_text_goes(click, field):
    elements = {"send": {"role": "AXButton", "name": "Send", "frame": [0, 80, 40, 20]}, "search": {"role": "AXSearchField", "name": "Find", "frame": [10, 10, 50, 20]},
                "box": {"role": "AXTextArea", "name": "", "frame": [0, 0, 300, 100], "focused": True}}
    assert written_in({"action": "type", "text": "hi"}, click, False, elements) == field
    assert written_in({"action": "type", "text": "hi"}, click, True, elements) == "box"
    elements["box"]["focused"] = False
    assert written_in({"action": "type", "text": "hi"}, click, True, elements) == (field if field == "search" or click == {"x": 20, "y": 90} else None)
