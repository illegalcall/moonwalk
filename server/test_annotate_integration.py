"""Screen annotations end to end: partial-transcript pills, local modes with no planner call, and planner shapes
streamed to the client one overlay.annotate per shape."""
import asyncio
import json
import sys
import time

import pytest

import annotate
import claude_cli
import server
from server import Session
from test_claude_cli import FAKE_CLI, MAIL, FakeChannel, make_session
from test_plan import PlanClient, turns

PILL_E4 = {"kind": "pill", "target": "e4", "text": "Message body"}
PILL_E5 = {"kind": "pill", "target": "e5", "text": "Send button", "color": "#facc15"}


class NoCalls:
    """A planner that records instructions instead of calling a model."""
    annotates = True

    def __init__(self, s):
        self.calls = []

    def start(self):
        pass

    async def on_text(self, text):
        self.calls.append(text)

    async def close(self):
        pass


def local_session(model_cls=NoCalls):
    s = Session(None, model_cls)
    s.channel = FakeChannel()
    s.channel.session = s
    s.on_message(json.dumps({"type": "state_snapshot", "screen": {"width": 1440, "height": 900, "scale": 2},
                             "frontmost_app": "Mail"}))
    s.on_message(json.dumps(MAIL))
    return s


def overlays(s):
    return [m for m in s.channel.sent if m["type"] in ("overlay.annotate", "overlay.clear")]


def fake_cli(monkeypatch, tmp_path, replies, plan=False):
    monkeypatch.setattr(claude_cli, "CLAUDE", [sys.executable, "-c", FAKE_CLI])
    monkeypatch.setattr(claude_cli, "SETTLE_MAX_S", 0)
    monkeypatch.setenv("FAKE_REPLIES", json.dumps([json.dumps(r) for r in replies]))
    monkeypatch.setenv("FAKE_LOG", str(tmp_path / "log.jsonl"))
    monkeypatch.setenv("MOONWALK_CLAUDE_FRAMES", "0")
    s = make_session(MAIL)
    if plan:
        s.channel = PlanClient()
        s.channel.session = s
    return s


async def handle(s, *texts):
    s.model.start()
    try:
        for text in texts:
            await asyncio.wait_for(s.handle(text), 60)
    finally:
        await s.model.close()


def test_partial_sends_overview_pills_once():
    s = local_session()
    t0 = time.perf_counter()
    s.on_partial("annotate the")
    assert time.perf_counter() - t0 < 0.05
    s.on_partial("annotate the screen")
    s.on_partial("annotate the screen please")
    sent = overlays(s)
    assert len(sent) == 1 and sent[0]["append"] is False and sent[0]["shapes"]
    assert all(sh["kind"] == "pill" for sh in sent[0]["shapes"])
    # Not an annotation request: nothing drawn.
    s2 = local_session()
    s2.on_partial("draw a cat")
    assert overlays(s2) == []


def test_clear_draw_and_targeted_need_no_planner():
    s = local_session()
    asyncio.run(handle(s, "clear annotations", "draw a star on my screen", "point to Send"))
    clear, star, target = overlays(s)
    assert clear == {"type": "overlay.clear", "all": True}
    assert star["append"] is False and any(sh["kind"] == "path" for sh in star["shapes"])
    assert any(sh.get("target") == "e5" or sh.get("frame") == [24, 60, 32, 28] for sh in target["shapes"])
    assert s.model.calls == []
    assert [m["text"] for m in s.channel.sent if m["type"] == "agent.message"] == [
        "Cleared the annotations.", "Drew a star.", "Pointed out Send."]
    assert s.active_mode == "annotate"


def test_targeted_miss_goes_to_the_planner():
    s = local_session()
    asyncio.run(handle(s, "highlight all the text and make it bold"))
    assert overlays(s) == []
    assert s.model.calls == ["highlight all the text and make it bold"]


def test_overview_without_annotating_planner_ends_locally():
    class Plain(NoCalls):
        annotates = False
    s = local_session(Plain)
    asyncio.run(handle(s, "annotate the screen"))
    assert len(overlays(s)) == 1 and s.model.calls == []
    assert s.channel.sent[-1]["text"].startswith("Labeled ")


