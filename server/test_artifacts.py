"""artifacts.py, the /artifacts endpoints, the planner's create_artifact step and the "open chat" command."""
import asyncio
import json
import os
import stat
import sys

import pytest
from aiohttp.test_utils import TestClient, TestServer

import artifacts
import claude_cli
import server
from artifacts import ArtifactStore, markdown_html, media_path, render_slides_html
from server import ScriptedModel, Session, make_app
from test_annotate_integration import handle
from test_approvals import NoCalls
from test_claude_cli import FAKE_CLI, MAIL, FakeChannel, make_session
from test_plan import plan_session, turns
from test_stream import FAKE_STREAM_CLI

DECK_MD = "# Moonwalk\nA **fast** agent\n---\n## Speed\n- 0.5 s first command\n- `local` lane\n---\n## Next steps\n1. ship"


@pytest.fixture
def store(tmp_path):
    return ArtifactStore(tmp_path / "Artifacts")


def test_slides_from_markdown_and_sections(store):
    a = store.create("slides", "Q4 Launch Deck", DECK_MD, instruction="make a deck")
    assert (a["kind"], a["mime"], a["filename"]) == ("slides", "text/html; charset=utf-8", "q4-launch-deck.html")
    assert a["preview_text"] == "3 slides: Moonwalk, Speed, Next steps"
    assert a["content_url"] == f"/artifacts/{a['id']}/content" and a["instruction"] == "make a deck"
    _, path = store.get(a["id"])
    page = path.read_text()
    assert page.count('<section class="slide"') == 3 and "<strong>fast</strong>" in page and "<code>local</code>" in page
    for feature in ("ArrowRight", "ArrowLeft", '" "', "`${i + 1} / ${slides.length}`", 'id="progress"', 'id="prev"',
                    "prefers-color-scheme: dark", "@media print", "break-after: page"):
        assert feature in page, feature
    assert "<script src" not in page and "<link" not in page and "http" not in page  # nothing from outside
    html_deck = store.create("slides", "Raw", "<section><h1>One</h1></section><section><h2>Two</h2><p>x</p></section>")
    assert html_deck["preview_text"] == "2 slides: One, Two"
    page, titles = render_slides_html("<T>", "plain text only")
    assert titles == ["Slide 1"] and "<title>&lt;T&gt;</title>" in page


def test_markdown_html_escapes_and_formats():
    out = markdown_html("# H\n<script>alert(1)</script>\n\n- a\n- *b*\n\n```\nx < y\n```\n> quote\n[site](https://x.io)")
    assert "<h1>H</h1>" in out and "&lt;script&gt;" in out and "<script>" not in out
    assert "<ul><li>a</li><li><em>b</em></li></ul>" in out and "<pre><code>x &lt; y</code></pre>" in out
    assert "<blockquote>quote</blockquote>" in out and '<a href="https://x.io">site</a>' in out
    table = markdown_html("Mills:\n| Mill | 40 bags |\n|---|--:|\n| **P** | a \\\\| b |\n| H |\nEnd | here".replace("\\\\", "\\"))
    assert table == ("<p>Mills:</p>\n<table><tr><th>Mill</th><th>40 bags</th></tr><tr><td><strong>P</strong></td><td>a | b</td></tr>"
                     "<tr><td>H</td><td></td></tr><tr><td>End</td><td>here</td></tr></table>")
    assert markdown_html("a | b\nc") == "<p>a | b c</p>"


def test_pictures_on_this_mac_go_into_the_page(store, tmp_path, monkeypatch):
    monkeypatch.setattr(artifacts, "MEDIA_ROOTS", [str(tmp_path / "shown")])
    (tmp_path / "shown").mkdir()
    for p in ("shown/my chart.png", "secret.png"):
        (tmp_path / p).write_bytes(b"\x89PNG")
    def page(kind, content):
        return store.get(store.create(kind, "x", content)["id"])[1].read_text()
    deck = page("slides", f'# Sales\n![Sales "Q4"]({tmp_path}/shown/my chart.png)\n---\n![Web](https://example.com/a.png)')
    assert '<img src="data:image/png;base64,iVBORw==" alt="Sales &quot;Q4&quot;">' in deck
    assert '<p><a href="https://example.com/a.png">Web</a></p>' in deck  # previews load nothing from outside
    url = (tmp_path / "shown/my chart.png").as_uri()
    assert page("html", f"<img class='a' src='{url}'>") == "<img class='a' src='data:image/png;base64,iVBORw=='>"
    for name in ("Chart (1).png", "_out_.png", "Mother's day.png"):
        (tmp_path / "shown" / name).write_bytes(b"\x89PNG")
        assert "base64,iVBORw==" in page("slides", f"![x]({tmp_path}/shown/{name})"), name
        assert "base64,iVBORw==" in page("html", f'<img src="{tmp_path}/shown/{name}">'), name
    outside = f'<img src="{tmp_path}/secret.png">'
    assert page("html", outside) == outside
    monkeypatch.setattr(artifacts, "MAX_PICTURES_BYTES", 5)
    assert page("html", f"<img src='{url}'>" * 2).count("base64") == 1


