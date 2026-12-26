"""Artifacts the planner creates for the Chat window: slides, HTML pages, Markdown, SVG, code, and images or videos
already on disk. Files live in MOONWALK_ARTIFACTS (default Artifacts in home.HOME) with a
JSON index; the newest MAX_ITEMS are kept."""
import base64
import html
import json
import os
import re
import shutil
import stat
import tempfile
import time
import uuid
from pathlib import Path
from urllib.parse import unquote

from home import HOME

MAX_ITEMS = 200
MAX_TEXT_BYTES = 2_000_000
MAX_PICTURES_BYTES = 30 * 1024 * 1024  # in one page
MAX_FILE_BYTES = 100 * 1024 * 1024
GROW_S = 0.15  # between two looks at an artifact that is being written
TEXT_KINDS = {"slides": ("text/html; charset=utf-8", "html"), "html": ("text/html; charset=utf-8", "html"),
              "markdown": ("text/markdown; charset=utf-8", "md"), "svg": ("image/svg+xml", "svg"),
              "code": ("text/plain; charset=utf-8", "txt")}
MEDIA = {"image": {".png": "image/png", ".jpg": "image/jpeg", ".jpeg": "image/jpeg", ".webp": "image/webp",
                   ".gif": "image/gif"},
         "video": {".mp4": "video/mp4", ".mov": "video/quicktime", ".m4v": "video/x-m4v", ".webm": "video/webm"}}
KINDS = (*TEXT_KINDS, *MEDIA)
CODE_EXT = {"python": "py", "javascript": "js", "typescript": "ts", "swift": "swift", "go": "go", "rust": "rs",
            "java": "java", "c": "c", "cpp": "cpp", "ruby": "rb", "shell": "sh", "bash": "sh", "sql": "sql",
            "json": "json", "yaml": "yaml", "html": "html", "css": "css"}
# Folders a media file may come from: temporary files and the user's own media and document folders.
MEDIA_ROOTS = [tempfile.gettempdir(), "/tmp", "/var/folders", "~/Desktop", "~/Downloads", "~/Documents", "~/Movies",
               "~/Pictures"]
# API keys, tokens, private keys and stated passwords. Not memory.SECRET: its card-number rule matches SVG coordinates.
SECRET = re.compile(
    r"\b(?:sk|pk|rk)[-_][\w-]{16,}|\bgh[opusr]_\w{16,}|\bxox[abprs]-[\w-]{10,}|\bAKIA[0-9A-Z]{16}\b|\bAIza[\w-]{30,}"
    r"|\bcsk-\w{20,}|\beyJ[\w-]{10,}\.[\w-]{10,}\.[\w-]+"
    r"|-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?(?:-----END [A-Z ]*PRIVATE KEY-----|$)"
    r"|\b(?:password|passcode|passwd|api[ _-]?key|secret[ _-]?key)\b\s*(?:is|=|:)\s*[^\s<\"']+", re.I)

ARTIFACT_PROMPT_GUIDE = (
    "Artifacts (documents shown in the user's Chat window; nothing is typed on screen):\n"
    '{"action":"create_artifact","kind":"slides|html|markdown|svg|code","title":"...","content":"..."}: slides are '
    "Markdown with slides separated by lines of ---, or <section> elements; html is one self-contained page (inline CSS "
    "and JS, no external URLs) with no background and no text colours unless the user asks for them: the window supplies "
    'both, for dark and light; code may add "language":"python".\n'
    '{"action":"create_artifact","kind":"image|video","title":"...","path":"/tmp/file.png"} shows a file already on disk.\n'
    "Use create_artifact when the user asks for slides, a presentation, a report or document, an interactive page, a "
    "picture, chart or diagram (svg), a code file, or to see a generated image or video, and finish after it. In a plan it is a step.\n"
    'Short answers stay {"done":true,"message":"..."}; pointing at or drawing over the screen is annotate.')