def test_overview_pills_then_planner_shapes_stream_with_append(monkeypatch, tmp_path):
    bad = {"kind": "pill", "target": "e99", "text": "not on screen"}
    s = fake_cli(monkeypatch, tmp_path, [
        {"plan": [{"action": "annotate", "shapes": [PILL_E4, bad, PILL_E5]}], "finish": "Annotated the screen"}],
        plan=True)

    async def go():
        s.on_partial("annotate my")
        await handle(s, "annotate my screen")
    asyncio.run(go())

    quick, *streamed = overlays(s)
    assert quick["append"] is False and quick["shapes"]
    # One message per valid shape: the first replaces the quick pills, the next adds; the e99 pill is dropped.
    assert [m["append"] for m in streamed] == [False, True]
    assert [m["shapes"] for m in streamed] == [
        [{"kind": "pill", "color": "#38bdf8", "target": "e4", "frame": [20, 210, 700, 420], "text": "Message body"}],
        [{"kind": "pill", "color": "#facc15", "target": "e5", "frame": [24, 60, 32, 28], "text": "Send button"}]]
    # Annotate steps never reach the client as commands.
    assert not [m for m in s.channel.sent if m["type"] in ("computer.plan", "computer.commands")]
    assert s.channel.sent[-1] == {"type": "agent.message", "text": "Annotated the screen"}
    argv, texts = turns(tmp_path)
    assert annotate.ANNOTATE_PROMPT_GUIDE in argv[argv.index("--system-prompt") + 1]
    assert "already drawn: " + quick["shapes"][0]["text"] in texts[0]


def test_plan_annotate_and_clear_overlay(monkeypatch, tmp_path):
    s = fake_cli(monkeypatch, tmp_path, [
        {"plan": [{"action": "annotate", "shapes": [PILL_E5]}]}, {"plan": [{"action": "clear_overlay"}]},
        {"done": True, "message": "marked and cleared"}])
    asyncio.run(handle(s, "mark up the send control then wipe it"))
    assert [m["type"] for m in overlays(s)] == ["overlay.annotate", "overlay.clear"]
    assert overlays(s)[0]["append"] is False  # the instruction's first shape replaces earlier annotations
    assert not [m for m in s.channel.sent if m["type"] == "computer.commands"]
    assert s.channel.sent[-1] == {"type": "agent.message", "text": "marked and cleared"}
    _, texts = turns(tmp_path)
    assert "all steps ran and passed their checks" in texts[1] and "all steps ran and passed their checks" in texts[2]


def test_say_step_tells_the_user_and_the_task_goes_on(monkeypatch, tmp_path):
    s = fake_cli(monkeypatch, tmp_path, [
        {"plan": [{"action": "say", "text": " 3.0 bar "}]}, {"plan": [{"action": "say", "text": "5.0 bar"}]},
        {"done": True, "message": "Those were the readings."}])
    asyncio.run(handle(s, "give me the pressure now and once more"))
    told = [m for m in s.channel.sent if m["type"] == "agent.message"]
    assert [m["text"] for m in told] == ["3.0 bar", "5.0 bar", "Those were the readings."]
    after = s.channel.sent[s.channel.sent.index(told[0]) + 1]
    assert after["type"] == "agent.status" and after["phase"] == "acting"
    for bad in ({}, {"text": "  "}, {"text": 3}):
        with pytest.raises(ValueError):
            claude_cli.parse_action({"action": "say", **bad})


def test_parse_action_and_no_replay():
    assert claude_cli.parse_action({"action": "clear_overlay"}) == {"action": "clear_overlay"}
    cmd = claude_cli.parse_action({"action": "annotate", "shapes": [PILL_E5, {"kind": "blob"}]})
    assert cmd == {"action": "annotate", "shapes": [{"kind": "pill", "color": "#facc15", "target": "e5",
                                                     "text": "Send button"}]}
    for bad in ({"action": "annotate"}, {"action": "annotate", "shapes": [{"kind": "blob"}]}):
        with pytest.raises(ValueError):
            claude_cli.parse_action(bad)
    s = make_session(MAIL)
    s.model.ran = []
    s.model.remember({"action": "annotate", "shapes": [PILL_E5]}, s.ax)
    assert s.model.ran is None
    assert server.step_label({"action": "clear_overlay"}) == "Clear overlay"


def test_each_reply_replaces_the_drawings_unless_it_adds(monkeypatch, tmp_path):
    """Drawings stay on screen, so a reply's first shape replaces them, also within one instruction."""
    attach = {"kind": "pill", "target": "e6", "text": "Attach"}
    step = lambda *shapes, **more: {"plan": [{"action": "annotate", **more, "shapes": list(shapes)}]}
    s = fake_cli(monkeypatch, tmp_path, [step(PILL_E4, PILL_E5), step(PILL_E5, PILL_E4), {"done": True, "message": "ok"},
                                         {**step(attach, add=True), "finish": "marked"}], plan=True)
    asyncio.run(handle(s, "mark up the mail window", "mark Attach too"))
    appends = [m["append"] for m in overlays(s)]
    assert appends == [False, True, False, True, True]
    assert [m["shapes"][0]["text"] for m in overlays(s)] == [
        "Message body", "Send button", "Send button", "Message body", "Attach"]


