"""A done reply about things in different places gives "points", each with its element id or frame."""
import asyncio
import json

import pytest

import claude_cli
import server
from claude_cli import ReplyScanner, parse_plan
from test_claude_cli import MAIL
from test_plan import plan_session, sent

ELEMENTS = {e["id"]: e for e in MAIL["elements"]}
POINTS = {"done": True, "outcome": "observed", "points": [
    {"target": "e1", "text": "Leah: boat trip, any Sunday"},
    {"target": [900, 300, 400, 60], "text": "Kate: two new lamps for the hall"}]}


def test_points_are_joined_for_the_message_and_kept_with_their_anchor():
    done = parse_plan(json.dumps(POINTS), ELEMENTS, 6)
    assert done["message"] == "- Leah: boat trip, any Sunday\n- Kate: two new lamps for the hall"
    assert done["points"] == [{"text": "Leah: boat trip, any Sunday", "target": "e1"},
                              {"text": "Kate: two new lamps for the hall", "frame": [900, 300, 400, 60]}]
    # An id that is not on screen leaves the point without an anchor; the client shows it under the mark.
    gone = parse_plan(json.dumps({"done": True, "points": [{"target": "e99", "text": "x"}, {"text": "y"}]}), ELEMENTS, 6)
    assert gone["points"] == [{"text": "x"}, {"text": "y"}] and gone["message"] == "- x\n- y"
    # A plain message stays as it was.
    assert parse_plan('{"done":true,"message":"It is 18:42."}', ELEMENTS, 6) == {"done": True, "message": "It is 18:42."}



def test_a_usable_reply_is_accepted_instead_of_asking_claude_again():
    both = parse_plan(json.dumps({"done": True, "message": "long text", "points": [{"target": "e1", "text": "a"}]}), ELEMENTS, 6)
    assert both == {"done": True, "message": "- a", "points": [{"text": "a", "target": "e1"}]}
    many = parse_plan(json.dumps({"done": True, "points": [{"target": "e1", "text": str(i)} for i in range(8)]}), ELEMENTS, 6)
    assert len(many["points"]) == 6 and many["message"] == "\n".join(f"- {i}" for i in range(8))
    odd = parse_plan(json.dumps({"done": True, "points": [{"target": [1, 2, 0, 5], "text": "a"}, {"target": 7, "text": "b"},
                                                          {"target": "e1"}, "x"]}), ELEMENTS, 6)
    assert odd["points"] == [{"text": "a"}, {"text": "b"}] and odd["message"] == "- a\n- b"
    # Points without text fall back to the message.
    assert parse_plan(json.dumps({"done": True, "message": "m", "points": [{"target": "e1"}]}), ELEMENTS, 6) == \
        {"done": True, "message": "m"}
    for bad in ({"done": True, "points": []}, {"done": True, "points": [{"target": "e1"}]}, {"done": True, "points": "x"}):
        with pytest.raises(ValueError):
            parse_plan(json.dumps(bad), ELEMENTS, 6)


def test_partials_show_at_most_six_bubbles_and_every_point_in_the_text():
    scan, last = ReplyScanner(), None
    for ch in json.dumps({"done": True, "points": [{"target": "e1", "text": str(i)} for i in range(8)]}):
        last = next((obj for kind, obj in scan.feed(ch) if kind == "text" and obj[0] == "points"), last)
    assert len(last[3]) == 6 and last[2] == "\n".join(f"- {i}" for i in range(8))


def test_points_stream_once_their_target_and_text_are_known():
    reply = json.dumps(POINTS)
    scan, seen = ReplyScanner(), []
    for ch in reply:
        seen += [obj for kind, obj in scan.feed(ch) if kind == "text"]
    points = [obj for obj in seen if obj[0] == "points"]
    assert points, "no partial points"
    first = next(obj for obj in points if obj[3])
    assert first[3][0]["target"] == "e1" and first[2] == "- " + first[3][0]["text"]
    assert any(len(obj[3]) == 2 and obj[3][1].get("frame") == [900, 300, 400, 60] for obj in points)
    last = points[-1]
    assert last[1].get("done") is True and last[2].endswith("Kate: two new lamps for the hall")
    # The text of a point fills in as it is written.
    assert any(obj[3] and obj[3][0]["text"] == "Leah" for obj in points)


def test_a_done_reply_with_points_sends_them_with_the_joined_text(monkeypatch, tmp_path):
    monkeypatch.setattr(server, "DIRECTED", False)
    s = plan_session(monkeypatch, tmp_path, [POINTS])

    async def go():
        s.model.start()
        try:
            s.instruct("what are these emails about")
            await asyncio.wait_for(s.model_task, 30)
        finally:
            await s.model.close()
    asyncio.run(go())
    final = sent(s, "agent.message")[-1]
    assert final["text"] == "- Leah: boat trip, any Sunday\n- Kate: two new lamps for the hall"
    assert final["points"][0] == {"text": "Leah: boat trip, any Sunday", "target": "e1"}


def test_the_prompt_asks_for_points_only_for_different_places():
    p = claude_cli.PLAN_PROMPT
    assert '"points":[{"target":"e12","text":' in p and "different places" in p