def redact(text):
    return SECRET.sub("[redacted]", text)


def slug(title):
    return re.sub(r"[^a-z0-9]+", "-", title.lower()).strip("-")[:60] or "artifact"


def _inline(text):
    # Set aside: the signs in a file's name are no Markdown.
    pictures = []
    def picture(m):
        pictures.append('<img src="{}" alt="{}">'.format(*(s.replace('"', "&quot;") for s in (m[2], m[1]))))
        return f"\0{len(pictures) - 1}\0"
    text = re.sub(r"!\[([^\]]*)\]\(((?:/|~/|file://)(?:[^()]|\([^()]*\))+)\)", picture, html.escape(text.replace("\0", ""), quote=False))
    text = re.sub(r"`([^`]+)`", r"<code>\1</code>", text)
    text = re.sub(r"\*\*(.+?)\*\*", r"<strong>\1</strong>", text)
    text = re.sub(r"(?<![\w*])[*_](?!\s)(.+?)(?<!\s)[*_](?![\w*])", r"<em>\1</em>", text)
    text = re.sub(r"!?\[([^\]]+)\]\((https?://[^)\s\"]+)\)", r'<a href="\2">\1</a>', text)
    return re.sub(r"\0(\d+)\0", lambda m: pictures[int(m[1])], text)


def with_pictures(page):
    """The page with the pictures it names on this Mac inside it: a preview reads no files. One that media_path refuses,
    or that is too much for one page, stays as it is."""
    room = MAX_PICTURES_BYTES
    def data(m):
        nonlocal room
        try:
            file = media_path(unquote(html.unescape(m[3]).removeprefix("file://")), "image")
            size = file.stat().st_size
            if size > room:
                return m[0]
            room -= size
            return f"{m[1]}data:{MEDIA['image'][file.suffix.lower()]};base64,{base64.b64encode(file.read_bytes()).decode()}{m[2]}"
        except (ValueError, OSError):
            return m[0]
    return re.sub(r"""(<img\b[^>]*?\ssrc\s*=\s*(["']))((?:/|~/|file://).+?)\2""", data, page, flags=re.I)


def markdown_html(md):
    """HTML for the Markdown a slide uses: headings, lists, tables, fenced code, quotes and paragraphs."""
    out, para, items, table, code = [], [], None, None, None
    def cells(s):
        return [c.strip().replace("\\|", "|") for c in re.split(r"(?<!\\)\|", s.removeprefix("|").removesuffix("|"))]
    def flush():
        nonlocal para, items, table
        if table:
            out.append("<table>" + "".join("<tr>" + "".join(f"<{t}>{_inline(c)}</{t}>" for c in row) + "</tr>"
                                           for row, t in zip(table, ["th"] + ["td"] * len(table))) + "</table>")
            table = None
        if para:
            out.append(f"<p>{_inline(' '.join(para))}</p>")
            para = []
        if items:
            tag = items[0]
            out.append(f"<{tag}>" + "".join(f"<li>{_inline(i)}</li>" for i in items[1:]) + f"</{tag}>")
            items = None
    for line in md.splitlines():
        if code is not None:
            if line.strip().startswith("```"):
                out.append(f"<pre><code>{html.escape(chr(10).join(code))}</code></pre>")
                code = None
            else:
                code.append(line)
            continue
        s = line.strip()
        if s.startswith("```"):
            flush()
            code = []
        elif m := re.match(r"(#{1,4})\s+(.*)", s):
            flush()
            out.append(f"<h{len(m[1])}>{_inline(m[2])}</h{len(m[1])}>")
        elif m := re.match(r"([-*+]|\d+[.)])\s+(.*)", s):
            tag = "ol" if m[1][0].isdigit() else "ul"
            if para or (items and items[0] != tag):
                flush()
            items = items or [tag]
            items.append(m[2])
        elif s.startswith(">"):
            flush()
            out.append(f"<blockquote>{_inline(s.lstrip('> '))}</blockquote>")
        elif not s:
            flush()
        elif table and "|" in s:
            table.append((cells(s) + [""] * len(table[0]))[:len(table[0])])
        elif para and "|" in para[-1] and "|" in s and all(re.fullmatch(":?-+:?", c) for c in cells(s)) and len(cells(s)) == len(cells(para[-1])):
            head = cells(para.pop())
            flush()
            table = [head]
        else:
            if items or table:
                flush()
            para.append(s)
    if code is not None:
        out.append(f"<pre><code>{html.escape(chr(10).join(code))}</code></pre>")
    flush()
    return "\n".join(out)