@pytest.mark.parametrize("text", ["Remove that drawing.", "Delete these two drawings", "clear the drawing",
                                  "erase this drawing", "delete the ink"])
def test_canvas_drawings_are_not_annotations(text):
    """In a drawing app these words are about its own drawings, so the annotations are not cleared for them."""
    assert annotate.detect_annotate_intent(text) is None


@pytest.mark.parametrize("text", ["clear annotations", "remove the overlay", "hide the labels", "remove the pills",
                                  "clear the screen annotations", "erase the screen drawings"])
def test_overlay_words_still_clear(text):
    assert annotate.detect_annotate_intent(text) == {"mode": "clear"}


def test_clear_the_screen_needs_something_drawn():
    s = local_session()
    asyncio.run(handle(s, "clear the screen"))  # nothing is drawn: Terminal's "clear the screen", say
    assert s.model.calls == ["clear the screen"] and overlays(s) == []
    report(s, D1)
    asyncio.run(handle(s, "clear the screen"))
    assert overlays(s)[-1]["type"] == "overlay.clear" and s.model.calls == ["clear the screen"]
    report(s)
    asyncio.run(handle(s, "clear annotations"))  # said outright, it clears even with nothing known to be drawn
    assert len(overlays(s)) == 2 and s.model.calls == ["clear the screen"]


D1 = {"id": "d1", "kind": "path", "text": "Ball", "frame": [1, 2, 30, 40], "keep": True}
D2 = {"id": "d2", "kind": "ring", "text": "", "frame": [5, 6, 7, 8], "keep": False}


def report(s, *drawings):
    s.on_message(json.dumps({"type": "overlay.state", "drawings": list(drawings)}))


def test_each_turn_lists_the_drawings_on_screen():
    s = make_session(MAIL)
    turn = lambda: s.model.turn("is it still there", "none")[0]["text"]
    assert "drawings" not in turn()
    report(s, D1, D2)
    assert ('Your drawings on screen now (the screenshot leaves them out): d1 path "Ball" [1,2,27,36] kept; '
            "d2 ring [4,5,6,7].") in turn()  # 1280 px show 1440 points
    report(s)
    assert "Your drawings on screen now: none." in turn()
    report(s, "junk", {"id": 3}, D2)
    assert [d["id"] for d in s.drawings] == ["d2"]


def test_clearing_leaves_kept_drawings_until_only_they_are_left():
    s = local_session()
    report(s, D1, D2)
    asyncio.run(handle(s, "clear the annotations"))
    assert overlays(s)[-1] == {"type": "overlay.clear"} and "kept" in s.channel.sent[-1]["text"]
    report(s, D1)
    asyncio.run(handle(s, "clear the annotations"))
    assert overlays(s)[-1] == {"type": "overlay.clear", "all": True}
    report(s, D1, D2)
    asyncio.run(handle(s, "clear all annotations"))
    assert overlays(s)[-1] == {"type": "overlay.clear", "all": True}


def test_planner_keeps_and_clears_single_drawings(monkeypatch, tmp_path):
    keep = {"action": "annotate", "keep": ["d1"]}
    assert claude_cli.parse_action(keep) == keep
    assert claude_cli.parse_action({"action": "clear_overlay", "ids": ["d2"]}) == {"action": "clear_overlay", "ids": ["d2"]}
    assert claude_cli.parse_action({"action": "clear_overlay", "all": True}) == {"action": "clear_overlay", "all": True}
    for bad in ({"action": "clear_overlay", "ids": "d2"}, {"action": "clear_overlay", "ids": []}, {"action": "annotate", "keep": [1]}):
        with pytest.raises(ValueError):
            claude_cli.parse_action(bad)
    s = fake_cli(monkeypatch, tmp_path, [{"plan": [keep, {"action": "clear_overlay", "ids": ["d2"]}], "finish": "Kept it."}], plan=True)
    asyncio.run(handle(s, "keep the arrow on my screen and drop the circle"))
    assert {"type": "overlay.keep", "ids": ["d1"]} in s.channel.sent
    assert overlays(s) == [{"type": "overlay.clear", "ids": ["d2"]}]


def test_size_request_needs_no_planner_and_goes_to_the_client():
    s = local_session()
    asyncio.run(handle(s, "make your labels larger"))
    assert not s.model.calls
    assert [m for m in s.channel.sent if m["type"] == "overlay.size"] == [{"type": "overlay.size", "size": "larger"}]


