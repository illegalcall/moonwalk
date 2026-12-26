"""What is typed into a password field is nowhere in the step list, the log, the database or a message to the planner."""
import asyncio
import io
import json
import sys

import pytest

import server
import telemetry
from test_fields import DONE, Form
from test_plan import plan_session, run, sent, turns

SECRET = 'hun"ter ☃ 22'
CLICK, TYPE = {"action": "click"}, {"action": "type"}


class Login(Form):
    def elements(self):
        return [{**e, **({"password": True, "value": "•" * len(e["value"])} if e["name"] == "Password" else {})} for e in super().elements()]

    def act(self, st):
        if st["action"] == "key":  # a tab moves on to the next field
            keys = [k for k, _ in self.parts]
            self.focus = self.clicked = keys[keys.index(self.focus) + 1]
            return None
        if st["action"] == "type" and "target" not in st:
            st = {**st, "target": self.ids[self.focus]}
            if "\t" in st["text"]:
                (self.values["name"], self.values["password"]) = st["text"].split("\t")
                return None
        return super().act(st)


WAYS = {
    "fields": [{**TYPE, "fields": {"f0": "Asha", "f1": SECRET}}],
    "by id": [{**CLICK, "target": "f1"}, {**TYPE, "text": SECRET}],
    "by name": [{**CLICK, "target": {"name": "Password"}}, {**TYPE, "text": SECRET}],
    "key": [{**CLICK, "target": "f0"}, {**TYPE, "text": "Asha"}, {"action": "key", "keys": ["tab"]}, {**TYPE, "text": SECRET}],
    "tab": [{**CLICK, "target": "f0"}, {**TYPE, "text": f"Asha\t{SECRET}"}],
}


def holds(text):
    return "ter ☃" in text or "ter \\u2603" in text


def written(monkeypatch, tmp_path, parts, plan):
    """Everything that is written down while the plan runs, by place."""
    monkeypatch.setattr(telemetry, "HIDDEN", [])
    monkeypatch.setattr(server, "LOG_STATUS", True)
    monkeypatch.setattr(sys, "stdout", io.StringIO())
    server.hide_passwords(sys.stdout)
    form = Login(parts)
    s = form.session = plan_session(monkeypatch, tmp_path, [{"plan": plan}, DONE])
    s.channel = form
    form.look()
    asyncio.run(run(s, "log in"))
    places = {"list": json.dumps(sent(s, "agent.status"), ensure_ascii=False), "log": sys.stdout.getvalue(),
              "database": "\n".join(s.telemetry.db.iterdump()), "planner": "\n".join(turns(tmp_path)[1])}
    return form, places


@pytest.mark.parametrize("way", WAYS)
def test_a_password_is_written_nowhere(monkeypatch, tmp_path, way):
    form, places = written(monkeypatch, tmp_path, [("name", "AXTextField"), ("password", "AXTextField")], WAYS[way])
    assert form.values["password"] == SECRET, "it is typed all the same"
    assert [k for k, text in places.items() if holds(text)] == []
    assert "reply 1:" in places["log"] and "Type" in places["list"] and "INSERT INTO" in places["database"]
    marks = [st.get("hidden") for m in sent(form.session, "computer.plan") for st in m["steps"] if SECRET in st.get("text", "")]
    assert marks and all(marks), "the client hides it in its log"


def test_the_log_hides_a_text_for_a_field_that_is_not_there_yet(monkeypatch, tmp_path):
    plan = [{**CLICK, "target": {"name": "Password"}}, {**TYPE, "text": SECRET}]
    _, places = written(monkeypatch, tmp_path, [("name", "AXTextField")], plan)
    assert "[text]" in places["log"] and "[text]" in places["database"]
    assert [k for k, text in places.items() if holds(text)] == []


@pytest.mark.parametrize("known", [True, False])
def test_the_page_puts_the_focus_into_the_password_field(monkeypatch, known):
    s = server.Session.__new__(server.Session)
    s.typing_into, step = "f1", {**TYPE, "text": SECRET}
    monkeypatch.setattr(telemetry, "HIDDEN", [])
    s.ax = {"f0": {"role": "AXTextField", "password": True, **({"focused": True} if known else {})}, "f1": {"role": "AXButton"}}
    s.hide_typed([step])
    assert step["hidden"] == ("password" if known else "text") and not holds(telemetry.hide(SECRET))
    assert server.summary(step) == ("type the password" if known else "type text")


def test_the_log_hides_a_text_after_return_led_to_another_field(monkeypatch, tmp_path):
    model = plan_session(monkeypatch, tmp_path, []).model
    model.s.ax = {"f0": {"role": "AXTextField", "name": "Name"}}
    shown = model.shown(json.dumps({"plan": [{**CLICK, "target": "f0"}, {**TYPE, "text": "Asha"}, {"action": "key", "keys": ["return"]},
                                             {**TYPE, "text": SECRET}]}))
    assert "Asha" in shown and "[text]" in shown and not holds(shown)


@pytest.mark.parametrize("reply", ['{"plan":[{"action":"type","text":%s', '{"plan":[{"action":"type","target":"f1","txt":%s}]}', "I type %s"])
def test_a_reply_that_cannot_be_read_is_not_written(monkeypatch, tmp_path, reply):
    model = plan_session(monkeypatch, tmp_path, []).model
    reply %= json.dumps(SECRET)
    assert model.shown(reply) == reply
    model.s.ax = {"f1": {"role": "AXTextField", "password": True}}
    assert model.shown(reply) == f"[invalid reply, {len(reply)} characters]"


def test_only_what_can_be_a_password_is_hidden_from_then_on(monkeypatch, tmp_path):
    plan = [{**CLICK, "target": "f0"}, {**TYPE, "text": f"and\t{SECRET}"}]
    written(monkeypatch, tmp_path, [("name", "AXTextField"), ("password", "AXTextField")], plan)
    assert telemetry.redact(f"bread and {SECRET}") == "bread and [password]"


def test_other_texts_are_shown(monkeypatch, tmp_path):
    plan = [{**CLICK, "target": "f0"}, {**TYPE, "text": "Asha"}]
    for parts in ([("name", "AXTextField"), ("password", "AXTextField")], [("name", "AXTextField")]):
        (folder := tmp_path / str(len(parts))).mkdir()
        _, places = written(monkeypatch, folder, parts, plan)
        assert all("Asha" in places[k] for k in ("list", "log", "database"))


def test_a_typed_password_is_hidden_from_then_on(monkeypatch):
    monkeypatch.setattr(telemetry, "HIDDEN", [])
    out = io.StringIO()
    server.hide_passwords(out)
    telemetry.hide_text(SECRET)
    for text in (SECRET, repr(SECRET), json.dumps(SECRET), json.dumps(SECRET, ensure_ascii=False)):
        print("it said", text, file=out)
        assert "[password]" in telemetry.redact(text) and not holds(telemetry.redact(text))
    assert out.getvalue().count("[password]") == 4 and not holds(out.getvalue())
