"""Unit tests for context-aware local STT phonetic correction (server/stt_correct.py)."""
import time

import pytest

import stt_correct


FULL_APPS = [
    "Google Chrome", "Safari", "Notes", "Mail", "Finder", "Slack", "Calendar", "Calculator",
    "Preview", "Terminal", "TextEdit", "Messages", "Music", "Photos", "System Settings",
    "Visual Studio Code", "Notion", "Linear", "Figma", "Adobe Illustrator", "Obsidian",
    "Tailscale", "Quickbar", "Ghostty", "Spotify",
]


@pytest.fixture
def desktop_vocab():
    return stt_correct.build_context_vocab(
        installed_apps=FULL_APPS,
        frontmost_app="Google Chrome",
        window_title="Excalidraw — Google Chrome",
        tabs=[
            "Excalidraw | Hand-drawn look & feel",
            "(3) Gmail - Inbox",
            "GitHub - example/moonwalk",
            "Adobe Illustrator - session-12",
        ],
        ax_elements={
            "e1": {"id": "e1", "role": "AXButton", "name": "Cancel"},
            "e2": {"id": "e2", "role": "AXButton", "name": "Submit"},
            "e3": {"id": "e3", "role": "AXTextField", "name": "Excalidraw Canvas"},
            "e4": {"id": "e4", "role": "AXSecureTextField", "name": "SuperSecretField", "value": "hunter2"},
        },
        memory_notes=[
            {"id": 1, "text": "Always use Excalidraw for architecture diagrams in Moonwalk"},
            {"id": 2, "text": "password is supersecret123"},
        ],
    )


def test_build_context_vocab_priority_dedupe_and_safety(desktop_vocab):
    # Frontmost app, active window title, and tabs come ahead of distant installed apps.
    assert desktop_vocab.index("Google Chrome") < desktop_vocab.index("Spotify")
    assert desktop_vocab.index("Excalidraw") < desktop_vocab.index("Spotify")
    assert "Illustrator" in desktop_vocab
    assert "Moonwalk" in desktop_vocab
    assert "Chrome" in desktop_vocab
    # Secure fields, secrets, generic UI labels, and marketing taglines are excluded.
    low = {v.lower() for v in desktop_vocab}
    assert "supersecretfield" not in low
    assert "hunter2" not in low
    assert "supersecret123" not in low
    assert "cancel" not in low
    assert "submit" not in low
    assert "hand-drawn look & feel" not in low
    # Case-insensitive uniqueness and bounded size.
    assert len(low) == len(desktop_vocab)
    assert len(desktop_vocab) <= 256


def test_build_context_vocab_accepts_list_ax_and_string_notes_and_app_suffix():
    vocab = stt_correct.build_context_vocab(
        installed_apps=["Excalidraw.app", "Visual Studio Code.app"],
        ax_elements=[{"role": "AXButton", "title": "LinearBoard"}, "Close", "QuickbarPanel"],
        memory_notes=["Check excalidraw.com and Wikipedia daily"],
    )
    assert "Excalidraw" in vocab
    assert "Visual Studio Code" in vocab
    assert "LinearBoard" in vocab
    assert "QuickbarPanel" in vocab
    assert "Wikipedia" in vocab
    assert "Close" not in vocab


@pytest.mark.parametrize("spoken, expected, expected_repls", [
    ("Open Excalibur", "Open Excalidraw", [("Excalibur", "Excalidraw")]),
    ("Open Excalibur.", "Open Excalidraw.", [("Excalibur", "Excalidraw")]),
    ("Go to Excalibur and add a circle", "Go to Excalidraw and add a circle", [("Excalibur", "Excalidraw")]),
    ("go to illustra", "go to Illustrator", [("illustra", "Illustrator")]),
    ("show the illustration project", "show the Illustrator project", [("illustration", "Illustrator")]),
    ("open micro", "open my Chrome", [("micro", "my Chrome")]),
    ("Open micro.", "Open my Chrome.", [("micro", "my Chrome")]),
    ("Open micro and check the mail", "Open my Chrome and check the mail", [("micro", "my Chrome")]),
    # Split-word joins and multi-word phrase matches
    ("open moon walk", "open Moonwalk", [("moon walk", "Moonwalk")]),
    ("open text edit", "open TextEdit", [("text edit", "TextEdit")]),
    ("open git hub", "open GitHub", [("git hub", "GitHub")]),
    ("open excali draw", "open Excalidraw", [("excali draw", "Excalidraw")]),
    ("open google crome", "open Google Chrome", [("google crome", "Google Chrome")]),
    ("open adobe illustra", "open Adobe Illustrator", [("adobe illustra", "Adobe Illustrator")]),
    # Other realistic phonetic app misses
    ("open excalidra", "open Excalidraw", [("excalidra", "Excalidraw")]),
    ("open obsidion", "open Obsidian", [("obsidion", "Obsidian")]),
    ("open figmo", "open Figma", [("figmo", "Figma")]),
    ("open ghosty", "open Ghostty", [("ghosty", "Ghostty")]),
    ("open spotifi", "open Spotify", [("spotifi", "Spotify")]),
    ("open talescale", "open Tailscale", [("talescale", "Tailscale")]),
])
def test_correct_transcript_misses(desktop_vocab, spoken, expected, expected_repls):
    corrected, repls = stt_correct.correct_transcript(spoken, desktop_vocab)
    assert corrected == expected
    assert repls == expected_repls


