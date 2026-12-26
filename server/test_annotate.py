"""Tests and latency checks for server/annotate.py (built-in streaming screen annotations)."""
import time

import pytest

import annotate
from annotate import (
    ANNOTATE_PROMPT_GUIDE,
    DEFAULT_COLOR,
    LABEL_COLOR,
    MAX_POINTS,
    MAX_SHAPES,
    SPARKLE_COLOR,
    AnnotationStreamParser,
    detect_annotate_intent,
    make_clear_message,
    make_overlay_message,
    quick_ax_annotations,
    quick_ink_shapes,
    quick_target_annotation,
    validate_shape,
    validate_shapes,
)


def workspace_ax():
    """Realistic desktop AX tree (sidebar, toolbar, main thread, changed file, composer, panel)."""
    els = [
        # Generic window controls (should be ignored for overview pills).
        {"id": "e1", "role": "AXButton", "name": "Close", "enabled": True, "frame": [14, 10, 14, 14]},
        {"id": "e2", "role": "AXButton", "name": "Minimize", "enabled": True, "frame": [34, 10, 14, 14]},
        {"id": "e3", "role": "AXButton", "name": "Zoom", "enabled": True, "frame": [54, 10, 14, 14]},
        # Left sidebar: navigation, projects, sessions.
        {"id": "e4", "role": "AXOutline", "name": "Sidebar", "enabled": True, "frame": [0, 48, 250, 820]},
        {"id": "e5", "role": "AXHeading", "name": "Projects", "enabled": True, "frame": [16, 62, 180, 24]},
        {"id": "e6", "role": "AXButton", "name": "New Session", "enabled": True, "frame": [16, 100, 210, 32]},
        {"id": "e7", "role": "AXStaticText", "name": "session-7", "enabled": True, "frame": [20, 148, 180, 20]},
        {"id": "e8", "role": "AXStaticText", "name": "9:41 AM", "enabled": True, "frame": [200, 148, 44, 16]},
        {"id": "e9", "role": "AXButton", "name": "Settings", "enabled": True, "frame": [16, 820, 110, 30]},
        # Top toolbar & right status/account popover.
        {"id": "e10", "role": "AXSearchField", "name": "Search", "enabled": True, "frame": [300, 16, 260, 28]},
        {"id": "e11", "role": "AXButton", "name": "Agent updates", "enabled": True, "frame": [920, 16, 130, 28]},
        {"id": "e12", "role": "AXButton", "name": "Account panel", "enabled": True, "frame": [1260, 16, 140, 28]},
        # Center main thread: response heading, long prose, changed file link.
        {"id": "e13", "role": "AXHeading", "name": "Agent response", "enabled": True, "frame": [310, 96, 220, 28]},
        {
            "id": "e14",
            "role": "AXStaticText",
            "name": "I inspected the overlay renderer and verified that all 94 Swift tests pass after applying the streaming patch across the client package.",
            "enabled": True,
            "frame": [310, 134, 720, 68],
        },
        {"id": "e15", "role": "AXLink", "name": "Changed file", "enabled": True, "frame": [310, 260, 160, 24]},
        {"id": "e16", "role": "AXStaticText", "name": "Send a message below", "enabled": True, "frame": [310, 740, 180, 18]},
        # Bottom message composer + Send button.
        {"id": "e17", "role": "AXTextArea", "name": "", "enabled": True, "frame": [300, 776, 760, 86]},
        {"id": "e18", "role": "AXButton", "name": "Send", "enabled": True, "frame": [1080, 804, 84, 34]},
        # Right inspector panel.
        {"id": "e19", "role": "AXHeading", "name": "Changed files", "enabled": True, "frame": [1140, 200, 200, 26]},
        {"id": "e20", "role": "AXButton", "name": "Open diff", "enabled": True, "frame": [1140, 440, 120, 32]},
    ]
    return {e["id"]: e for e in els}