def test_text_kinds_files_index_and_pruning(store, monkeypatch):
    made = {k: store.create(k, f"My {k}", body, language=lang) for k, body, lang in [
        ("html", "<html><body><h1>Chart</h1></body></html>", None), ("markdown", "# Report\n\nText", None),
        ("svg", '<svg xmlns="http://www.w3.org/2000/svg"><path d="M 100 200 300 400 500 600 700"/></svg>', None),
        ("code", "print('hi')", "python")]}
    assert {k: (a["mime"], a["filename"]) for k, a in made.items()} == {
        "html": ("text/html; charset=utf-8", "my-html.html"), "markdown": ("text/markdown; charset=utf-8", "my-markdown.md"),
        "svg": ("image/svg+xml", "my-svg.svg"), "code": ("text/plain; charset=utf-8", "my-code.py")}
    assert "M 100 200 300 400 500 600 700" in store.get(made["svg"]["id"])[1].read_text()  # coordinates are not secrets
    assert made["markdown"]["preview_text"] == "# Report Text"
    assert stat.S_IMODE(os.stat(store.dir).st_mode) == 0o700
    assert all(stat.S_IMODE(os.stat(p).st_mode) == 0o600 for p in store.dir.iterdir())
    assert [a["id"] for a in ArtifactStore(store.dir).list()] == [made[k]["id"] for k in ("code", "svg", "markdown", "html")]
    assert "file" not in store.list()[0]
    assert store.delete(made["html"]["id"]) and not store.delete(made["html"]["id"])
    assert store.get(made["html"]["id"]) == (None, None) and len(list(store.dir.glob("*.html"))) == 0
    monkeypatch.setattr(artifacts, "MAX_ITEMS", 2)
    store.create("markdown", "newest", "x")
    assert [a["title"] for a in store.list()] == ["newest", "My code"] and len(list(store.dir.glob("*.*"))) == 3
    with pytest.raises(ValueError):
        store.create("pdf", "x", "y")
    with pytest.raises(ValueError):
        store.create("markdown", "x", "   ")


def test_secrets_are_redacted(store):
    a = store.create("markdown", "Keys", "key sk-ant-api03-abcdefghijklmnop and password: hunter2\n"
                     "-----BEGIN RSA PRIVATE KEY-----\nMIIE\n-----END RSA PRIVATE KEY-----\nok")
    text = store.get(a["id"])[1].read_text()
    assert "abcdefghijklmnop" not in text and "hunter2" not in text and "MIIE" not in text
    assert text.count("[redacted]") == 3 and text.endswith("ok")
    page = store.get(store.create("html", "Form", '<input type="password"><p style="color:#38bdf8">x</p>')["id"])[1]
    assert page.read_text() == '<input type="password"><p style="color:#38bdf8">x</p>'


