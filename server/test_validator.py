"""What the plan validator accepts, what it hands to the approval instead of rejecting, and what it still rejects."""
import asyncio, json, re

import pytest

import claude_cli, server
from test_plan import plan_session, run, sent


def test_plans_up_to_twelve_steps_parse():
    steps = [{"action": "type", "text": f"line {i}"} for i in range(9)]
    assert len(claude_cli.parse_plan(json.dumps({"plan": steps}), {}, 6)["plan"]) == 9
    with pytest.raises(ValueError, match="1 to 12 steps"):
        claude_cli.parse_plan(json.dumps({"plan": steps * 2}), {}, 6)


def test_a_long_streamed_plan_runs(monkeypatch, tmp_path):
    steps = [{"action": "key", "keys": ["right"]} for _ in range(9)]
    s = plan_session(monkeypatch, tmp_path, [{"plan": steps, "finish": "moved"}, {"done": True, "message": "moved"}])
    s.on_message(json.dumps({"type": "ax.snapshot", "app": "TextEdit", "window": "Untitled", "elements": []}))
    asyncio.run(run(s, "move right nine times"))
    assert sum(len(p["steps"]) for p in sent(s, "computer.plan")) == 9


SHOW = ["https://www.youtube.com", "file:///tmp/mw/page.html", "maps://?saddr=Ferry+Building&daddr=Coit+Tower&dirflg=w",
        "x-apple.systempreferences:com.apple.Displays-Settings.extension"]
ACT = ["tel:+15550100", "sms:+15550100", "facetime:someone@example.com", "shortcuts://run-shortcut?name=x",
       "javascript:alert(1)", "ftp://x.com/f", "someapp://do-thing"]


@pytest.mark.parametrize("url", SHOW + ACT)
def test_urls_with_a_scheme_parse(url):
    assert claude_cli.parse_action({"action": "open_url", "url": url})["url"] == url


@pytest.mark.parametrize("url", ["youtube.com", "https://", "http:///path", "file://", "file:", "maps:", "", 5, None])
def test_urls_without_an_address_are_rejected(url):
    with pytest.raises(ValueError):
        claude_cli.parse_action({"action": "open_url", "url": url})


def test_only_urls_that_show_something_skip_the_approval():
    for url in SHOW:
        assert not server.needs_review({"action": "open_url", "url": url}), url
    for url in ACT:
        assert server.needs_review({"action": "open_url", "url": url}), url
    assert server.review_rule({"action": "open_url", "url": "tel:+15550100"}) == "open:tel"
    assert server.review_rule({"action": "open_url", "url": "https://x.com"}) is None


def test_an_empty_contains_check_means_the_field_is_there():
    el = {"e3": {"role": "AXTextField", "name": "Subject:"}}
    step = {"action": "click", "target": "e3", "check": {"value_of": {"role": "AXTextField", "name": "Subject:"}, "contains": ""}}
    assert claude_cli.parse_plan(json.dumps({"plan": [step]}), el, 6)["plan"][0]["check"] == {
        "appears": {"role": "AXTextField", "name": "Subject:"}}
    focused = {"action": "click", "target": "e3", "check": {"contains": ""}}
    assert claude_cli.parse_plan(json.dumps({"plan": [focused]}), el, 6)["plan"][0]["check"] is None
    nested = {"action": "click", "target": "e3", "check": {"any": [{"contains": ""}, {"frontmost_app": "Mail"}]}}
    assert claude_cli.parse_plan(json.dumps({"plan": [nested]}), el, 6)["plan"][0]["check"] == {"any": [{"frontmost_app": "Mail"}]}


def test_every_example_in_the_prompt_passes_the_validator():
    """A prompt example the validator refuses would teach the planner a reply that costs a correction call."""
    prompt = claude_cli.PLAN_PROMPT.replace("MAX_STEPS", "6")
    examples = []
    for m in re.finditer(r'\{"action":', prompt):
        depth = 0
        for j in range(m.start(), len(prompt)):
            depth += {"{": 1, "}": -1}.get(prompt[j], 0)
            if depth == 0:
                break
        examples.append(prompt[m.start():j + 1])
    real = [e for e in examples if "..." not in e]  # templates such as "shapes":[...] or "title":"..."
    assert len(real) > 15
    for e in real:
        claude_cli.parse_action(json.loads(e))
    checks = [json.loads(m) for m in re.findall(r'(\{"(?:appears|disappears|enabled|disabled|value_of|frontmost_app|window_title_contains|window_on_display)":'
                                                r'(?:[^{}]|\{[^{}]*\})*\})', prompt)]
    assert len(checks) >= 8
    for c in checks:
        claude_cli.check_check(c)