def slide_bodies(content):
    """The HTML of each slide: <section> elements as given, else Markdown split at lines of ---."""
    if re.search(r"<section\b", content, re.I):
        return [b.strip() for b in re.findall(r"<section\b[^>]*>(.*?)</section>", content, re.S | re.I)]
    return [markdown_html(p) for p in re.split(r"^\s*---\s*$", content, flags=re.M) if p.strip()]


def slide_titles(bodies):
    return [re.sub(r"<[^>]+>", "", m[1]).strip() if (m := re.search(r"<h[1-3][^>]*>(.*?)</h[1-3]>", b, re.S | re.I))
            else f"Slide {i}" for i, b in enumerate(bodies, 1)]


DECK = """<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>TITLE</title>
<style>
:root { color-scheme: light dark; --bg: #f6f7f9; --card: #ffffff; --ink: #14161a; --muted: #5d6470; --accent: #0ea5e9; }
@media (prefers-color-scheme: dark) { :root { --bg: #0c0e12; --card: #171a21; --ink: #eef1f5; --muted: #9aa3b2; } }
* { box-sizing: border-box; }
html, body { margin: 0; height: 100%; background: var(--bg); color: var(--ink);
  font: 18px/1.5 -apple-system, BlinkMacSystemFont, "Helvetica Neue", sans-serif; }
.deck { position: fixed; inset: 0 0 56px 0; display: grid; place-items: center; padding: 24px; }
.slide { display: none; width: min(100%, calc((100vh - 104px) * 16 / 9)); aspect-ratio: 16 / 9; background: var(--card);
  border-radius: 16px; box-shadow: 0 10px 40px rgba(0,0,0,.18); padding: 5% 6%; overflow: auto; }
.slide.active { display: flex; flex-direction: column; justify-content: center; }
.slide h1 { font-size: 2.6em; line-height: 1.1; margin: 0 0 .4em; }
.slide h2 { font-size: 1.9em; margin: 0 0 .5em; }
.slide h3 { font-size: 1.3em; color: var(--muted); margin: 0 0 .5em; }
.slide li { margin: .3em 0; } .slide a { color: var(--accent); }
.slide code { font: .9em ui-monospace, Menlo, monospace; background: rgba(127,127,127,.15); padding: .1em .3em; border-radius: 4px; }
.slide pre { background: rgba(127,127,127,.12); padding: 1em; border-radius: 8px; overflow: auto; }
.slide pre code { background: none; padding: 0; }
.slide blockquote { border-left: 4px solid var(--accent); margin: 0; padding-left: 1em; color: var(--muted); }
.slide table { border-collapse: collapse; width: 100%; } .slide th { color: var(--muted); }
.slide th, .slide td { text-align: left; padding: .45em .6em .45em 0; border-bottom: 1px solid rgba(127,127,127,.3); }
.slide img, .slide svg { max-width: 100%; max-height: 60vh; }
.bar { position: fixed; left: 0; right: 0; bottom: 0; height: 56px; display: flex; align-items: center;
  justify-content: center; gap: 16px; color: var(--muted); font-size: 15px; }
.bar button { font: inherit; color: var(--ink); background: var(--card); border: 1px solid rgba(127,127,127,.3);
  border-radius: 8px; padding: 6px 14px; cursor: pointer; }
.bar button:disabled { opacity: .4; cursor: default; }
.progress { position: fixed; left: 0; top: 0; height: 3px; background: var(--accent); transition: width .2s; }
@media print {
  @page { size: landscape; margin: 0; }
  html, body { height: auto; background: #fff; color: #000; }
  .deck { position: static; display: block; padding: 0; }
  .slide { display: flex !important; flex-direction: column; justify-content: center; width: 100%; height: 100vh;
    box-shadow: none; border-radius: 0; break-after: page; }
  .bar, .progress { display: none; }
}
</style></head>
<body>
<div class="progress" id="progress"></div>
<main class="deck">
SLIDES
</main>
<nav class="bar"><button id="prev" aria-label="Previous slide">&larr; Prev</button><span id="count"></span>
<button id="next" aria-label="Next slide">Next &rarr;</button></nav>
<script>
(() => {
  const slides = [...document.querySelectorAll(".slide")];
  let i = Math.min(Math.max(parseInt(location.hash.slice(1), 10) - 1 || 0, 0), slides.length - 1);
  const show = n => {
    i = Math.min(Math.max(n, 0), slides.length - 1);
    slides.forEach((s, k) => s.classList.toggle("active", k === i));
    document.getElementById("count").textContent = `${i + 1} / ${slides.length}`;
    document.getElementById("progress").style.width = `${(i + 1) / slides.length * 100}%`;
    document.getElementById("prev").disabled = i === 0;
    document.getElementById("next").disabled = i === slides.length - 1;
    history.replaceState(null, "", `#${i + 1}`);
  };
  document.getElementById("prev").onclick = () => show(i - 1);
  document.getElementById("next").onclick = () => show(i + 1);
  document.addEventListener("keydown", e => {
    if (["ArrowRight", "PageDown", " ", "Enter"].includes(e.key)) { e.preventDefault(); show(i + 1); }
    else if (["ArrowLeft", "PageUp", "Backspace"].includes(e.key)) { e.preventDefault(); show(i - 1); }
    else if (e.key === "Home") show(0);
    else if (e.key === "End") show(slides.length - 1);
  });
  show(i);
})();
</script>
</body></html>
"""