def test_attach_media_and_reject_unsafe_paths(store, tmp_path, monkeypatch):
    png, mp4 = tmp_path / "shot.png", tmp_path / "clip.mp4"
    png.write_bytes(b"\x89PNG\r\n\x1a\nfake")
    mp4.write_bytes(b"\x00\x00\x00\x18ftypmp42")
    image = store.attach(str(png), "Screenshot", "image")
    video = store.attach(str(mp4), "", "video")
    assert (image["mime"], image["filename"], image["size"]) == ("image/png", "screenshot.png", 12)
    assert (video["mime"], video["title"]) == ("video/mp4", "clip")
    assert store.get(image["id"])[1].read_bytes() == png.read_bytes()
    (tmp_path / "dir.png").mkdir()
    (tmp_path / "notes.txt").write_text("x")
    (tmp_path / "empty.png").write_bytes(b"")
    (tmp_path / ".hidden").mkdir()
    (tmp_path / ".hidden" / "a.png").write_bytes(b"x")
    os.symlink("/etc/hosts", tmp_path / "hosts.png")
    bad = [("relative.png", "image"), (f"{tmp_path}/../{tmp_path.name}/shot.png", "image"),
           (str(tmp_path / "notes.txt"), "image"), (str(mp4), "image"), (str(png), "video"),
           (str(tmp_path / "missing.png"), "image"), (str(tmp_path / "dir.png"), "image"),
           (str(tmp_path / "empty.png"), "image"), (str(tmp_path / ".hidden" / "a.png"), "image"),
           (str(tmp_path / "hosts.png"), "image"), ("/etc/hosts", "image"), ("~/.ssh/id_rsa.png", "image"),
           ("~/Library/Keychains/login.keychain-db", "image"), ("/System/Library/x.png", "image")]
    for path, kind in bad:
        with pytest.raises(ValueError):
            media_path(path, kind)
    monkeypatch.setattr(artifacts, "MAX_FILE_BYTES", 4)
    with pytest.raises(ValueError, match="between 1 byte"):
        store.attach(str(png), "big", "image")
    with pytest.raises(ValueError):
        store.attach(str(png), "x", "slides")


def test_http_endpoints(store, tmp_path, monkeypatch):
    monkeypatch.setenv("MOONWALK_TOKEN", "tok")
    app = make_app(ScriptedModel)
    app[server.ARTIFACTS] = store
    deck = store.create("slides", "Deck", DECK_MD)
    png = tmp_path / "a.png"
    png.write_bytes(b"\x89PNG\r\n\x1a\nimg")
    image = store.attach(str(png), "Pic", "image")
    auth = {"X-Moonwalk-Token": "tok"}

    async def scenario():
        async with TestClient(TestServer(app)) as c:
            body = await (await c.get("/artifacts?limit=1", headers=auth)).json()
            assert [a["id"] for a in body["items"]] == [image["id"]]
            assert len((await (await c.get("/artifacts", headers=auth)).json())["items"]) == 2
            assert (await c.get("/artifacts?limit=x", headers=auth)).status == 400
            body = await (await c.get(f"/artifacts/{deck['id']}", headers=auth)).json()
            assert body["artifact"] == deck and body["content"].startswith("<!doctype html>")
            assert (await (await c.get(f"/artifacts/{image['id']}", headers=auth)).json())["content"] is None
            r = await c.get(f"/artifacts/{image['id']}/content", headers=auth)
            assert (r.status, await r.read()) == (200, png.read_bytes())
            assert r.headers["Content-Type"] == "image/png"
            assert r.headers["Content-Disposition"] == 'inline; filename="pic.png"'
            r = await c.get(f"/artifacts/{deck['id']}/content", headers=auth)
            assert r.headers["Content-Type"] == "text/html; charset=utf-8"
            assert (await c.get("/artifacts/nope", headers=auth)).status == 404
            assert (await c.get("/artifacts/nope/content", headers=auth)).status == 404
            assert (await c.delete(f"/artifacts/{deck['id']}", headers=auth)).status == 200
            assert (await c.delete(f"/artifacts/{deck['id']}", headers=auth)).status == 404
            assert (await c.get(f"/artifacts/{deck['id']}", headers=auth)).status == 404
            assert (await c.get("/artifacts")).status == 403
            assert (await c.get("/artifacts", headers={**auth, "Origin": "https://evil.example"})).status == 403
    asyncio.run(scenario())


@pytest.fixture
def planner(monkeypatch):
    monkeypatch.setattr(claude_cli, "SETTLE_MAX_S", 0)
    monkeypatch.setattr(server, "DIRECTED", False)


