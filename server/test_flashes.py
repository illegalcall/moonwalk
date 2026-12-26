"""Texts that came and went between two of the planner's pictures."""
import json

from claude_cli import View
from flashes import Flashes
from test_claude_cli import make_session


def text(i, words, x=100, y=100, role="AXStaticText"):
    return {"id": i, "role": role, "name": words, "frame": [x, y, 80, 20]}


def came(f, i, words, start, end, **at):
    f.update([text(i, words, **at)], [], start)
    f.update([], [i], end)


def test_a_text_that_came_and_went_is_told_once_with_its_time():
    s = make_session({"type": "ax.snapshot", "app": "Chrome", "window": "Code", "elements": [text("e1", "Wait for it")]})
    s.model.turn("enter the code", "none")
    s.on_message(json.dumps({"type": "ax.diff", "added": [text("e2", "109167", y=200)], "changed": [], "removed": []}))
    s.on_message(json.dumps({"type": "ax.diff", "added": [], "changed": [], "removed": ["e2"]}))
    turn = s.model.turn("enter the code", "none")[0]["text"]
    assert 'Came and went since your last turn, so not in the screenshot: "109167" at [' in turn and "there for 0.0 s" in turn
    assert "Came and went" not in s.model.turn("enter the code", "none")[0]["text"]


def note(f, *now, at=10):
    return f.note(now, View(), at)


def test_a_text_the_planner_has_seen_or_can_see_is_not_told():
    f = Flashes()
    note(f, text("e1", "Ready"))
    came(f, "e1", "Ready", 1, 2)  # it was on the last picture
    came(f, "e2", "Saved", 1, 2)
    f.update([text("e3", "Loading")], [], 3)
    assert note(f, text("e9", "Saved"), text("e3", "Loading")) == ""


def test_a_text_that_changes_in_place_counts():
    f = Flashes()
    note(f, text("e1", "Ready"))
    f.update([text("e1", "4711")], [], 2)
    f.update([text("e1", "Ready")], [], 5)
    assert '"4711" at [100,100,80,20], there for 3.0 s, gone 5.0 s ago' in note(f, text("e1", "Ready"))


def test_a_clock_is_left_out_but_not_the_code_after_a_countdown():
    f = Flashes()
    for t in range(8):
        came(f, "e1", f"12:00:0{t}", t, t + 1)
    assert note(f) == ""
    for t, words in enumerate(("3", "2", "1")):
        came(f, f"e{t}", words, t, t + 1)  # new elements in the same place
    came(f, "e9", "4711", 3, 6)
    told = note(f)
    assert '"4711"' in told and told.count(" at [") == 1


def test_long_texts_and_a_whole_page_are_left_out():
    f = Flashes()
    came(f, "e1", "x" * 61, 1, 2)
    page = [text(f"e{i}", f"line {i}", y=40 * i) for i in range(9)]
    f.update(page, [], 1)
    f.update([], [e["id"] for e in page], 2)
    assert note(f) == ""


def test_only_a_few_are_told_those_near_the_task_first():
    f = Flashes()
    f.places.append([1000, 1000, 50, 20])
    for i in range(9):
        came(f, f"e{i}", f"note {i}", 1, 2, x=200 * i, y=1000)
    assert note(f) and [t[0] for t in f.told] == ["note 5", "note 4", "note 6", "note 3"]


def test_a_dropped_turn_tells_it_again():
    f = Flashes()
    came(f, "e1", "4711", 1, 2)
    f.ran(3)
    line = note(f)
    f.untell()
    assert '"4711"' in line and "before" in line and note(f) == line


def test_a_text_that_left_before_the_last_plan_is_told_so():
    f = Flashes()
    came(f, "e1", "109167", 1, 3)
    f.ran(4)
    f.ran(6)  # a later part of the same reply
    came(f, "e2", "482311", 5, 7)
    line = note(f)
    assert "gone 7.0 s ago, before your last plan ran" in line and line.endswith("gone 3.0 s ago")
    came(f, "e3", "777", 11, 12)
    assert "before" not in note(f, at=13)