def render_slides_html(title, content):
    """A self-contained HTML deck: keyboard and button navigation, slide counter, progress bar, light and dark, print."""
    bodies = slide_bodies(content) or [markdown_html(content)]
    slides = "\n".join(f'<section class="slide" aria-label="Slide {i} of {len(bodies)}">\n{b}\n</section>'
                       for i, b in enumerate(bodies, 1))
    return DECK.replace("TITLE", html.escape(title)).replace("SLIDES", slides), slide_titles(bodies)


WRITTEN = re.compile(r'"action"\s*:\s*"create_artifact"\s*,\s*"kind"\s*:\s*"(\w+)"\s*,\s*"title"\s*:\s*("(?:[^"\\]|\\.)*")\s*,\s*'
                     r'(?:"language"\s*:\s*"[^"]*"\s*,\s*)?"content"\s*:\s*"')
STRING = re.compile(r'(?:[^"\\]+|\\(?:u[0-9a-fA-F]{4}|[^u]))*')  # what is there of a JSON string, up to its end
UNSEEN = re.compile(r"<(style|script|title|noscript|defs)\b.*?(?:</\1\s*>|$)|<!--.*?(?:-->|$)", re.S | re.I)
# The least that is worth a window: a text of the page, or a second shape, as the first is often an empty background.
USABLE = {"html": re.compile(r">\s*[^<\s][^<]*</"), "svg": re.compile(r"(?:<(?:path|rect|circle|ellipse|line|poly\w+|text|use|image)\b[^>]*>.*?){2}", re.S | re.I)}