@pytest.mark.parametrize("phrase", [
    "clear annotations",
    "clear the annotations",
    "clear all annotations",
    "clear screen",
    "clear the screen",
    "clear overlay",
    "hide annotations",
    "erase annotations",
    "dismiss overlay",
    "stop annotating",
    "Hey Moonwalk, please clear screen annotations.",
])
def test_detect_clear_final(phrase):
    assert detect_annotate_intent(phrase, partial=False) == {"mode": "clear"}


@pytest.mark.parametrize("phrase", [
    "clear annot",
    "hide annotations",
    "erase annot",
    "clear overlay",
    "stop annot",
])
def test_detect_clear_partial(phrase):
    assert detect_annotate_intent(phrase, partial=True) == {"mode": "clear"}


@pytest.mark.parametrize("phrase", [
    "clear",
    "clear the calculator",
    "clear search",
    "clear the text field",
    "hide Chrome",
])
def test_detect_clear_no_false_positives(phrase):
    assert detect_annotate_intent(phrase, partial=False) is None
    assert detect_annotate_intent(phrase, partial=True) is None


@pytest.mark.parametrize("phrase", [
    "annotate the screen",
    "annotate my screen",
    "annotate this screen",
    "label the screen",
    "label everything on screen",
    "label everything on my screen",
    "show me what's on screen",
    "show me what is on the screen",
    "Hey, can you annotate this window please?",
])
def test_detect_screen_overview_final(phrase):
    assert detect_annotate_intent(phrase, partial=False) == {"mode": "screen_overview"}


@pytest.mark.parametrize("phrase", [
    "annotate the",
    "annotate my",
    "annotate this",
    "annotate screen",
    "annotate the scr",
    "label the",
    "label everything",
    "show me what's on",
])
def test_detect_screen_overview_partial_before_sentence_ends(phrase):
    assert detect_annotate_intent(phrase, partial=True) == {"mode": "screen_overview"}


def test_partial_overview_transitions_to_targeted_once_target_spoken():
    assert detect_annotate_intent("annotate the", partial=True) == {"mode": "screen_overview"}
    assert detect_annotate_intent("annotate the s", partial=True) is None
    res = detect_annotate_intent("annotate the Send button", partial=True)
    assert res is not None and res["mode"] == "targeted" and res["query"] == "Send button"


@pytest.mark.parametrize("phrase,shape,label", [
    ("draw a star on my screen", "star", None),
    ("draw a glowing cyan star on my screen", "star", None),
    ("draw a star on my screen saying moonwalk's built-in screen annotations", "star", "moonwalk's built-in screen annotations"),
    ("draw a circle on the screen", "circle", None),
    ("put a checkmark on my screen", "check", None),
    ("draw a box on the overlay", "box", None),
    ("draw an arrow on this screen", "arrow", None),
    ("on my screen draw a star labeled Look here", "star", "Look here"),
])
def test_detect_draw_shape_requires_screen_cue(phrase, shape, label):
    res = detect_annotate_intent(phrase, partial=False)
    assert res is not None
    assert res["mode"] == "draw_shape"
    assert res["shape"] == shape
    assert res["text"] == phrase
    assert res.get("label") == label


@pytest.mark.parametrize("phrase", [
    "draw a cat",
    "color this cat",
    "color the cat blue",
    "draw a star",
    "draw a circle",
    "draw a box in Excalidraw",
    "sketch a house in Notes",
    "paint a tree",
    "circle in red",
    "click the Send button",
    "open System Settings",
    "type hello world",
    "scroll down",
])
def test_canvas_and_normal_commands_never_false_trigger(phrase):
    assert detect_annotate_intent(phrase, partial=False) is None
    assert detect_annotate_intent(phrase, partial=True) is None


