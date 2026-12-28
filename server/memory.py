"""What moonwalk remembers on this Mac: short notes and the history of instructions, in one SQLite file.

Nothing here is sent anywhere except the notes, which go to the planner with an instruction."""
import functools
import json
import math
import os
import re
import sqlite3
import time

import voice
from home import HOME

PATH = os.path.expanduser(os.environ.get("MOONWALK_MEMORY", HOME / "memory.db"))
MAX_NOTE, MAX_NOTES, KEEP_TASKS = 300, 40, 500
SECRET = re.compile(
    r"\b(?:sk|pk|rk)[-_][\w-]{12,}|\bgh[opusr]_\w{16,}|\bxox[abprs]-[\w-]{10,}|\bAKIA[0-9A-Z]{16}\b|\beyJ[\w-]{10,}\.[\w-]{10,}"
    r"|-----BEGIN|\b(?:\d[ -]?){13,19}\b"
    r"|\b(?:password|passcode|passwd|pin|secret|api key|token|contrase[nñ]a)\b(?:\s+\w+){0,4}?\s*(?:is|es|=|:)\s*\S+", re.I)
STOP = set("a an and are as at be by can do for from go has have i in is it its me my of on or please so that the this "
           "to up use was what when which with you your open click".split())


WARN_S = 30
_warned = {}  # method -> time.monotonic() of its last warning


def db_safe(default=None):
    """Makes a database method return `default` (or default() when callable) instead of raising sqlite3.Error, such as
    "database or disk is full", printing one warning per method every WARN_S. Sessions keep running without history."""
    def wrap(fn):
        @functools.wraps(fn)
        def safe(*args, **kwargs):
            try:
                return fn(*args, **kwargs)
            except sqlite3.Error as e:
                now = time.monotonic()
                if now - _warned.get(fn.__qualname__, -WARN_S) >= WARN_S:
                    _warned[fn.__qualname__] = now
                    print(f"warning: {fn.__qualname__} failed, continuing without it: {e}", flush=True)
                return default() if callable(default) else default
        return safe
    return wrap


def connect(path, **kwargs):
    """A connection to the database at path (0600 in a 0700 folder), or to a database in memory when the file cannot be
    created or opened, so a full disk does not stop a session from starting."""
    if path != ":memory:":
        try:
            os.makedirs(os.path.dirname(path) or ".", mode=0o700, exist_ok=True)
            db = sqlite3.connect(path, **kwargs)
            os.chmod(path, 0o600)
            return db
        except (sqlite3.Error, OSError) as e:
            print(f"warning: cannot open {path}, keeping this session's data in memory: {e}", flush=True)
    return sqlite3.connect(":memory:", **kwargs)


def words(text):
    return [w for w in re.findall(r"\w+", text.lower()) if w not in STOP and len(w) > 1]


def stems(text):
    """The first letters of each word, without a plural s: they match "meeting" and "meetings", "seat" and "seats"."""
    return {w.rstrip("s")[:5] for w in words(text)}