def so_far(kind, title, text):
    """What can be shown of an artifact whose content is written up to `text`; "" while that is not worth a window.
    An unfinished word, line or slide waits, also because it can be half of a password."""
    if kind == "slides":
        parts = [text] if re.search(r"<section\b", text, re.I) else re.split(r"^\s*---\s*$", text, flags=re.M)[:-1]
        if not (bodies := slide_bodies(redact("\n---\n".join(parts)))):
            return ""
        # The first slide stands; each one brings the number so far, over the one before.
        return DECK.split("SLIDES")[0].replace("TITLE", html.escape(title)) + "\n".join(
            f'<section class="slide{" active" if i == 1 else ""}">\n{b}\n</section><p class="bar" style="margin:0;background:var(--bg)">1 / {i}…</p>'
            for i, b in enumerate(bodies, 1))
    ends = "\n" if kind in ("markdown", "code") else " \n>"
    text = redact(text[:max(text.rfind(c) for c in ends) + 1])
    usable = USABLE.get(kind)
    return text if (usable.search(UNSEEN.sub("", text)) if usable else text.strip()) else ""


class Writing:
    """Finds the artifacts in a reply while it streams."""

    def __init__(self):
        self.text, self.i, self.art, self.shown, self.at = "", 0, None, "", 0.0

    def feed(self, chunk):
        """The artifact being written, as {"id", "kind", "title"}, and its content so far, when there is more to show; else None."""
        self.text += chunk
        try:
            return self.more()
        except ValueError:  # not JSON: the reply will be refused
            return None

    def more(self):
        if not self.art:
            if not (m := WRITTEN.search(self.text, self.i)) or m[1] not in TEXT_KINDS:
                return None
            self.art, self.i, self.shown = {"id": uuid.uuid4().hex[:12], "kind": m[1], "title": json.loads(m[2], strict=False)}, m.end(), ""
        end = STRING.match(self.text, self.i).end()
        if self.text[end:end + 1] == '"':  # whole: the file itself comes next
            self.art, self.i = None, end
            return None
        if time.monotonic() - self.at < GROW_S:
            return None
        art, self.at = self.art, time.monotonic()
        new = so_far(art["kind"], art["title"], json.loads(f'"{self.text[self.i:end]}"', strict=False))
        if not new or new == self.shown:
            return None
        self.shown = new
        return art, new


def media_path(path, kind):
    """The real path of an image or video file the planner named. Raises ValueError for anything else."""
    if not isinstance(path, str) or not path.strip():
        raise ValueError("path must be a file path")
    p = Path(os.path.expanduser(path.strip()))
    if not p.is_absolute() or ".." in p.parts:
        raise ValueError("path must be absolute, without ..")
    real = Path(os.path.realpath(p))
    roots = {os.path.realpath(os.path.expanduser(r)) for r in MEDIA_ROOTS}
    if not any(str(real) == r or str(real).startswith(r.rstrip("/") + "/") for r in roots):
        raise ValueError("only files in temporary folders, Desktop, Downloads, Documents, Movies or Pictures can be shown")
    if any(part.startswith(".") for part in real.parts[1:]):
        raise ValueError("hidden files and folders cannot be shown")
    if real.suffix.lower() not in MEDIA[kind]:
        raise ValueError(f"a {kind} must be one of {', '.join(MEDIA[kind])}")
    try:
        st = real.stat()
    except OSError:
        raise ValueError(f"no file at {path}") from None
    if not stat.S_ISREG(st.st_mode):
        raise ValueError(f"{path} is not a file")
    if not 0 < st.st_size <= MAX_FILE_BYTES:
        raise ValueError(f"a {kind} must be between 1 byte and {MAX_FILE_BYTES // 1024 // 1024} MB")
    return real


