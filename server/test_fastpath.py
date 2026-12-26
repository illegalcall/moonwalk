from fastpath import calc_keys, diff, normalize, parse

APPS = ["Calculator", "TextEdit", "Safari"]


def test_normalize():
    assert normalize("Okay, 3 multiplied by four. No, not four, five.") == "okay 3 * 5"
    assert normalize("twenty seven plus thirty") == "27 + 30"
    assert normalize("type moonwalk. Test alpha. Not alpha, beta.") == "type moonwalk test beta"
    assert normalize("Open calculator, multiply 6 by 7.") == "open calculator 6 * 7"
    assert normalize("subtract three from ten") == "10 - 3" and normalize("add 2 and 5") == "2 + 5"


def test_parse():
    p = lambda t, front="Finder", final=True: parse(t, APPS, front, final)
    assert p("Okay, open the calculator, let's see.") == [("open", "Calculator")]
    assert p("Okay, open the calculator. Okay, 3 multiplied by 4. No, not 4, 5.") == \
        [("open", "Calculator"), ("calc", "3", "*", "5", True)]
    assert p("Open calculator, multiply 6 by 7.") == [("open", "Calculator"), ("calc", "6", "*", "7", True)]
    # Mid-utterance: the number so far, the operation not complete yet.
    assert p("open calculator okay 3 multiplied by 4 but", final=False) == [("open", "Calculator"), ("calc", "3", "*", "4", False)]
    assert p("Okay, open text edit and type moonwalk. Test alpha. Not alpha, beta.") == \
        [("open", "TextEdit"), ("type", "moonwalk test beta")]
    assert p("undo", front="TextEdit") == [("keys", ["cmd", "z"])] and p("select all and make it bold", front="TextEdit") == \
        [("keys", ["cmd", "a"]), ("keys", ["cmd", "b"])]
    # Anything else is the planner's.
    assert p("open the link to the second page") is None and p("In Safari, follow the link") is None
    assert p("In Calculator, what is 50 percent of 80?") is None and p("open calculator and compute 50 percent of 80") is None
    assert p("type the answer to question 3") is None and p("type a polite answer to this mail") is None and p("type my name") is None
    assert p("Write Sam that I'm late") is None and p("Can you write back?") is None and p("write an email to Bob", final=False) is None


def test_keys_and_diff():
    assert calc_keys("3", "*", "5", True, rpn=True) == ["3", "return", "5", "*"]
    assert calc_keys("3", "*", "5", True, rpn=False) == ["3", "*", "5", "="]
    assert calc_keys("3", "*", None, False, rpn=True) == ["3", "return"]
    assert diff(["3", "return", "4"], ["3", "return", "5"]) == (1, ["5"])
    assert diff("moonwalk test alpha", "moonwalk test beta") == (5, list("beta"))


def test_expanded_instant_commands_and_safety():
    """Expanded browser/tab, editing/scrolling, and window/app voice commands parse locally; negations/partials stay safe."""
    p = lambda t, front="Safari", final=True: parse(t, APPS, front, final)
    # Browser/tabs
    assert p("new tab") == [("cmd", {"action": "shortcut", "name": "new_tab"})]
    assert p("open a new tab") == [("cmd", {"action": "shortcut", "name": "new_tab"})]
    assert p("close tab") == [("cmd", {"action": "shortcut", "name": "close_tab"})]
    assert p("reopen tab") == [("cmd", {"action": "shortcut", "name": "reopen_tab"})]
    assert p("next tab") == [("cmd", {"action": "shortcut", "name": "next_tab"})]
    assert p("previous tab") == [("cmd", {"action": "shortcut", "name": "previous_tab"})]
    assert p("reload") == [("cmd", {"action": "shortcut", "name": "reload"})]
    assert p("refresh") == [("cmd", {"action": "shortcut", "name": "reload"})]
    assert p("go back") == [("cmd", {"action": "shortcut", "name": "back"})]
    assert p("go forward") == [("cmd", {"action": "shortcut", "name": "forward"})]
    assert p("zoom in") == [("cmd", {"action": "zoom", "dir": "in"})]
    assert p("zoom out") == [("cmd", {"action": "zoom", "dir": "out"})]
    assert p("reset zoom") == [("cmd", {"action": "zoom", "dir": "reset"})]
    assert p("find privacy policy on this page") == [("cmd", {"action": "find", "text": "privacy policy"})]
    assert p("find pricing") == [("cmd", {"action": "find", "text": "pricing"})]
    # Editing/scrolling
    assert p("scroll down") == [("cmd", {"action": "scroll", "dx": 0, "dy": 600})]
    assert p("scroll up") == [("cmd", {"action": "scroll", "dx": 0, "dy": -600})]
    assert p("scroll to top") == [("keys", ["cmd", "up"])]
    assert p("scroll to bottom") == [("keys", ["cmd", "down"])]
    assert p("copy") == [("cmd", {"action": "shortcut", "name": "copy"})]
    assert p("paste") == [("keys", ["cmd", "v"])]
    assert p("cut") == [("keys", ["cmd", "x"])]
    assert p("redo") == [("keys", ["cmd", "shift", "z"])]
    assert p("save") == [("cmd", {"action": "shortcut", "name": "save"})]
    assert p("make it italic") == [("keys", ["cmd", "i"])]
    # Window/app
    assert p("switch to Safari", front="Finder") == [("open", "Safari")]
    assert p("hide Safari", front="TextEdit") == [("open", "Safari"), ("keys", ["cmd", "h"])]
    assert p("hide", front="Safari") == [("keys", ["cmd", "h"])]
    assert p("minimize window") == [("keys", ["cmd", "m"])]
    # Negations, conditions, and ambiguous commands go to the planner
    assert p("don't close the tab") is None
    assert p("scroll until you see the price") is None
    assert p("find it on this page") is None
    assert p("find me a flight") is None
    assert p("go back to the first result") is None
    assert p("save the file as draft two") is None
    # Partials never emit hide or find
    assert p("hide Safari", final=False) is None
    assert p("find pricing", final=False) is None