def test_planner_creates_an_artifact(planner, monkeypatch, tmp_path, store):
    body = DECK_MD + "\n---\n" + "\n---\n".join(f"## Slide {i}\n" + "detail " * 140 for i in range(9))
    reply = {"plan": [{"action": "create_artifact", "kind": "slides", "title": "Q4 Launch Deck", "content": body}],
             "finish": "Made a 12-slide deck"}
    assert len(json.dumps(reply)) > claude_cli.MAX_REPLY_CHARS  # longer than any reply that is not an artifact
    s = plan_session(monkeypatch, tmp_path, [reply])
    s.artifacts = store
    asyncio.run(handle(s, "Make me a deck about moonwalk"))
    created = [m for m in s.channel.sent if m["type"] == "artifact.created"]
    assert len(created) == 1 and created[0]["auto_open"] is True
    art = created[0]["artifact"]
    assert (art["kind"], art["title"], art["instruction"]) == ("slides", "Q4 Launch Deck", "Make me a deck about moonwalk")
    assert art["preview_text"].startswith("12 slides: Moonwalk, Speed, Next steps, Slide 0")
    assert store.list()[0] == art
    assert not [m for m in s.channel.sent if m["type"] in ("computer.plan", "computer.commands")]
    assert [m["text"] for m in s.channel.sent if m["type"] == "agent.message"] == ["Made a 12-slide deck"]
    with s.telemetry.lock:
        rows = s.telemetry.db.execute("SELECT action, summary, outcome FROM actions").fetchall()
    assert rows == [("create_artifact", "Created slides: Q4 Launch Deck", "ok")]
    argv, _ = turns(tmp_path)
    assert artifacts.ARTIFACT_PROMPT_GUIDE in argv[argv.index("--system-prompt") + 1]
    assert s.model.cache == {}  # an artifact is made once, never replayed


def test_plan_artifact_and_a_refused_path(planner, monkeypatch, tmp_path, store):
    monkeypatch.setattr(claude_cli, "CLAUDE", [sys.executable, "-c", FAKE_CLI])
    monkeypatch.setenv("FAKE_REPLIES", json.dumps([json.dumps(r) for r in [
        {"plan": [{"action": "create_artifact", "kind": "image", "title": "Keys", "path": "/etc/moonwalk-test.png"}]},
        {"plan": [{"action": "create_artifact", "kind": "code", "title": "Script", "content": "print(1)", "language": "python"}]},
        {"done": True, "message": "done"}]]))
    monkeypatch.setenv("FAKE_LOG", str(tmp_path / "log.jsonl"))
    monkeypatch.setenv("MOONWALK_CLAUDE_FRAMES", "0")
    s = make_session(MAIL)
    s.artifacts = store
    asyncio.run(handle(s, "write me a script"))
    _, texts = turns(tmp_path)
    assert "create_artifact: failed, only files in temporary folders" in texts[1]
    assert "created code artifact" in texts[2]
    assert [a["filename"] for a in store.list()] == ["script.py"]
    assert not [m for m in s.channel.sent if m["type"] == "computer.commands"]
    with pytest.raises(ValueError):
        claude_cli.parse_action({"action": "create_artifact", "kind": "image", "title": "x", "content": "y"})
    with pytest.raises(ValueError):
        claude_cli.parse_action({"action": "create_artifact", "kind": "slides", "title": " ", "content": "y"})


def test_open_chat_needs_no_model():
    s = Session(None, NoCalls)
    s.channel = FakeChannel()
    s.channel.session = s

    async def go():
        s.instruct("Open chat")
        s.on_final("Show me the chat window.")
        s.instruct("click Send")  # a task runs; "open chat" still answers at once and is not queued
        s.instruct("open the chat")
        await s.model_task
    asyncio.run(go())
    kinds = [m["type"] for m in s.channel.sent if m["type"] in ("chat.open", "agent.message")]
    assert kinds[:4] == ["chat.open", "agent.message", "chat.open", "agent.message"]
    assert kinds.count("chat.open") == 3 and s.model.calls == ["click Send"] and not s.queue
    assert server.CHAT_OPEN.match("please open my chat") and not server.CHAT_OPEN.match("open chat with Bob in Slack")


def written(kind, content, monkeypatch, **more):
    """What the client gets while a reply with this artifact comes one character at a time."""
    monkeypatch.setattr(artifacts, "GROW_S", 0)
    w = artifacts.Writing()
    reply = json.dumps({"plan": [{"action": "create_artifact", "kind": kind, "title": "A \"b\"", **more, "content": content}]})
    got = [g for c in reply if (g := w.feed(c))]
    assert len({a["id"] for a, _ in got}) <= 1 and all(a["title"] == 'A "b"' and a["kind"] == kind for a, _ in got)
    return [t for _, t in got]