class ArtifactStore:
    def __init__(self, path=None):
        self.dir = Path(os.path.expanduser(path or os.environ.get("MOONWALK_ARTIFACTS")
                                           or HOME / "Artifacts"))
        self._items = None  # newest first; read from index.json on first use

    @property
    def items(self):
        if self._items is None:
            try:
                self._items = json.loads((self.dir / "index.json").read_text())
            except (OSError, ValueError):
                self._items = []
        return self._items

    def _write(self, name, data):
        self.dir.mkdir(parents=True, exist_ok=True)
        os.chmod(self.dir, 0o700)
        tmp = self.dir / f".{name}.tmp"
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "wb") as f:
            f.write(data)
        os.replace(tmp, self.dir / name)

    def _add(self, art):
        self.items.insert(0, art)
        for old in self.items[MAX_ITEMS:]:
            (self.dir / old["file"]).unlink(missing_ok=True)
        del self.items[MAX_ITEMS:]
        self._write("index.json", json.dumps(self.items, indent=1).encode())
        return self.public(art)

    def _new(self, kind, title, mime, ext, size, instruction, preview, aid=None):
        aid = aid or uuid.uuid4().hex[:12]
        return {"id": aid, "title": title, "kind": kind, "mime": mime, "filename": f"{slug(title)}.{ext}", "size": size,
                "created_at": time.time(), "instruction": instruction[:500], "content_url": f"/artifacts/{aid}/content",
                "preview_text": preview[:200], "file": f"{aid}.{ext}"}

    def create(self, kind, title, content, instruction="", language=None, aid=None):
        """Saves a text artifact and returns it, with the id `aid` it was shown under while it was written.
        Raises ValueError for an unknown kind or content that is too large."""
        if kind not in TEXT_KINDS:
            raise ValueError(f"kind must be one of {', '.join(KINDS)}")
        title = " ".join(str(title or "").split())[:120] or kind.capitalize()
        content = redact(str(content or ""))
        if not content.strip():
            raise ValueError("content is empty")
        mime, ext = TEXT_KINDS[kind]
        if kind == "slides":
            content, titles = render_slides_html(title, content)
            preview = f"{len(titles)} slides: " + ", ".join(titles)
        else:
            if kind == "code":
                ext = CODE_EXT.get(str(language or "").lower(), "txt")
            preview = " ".join(re.sub(r"<[^>]+>", " ", content).split())
        data = content.encode()
        if len(data) > MAX_TEXT_BYTES:
            raise ValueError(f"content is over {MAX_TEXT_BYTES // 1_000_000} MB")
        if kind in ("slides", "html"):
            data = with_pictures(content).encode()
        art = self._new(kind, title, mime, ext, len(data), instruction, preview, aid)
        self._write(art["file"], data)
        return self._add(art)

    def attach(self, path, title, kind, instruction=""):
        """Copies an image or video file into the store and returns the artifact. Raises ValueError for a file it
        will not show (see media_path)."""
        if kind not in MEDIA:
            raise ValueError("only an image or a video can be shown from a path")
        src = media_path(path, kind)
        title = " ".join(str(title or "").split())[:120] or src.stem
        ext = src.suffix.lower()
        art = self._new(kind, title, MEDIA[kind][ext], ext[1:], src.stat().st_size, instruction, src.name)
        self.dir.mkdir(parents=True, exist_ok=True)
        os.chmod(self.dir, 0o700)
        shutil.copyfile(src, self.dir / art["file"])
        os.chmod(self.dir / art["file"], 0o600)
        return self._add(art)

    @staticmethod
    def public(art):
        return {k: v for k, v in art.items() if k != "file"}

    def find(self, aid):
        return next((a for a in self.items if a["id"] == aid), None)

    def get(self, aid):
        """(artifact, file path), or (None, None)."""
        art = self.find(aid)
        return (self.public(art), self.dir / art["file"]) if art else (None, None)

    def list(self, limit=50):
        return [self.public(a) for a in self.items[:max(0, limit)]]

    def delete(self, aid):
        art = self.find(aid)
        if art is None:
            return False
        (self.dir / art["file"]).unlink(missing_ok=True)
        self.items.remove(art)
        self._write("index.json", json.dumps(self.items, indent=1).encode())
        return True