@pytest.mark.parametrize("phrase,query,style", [
    ("highlight Search", "Search", "highlight"),
    ("highlight the Search field", "Search field", "highlight"),
    ("circle the Send button", "Send button", "ring"),
    ("put a circle around Settings", "Settings", "ring"),
    ("point to Settings", "Settings", "pill"),
    ("point out the Account panel", "Account panel", "pill"),
    ("show me where Appearance is", "Appearance", "pill"),
    ("annotate the Message composer", "Message composer", "pill"),
])
def test_detect_targeted_annotations(phrase, query, style):
    res = detect_annotate_intent(phrase, partial=False)
    assert res is not None
    assert res["mode"] == "targeted"
    assert res["query"] == query
    assert res["style"] == style
    assert res["text"] == phrase


def test_targeted_partial_waits_for_target_word():
    assert detect_annotate_intent("highlight", partial=True) is None
    assert detect_annotate_intent("point to", partial=True) is None
    assert detect_annotate_intent("point to the", partial=True) is None
    res = detect_annotate_intent("point to Settings", partial=True)
    assert res is not None and res["mode"] == "targeted" and res["query"] == "Settings"


def test_quick_ax_annotations_quality_spread_and_latency():
    ax = workspace_ax()
    screen = {"width": 1440, "height": 900, "scale": 2}
    pills = quick_ax_annotations(ax, screen=screen, window_title="session-7", frontmost_app="Workspace", max_items=8)

    assert 5 <= len(pills) <= 8
    labels = [p["text"] for p in pills]
    # Every pill must be valid under the strict wire contract.
    for p in pills:
        assert p["kind"] == "pill"
        assert p["color"] == DEFAULT_COLOR
        assert validate_shape(p, ax) is not None
        assert "from" in p and len(p["from"]) == 2
        assert len(p["text"]) <= 30

    # Unique labels, no generic traffic lights, no timestamps.
    assert len({l.lower() for l in labels}) == len(labels)
    for bad in ("Close", "Minimize", "Zoom", "9:41 AM"):
        assert bad not in labels

    # Expected high-signal landmarks: sidebar/projects, search, composer, right/top actions.
    joined = " | ".join(labels).lower()
    assert any(k in joined for k in ("sidebar", "projects", "new session"))
    assert "search" in joined
    assert "message composer" in joined

    # Spatially distributed across screen (at least 3 distinct quadrants).
    quads = {(p["from"][0] > 720, p["from"][1] > 450) for p in pills}
    assert len(quads) >= 3

    # Under 5 ms on a 250-element tree. The best try counts: other programs can only make one slower.
    stress = dict(ax)
    for idx in range(25, 255):
        col, row = idx % 10, (idx // 10) % 23
        stress[f"e{idx}"] = {
            "id": f"e{idx}",
            "role": ("AXButton", "AXStaticText", "AXLink", "AXTextField")[idx % 4],
            "name": f"Control item {idx}",
            "enabled": True,
            "frame": [40 + col * 130, 50 + row * 34, 110, 24],
        }
    times_ms = []
    for _ in range(40):
        t0 = time.perf_counter()
        res = quick_ax_annotations(stress, screen=screen, max_items=8)
        times_ms.append((time.perf_counter() - t0) * 1000.0)
        assert len(res) == 8
    assert min(times_ms) < 5.0


def test_quick_ax_annotations_accepts_list_and_handles_empty():
    assert quick_ax_annotations({}) == []
    assert quick_ax_annotations([]) == []
    ax_list = list(workspace_ax().values())
    pills = quick_ax_annotations(ax_list, max_items=6)
    assert len(pills) == 6
    assert all(p["kind"] == "pill" for p in pills)


def test_a_one_letter_word_in_a_name_matches_no_longer_word():
    ax = {"e1": {"id": "e1", "role": "AXCheckBox", "name": "Breakfast, 250 a person", "frame": [10, 10, 200, 20]}}
    assert quick_target_annotation("my alarm", ax) == []


def test_quick_target_annotation_matching_and_latency():
    ax = workspace_ax()

    # Exact match with full command phrase.
    s = quick_target_annotation("point to Settings", ax)
    assert [x["kind"] for x in s] == ["highlight", "pill"]
    assert all(x["target"] == "e9" for x in s)
    assert s[1]["text"] == "Settings"

    # Role-hinted match: "Send button" picks AXButton "Send" (e18), not AXStaticText "Send a message below" (e16).
    s = quick_target_annotation("circle the Send button", ax)
    assert [x["kind"] for x in s] == ["ring", "pill"]
    assert all(x["target"] == "e18" for x in s)
    assert all(validate_shape(x, ax) is not None for x in s)

    # Fuzzy single-edit tolerance for STT slips ("Setting" -> "Settings", "Serch" -> "Search").
    s = quick_target_annotation("highlight Setting", ax)
    assert s and s[0]["target"] == "e9"
    s = quick_target_annotation("highlight Serch", ax)
    assert s and s[0]["target"] == "e10"

    # Non-existent target returns empty list so planner can take over.
    assert quick_target_annotation("highlight Quantum Flux Capacitor", ax) == []
    assert quick_target_annotation("", ax) == []

    # Under 2 ms, the best try.
    times_ms = []
    for _ in range(100):
        t0 = time.perf_counter()
        res = quick_target_annotation("circle the Send button", ax)
        times_ms.append((time.perf_counter() - t0) * 1000.0)
        assert len(res) == 2
    assert min(times_ms) < 2.0


def test_quick_ink_shapes_star_and_all_kinds():
    screen = {"width": 1440, "height": 900}
    times_ms = []
    for _ in range(20):
        t0 = time.perf_counter()
        star = quick_ink_shapes("star", screen=screen, label="moonwalk's built-in screen annotations")
        times_ms.append((time.perf_counter() - t0) * 1000.0)
    assert min(times_ms) < 5.0

    # 1 cyan closed smooth star + 3 yellow '+' sparkles (6 strokes) + 1 white floating label = 8 shapes.
    assert len(star) == 8
    assert star[0]["kind"] == "path"
    assert star[0]["color"] == DEFAULT_COLOR
    assert star[0]["smooth"] is True and star[0]["closed"] is True
    assert len(star[0]["points"]) == 10
    assert all(s["kind"] == "path" and s["color"] == SPARKLE_COLOR for s in star[1:7])
    assert star[7]["kind"] == "label"
    assert star[7]["color"] == LABEL_COLOR
    assert star[7]["text"] == "moonwalk's built-in screen annotations"

    for kind in ("star", "circle", "box", "arrow", "check", "checkmark", "rectangle", "ring"):
        shapes = quick_ink_shapes(kind, screen=screen, label="Demo")
        assert shapes, kind
        assert all(validate_shape(s) is not None for s in shapes), kind

    assert quick_ink_shapes("unknown_shape", screen=screen) == []


def test_validate_shape_all_kinds_and_normalization():
    ax = workspace_ax()

    # 1. pill with target ID resolution & 3-digit hex expansion.
    p = validate_shape({"kind": "pill", "target": "e12", "from": [1330, 30], "text": "Account panel", "color": "#38f"}, ax)
    assert p == {
        "kind": "pill",
        "target": "e12",
        "frame": [1260.0, 16.0, 140.0, 28.0],
        "from": [1330.0, 30.0],
        "text": "Account panel",
        "color": "#3388ff",
    }

    # 2. path requires NO frame, enforces defaults and clamps width.
    path = validate_shape({"kind": "path", "points": [[600, 300], [640, 400], [740, 410]], "width": 50, "color": "FACC15"})
    assert path == {
        "kind": "path",
        "points": [[600.0, 300.0], [640.0, 400.0], [740.0, 410.0]],
        "smooth": True,
        "closed": False,
        "width": 24.0,
        "glow": True,
        "color": "#facc15",
    }

    # 3. label defaults to crisp white #ffffff.
    lbl = validate_shape({"kind": "label", "frame": [500, 620, 260, 32], "text": "Example label"})
    assert lbl == {"kind": "label", "frame": [500.0, 620.0, 260.0, 32.0], "text": "Example label", "color": "#ffffff"}

    # 4-7. legacy kinds + selector resolution.
    hl = validate_shape({"kind": "highlight", "target": {"role": "AXButton", "name": "Send"}}, ax)
    assert hl["target"] == "e18" and hl["frame"] == [1080.0, 804.0, 84.0, 34.0] and hl["color"] == DEFAULT_COLOR

    ring = validate_shape({"kind": "ring", "frame": [10, 20, 30, 40], "color": "not-hex"})
    assert ring["color"] == DEFAULT_COLOR

    arr = validate_shape({"kind": "arrow", "frame": [100, 200, 50, 30], "from": [40, 120], "text": "Click"})
    assert arr["from"] == [40.0, 120.0] and arr["text"] == "Click"

    co = validate_shape({"kind": "callout", "frame": [10, 20, 100, 40], "text": "Heads up"})
    assert co["kind"] == "callout" and co["text"] == "Heads up" and "subtitle" not in co

    sub = validate_shape({"kind": "callout", "frame": [10, 20, 100, 40], "text": "Inbox",
                          "subtitle": "  12 unread\n messages " + "x" * 200})
    assert sub["subtitle"].startswith("12 unread messages x") and len(sub["subtitle"]) == 120
    assert validate_shape({"kind": "pill", "frame": [0, 0, 9, 9], "text": "A", "subtitle": "Search"})["subtitle"] == "Search"
    for bad in (5, "   ", None):
        assert "subtitle" not in validate_shape({"kind": "pill", "frame": [0, 0, 9, 9], "text": "A", "subtitle": bad})
    assert "subtitle" not in validate_shape({"kind": "ring", "frame": [0, 0, 9, 9], "subtitle": "no"})
    streamed = AnnotationStreamParser().feed(
        '{"action":"annotate","shapes":[{"kind":"pill","frame":[1,2,3,4],"text":"Sidebar","subtitle":"Your channels"}]}')
    assert streamed[0]["subtitle"] == "Your channels"

    # Path downsampling preserves endpoints and caps at MAX_POINTS.
    huge = [[i, i * 0.5] for i in range(400)]
    capped = validate_shape({"kind": "path", "points": huge})
    assert len(capped["points"]) == MAX_POINTS
    assert capped["points"][0] == [0.0, 0.0]
    assert capped["points"][-1] == [399.0, 199.5]


@pytest.mark.parametrize("bad", [
    None,
    "not a dict",
    {"kind": "unknown", "frame": [0, 0, 10, 10]},
    {"kind": "path", "points": [[10, 20]]},  # < 2 points
    {"kind": "path", "points": [[10, "x"], [20, 30]]},
    {"kind": "path", "points": [[10, float("nan")], [20, 30]]},
    {"kind": "path", "points": [[10, 20], [30, 40]], "width": True},
    {"kind": "pill", "frame": [10, 20, 100, 30]},  # missing text
    {"kind": "label", "frame": [10, 20, 100, 30], "text": "   "},  # blank text
    {"kind": "callout", "frame": [10, 20, 100, 30], "text": ""},  # blank text
    {"kind": "highlight", "frame": [10, 20, -5, 30]},  # negative width
    {"kind": "highlight", "frame": [10, 20, 30]},  # wrong length
    {"kind": "ring"},  # neither frame nor target
    {"kind": "ring", "target": "e999"},  # unknown target id when elements supplied
    {"kind": "arrow", "frame": [10, 20, 30, 40], "from": [10]},  # malformed from
    {"kind": "highlight", "frame": [True, 20, 30, 40]},  # bool instead of number
])
def test_validate_shape_rejects_malformed(bad):
    assert validate_shape(bad, workspace_ax()) is None


def test_validate_shapes_caps_at_max_shapes():
    raw = [{"kind": "label", "frame": [10, i * 20, 100, 20], "text": f"L{i}"} for i in range(30)]
    out = validate_shapes(raw)
    assert len(out) == MAX_SHAPES


def test_stream_parser_yields_shapes_mid_stream_before_closing():
    ax = workspace_ax()
    parser = AnnotationStreamParser(elements=ax)

    # Chunk 1: opens action + first complete pill, stream still open (no comma or closing `]}` yet).
    c1 = '{"action":"annotate","shapes":[{"kind":"pill","target":"e5","from":[40,74],"text":"Projects","color":"#38bdf8"}'
    s1 = parser.feed(c1)
    assert len(s1) == 1
    assert s1[0]["kind"] == "pill" and s1[0]["text"] == "Projects" and s1[0]["frame"] == [16.0, 62.0, 180.0, 24.0]

    # Chunk 2: partial second shape — nothing new yet.
    c2 = ',{"kind":"path","points":[[600,300],[640,400],'
    assert parser.feed(c2) == []

    # Chunk 3: completes path shape AND starts third shape.
    c3 = '[740,410]],"smooth":true,"color":"#38bdf8"},{"kind":"label","frame":[500,620,'
    s2 = parser.feed(c3)
    assert len(s2) == 1
    assert s2[0]["kind"] == "path" and len(s2[0]["points"]) == 3

    # Chunk 4: finishes label and closes JSON.
    c4 = '260,32],"text":"Glowing style"}]}'
    s3 = parser.feed(c4)
    assert len(s3) == 1
    assert s3[0]["kind"] == "label" and s3[0]["text"] == "Glowing style"
    assert parser.emitted == 3


def test_stream_parser_char_by_char_with_nested_objects_escapes_and_prose():
    ax = workspace_ax()
    payload = (
        'Sure, annotating now:\n```json\n'
        '{"annotate":['
        '{"kind":"pill","target":{"role":"AXButton","name":"Send"},"text":"Send \\"now\\" } ]"},'
        '{"kind":"bad_kind","frame":[0,0,10,10]},'
        '{"kind":"label","frame":[100,100,200,30],"text":"Done"}'
        ']}\n```'
    )
    parser = AnnotationStreamParser(elements=ax)
    yielded_at = []
    for idx, ch in enumerate(payload):
        got = parser.feed(ch)
        for s in got:
            yielded_at.append((idx, s))

    assert len(yielded_at) == 2
    # First shape yielded long before end of payload.
    first_idx, first = yielded_at[0]
    second_idx, second = yielded_at[1]
    assert first_idx < second_idx < len(payload) - 5
    assert first["kind"] == "pill" and first["target"] == "e18" and first["text"] == 'Send "now" } ]'
    assert second["kind"] == "label" and second["text"] == "Done"


def test_stream_parser_inside_plan_and_clear_overlay_and_non_annotate():
    ax = workspace_ax()
    # Plan mode wrapper.
    p = AnnotationStreamParser(elements=ax)
    got = p.feed('{"plan":[{"action":"annotate","shapes":[{"kind":"ring","target":"e10"}]}],"finish":"highlighted"}')
    assert len(got) == 1 and got[0]["kind"] == "ring" and got[0]["target"] == "e10"

    # Non-annotation plan emits nothing.
    p2 = AnnotationStreamParser(elements=ax)
    assert p2.feed('{"plan":[{"action":"click","target":"e18"}]}') == []

    # Clearing emits nothing either.
    p3 = AnnotationStreamParser(elements=ax)
    assert p3.feed('{"action":"clear_overlay"}') == []


def test_wire_helpers_and_prompt_guide():
    shapes = quick_ink_shapes("check")
    msg = make_overlay_message(shapes, append=True)
    assert msg["type"] == "overlay.annotate"
    assert msg["append"] is True
    assert "ms" not in msg  # drawings do not expire
    assert msg["shapes"] == shapes
    assert make_clear_message() == {"type": "overlay.clear"}

    for tok in ("annotate", "clear_overlay", "pill", "path", "label", "#38bdf8", '"size":"larger"'):
        assert tok in ANNOTATE_PROMPT_GUIDE


@pytest.mark.parametrize("phrase, size", [
    ("Increase your drawing font size.", "larger"),
    ("increase your text size please", "larger"),
    ("bigger annotations", "larger"),
    ("Make the annotations bigger", "larger"),
    ("make your text a lot larger", "larger"),
    ("larger annotation text", "larger"),
    ("can you make the annotation font bigger", "larger"),
    ("make your labels smaller", "smaller"),
    ("decrease your font size", "smaller"),
])
def test_size_requests_are_about_moonwalks_drawings(phrase, size):
    assert annotate.detect_annotate_intent(phrase) == {"mode": "size", "size": size}


@pytest.mark.parametrize("phrase", [
    "increase the font size", "make the text bigger", "make the heading larger", "make this window bigger",
    "increase the font size in my document", "make the annotations bigger and circle the title",
    "make your labels blue", "zoom in",
])
def test_other_size_requests_go_to_the_planner(phrase):
    assert (annotate.detect_annotate_intent(phrase) or {}).get("mode") != "size"


def test_shape_size_is_kept_only_when_known():
    shape = {"kind": "label", "frame": [10, 20, 30, 40], "text": "A"}
    assert annotate.validate_shape({**shape, "size": "huge"})["size"] == "huge"
    assert annotate.validate_shape({"kind": "path", "points": [[0, 0], [9, 9]], "text": "A", "size": "small"})["size"] == "small"
    for bad in ("larger", 40, None):
        assert "size" not in annotate.validate_shape({**shape, "size": bad})


def test_label_may_have_only_a_spot():
    label = {"kind": "label", "from": [5, 6], "text": "Hi"}
    assert annotate.validate_shape(label)["from"] == [5.0, 6.0]
    assert annotate.validate_shape({**label, "from": "x"}) is None and annotate.validate_shape({**label, "kind": "ring"}) is None


def test_ink_label_names_the_shape_it_is_beside():
    ink, label = annotate.quick_ink_shapes("circle", {"width": 1440, "height": 900}, "Here")
    xs, ys = zip(*ink["points"])
    assert label["frame"] == pytest.approx([min(xs), min(ys), max(xs) - min(xs), max(ys) - min(ys)], abs=0.2)


def test_stream_parser_reads_add_and_shapes_keep():
    ring = '{"kind":"ring","frame":[1,2,3,4],"keep":true}'
    for step, add in (('{"action":"annotate","add":true,"shapes":[', True), ('{"action":"annotate","shapes":[', False),
                      ('{"action":"annotate","add": false,"shapes":[', False)):
        p = AnnotationStreamParser()
        assert p.feed('{"plan":[' + step + ring)[0]["keep"] is True and p.add is add
    assert "keep" not in annotate.validate_shape({"kind": "ring", "frame": [1, 2, 3, 4], "keep": "yes"})


def test_only_planner_drawings_follow_what_is_under_them():
    # A star on the screen is not about anything there.
    assert all(sh["follow"] is False for kind in ("star", "circle", "box") for sh in annotate.quick_ink_shapes(kind))
    ring = {"kind": "ring", "frame": [1, 2, 3, 4]}
    assert "follow" not in annotate.validate_shape(ring)
    assert annotate.validate_shape({**ring, "follow": False})["follow"] is False
    assert annotate.validate_shape({"kind": "path", "points": [[0, 0], [9, 9]], "follow": False})["follow"] is False
    assert make_overlay_message([ring], still="s1")["still"] == "s1"
    assert "still" not in make_overlay_message([ring])


def test_prompt_asks_for_outlines_that_follow():
    for said in ('one closed "path"', "never a box or ring", "pause it only if the user asks", '"follow":false', "which part is a guess"):
        assert said in ANNOTATE_PROMPT_GUIDE
