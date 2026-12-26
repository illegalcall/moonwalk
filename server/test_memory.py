import os
import sqlite3
import stat
from pathlib import Path

import pytest

import memory
from memory import Memory, command


@pytest.fixture
def mem(tmp_path):
    return Memory(str(tmp_path / "d" / "memory.db"))


def test_notes_survive_and_are_private(mem, tmp_path):
    assert mem.note("I sign  emails as Dee")["text"] == "I sign emails as Dee"
    mem.note("i sign emails as dee")  # the same note again
    path = str(tmp_path / "d" / "memory.db")
    again = Memory(path)
    assert [n["text"] for n in again.notes()] == ["I sign emails as Dee"]
    assert stat.S_IMODE(os.stat(path).st_mode) == 0o600


@pytest.mark.parametrize("secret", ["my password is hunter22", "the api key for work: abcdef", "sk-ant-REDACTED",
                                    "ghp_abcdefghijklmnop1234", "card 4111 1111 1111 1111", "la contraseña es perro123", "   "])
def test_secrets_are_not_kept(mem, secret):
    assert mem.note(secret) is None and mem.notes() == []
    task = mem.begin(f"log in with {secret}")
    mem.end(task, "done", secret)
    assert secret.strip() not in (mem.last_task()["instruction"] + mem.last_task()["result"]) or not secret.strip()


def test_lines_for_the_planner(mem, monkeypatch):
    mem.note("Meetings go in the Work calendar", "asked", "Put meetings in Work, please", at=1796256000)
    mem.note("You live in Pune", "request", "I live in Pune, find a dentist", at=1797033600)
    mem.note("You have a cat", "summary", at=0)
    mem.note("Your desk is 4B")
    lines = [line.split(": ", 1)[1] for line in mem.lines("hello")]
    assert lines[1:] == [
        '"You live in Pune" (they said "I live in Pune, find a dentist" on 12 December 2026)',
        '"Meetings go in the Work calendar" (they said "Put meetings in Work, please" on 03 December 2026)',
        '"You have a cat" (from a summary of earlier requests)']
    assert lines[0].startswith('"Your desk is 4B" (origin not known, kept on ')
    monkeypatch.setattr(memory, "MAX_NOTES", 1)
    assert "Work calendar" in mem.lines("Add a meeting with Sam")[0], "the note about the request comes first"


def test_a_file_of_an_older_version_keeps_its_notes_and_can_go_back(tmp_path):
    path = str(tmp_path / "old.db")
    old = sqlite3.connect(path, isolation_level=None)
    old.execute("CREATE TABLE notes (id INTEGER PRIMARY KEY, text TEXT NOT NULL UNIQUE COLLATE NOCASE, at REAL NOT NULL)")
    insert = "INSERT INTO notes (text, at) VALUES (?, ?) ON CONFLICT(text) DO UPDATE SET at = excluded.at"
    old.execute(insert, ("Your desk is 4B", 1796256000))
    first, second = Memory(path), Memory(path)
    want = {"id": 1, "text": "Your desk is 4B", "at": 1796256000, "origin": None, "quote": None, "subject": None}
    assert first.notes() == second.notes() == [want]
    old.execute(insert, ("You live in Pune", 1796256001))  # what the older version runs
    assert old.execute("SELECT id, text, at FROM notes ORDER BY id").fetchall() == [(1, "Your desk is 4B", 1796256000), (2, "You live in Pune", 1796256001)]
    assert len(first.notes()) == 2 and first.readable()


def test_change_a_note(mem):
    a, b = mem.note("You own Harbour Bikes"), mem.note("You live in Pune")
    mem.sort(a["id"], " Work ")
    assert mem.note("Tom owns Harbour Bikes", "typed", id=a["id"]) == {"id": a["id"], "text": "Tom owns Harbour Bikes"}
    assert [(n["text"], n["origin"], n["subject"]) for n in mem.notes()] == [("Tom owns Harbour Bikes", "typed", "Work"), ("You live in Pune", None, None)]
    assert mem.note("my password is hunter22", id=b["id"]) is None and mem.note("You like tea", id=99) is None
    mem.note("tom owns harbour bikes", id=b["id"])
    assert [n["id"] for n in mem.notes()] == [b["id"]], "two notes that say the same become one"