class Memory:
    def __init__(self, path=None):
        self.path = PATH if path is None else path
        self.db = connect(self.path, isolation_level=None)
        self._setup()

    @db_safe()
    def _setup(self):
        # secure_delete: a forgotten note is overwritten in the file, not only unlinked.
        self.db.executescript("""
            PRAGMA secure_delete = ON;
            CREATE TABLE IF NOT EXISTS notes (id INTEGER PRIMARY KEY, text TEXT NOT NULL UNIQUE COLLATE NOCASE, at REAL NOT NULL);
            CREATE TABLE IF NOT EXISTS tasks (id INTEGER PRIMARY KEY, instruction TEXT NOT NULL, state TEXT NOT NULL,
                result TEXT NOT NULL DEFAULT '', at REAL NOT NULL);
            CREATE TABLE IF NOT EXISTS agreed (id INTEGER PRIMARY KEY AUTOINCREMENT, at REAL NOT NULL, about TEXT NOT NULL,
                said TEXT NOT NULL, every REAL NOT NULL, begun INTEGER NOT NULL DEFAULT 0);""")
        # An older version reads and writes the file without these. origin: "asked" (the user asked to keep it), "request"
        # (they said it in a request), "summary" (no request found for it), "typed" (written on the Memory page), NULL (unknown).
        have = {row[1] for row in self.db.execute("PRAGMA table_info(notes)")}
        for column in {"origin", "quote", "subject"} - have:
            try:
                self.db.execute(f"ALTER TABLE notes ADD COLUMN {column} TEXT")
            except sqlite3.OperationalError as e:
                if "duplicate column" not in str(e):  # another connection added it
                    raise
        if not self.cleared_at():  # an older version did not write down when it cleared the history
            at = self.db.execute("SELECT MIN(at) FROM tasks").fetchone()[0] or time.time()
            self.db.execute(f"PRAGMA user_version = {int(at)}")
        # A task still running when the server last stopped did not finish.
        self.db.execute("UPDATE tasks SET state = 'interrupted' WHERE state = 'running'")

    @db_safe()
    def note(self, text, origin=None, quote=None, at=None, id=None):
        """Saves a note, or changes the text of the note `id`. Returns the note, or None when it is empty, looks like a
        secret or has no such id. `quote`: the user's words it comes from. `at`: when they said them, 0 when unknown."""
        text = " ".join(text.split())[:MAX_NOTE]
        if not words(text) or SECRET.search(text):
            return None
        quote = quote and SECRET.sub("[removed]", " ".join(quote.split()))[:MAX_NOTE]
        same = self.db.execute("SELECT id, text FROM notes WHERE text = ? COLLATE NOCASE", (text,)).fetchone()
        if id is not None:
            if not self.db.execute("SELECT 1 FROM notes WHERE id = ?", (id,)).fetchone():
                return None
            if same and same[0] != id:  # two notes that say the same become one
                self.db.execute("DELETE FROM notes WHERE id = ?", (same[0],))
        elif same:
            id, text = same
        values = text, time.time() if at is None else at, origin, quote
        if id is None:
            id = self.db.execute("INSERT INTO notes (text, at, origin, quote) VALUES (?, ?, ?, ?)", values).lastrowid
        else:
            self.db.execute("UPDATE notes SET text = ?, at = ?, origin = ?, quote = ? WHERE id = ?", (*values, id))
        return {"id": id, "text": text}

    @db_safe(list)
    def notes(self):
        return [dict(zip(("id", "text", "at", "origin", "quote", "subject"), row)) for row in
                self.db.execute("SELECT id, text, at, origin, quote, subject FROM notes ORDER BY at DESC, id DESC")]

    def readable(self):
        """Whether the notes are in the file and can be read: connect() goes on without it when it cannot be opened."""
        try:
            self.db.execute("SELECT origin FROM notes LIMIT 1")
            return self.path == ":memory:" or bool(self.db.execute("PRAGMA database_list").fetchone()[2])
        except sqlite3.Error:
            return False

    @db_safe()
    def sort(self, id, subject):
        self.db.execute("UPDATE notes SET subject = ? WHERE id = ?", (" ".join(subject.split())[:30], id))

    @db_safe(0)
    def asked_at(self, instruction):
        """When the user made this request, 0 when it is not in the history."""
        row = self.db.execute("SELECT at FROM tasks WHERE instruction = ? COLLATE NOCASE ORDER BY id DESC",
                              (SECRET.sub("[removed]", instruction),)).fetchone()
        return row[0] if row else 0

    def lines(self, instruction):
        """The notes for the planner, newest first, each with its number and origin. Above MAX_NOTES, those that share
        the most words with the instruction."""
        notes, want = self.notes(), stems(instruction)
        keep = {n["id"] for n in sorted(notes, key=lambda n: -len(want & stems(n["text"])))[:MAX_NOTES]}
        return [f'{n["id"]}: {json.dumps(n["text"], ensure_ascii=False)} ({origin(n)})' for n in notes if n["id"] in keep]

    def about(self, text):
        """The notes containing every word of `text`."""
        want = set(words(text))
        return [n for n in self.notes() if want and want <= set(words(n["text"]))]

    @db_safe(list)
    def forget(self, about=None, id=None):
        """Deletes the note `id`, the notes containing every word of `about`, or all notes. Returns the deleted texts."""
        gone = [n for n in self.notes() if n["id"] == id] if id is not None else self.about(about) if about else self.notes()
        self.db.executemany("DELETE FROM notes WHERE id = ?", [(n["id"],) for n in gone])
        return [n["text"] for n in gone]

    @db_safe()
    def begin(self, instruction):
        """Records an instruction, without what looks like a secret. Returns its task id."""
        task = self.db.execute("INSERT INTO tasks (instruction, state, at) VALUES (?, 'running', ?)",
                               (SECRET.sub("[removed]", instruction), time.time())).lastrowid
        # The newest KEEP_TASKS rows by count: ids can have gaps, so a distance from the newest id would drop more.
        self.db.execute("DELETE FROM tasks WHERE id NOT IN (SELECT id FROM tasks ORDER BY id DESC LIMIT ?)", (KEEP_TASKS,))
        return task

    @db_safe()
    def end(self, task, state, result=""):
        self.db.execute("UPDATE tasks SET state = ?, result = ? WHERE id = ?", (state, SECRET.sub("[removed]", result)[:MAX_NOTE], task))

    @db_safe()
    def drop(self, task):
        self.db.execute("DELETE FROM tasks WHERE id = ?", (task,))

    @db_safe(list)
    def tasks(self, n=20):
        return [dict(zip(("id", "instruction", "state", "result", "at"), r)) for r in
                self.db.execute("SELECT id, instruction, state, result, at FROM tasks ORDER BY id DESC LIMIT ?", (n,))]

    def last_task(self):
        return next(iter(self.tasks(1)), None)

    @db_safe()
    def forget_tasks(self):
        """Clears the history, and the notes that were taken from its requests without the user asking to keep them."""
        self.db.execute("DELETE FROM tasks")
        self.db.execute("DELETE FROM notes WHERE origin IN ('request', 'summary')")
        self.db.execute(f"PRAGMA user_version = {math.ceil(time.time())}")

    @db_safe(list)
    def agreed(self):
        """What moonwalk has to tell or do at a time, the next one first. `said`: the user's words for it. `every`: seconds
        until it comes again, or 0. `begun`: its first step went out."""
        return [dict(zip(("id", "at", "about", "said", "every", "begun"), row)) for row in
                self.db.execute("SELECT id, at, about, said, every, begun FROM agreed ORDER BY at, id")]

    @db_safe(False)
    def agree(self, at, about, said, every=0, id=None):
        """Keeps an agreed time, or changes the one with this id. Returns its id."""
        about, said = (SECRET.sub("[removed]", " ".join(t.split()))[:MAX_NOTE] for t in (about, said))
        return self.db.execute("INSERT OR REPLACE INTO agreed (id, at, about, said, every) VALUES (?, ?, ?, ?, ?)",
                               (id, at, about, said, every)).lastrowid

    @db_safe(False)
    def begin_agreed(self, id):
        self.db.execute("UPDATE agreed SET begun = 1 WHERE id = ?", (id,))
        return True

    @db_safe()
    def end_agreed(self, id):
        """The time has come and is told: one that comes again gets its next time, any other goes."""
        now = time.time()
        self.db.execute("DELETE FROM agreed WHERE id = ? AND at <= ? AND every = 0", (id, now))
        self.db.execute("UPDATE agreed SET begun = 0, at = at + every * (CAST((? - at) / every AS INTEGER) + 1) WHERE id = ? AND at <= ?",
                        (now, id, now))

    @db_safe()
    def drop_agreed(self, id):
        self.db.execute("DELETE FROM agreed WHERE id = ?", (id,))

    @db_safe(0)
    def cleared_at(self):
        """When the history was cleared last, 0 for never."""
        return self.db.execute("PRAGMA user_version").fetchone()[0]