def only_grows(texts):
    return all(b.startswith(a) for a, b in zip(texts, texts[1:]))


@pytest.mark.parametrize("kind, content, first", [
    ("html", "<!doctype html><title>T</title><style>p{margin:0}</style><!-- <p>x</p> --><h1>Plan für 😀</h1><p>One two</p><script>go()</script>",
     "<!doctype html><title>T</title><style>p{margin:0}</style><!-- <p>x</p> --><h1>Plan für 😀</h1>"),
    ("svg", '<svg viewBox="0 0 9 9"><rect width="9" height="9"/><defs><path d="M0 0"/></defs><circle r="2"/><circle r="3"/></svg>',
     '<svg viewBox="0 0 9 9"><rect width="9" height="9"/><defs><path d="M0 0"/></defs><circle r="2"/>'),
    ("markdown", "# Plan\n\nOne **two** three\nfour", "# Plan\n"),
    ("code", "import os\nprint(1)", "import os\n")])
def test_an_artifact_is_shown_while_it_is_written(kind, content, first, monkeypatch):
    texts = written(kind, content, monkeypatch, **({"language": "python"} if kind == "code" else {}))
    assert texts[0] == first and content.startswith(texts[-1]) and only_grows(texts)


@pytest.mark.parametrize("content", ["# One\n\n- a\n- b\n---\n## Two\ntext\n---\n## Three", "<section><h1>One</h1></section><section><h2>Two</h2></section><section><h2>Three</h2></section>"])
def test_a_deck_grows_by_whole_slides(content, monkeypatch):
    texts = written("slides", content, monkeypatch)
    assert [t.count("<section") for t in texts] == [1, 2, 3][:len(texts)] and len(texts) >= 2 and only_grows(texts)
    assert all(t.count('class="slide active"') == 1 and "<script" not in t for t in texts)


def test_a_password_is_never_shown_while_it_is_written(monkeypatch):
    texts = written("html", "<p>Hello</p><p>password: hunter22 and sk-abcdefghijklmnopqrstuv</p><p>end</p>", monkeypatch)
    assert "<p>Hello</p><p>[redacted] and [redacted]</p>" in texts and not any("hun" in t or "sk-" in t for t in texts)


@pytest.mark.parametrize("reply", ['{"done":true,"message":"\\"action\\":\\"create_artifact\\""}', '{"plan":[{"action":"create_artifact","kind":"image","title":"x","path":"/a"}]}',
                                   '{"plan":[{"action":"create_artifact","kind":"html","title":"x","content":"<p>\\q</p>"}]}'])
def test_a_reply_without_a_text_artifact_shows_nothing(reply, monkeypatch):
    monkeypatch.setattr(artifacts, "GROW_S", 0)
    w = artifacts.Writing()
    assert not [g for c in reply if (g := w.feed(c))]


PAGE = '{"action":"create_artifact","kind":"html","title":"Plan","content":"<h1>Plan</h1><p>One</p>'
CLICK = '{"action":"click","target":"e1","check":{"appears":{"name":"To:"}}}'


def streamed(s, monkeypatch, store, replies):
    """`replies` come in chunks, each with a pause after it. A step takes 0.1 s, and the client's list gets "ran" after it."""
    monkeypatch.setattr(claude_cli, "CLAUDE", [sys.executable, "-c", FAKE_STREAM_CLI])
    monkeypatch.setattr(artifacts, "GROW_S", 0)
    monkeypatch.setenv("FAKE_CHUNKS", json.dumps(replies))
    s.artifacts, run_plan = store, s.run_plan

    async def slow(*a, **k):
        out = await run_plan(*a, **k)
        await asyncio.sleep(0.1)
        s.channel.sent.append({"type": "ran"})
        return out
    s.run_plan = slow


def order(s):
    """What the client got and did, in order."""
    return [{True: "shown", False: "gone"}["content" in m] if m["type"] == "artifact.writing" else m["type"]
            for m in s.channel.sent if m["type"] in ("ran", "artifact.writing", "artifact.created")]