def test_clearing_the_history_removes_what_was_taken_from_it(mem):
    for origin in ("asked", "typed", None, "request", "summary"):
        mem.note(f"This is a note from {origin}", origin)
    mem.forget_tasks()
    assert {n["origin"] for n in mem.notes()} == {"asked", "typed", None}


def test_an_unreadable_file_is_said(tmp_path):
    (tmp_path / "f").write_text("")
    assert not Memory(str(tmp_path / "f" / "memory.db")).readable()


def test_forget(mem, tmp_path):
    for t in ("Meetings go in the Work calendar", "My zebracode folder is Dev", "Work starts at nine"):
        mem.note(t)
    assert mem.forget("the") == [], "only filler words match nothing"
    assert mem.forget("work calendar") == ["Meetings go in the Work calendar"]
    assert mem.forget(id=mem.notes()[-1]["id"]) == ["My zebracode folder is Dev"]
    assert b"zebracode" not in (tmp_path / "d" / "memory.db").read_bytes()
    mem.forget()
    assert mem.notes() == []


def test_tasks(mem, tmp_path):
    a = mem.begin("open Notes")
    mem.end(a, "done", "Opened Notes")
    mem.begin("write the report")
    last = Memory(str(tmp_path / "d" / "memory.db")).last_task()  # the server stopped during it
    assert (last["instruction"], last["state"]) == ("write the report", "interrupted")
    mem.forget_tasks()
    assert mem.last_task() is None


def test_tasks_keep_the_newest_by_count(mem, monkeypatch):
    monkeypatch.setattr(memory, "KEEP_TASKS", 3)
    ids = [mem.begin(f"task {i}") for i in range(3)]
    mem.db.execute("DELETE FROM tasks WHERE id IN (?, ?)", ids[1:])  # gaps, as removed rows leave
    mem.begin("task 3")
    mem.begin("task 4")
    assert [t["instruction"] for t in mem.tasks()] == ["task 4", "task 3", "task 0"]  # three rows: none dropped
    mem.begin("task 5")
    assert [t["instruction"] for t in mem.tasks()] == ["task 5", "task 4", "task 3"]


@pytest.mark.parametrize("text, want", [
    ("Remember that I sign emails as Dee.", ("note", "I sign emails as Dee")),
    ("please remember my desk is 4B", ("note", "my desk is 4B")),
    ("remember to call Sam", None), ("make a note that the boiler man comes on Friday", ("note", "the boiler man comes on Friday")),
    ("remember I like my tea black", ("note", "I like my tea black")),
    ("note down what I need to buy for this, skip what everyone has at home", None), ("remember the thing about the invoice? open it", None),
    ("remember that hotel, find the mail", None), ("make a note with the shopping list from this recipe", None),
    ("remember my address and put it in the form", None),
    ("What do you know about me?", ("list", None)),
    ("what do you know about cats", None),
    ("Forget what I said about my desk", ("forget", "my desk")),
    ("forget the meetings note", ("forget", "the meetings")), ("forget it", None), ("Forget everything.", ("forget", None)), ("delete all my notes", ("forget", None)),
    ("delete the note in Notes", None), ("What do you remember?", ("list", None)),
    ("reopen the last task", ("reopen", None)), ("Continue where you left off", ("reopen", None)), ("continúa la última tarea", ("reopen", None)),
    ("clear my history", ("forget_tasks", None)), ("open the last tab", None), ("clear my browsing history", None),
])
def test_commands(text, want):
    assert command(text) == want


def test_default_memory_uses_current_path(monkeypatch, tmp_path):
    path = tmp_path / "default.db"
    monkeypatch.setattr(memory, "PATH", str(path))
    mem = Memory()
    try:
        assert mem.db.execute("PRAGMA database_list").fetchone()[2] == str(path)
    finally:
        mem.db.close()
    support = (Path.home() / "Library" / "Application Support").resolve()
    for name in ("MOONWALK_MEMORY", "MOONWALK_TELEMETRY"):
        assert not Path(os.environ[name]).resolve().is_relative_to(support)