def origin(note):
    """Where a note comes from, in words for the planner."""
    quote = json.dumps(note["quote"], ensure_ascii=False)
    where = {"asked": f"they said {quote}", "request": f"they said {quote}", "typed": "they typed it",
             "summary": "from a summary of earlier requests"}.get(note["origin"], "origin not known, kept")
    return where + (time.strftime(" on %d %B %Y", time.localtime(note["at"])) if note["at"] else "")


def told(items):
    """The lines under a reply that say what changed in the notes."""
    words = {"kept": "I'll remember: {text}", "changed": "Changed: {text}", "forgot": "Forgot: {old}",
             "refused": "I did not change what I remember."}
    return "\n".join(words[i["kind"]].format(**i) for i in items if i["kind"] in words)


def without_old(text, items):
    """`text` for the history, without the notes it says were forgotten."""
    for i in items or ():
        text = text.replace(f"Forgot: {i.get('old')}", "Forgot it.")
    return text


NOTE = re.compile(r"(?:remember|make a note|note down|recuerda)(?: that | que |: ?| (?=(?:i|i[’']m|i[’']ve|we|we[’']re)\b|(?:my|our)\b.* (?:is|are|was|has)\b))(.+)", re.I)


def command(text):
    """A memory request in `text`: ("note", text), ("forget", words or None for all), ("list", None), ("reopen", None)
    or ("forget_tasks", None); None for any other instruction."""
    t = " ".join(text.split()).strip(" .!?")
    t = re.sub(r"^(?:(?:hey|ok|okay|please|moonwalk|can you|could you)[, ]+)+|[, ]+please$", "", t, flags=re.I)
    low = t.lower()
    if re.fullmatch(r"(?:(?:re)?open|resume|continue|redo|repeat)(?: (?:with )?(?:my|the))? (?:last|previous) task|continue where (?:you|we|i) left off"
                    r"|(?:abre|contin[uú]a|retoma)(?: con)? la [uú]ltima tarea", low):
        return "reopen", None
    if re.fullmatch(r"(?:tell me )?what (?:do )?you (?:do )?(?:remember(?: about me)?|know about me)|(?:show|list|read)(?: me)? (?:my|your|the) notes"
                    r"|qu[eé] recuerdas|qu[eé] sabes de m[ií]", low):
        return "list", None
    if re.fullmatch(r"(?:forget|delete|clear) (?:everything|all(?: (?:of )?(?:my|your|the))? notes|(?:my|your) memory)|olv[ií]dalo todo|olvida todo", low):
        return "forget", None
    if re.fullmatch(r"(?:forget|delete|clear) (?:my|the) (?:task )?history", low):
        return "forget_tasks", None
    if m := NOTE.match(t):  # a statement and nothing else: "note down what I need to buy" is for the planner
        orders = any(map(voice.ACTION_START_RE.match, re.split(r", | and | then ", m[1])))
        return None if orders or "?" in text else ("note", m[1])
    if m := re.match(r"(?:forget|olvida)(?: (?:that|about|what i said about|the note about|que|lo de))? (.+)", t, re.I):
        about = re.sub(r" notes?$", "", m[1], flags=re.I)
        return None if about.lower() in ("it", "that", "this") else ("forget", about)
    return None