@pytest.mark.parametrize("before", [[CLICK, CLICK], [CLICK, '{"action":"wait","ms":50}']])
def test_an_artifact_is_shown_after_the_steps_before_it(before, planner, monkeypatch, tmp_path, store):
    s = plan_session(monkeypatch, tmp_path, [])
    streamed(s, monkeypatch, store, [[['{"plan":[' + ",".join(before) + "," + PAGE, 0.1], ["<p>Two</p>", 0.6], ['"}],"finish":"Made it"}', 0]],
                                     [['{"done":true,"message":"ok"}', 0]]])
    asyncio.run(handle(s, "Write a plan"))
    assert order(s) == ["ran", "ran", "shown", "artifact.created", "ran"]
    assert next(m for m in s.channel.sent if m["type"] == "artifact.writing")["content"].endswith("<p>Two</p>")  # the newest


@pytest.mark.parametrize("cut", ["words", "error", "failed"])
def test_an_artifact_that_does_not_come_goes_before_the_next_step(cut, planner, monkeypatch, tmp_path, store):
    s = plan_session(monkeypatch, tmp_path, [], fail=("c1",) if cut == "failed" else ())
    first = {"words": [["<p>Two</p>", 0.5], ['"}]}', 0]], "error": [["\\q", 0], ['"}]}', 0]], "failed": [['"}]}', 0]]}[cut]
    streamed(s, monkeypatch, store, [[['{"plan":[' + (CLICK + "," if cut == "failed" else "") + PAGE, 0.3], *first],
                                     [[f'{{"plan":[{CLICK}]}}', 0]], [['{"done":true,"message":"ok"}', 0]]])
    show = s.show_writing

    def shown(*a):
        show(*a)
        if cut == "words":
            s.model.hear("no, write it in Mail", wrong=True)
    s.show_writing = shown
    asyncio.run(handle(s, "Write a plan"))
    assert order(s) == (["ran", "ran"] if cut == "failed" else ["shown", "gone", "ran"])


def test_two_artifacts_with_one_title_keep_their_ids(planner, monkeypatch, tmp_path, store):
    s = plan_session(monkeypatch, tmp_path, [])
    streamed(s, monkeypatch, store, [[['{"plan":[' + PAGE, 0.2], ['"},', 0], [PAGE, 0.4], ['"}],"finish":"Made both"}', 0]],
                                     [['{"done":true,"message":"ok"}', 0]]])
    asyncio.run(handle(s, "Write two plans"))
    a, b = [m["artifact"]["id"] for m in s.channel.sent if m["type"] == "artifact.created"]
    assert a != b and [m["artifact"]["id"] for m in s.channel.sent if m["type"] == "artifact.writing"] == [a, b]


@pytest.mark.parametrize("fails", [False, True])
def test_what_was_shown_becomes_the_artifact_or_goes_away(fails, planner, monkeypatch, tmp_path, store):
    s = plan_session(monkeypatch, tmp_path, [])
    streamed(s, monkeypatch, store, [[['{"plan":[' + PAGE, 0.1], ['"}],"finish":"Made it"}', 0]],
                                     [['{"done":true,"message":"It did not work"}', 0]]])
    if fails:
        monkeypatch.setattr(store, "create", lambda *a: (_ for _ in ()).throw(OSError("disk full")))
    asyncio.run(handle(s, "Write a plan"))
    sent = [m for m in s.channel.sent if m["type"].startswith("artifact.")]
    assert sent[0]["type"] == "artifact.writing" and sent[0]["content"].startswith("<h1>Plan</h1>")
    assert sent[-1]["artifact"]["id"] == sent[0]["artifact"]["id"] and s.writing == {}
    assert sent[-1]["type"] == ("artifact.writing" if fails else "artifact.created") and "content" not in sent[-1]


def test_an_artifact_that_was_interrupted_goes_away(store):
    s = Session(None, ScriptedModel, artifact_store=store)
    s.channel = FakeChannel()
    s.channel.session = s

    async def go():
        async def on_text(text):
            s.show_writing({"id": "a", "kind": "html", "title": "Plan"}, "<h1>Plan</h1>")
            await asyncio.sleep(60)
        s.model.on_text = on_text
        task = asyncio.ensure_future(s.plan_text("write a plan"))
        await asyncio.sleep(0.01)
        task.cancel()
        await asyncio.wait({task})
    asyncio.run(go())
    assert [("content" in m, m["artifact"]["id"]) for m in s.channel.sent if m["type"] == "artifact.writing"] == [(True, "a"), (False, "a")]