def test_correct_transcript_multiple_replacements_keep_left_to_right_order(desktop_vocab):
    corrected, repls = stt_correct.correct_transcript(
        "Open Excalibur, then open micro, then go to illustra.", desktop_vocab
    )
    assert corrected == "Open Excalidraw, then open my Chrome, then go to Illustrator."
    assert repls == [("Excalibur", "Excalidraw"), ("micro", "my Chrome"), ("illustra", "Illustrator")]


def test_correct_transcript_is_strictly_gated_on_vocab():
    small_vocab = ["Google Chrome", "Notes", "Safari"]
    for text in ("Open Excalibur", "go to illustra", "show the illustration project"):
        corrected, repls = stt_correct.correct_transcript(text, small_vocab)
        assert corrected == text and repls == []


def test_micro_rule_gating():
    # Preceded by "open" rewrites even with empty vocab.
    assert stt_correct.correct_transcript("open micro", []) == ("open my Chrome", [("micro", "my Chrome")])
    # Not preceded by "open" -> untouched.
    for safe in (
        "micro",
        "make a micro adjustment",
        "open microphone settings",
        "open Microsoft Word",
        "open micro usb preferences",
        "open micro sd card",
        "open micro services dashboard",
    ):
        assert stt_correct.correct_transcript(safe, ["Google Chrome"]) == (safe, [])
    # When "micro" is explicitly in vocab (e.g., the micro terminal editor), do not rewrite.
    assert stt_correct.correct_transcript("open micro", ["micro", "Google Chrome"]) == ("open micro", [])


def test_numbered_session_ids_do_not_overwrite_plain_words():
    vocab = ["session-12", "pr-42"]
    assert stt_correct.correct_transcript("open session", vocab) == ("open session", [])


@pytest.mark.parametrize("sentence", [
    "Open the settings page and turn on dark mode.",
    "Search for flights from Delhi to Bangalore next Friday.",
    "Click the send button and then close the window.",
    "Scroll down to the pricing section and read me the first plan.",
    "Type hello world into the message box and press enter.",
    "Go back to the previous tab and refresh it.",
    "Make a note to call mom tomorrow morning.",
    "Calculate 5 plus 3 and clear the line.",
    "Focus the window and filter by date.",
    "Notice the black background on the stack.",
    "Sorry about that, let us figure it out later.",
    "Take the escalator to the main floor.",
    "Send a photo in the message box.",
    "Review the code and determine the internal option.",
    "Nothing else to change in this motion.",
    "Multiply 6 by 7.",
    "Go home and come back on Monday.",
    "Put it in the box and back up the folder.",
    "Open Google search and check Google docs.",
    "Open Notes and write a quick note.",
    "Open Mail and read the latest email.",
    "Open Finder and find the download.",
    "Open Safari and go to the main page.",
    "Exclude the example from the excellent summary.",
    "Organize the ordinary order on Thursday.",
    "I like the illustration on this page.",
    "Illustration of books is hard.",
    "The sword Excalibur is a legend.",
    "सुनना बंद करो।",
    "यूट्यूब खोलो",
    "Apágate.",
    "",
])
def test_zero_false_positives_on_normal_sentences(desktop_vocab, sentence):
    corrected, repls = stt_correct.correct_transcript(sentence, desktop_vocab)
    assert corrected == sentence, f"unexpectedly rewrote {sentence!r} -> {corrected!r} ({repls})"
    assert repls == []


def test_format_vocab_hint(desktop_vocab):
    hint = stt_correct.format_vocab_hint(desktop_vocab, limit=8)
    assert hint.startswith("Context names: ")
    assert "\n" not in hint
    names = [x.strip() for x in hint.removeprefix("Context names: ").split(",")]
    assert len(names) == 8
    assert "Excalidraw" in names
    assert "Google Chrome" in names
    # Empty or noise-only vocab returns empty string.
    assert stt_correct.format_vocab_hint([]) == ""
    assert stt_correct.format_vocab_hint(["Close", "Cancel", "Open", ""]) == ""
    assert stt_correct.format_vocab_hint(desktop_vocab, limit=0) == ""


def test_correct_transcript_under_2ms_budget():
    # Stress test with full 128-item vocab and a 25-word sentence.
    large_vocab = FULL_APPS + [f"WorkspaceApp{i}" for i in range(110)] + ["Excalidraw", "Illustrator"]
    large_vocab = stt_correct.build_context_vocab(installed_apps=large_vocab)
    text = (
        "Open Excalibur and check the illustration project while scrolling down the pricing section "
        "in the previous tab before we open micro and save everything."
    )
    # Warm once, then take the fastest of 100 runs: other programs slow down some of them, slower code all.
    stt_correct.correct_transcript(text, large_vocab)
    times_ms = []
    for _ in range(100):
        t0 = time.perf_counter()
        corrected, _ = stt_correct.correct_transcript(text, large_vocab)
        times_ms.append((time.perf_counter() - t0) * 1000)
    assert "Excalidraw" in corrected and "Illustrator" in corrected and "my Chrome" in corrected
    assert min(times_ms) < 2.0, f"the fastest run took {min(times_ms):.3f} ms, the budget is 2.0 ms"