def test_planner_sets_the_size_with_or_without_shapes(monkeypatch, tmp_path):
    assert claude_cli.parse_action({"action": "annotate", "size": "larger"}) == {"action": "annotate", "size": "larger"}
    assert claude_cli.parse_action({"action": "annotate", "size": "huge", "shapes": [PILL_E4]})["size"] == "huge"
    for bad in ({"action": "annotate"}, {"action": "annotate", "size": "giant"}):
        with pytest.raises(ValueError):
            claude_cli.parse_action(bad)
    s = fake_cli(monkeypatch, tmp_path, [{"plan": [{"action": "annotate", "size": "large"}], "finish": "Larger now."}], plan=True)
    asyncio.run(handle(s, "I can hardly read what you wrote"))
    assert {"type": "overlay.size", "size": "large"} in s.channel.sent
    assert s.channel.sent[-1]["text"] == "Larger now."


def test_shapes_name_the_picture_they_were_read_from(monkeypatch, tmp_path):
    s = fake_cli(monkeypatch, tmp_path, [
        {"plan": [{"action": "annotate", "shapes": [{"kind": "ring", "frame": [10, 20, 40, 40]}]}], "finish": "Marked"}], plan=True)
    monkeypatch.setenv("MOONWALK_CLAUDE_FRAMES", "1")
    s.model.frames = True
    s.sends_stills = True  # none comes, but the client marks the moment it was asked for
    asyncio.run(handle(s, "ring the first icon"))
    asked = [m["id"] for m in s.channel.sent if m["type"] == "screen.still"]
    assert asked and [m["still"] for m in overlays(s)] == [asked[0]]


BAR = {"name": "bar", "kind": "highlight", "frame": [100, 200, 20, 400], "text": "+0.3", "color": "#ffffff"}
drawn = lambda s: [(m["append"], m["shapes"][0]) for m in s.channel.sent if m["type"] == "overlay.annotate"]


def test_a_named_drawing_is_changed_by_sending_only_what_changed(monkeypatch, tmp_path):
    step = lambda *shapes: {"plan": [{"action": "annotate", "shapes": list(shapes)}], "finish": "ok"}
    s = fake_cli(monkeypatch, tmp_path, [
        step(BAR, PILL_E4), step({"name": "bar", "text": "+1.5"}, PILL_E5), step({"name": "bar", "frame": [300, 200, 20, 400]}),
        step({"name": "other", "text": "never drawn"})], plan=True)
    asyncio.run(handle(s, "show a bar", "go on", "move it", "and the other one"))
    out = drawn(s)
    assert [append for append, _ in out] == [True, False, True, False, True]  # a named one replaces only itself
    assert [shape.get("name") for _, shape in out] == ["bar", None, "bar", None, "bar"]
    full = annotate.validate_shape(BAR)
    assert out[0][1] == full and full["keep"] is True
    assert out[2][1] == {**full, "text": "+1.5", "changed": ["text"]}
    assert out[4][1] == {**full, "text": "+1.5", "frame": [300, 200, 20, 400], "changed": ["frame"]}


def test_a_changed_drawing_keeps_its_place_when_its_element_is_gone():
    named, elements = {}, {"e1": {"role": "AXButton", "name": "Go", "frame": [5, 6, 70, 80]}}
    feed = lambda shape, ax: annotate.AnnotationStreamParser(ax, named=named).feed(json.dumps({"annotate": [shape]}))
    assert feed({"name": "go", "kind": "callout", "target": "e1", "from": [1, 2], "text": "Press"}, elements)[0]["target"] == "e1"
    [shape] = feed({"name": "go", "text": "Wait"}, {})
    assert shape["frame"] == [5, 6, 70, 80] and "target" not in shape and shape["from"] == [1, 2]
    [shape] = feed({"name": "go", "frame": [50, 60, 7, 8]}, {})
    assert shape["frame"] == [50, 60, 7, 8] and "from" not in shape and shape["text"] == "Wait"


def test_a_name_outlives_the_connection():
    """The client's drawings stay over a reconnect, which makes a new Session."""
    a, b = make_session(MAIL), make_session(MAIL)
    assert a.named is b.named


def test_drawing_after_a_click_does_not_end_the_wait_for_its_effect(monkeypatch, tmp_path):
    s = fake_cli(monkeypatch, tmp_path, [
        {"plan": [{"action": "click", "target": "e6"}, {"action": "annotate", "shapes": [PILL_E4]}], "finish": "Done."},
        {"done": True, "message": "Done."}], plan=True)
    waited = []
    async def observe(*observation):
        waited.append(True)
        return True
    monkeypatch.setattr(s.model, "observe_after", observe)
    asyncio.run(handle(s, "press it and mark the message"))
    assert len(s.model.calls) == 2  # nothing checked the click, so the drawing after it does not end the task
    assert waited == [True]  # before the next picture