def test_codex_streams_a_long_artifact_reply(planner, monkeypatch, tmp_path, store):
    import codex_cli
    import test_codex_cli
    monkeypatch.setattr(codex_cli, "CODEX", [sys.executable, "-c", test_codex_cli.FAKE_SERVER])
    monkeypatch.setenv("FAKE_LOG", str(tmp_path / "codex.jsonl"))
    body = "\n---\n".join(f"## Slide {i}\n" + "detail " * 140 for i in range(10))
    reply = {"plan": [{"action": "create_artifact", "kind": "slides", "title": "Long Deck", "content": body}],
             "finish": "Made the deck"}
    assert len(json.dumps(reply)) > claude_cli.MAX_REPLY_CHARS
    s = test_codex_cli.session(monkeypatch, [json.dumps(reply)])
    s.model = codex_cli.CodexCLI(s)
    s.artifacts = store
    asyncio.run(handle(s, "make a long deck"))
    assert [m["artifact"]["title"] for m in s.channel.sent if m["type"] == "artifact.created"] == ["Long Deck"]
    assert [m["text"] for m in s.channel.sent if m["type"] == "agent.message"] == ["Made the deck"]


def test_the_next_request_knows_the_last_artifact_and_can_open_it(planner, monkeypatch, tmp_path, store):
    s = plan_session(monkeypatch, tmp_path, [
        {"plan": [{"action": "create_artifact", "kind": "svg", "title": 'A "cat"', "content": "<svg/>"}], "finish": "Drew a cat"},
        {"plan": [{"action": "open_artifact", "artifact": "ID"}], "finish": "Opened it"},
        {"done": True, "message": "ok"}])
    s.artifacts = store
    monkeypatch.setattr(artifacts.uuid, "uuid4", lambda: type("U", (), {"hex": "ID"})())

    async def go():
        s.model.start()
        try:
            await asyncio.wait_for(s.handle("draw a cat"), 60)
            s.on_message(json.dumps({"type": "artifact.preview", "id": "ID", "state": "failed", "reason": "The page is blank."}))
            await asyncio.wait_for(s.handle("it does not open"), 60)
            s.on_message(json.dumps({"type": "artifact.preview", "id": "ID", "state": "shown"}))
            await asyncio.wait_for(s.handle("thanks for the cat"), 60)
        finally:
            await s.model.close()
    asyncio.run(go())
    _, texts = turns(tmp_path)
    assert "Last artifact" not in texts[0]
    assert 'Last artifact in the Chat window: svg "A \\"cat\\"", id ID: it could not be shown: The page is blank.' in texts[1]
    assert '{"action":"open_artifact","artifact":"ID"}' in texts[1]
    assert "id ID: the user can see it now." in texts[2]
    assert [m for m in s.channel.sent if m["type"] == "chat.open"] == [{"type": "chat.open", "artifact": "ID"}]


def test_artifact_note_follows_the_clients_reports(store):
    s = Session(None, ScriptedModel, artifact_store=store)
    s.channel = FakeChannel()
    s.channel.session = s
    assert s.artifact_note() == ""
    old = store.create("markdown", "Old", "x")
    res = s.run_local({"id": "c1", "action": "create_artifact", "kind": "code", "title": "New", "content": "y"}, "planner")
    new = s.channel.sent[-1]["artifact"]["id"]
    assert res["ok"] and "shown" not in res["detail"]  # only the client knows that
    assert "no report yet" in s.artifact_note() and '"New"' in s.artifact_note()

    def report(**m):
        s.on_message(json.dumps({"type": "artifact.preview", **m}))
        return s.artifact_note()
    assert "closed or covered" in report(id=new, state="hidden")
    assert '"Old"' in report(id=old["id"], state="shown")  # the user opened another one
    before = s.artifact_note()
    for bad in ({}, {"id": "nope", "state": "shown"}, {"id": new, "state": "x"}, {"id": 3, "state": "shown"}):
        assert report(**bad) == before
    assert "a reason" in report(id=new, state="failed", reason="a reason " * 100) and len(s.artifact_note()) < 800
    s.artifact["at"] -= server.UNFINISHED_S
    assert s.artifact_note() == ""

    gone = s.run_local({"id": "c2", "action": "open_artifact", "artifact": "nope"}, "planner")
    assert not gone["ok"] and gone["error"] == "there is no artifact nope"
    with pytest.raises(ValueError):
        claude_cli.parse_action({"action": "open_artifact"})
