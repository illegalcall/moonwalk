"""Local SQLite telemetry & observability store for moonwalk: requests, model calls, actions, and transcripts.

Stored locally as telemetry.db in home.HOME (overridable via MOONWALK_TELEMETRY).
All free-text fields (instructions, transcripts, replies, typed summaries, targets, errors) are redacted against
known secret patterns before hitting disk. Nothing leaves this Mac.
"""
import csv
import datetime
import io
import json
import os
import re
import statistics
import threading
import time

import memory
from home import HOME

PATH = os.path.expanduser(os.environ.get("MOONWALK_TELEMETRY", HOME / "telemetry.db"))

KEEP_REQUESTS = 5000
KEEP_CALLS = 20000
KEEP_ACTIONS = 20000
KEEP_TRANSCRIPTS = 10000
MAX_TEXT = 20000  # characters of a request or an answer: the Chat window shows them again after a restart

VALID_RANGES = ("session", "today", "7d", "all")
VALID_TABLES = ("requests", "actions", "transcripts", "model_calls")

# Combine memory.SECRET with extra API key / auth header patterns (Google AIza..., Bearer tokens).
EXTRA_SECRET = re.compile(
    r"\bAIza[0-9A-Za-z_-]{20,}\b|\bBearer\s+[A-Za-z0-9._~+/=-]{16,}\b",
    re.I,
)


HIDDEN = []  # what was typed into password fields, also as JSON and repr write it


def hide_text(text):
    """Keeps `text`, typed into a password field, out of the log and the database from now on."""
    if len(text) > 2:  # shorter ones are parts of other words
        HIDDEN.extend({text, json.dumps(text)[1:-1], json.dumps(text, ensure_ascii=False)[1:-1], repr(text)[1:-1]} - set(HIDDEN))
        HIDDEN.sort(key=len, reverse=True)


def hide(text):
    for s in HIDDEN:
        text = text.replace(s, "[password]")
    return text


def redact(text, max_len=None):
    """Remove secret-looking tokens/passwords/card numbers from text before persisting."""
    if text is None:
        return ""
    s = str(text)
    if not s:
        return ""
    s = memory.SECRET.sub("[redacted]", hide(s))
    s = EXTRA_SECRET.sub("[redacted]", s)
    if max_len is not None and len(s) > max_len:
        return s[:max_len]
    return s


def has_secret(text):
    if not text:
        return False
    s = str(text)
    return bool(memory.SECRET.search(s) or EXTRA_SECRET.search(s))


def action_target_str(cmd, elements=None):
    """Compact target string for the actions audit table, redacted."""
    t = cmd.get("target")
    if isinstance(t, str):
        el = (elements or {}).get(t) or {}
        name = el.get("name")
        return redact(f"{t} ({name})" if name else t, 200)
    if isinstance(t, dict):
        role = t.get("role") or ""
        name = t.get("name") or ""
        if role and name:
            return redact(f"{role}:{name}", 200)
        return redact(name or role, 200)
    if cmd.get("action") == "open_app" and cmd.get("app"):
        return redact(cmd["app"], 200)
    if cmd.get("action") == "key" and cmd.get("keys"):
        return redact("+".join(str(k) for k in cmd["keys"]), 120)
    if cmd.get("action") == "shortcut" and cmd.get("name"):
        return redact(cmd["name"], 120)
    if "x" in cmd and "y" in cmd:
        if "to_x" in cmd and "to_y" in cmd:
            return f"({cmd['x']},{cmd['y']})->({cmd['to_x']},{cmd['to_y']})"
        return f"({cmd['x']},{cmd['y']})"
    return ""


def action_summary(cmd, elements=None, app=""):
    """Concise, human-readable action description with secrets redacted."""
    action = str(cmd.get("action") or "")
    t = cmd.get("target")
    label = None
    if isinstance(t, str):
        el = (elements or {}).get(t) or {}
        label = el.get("name") or el.get("role") or t
    elif isinstance(t, dict):
        label = t.get("name") or t.get("role")

    if action == "open_app":
        text = f"Open {cmd.get('app', 'app')}"
    elif action == "click":
        if label:
            text = f"Click {label}"
        elif "x" in cmd and "y" in cmd:
            text = f"Click ({cmd['x']},{cmd['y']})"
        else:
            text = "Click"
        if app:
            text += f" in {app}"
    elif action == "type":
        raw = str(cmd.get("text") or "")
        if cmd.get("hidden") or has_secret(raw):
            text = "Type [redacted]"
        elif len(raw) <= 28 and "\n" not in raw and "\r" not in raw:
            text = f'Type "{raw}"'
        else:
            text = f"Type {len(raw)} chars"
    elif action == "key":
        keys = "+".join(str(k) for k in (cmd.get("keys") or []))
        text = f"Press {keys}" if keys else "Press key"
    elif action == "shortcut":
        name = str(cmd.get("name") or "").replace("_", " ").strip()
        text = f"Shortcut: {name}" if name else "Shortcut"
    elif action == "drag":
        if cmd.get("points"):
            text = "Draw curve"
        elif cmd.get("files"):
            text = f"Drag {len(cmd['files'])} file(s)"
        elif "x" in cmd and "y" in cmd and "to_x" in cmd and "to_y" in cmd:
            text = f"Drag ({cmd['x']},{cmd['y']}) → ({cmd['to_x']},{cmd['to_y']})"
        elif label:
            text = f"Drag {label}"
        else:
            text = "Drag"
    elif action == "scroll":
        dy = cmd.get("dy") or 0
        dx = cmd.get("dx") or 0
        if dy:
            text = f"Scroll {'down' if dy > 0 else 'up'}"
        elif dx:
            text = f"Scroll {'right' if dx > 0 else 'left'}"
        else:
            text = "Scroll"
    elif action == "move":
        if label:
            text = f"Move to {label}"
        elif "x" in cmd and "y" in cmd:
            text = f"Move ({cmd['x']},{cmd['y']})"
        else:
            text = "Move pointer"
    elif action == "wait":
        text = f"Wait {cmd.get('ms', 0)} ms"
    elif action == "find":
        q = str(cmd.get("text") or "")
        text = "Find [redacted]" if has_secret(q) else f'Find "{q[:40]}"'
    elif action == "clipboard_paste":
        text = "Paste text"
    elif action == "zoom":
        text = f"Zoom {cmd.get('dir', '')}".strip()
    else:
        text = action or "Action"
    return redact(text, 240)


def _median_int(values):
    nums = [v for v in values if v is not None]
    return round(statistics.median(nums)) if nums else None


def _like_escape(text):
    return text.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_")


def _range_clause(col, time_range, session_id=None, alias=""):
    """Return (sql_clause, params) for range=session|today|7d|all."""
    prefix = f"{alias}." if alias else ""
    if time_range == "all":
        return "1=1", []
    if time_range == "session":
        if not session_id:
            return "1=0", []
        return f"{prefix}session_id = ?", [session_id]
    if time_range == "today":
        start = datetime.datetime.now().replace(hour=0, minute=0, second=0, microsecond=0).timestamp()
        return f"{prefix}{col} >= ?", [start]
    if time_range == "7d":
        return f"{prefix}{col} >= ?", [time.time() - 7 * 86400]
    raise ValueError(f"invalid range {time_range!r}; expected one of {', '.join(VALID_RANGES)}")


REQUEST_COLS = (
    "id", "session_id", "started_at", "ended_at", "duration_ms", "source",
    "instruction", "transcript_raw", "status", "mode", "provider", "model",
    "frontmost_app", "was_queued", "planner_calls", "action_count",
    "refused_count", "held_count", "check_failures", "ttfc_ms", "ttft_ms",
    "input_tokens", "cached_input_tokens", "output_tokens", "thinking_tokens",
    "total_tokens", "reply",
)

CALL_COLS = (
    "id", "request_id", "session_id", "at", "provider", "model", "purpose",
    "ttft_ms", "total_ms", "input_tokens", "cached_input_tokens",
    "output_tokens", "thinking_tokens", "total_tokens", "status", "reply_preview",
)

ACTION_COLS = (
    "id", "request_id", "session_id", "at", "cmd_id", "action", "summary",
    "app", "target", "via", "outcome", "error", "duration_ms", "settle_ms",
    "load_ms", "frame_ms",
)

TRANSCRIPT_COLS = (
    "id", "request_id", "session_id", "at", "text", "kind", "stt_model",
    "dbfs", "decode_ms", "voice",
)


def _row_request(r):
    d = dict(zip(REQUEST_COLS, r))
    d["was_queued"] = bool(d["was_queued"])
    return d


def _row_call(r):
    return dict(zip(CALL_COLS, r))


def _row_action(r, with_instruction=False):
    cols = ACTION_COLS + (("instruction",) if with_instruction else ())
    return dict(zip(cols, r))


def _row_transcript(r):
    return dict(zip(TRANSCRIPT_COLS, r))


class Telemetry:
    """Thread-safe local SQLite telemetry database."""

    def __init__(self, path=None):
        self.path = PATH if path is None else os.path.expanduser(str(path))
        self.lock = threading.RLock()
        self.db = memory.connect(self.path, isolation_level=None, check_same_thread=False)
        self._setup()

    @memory.db_safe()
    def _setup(self):
        with self.lock:
            self.db.executescript("""
                PRAGMA secure_delete = ON;
                PRAGMA journal_mode = WAL;
                PRAGMA synchronous = NORMAL;

                CREATE TABLE IF NOT EXISTS requests (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    session_id TEXT NOT NULL,
                    started_at REAL NOT NULL,
                    ended_at REAL,
                    duration_ms INTEGER,
                    source TEXT NOT NULL DEFAULT 'typed',
                    instruction TEXT NOT NULL DEFAULT '',
                    transcript_raw TEXT NOT NULL DEFAULT '',
                    status TEXT NOT NULL DEFAULT 'running',
                    mode TEXT NOT NULL DEFAULT '',
                    provider TEXT NOT NULL DEFAULT '',
                    model TEXT NOT NULL DEFAULT '',
                    frontmost_app TEXT NOT NULL DEFAULT '',
                    was_queued INTEGER NOT NULL DEFAULT 0,
                    planner_calls INTEGER NOT NULL DEFAULT 0,
                    action_count INTEGER NOT NULL DEFAULT 0,
                    refused_count INTEGER NOT NULL DEFAULT 0,
                    held_count INTEGER NOT NULL DEFAULT 0,
                    check_failures INTEGER NOT NULL DEFAULT 0,
                    ttfc_ms INTEGER,
                    ttft_ms INTEGER,
                    input_tokens INTEGER NOT NULL DEFAULT 0,
                    cached_input_tokens INTEGER NOT NULL DEFAULT 0,
                    output_tokens INTEGER NOT NULL DEFAULT 0,
                    thinking_tokens INTEGER NOT NULL DEFAULT 0,
                    total_tokens INTEGER NOT NULL DEFAULT 0,
                    reply TEXT NOT NULL DEFAULT ''
                );
                CREATE INDEX IF NOT EXISTS idx_requests_started ON requests(started_at);
                CREATE INDEX IF NOT EXISTS idx_requests_session ON requests(session_id);
                CREATE INDEX IF NOT EXISTS idx_requests_status ON requests(status);
                CREATE INDEX IF NOT EXISTS idx_requests_model ON requests(model);

                CREATE TABLE IF NOT EXISTS model_calls (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    request_id INTEGER,
                    session_id TEXT NOT NULL,
                    at REAL NOT NULL,
                    provider TEXT NOT NULL DEFAULT '',
                    model TEXT NOT NULL DEFAULT '',
                    purpose TEXT NOT NULL DEFAULT 'plan',
                    ttft_ms INTEGER,
                    total_ms INTEGER,
                    input_tokens INTEGER NOT NULL DEFAULT 0,
                    cached_input_tokens INTEGER NOT NULL DEFAULT 0,
                    output_tokens INTEGER NOT NULL DEFAULT 0,
                    thinking_tokens INTEGER NOT NULL DEFAULT 0,
                    total_tokens INTEGER NOT NULL DEFAULT 0,
                    status TEXT NOT NULL DEFAULT 'ok',
                    reply_preview TEXT NOT NULL DEFAULT ''
                );
                CREATE INDEX IF NOT EXISTS idx_calls_at ON model_calls(at);
                CREATE INDEX IF NOT EXISTS idx_calls_req ON model_calls(request_id);
                CREATE INDEX IF NOT EXISTS idx_calls_session ON model_calls(session_id);

                CREATE TABLE IF NOT EXISTS actions (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    request_id INTEGER,
                    session_id TEXT NOT NULL,
                    at REAL NOT NULL,
                    cmd_id TEXT NOT NULL DEFAULT '',
                    action TEXT NOT NULL DEFAULT '',
                    summary TEXT NOT NULL DEFAULT '',
                    app TEXT NOT NULL DEFAULT '',
                    target TEXT NOT NULL DEFAULT '',
                    via TEXT NOT NULL DEFAULT '',
                    outcome TEXT NOT NULL DEFAULT 'ok',
                    error TEXT NOT NULL DEFAULT '',
                    duration_ms INTEGER,
                    settle_ms INTEGER
                );
                CREATE INDEX IF NOT EXISTS idx_actions_at ON actions(at);
                CREATE INDEX IF NOT EXISTS idx_actions_req ON actions(request_id);
                CREATE INDEX IF NOT EXISTS idx_actions_session ON actions(session_id);
                CREATE INDEX IF NOT EXISTS idx_actions_app ON actions(app);
                CREATE INDEX IF NOT EXISTS idx_actions_action ON actions(action);
                CREATE INDEX IF NOT EXISTS idx_actions_outcome ON actions(outcome);

                CREATE TABLE IF NOT EXISTS transcripts (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    request_id INTEGER,
                    session_id TEXT NOT NULL,
                    at REAL NOT NULL,
                    text TEXT NOT NULL DEFAULT '',
                    kind TEXT NOT NULL DEFAULT 'final',
                    stt_model TEXT NOT NULL DEFAULT '',
                    dbfs REAL,
                    decode_ms REAL
                );
                CREATE INDEX IF NOT EXISTS idx_transcripts_at ON transcripts(at);
                CREATE INDEX IF NOT EXISTS idx_transcripts_req ON transcripts(request_id);
                CREATE INDEX IF NOT EXISTS idx_transcripts_session ON transcripts(session_id);
                CREATE INDEX IF NOT EXISTS idx_transcripts_kind ON transcripts(kind);
            """)
            # Databases from older versions have no columns for these.
            have = {row[1] for row in self.db.execute("PRAGMA table_info(actions)")}
            for col in ("load_ms", "frame_ms"):
                if col not in have:
                    self.db.execute(f"ALTER TABLE actions ADD COLUMN {col} INTEGER")
            if "voice" not in {row[1] for row in self.db.execute("PRAGMA table_info(transcripts)")}:
                self.db.execute("ALTER TABLE transcripts ADD COLUMN voice REAL")  # how alike the user's voice, see voice_id
            self.db.execute("UPDATE requests SET status = 'interrupted' WHERE status = 'running'")

    def close(self):
        with self.lock:
            self.db.close()

    @memory.db_safe()
    def begin_request(self, session_id, instruction, source="typed", transcript_raw="", mode="",
                      provider="", model="", frontmost_app="", was_queued=False, started_at=None):
        """Insert a running request row and return its integer id."""
        now = time.time() if started_at is None else float(started_at)
        with self.lock:
            self.db.execute(
                "DELETE FROM requests WHERE id <= (SELECT MAX(id) FROM requests) - ?",
                (KEEP_REQUESTS,),
            )
            cur = self.db.execute(
                """INSERT INTO requests (
                    session_id, started_at, source, instruction, transcript_raw, status,
                    mode, provider, model, frontmost_app, was_queued
                ) VALUES (?, ?, ?, ?, ?, 'running', ?, ?, ?, ?, ?)""",
                (
                    str(session_id),
                    now,
                    str(source or "typed"),
                    redact(instruction, MAX_TEXT),
                    redact(transcript_raw, 1000),
                    str(mode or ""),
                    str(provider or ""),
                    str(model or ""),
                    str(frontmost_app or ""),
                    1 if was_queued else 0,
                ),
            )
            return cur.lastrowid

    @memory.db_safe()
    def update_request(self, request_id, **fields):
        """Update mutable fields on an in-flight request."""
        if not request_id or not fields:
            return
        sets, params = [], []
        for k, v in fields.items():
            if k in ("instruction", "transcript_raw", "reply"):
                v = redact(v, MAX_TEXT)
            sets.append(f"{k} = ?")
            params.append(v)
        params.append(request_id)
        with self.lock:
            self.db.execute(f"UPDATE requests SET {', '.join(sets)} WHERE id = ?", params)

    @memory.db_safe()
    def end_request(self, request_id, status="done", reply="", ended_at=None, duration_ms=None,
                    mode=None, provider=None, model=None, frontmost_app=None,
                    ttfc_ms=None, ttft_ms=None, check_failures=None):
        """Finalize a request row with status, duration, reply, and any final metadata."""
        if not request_id:
            return
        now = time.time() if ended_at is None else float(ended_at)
        with self.lock:
            row = self.db.execute(
                "SELECT started_at, ttfc_ms, ttft_ms, check_failures FROM requests WHERE id = ?",
                (request_id,),
            ).fetchone()
            if not row:
                return
            started_at, cur_ttfc, cur_ttft, cur_cf = row
            dur = round(max(0.0, (now - started_at) * 1000)) if duration_ms is None else round(max(0, duration_ms))
            sets = ["ended_at = ?", "duration_ms = ?", "status = ?", "reply = ?"]
            params = [now, dur, str(status or "done"), redact(reply, MAX_TEXT)]
            if mode is not None and mode != "":
                sets.append("mode = ?"); params.append(str(mode))
            if provider is not None and provider != "":
                sets.append("provider = ?"); params.append(str(provider))
            if model is not None and model != "":
                sets.append("model = ?"); params.append(str(model))
            if frontmost_app is not None and frontmost_app != "":
                sets.append("frontmost_app = ?"); params.append(str(frontmost_app))
            if ttfc_ms is not None and cur_ttfc is None:
                sets.append("ttfc_ms = ?"); params.append(round(ttfc_ms))
            if ttft_ms is not None and cur_ttft is None:
                sets.append("ttft_ms = ?"); params.append(round(ttft_ms))
            if check_failures is not None and check_failures > (cur_cf or 0):
                sets.append("check_failures = ?"); params.append(int(check_failures))
            params.append(request_id)
            self.db.execute(f"UPDATE requests SET {', '.join(sets)} WHERE id = ?", params)

    @memory.db_safe()
    def record_call(self, session_id, provider="", model="", purpose="plan",
                    ttft_ms=None, total_ms=None, input_tokens=0, cached_input_tokens=0,
                    output_tokens=0, thinking_tokens=0, status="ok", reply_preview="",
                    request_id=None, at=None):
        """Record one LLM call and roll up tokens/call count/first TTFT onto its request."""
        now = time.time() if at is None else float(at)
        t_in = max(0, int(input_tokens or 0))
        t_cached = max(0, int(cached_input_tokens or 0))
        if t_cached > t_in:
            t_in = t_cached
        t_out = max(0, int(output_tokens or 0))
        t_think = max(0, int(thinking_tokens or 0))
        t_total = t_in + t_out
        ttft = None if ttft_ms is None else round(max(0, ttft_ms))
        total = None if total_ms is None else round(max(0, total_ms))
        preview = redact(reply_preview, 240)
        with self.lock:
            self.db.execute(
                "DELETE FROM model_calls WHERE id <= (SELECT MAX(id) FROM model_calls) - ?",
                (KEEP_CALLS,),
            )
            cur = self.db.execute(
                """INSERT INTO model_calls (
                    request_id, session_id, at, provider, model, purpose,
                    ttft_ms, total_ms, input_tokens, cached_input_tokens,
                    output_tokens, thinking_tokens, total_tokens, status, reply_preview
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
                (
                    request_id, str(session_id), now, str(provider or ""), str(model or ""),
                    str(purpose or "plan"), ttft, total, t_in, t_cached, t_out, t_think,
                    t_total, str(status or "ok"), preview,
                ),
            )
            call_id = cur.lastrowid
            if request_id:
                self.db.execute(
                    """UPDATE requests SET
                        planner_calls = planner_calls + 1,
                        input_tokens = input_tokens + ?,
                        cached_input_tokens = cached_input_tokens + ?,
                        output_tokens = output_tokens + ?,
                        thinking_tokens = thinking_tokens + ?,
                        total_tokens = total_tokens + ?,
                        ttft_ms = COALESCE(ttft_ms, ?),
                        provider = CASE WHEN ? != '' THEN ? ELSE provider END,
                        model = CASE WHEN ? != '' THEN ? ELSE model END
                    WHERE id = ?""",
                    (
                        t_in, t_cached, t_out, t_think, t_total, ttft,
                        str(provider or ""), str(provider or ""),
                        str(model or ""), str(model or ""),
                        request_id,
                    ),
                )
            return call_id

    @memory.db_safe()
    def update_call_status(self, call_id, status):
        if not call_id:
            return
        with self.lock:
            self.db.execute("UPDATE model_calls SET status = ? WHERE id = ?", (str(status), call_id))

    @memory.db_safe()
    def record_action(self, session_id, action, summary="", app="", target="", via="",
                      outcome="ok", error="", duration_ms=None, settle_ms=None,
                      cmd_id="", request_id=None, at=None, ttfc_ms=None, check_failed=False,
                      load_ms=None, frame_ms=None):
        """Record one executed/refused/held action and roll up counts onto its request.

        load_ms and frame_ms: from the end of the action until its page finished loading and until the last screen change."""
        now = time.time() if at is None else float(at)
        dur = None if duration_ms is None else round(max(0, duration_ms))
        settle = None if settle_ms is None else round(max(0, settle_ms))
        out = str(outcome or "ok")
        refused = 1 if out in ("refused", "held_denied") else 0
        held = 1 if out in ("held_allowed", "held_denied") else 0
        cf = 1 if check_failed else 0
        with self.lock:
            self.db.execute(
                "DELETE FROM actions WHERE id <= (SELECT MAX(id) FROM actions) - ?",
                (KEEP_ACTIONS,),
            )
            cur = self.db.execute(
                """INSERT INTO actions (
                    request_id, session_id, at, cmd_id, action, summary, app,
                    target, via, outcome, error, duration_ms, settle_ms, load_ms, frame_ms
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
                (
                    request_id, str(session_id), now, str(cmd_id or ""), str(action or ""),
                    redact(summary, 240), str(app or ""), redact(target, 200),
                    str(via or ""), out, redact(error, 300), dur, settle, load_ms, frame_ms,
                ),
            )
            action_id = cur.lastrowid
            if request_id:
                ttfc = None if ttfc_ms is None else round(max(0, ttfc_ms))
                self.db.execute(
                    """UPDATE requests SET
                        action_count = action_count + 1,
                        refused_count = refused_count + ?,
                        held_count = held_count + ?,
                        check_failures = check_failures + ?,
                        ttfc_ms = COALESCE(ttfc_ms, ?),
                        frontmost_app = CASE WHEN frontmost_app = '' AND ? != '' THEN ? ELSE frontmost_app END
                    WHERE id = ?""",
                    (refused, held, cf, ttfc, str(app or ""), str(app or ""), request_id),
                )
            return action_id

    @memory.db_safe()
    def record_transcript(self, session_id, text="", kind="final", stt_model="",
                          dbfs=None, decode_ms=None, request_id=None, at=None, voice=None):
        """Record one voice transcript or dropped quiet utterance."""
        now = time.time() if at is None else float(at)
        lvl = None if dbfs is None else round(float(dbfs), 1)
        dec = None if decode_ms is None else round(float(decode_ms), 1)
        with self.lock:
            self.db.execute(
                "DELETE FROM transcripts WHERE id <= (SELECT MAX(id) FROM transcripts) - ?",
                (KEEP_TRANSCRIPTS,),
            )
            cur = self.db.execute(
                """INSERT INTO transcripts (
                    request_id, session_id, at, text, kind, stt_model, dbfs, decode_ms, voice
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)""",
                (
                    request_id, str(session_id), now, redact(text, 1000),
                    str(kind or "final"), str(stt_model or ""), lvl, dec,
                    None if voice is None else round(float(voice), 2),
                ),
            )
            return cur.lastrowid

    @memory.db_safe()
    def link_transcript(self, transcript_id, request_id):
        if not transcript_id or not request_id:
            return
        with self.lock:
            self.db.execute("UPDATE transcripts SET request_id = ? WHERE id = ?", (request_id, transcript_id))

    def mark_transcript(self, transcript_id, kind, voice):
        with self.lock:
            self.db.execute("UPDATE transcripts SET kind = ?, voice = ? WHERE id = ?", (kind, round(voice, 2), transcript_id))

    def summary(self, time_range="all", session_id=None, current_session=None):
        """Aggregate totals, current_session, by_model, by_app, by_action, and by_day."""
        req_where, req_p = _range_clause("started_at", time_range, session_id)
        call_where, call_p = _range_clause("at", time_range, session_id)
        act_where, act_p = _range_clause("at", time_range, session_id)
        tr_where, tr_p = _range_clause("at", time_range, session_id)

        with self.lock:
            req_agg = self.db.execute(
                f"""SELECT
                    COUNT(*),
                    SUM(CASE WHEN status = 'done' THEN 1 ELSE 0 END),
                    SUM(CASE WHEN status = 'failed' THEN 1 ELSE 0 END),
                    SUM(CASE WHEN status = 'interrupted' THEN 1 ELSE 0 END),
                    SUM(CASE WHEN mode IN ('fast_path', 'directed') THEN 1 ELSE 0 END)
                FROM requests WHERE {req_where}""",
                req_p,
            ).fetchone()
            requests_n = req_agg[0] or 0
            completed_n = req_agg[1] or 0
            failed_n = req_agg[2] or 0
            interrupted_n = req_agg[3] or 0
            fast_n = req_agg[4] or 0

            call_agg = self.db.execute(
                f"""SELECT
                    COUNT(*),
                    COALESCE(SUM(input_tokens), 0),
                    COALESCE(SUM(cached_input_tokens), 0),
                    COALESCE(SUM(output_tokens), 0),
                    COALESCE(SUM(thinking_tokens), 0),
                    COALESCE(SUM(total_tokens), 0)
                FROM model_calls WHERE {call_where}""",
                call_p,
            ).fetchone()
            calls_n = call_agg[0] or 0
            tok_in = call_agg[1] or 0
            tok_cached = call_agg[2] or 0
            tok_out = call_agg[3] or 0
            tok_think = call_agg[4] or 0
            tok_total = call_agg[5] or 0
            tok_uncached = max(0, tok_in - tok_cached)

            act_agg = self.db.execute(
                f"""SELECT
                    COUNT(*),
                    SUM(CASE WHEN outcome IN ('ok', 'held_allowed') THEN 1 ELSE 0 END),
                    SUM(CASE WHEN outcome IN ('failed', 'timeout', 'check_failed') THEN 1 ELSE 0 END),
                    SUM(CASE WHEN outcome IN ('refused', 'held_denied') THEN 1 ELSE 0 END),
                    SUM(CASE WHEN outcome IN ('held_allowed', 'held_denied') THEN 1 ELSE 0 END)
                FROM actions WHERE {act_where}""",
                act_p,
            ).fetchone()
            actions_n = act_agg[0] or 0
            actions_ok = act_agg[1] or 0
            actions_failed = act_agg[2] or 0
            actions_refused = act_agg[3] or 0
            actions_held = act_agg[4] or 0

            tr_agg = self.db.execute(
                f"""SELECT
                    SUM(CASE WHEN kind NOT IN ('dropped_quiet', 'other_voice') THEN 1 ELSE 0 END),
                    SUM(CASE WHEN kind IN ('dropped_quiet', 'other_voice') THEN 1 ELSE 0 END)
                FROM transcripts WHERE {tr_where}""",
                tr_p,
            ).fetchone()
            tr_n = tr_agg[0] or 0
            tr_dropped = tr_agg[1] or 0

            ttfcs = [r[0] for r in self.db.execute(
                f"SELECT ttfc_ms FROM requests WHERE {req_where} AND ttfc_ms IS NOT NULL", req_p)]
            ttfts = [r[0] for r in self.db.execute(
                f"SELECT ttft_ms FROM model_calls WHERE {call_where} AND ttft_ms IS NOT NULL", call_p)]
            walls = [r[0] for r in self.db.execute(
                f"SELECT duration_ms FROM requests WHERE {req_where} AND duration_ms IS NOT NULL", req_p)]

            # by_model: merge model_calls metrics with request counts per (provider, model).
            # Speech checks were stored under the short name "sonnet": count them under the full name of their session.
            full = {(s, m.split("-")[1]): m for s, m in self.db.execute(
                """SELECT session_id, model FROM model_calls WHERE provider = 'claude-cli' AND model LIKE 'claude-%'
                GROUP BY session_id, model ORDER BY MAX(id)""")}
            self.db.create_function("full_name", 2, lambda s, m: full.get((s, m), m), deterministic=True)
            model_map = {}
            for prov, mod, cnt, t_i, t_c, t_o, t_th, t_tot, avg_ttft in self.db.execute(
                f"""SELECT provider, CASE provider WHEN 'claude-cli' THEN full_name(session_id, model) ELSE model END AS name,
                    COUNT(*), COALESCE(SUM(input_tokens), 0), COALESCE(SUM(cached_input_tokens), 0),
                    COALESCE(SUM(output_tokens), 0), COALESCE(SUM(thinking_tokens), 0),
                    COALESCE(SUM(total_tokens), 0), AVG(ttft_ms)
                FROM model_calls WHERE {call_where} AND (provider != '' OR model != '')
                GROUP BY provider, name""",
                call_p,
            ):
                model_map[(prov, mod)] = {
                    "provider": prov,
                    "model": mod,
                    "requests": 0,
                    "calls": cnt,
                    "input_tokens": t_i,
                    "cached_input_tokens": t_c,
                    "output_tokens": t_o,
                    "thinking_tokens": t_th,
                    "total_tokens": t_tot,
                    "avg_ttft_ms": None if avg_ttft is None else round(avg_ttft),
                }
            for prov, mod, rcnt in self.db.execute(
                f"""SELECT provider, model, COUNT(*) FROM requests
                WHERE {req_where} AND (provider != '' OR model != '') AND planner_calls > 0
                GROUP BY provider, model""",
                req_p,
            ):
                entry = model_map.setdefault((prov, mod), {
                    "provider": prov, "model": mod, "requests": 0, "calls": 0,
                    "input_tokens": 0, "cached_input_tokens": 0, "output_tokens": 0,
                    "thinking_tokens": 0, "total_tokens": 0, "avg_ttft_ms": None,
                })
                entry["requests"] = rcnt
            by_model = sorted(model_map.values(), key=lambda x: (-x["total_tokens"], -x["calls"], -x["requests"], x["model"]))

            # by_app: merge action counts and request counts per app name.
            app_map = {}
            for app_name, acnt in self.db.execute(
                f"SELECT app, COUNT(*) FROM actions WHERE {act_where} AND app != '' GROUP BY app",
                act_p,
            ):
                app_map[app_name] = {"app": app_name, "actions": acnt, "requests": 0}
            for app_name, rcnt in self.db.execute(
                f"SELECT frontmost_app, COUNT(*) FROM requests WHERE {req_where} AND frontmost_app != '' GROUP BY frontmost_app",
                req_p,
            ):
                app_map.setdefault(app_name, {"app": app_name, "actions": 0, "requests": 0})["requests"] = rcnt
            by_app = sorted(app_map.values(), key=lambda x: (-x["actions"], -x["requests"], x["app"]))

            by_action = [
                {"action": act, "count": cnt, "ok": ok_n or 0, "failed": fail_n or 0, "refused": ref_n or 0}
                for act, cnt, ok_n, fail_n, ref_n in self.db.execute(
                    f"""SELECT action, COUNT(*),
                        SUM(CASE WHEN outcome IN ('ok', 'held_allowed') THEN 1 ELSE 0 END),
                        SUM(CASE WHEN outcome IN ('failed', 'timeout', 'check_failed') THEN 1 ELSE 0 END),
                        SUM(CASE WHEN outcome IN ('refused', 'held_denied') THEN 1 ELSE 0 END)
                    FROM actions WHERE {act_where} AND action != ''
                    GROUP BY action ORDER BY COUNT(*) DESC, action ASC""",
                    act_p,
                )
            ]

            # by_day (local calendar days): merge requests, actions, and model_call tokens.
            day_map = {}

            def day_row(d):
                return day_map.setdefault(d, {
                    "day": d, "requests": 0, "actions": 0,
                    "input_tokens": 0, "output_tokens": 0, "total_tokens": 0,
                })

            for d, rcnt in self.db.execute(
                f"""SELECT strftime('%Y-%m-%d', started_at, 'unixepoch', 'localtime') AS day, COUNT(*)
                FROM requests WHERE {req_where} GROUP BY day""",
                req_p,
            ):
                if d:
                    day_row(d)["requests"] = rcnt
            for d, acnt in self.db.execute(
                f"""SELECT strftime('%Y-%m-%d', at, 'unixepoch', 'localtime') AS day, COUNT(*)
                FROM actions WHERE {act_where} GROUP BY day""",
                act_p,
            ):
                if d:
                    day_row(d)["actions"] = acnt
            for d, t_i, t_o, t_tot in self.db.execute(
                f"""SELECT strftime('%Y-%m-%d', at, 'unixepoch', 'localtime') AS day,
                    COALESCE(SUM(input_tokens), 0), COALESCE(SUM(output_tokens), 0), COALESCE(SUM(total_tokens), 0)
                FROM model_calls WHERE {call_where} GROUP BY day""",
                call_p,
            ):
                if d:
                    row = day_row(d)
                    row["input_tokens"] = t_i
                    row["output_tokens"] = t_o
                    row["total_tokens"] = t_tot
            by_day = [day_map[k] for k in sorted(day_map)]

            # by_hour: tokens of each hour of today so far, in the Mac's local time.
            by_hour = []
            if time_range == "today":
                used = dict(self.db.execute(
                    f"""SELECT CAST(strftime('%H', at, 'unixepoch', 'localtime') AS INTEGER) AS hour, COALESCE(SUM(total_tokens), 0)
                    FROM model_calls WHERE {call_where} GROUP BY hour""",
                    call_p,
                ))
                by_hour = [{"hour": h, "total_tokens": used.get(h, 0)} for h in range(datetime.datetime.now().hour + 1)]

        return {
            "range": time_range,
            "totals": {
                "requests": requests_n,
                "completed": completed_n,
                "failed": failed_n,
                "interrupted": interrupted_n,
                "model_calls": calls_n,
                "actions": actions_n,
                "actions_ok": actions_ok,
                "actions_failed": actions_failed,
                "actions_refused": actions_refused,
                "actions_held": actions_held,
                "transcripts": tr_n,
                "transcripts_dropped": tr_dropped,
                "input_tokens": tok_in,
                "cached_input_tokens": tok_cached,
                "uncached_input_tokens": tok_uncached,
                "output_tokens": tok_out,
                "thinking_tokens": tok_think,
                "total_tokens": tok_total,
                "cache_hit_rate": round(tok_cached / tok_in, 4) if tok_in > 0 else 0.0,
                "ttfc_p50_ms": _median_int(ttfcs),
                "ttft_p50_ms": _median_int(ttfts),
                "wall_p50_ms": _median_int(walls),
                "fast_path_pct": round(fast_n / requests_n, 4) if requests_n > 0 else 0.0,
            },
            "current_session": current_session,
            "by_model": by_model,
            "by_app": by_app,
            "by_action": by_action,
            "by_day": by_day,
            "by_hour": by_hour,
        }

    def list_requests(self, limit=50, offset=0, q="", model="", status="", source="",
                      time_range="all", session_id=None, talk=None):
        """`talk`: (from, to), only what the user said to moonwalk in that time, without other speech it heard."""
        limit = max(1, min(500, int(limit)))
        offset = max(0, int(offset))
        where, params = _range_clause("started_at", time_range, session_id)
        clauses = [where]
        if talk:
            clauses.append("started_at >= ? AND started_at < ? AND source NOT IN ('watch', 'live') "
                           "AND NOT (status = 'done' AND reply = '') AND reply NOT LIKE 'not an instruction%'")
            params.extend(talk)
        if q:
            pat = f"%{_like_escape(q)}%"
            clauses.append(
                "(instruction LIKE ? ESCAPE '\\' OR transcript_raw LIKE ? ESCAPE '\\' "
                "OR reply LIKE ? ESCAPE '\\' OR frontmost_app LIKE ? ESCAPE '\\' "
                "OR model LIKE ? ESCAPE '\\' OR provider LIKE ? ESCAPE '\\')"
            )
            params.extend([pat] * 6)
        if model:
            clauses.append("model = ?")
            params.append(model)
        if status:
            clauses.append("status = ?")
            params.append(status)
        if source:
            clauses.append("source = ?")
            params.append(source)
        cond = " AND ".join(clauses)
        cols = ", ".join(REQUEST_COLS)
        with self.lock:
            total = self.db.execute(f"SELECT COUNT(*) FROM requests WHERE {cond}", params).fetchone()[0]
            rows = self.db.execute(
                f"SELECT {cols} FROM requests WHERE {cond} ORDER BY started_at DESC, id DESC LIMIT ? OFFSET ?",
                params + [limit, offset],
            ).fetchall()
        return {"total": total, "items": [_row_request(r) for r in rows]}

    def get_request_detail(self, request_id):
        """Return full trace drill-down for one request, or None if not found."""
        with self.lock:
            row = self.db.execute(
                f"SELECT {', '.join(REQUEST_COLS)} FROM requests WHERE id = ?",
                (request_id,),
            ).fetchone()
            if not row:
                return None
            calls = self.db.execute(
                f"SELECT {', '.join(CALL_COLS)} FROM model_calls WHERE request_id = ? ORDER BY at ASC, id ASC",
                (request_id,),
            ).fetchall()
            actions = self.db.execute(
                f"SELECT {', '.join(ACTION_COLS)} FROM actions WHERE request_id = ? ORDER BY at ASC, id ASC",
                (request_id,),
            ).fetchall()
            transcripts = self.db.execute(
                f"SELECT {', '.join(TRANSCRIPT_COLS)} FROM transcripts WHERE request_id = ? ORDER BY at ASC, id ASC",
                (request_id,),
            ).fetchall()
        return {
            "request": _row_request(row),
            "model_calls": [_row_call(r) for r in calls],
            "actions": [_row_action(r) for r in actions],
            "transcripts": [_row_transcript(r) for r in transcripts],
        }

    def list_actions(self, limit=100, offset=0, app="", action="", outcome="", q="",
                     time_range="all", session_id=None):
        limit = max(1, min(500, int(limit)))
        offset = max(0, int(offset))
        where, params = _range_clause("at", time_range, session_id, alias="a")
        clauses = [where]
        if app:
            clauses.append("a.app = ?")
            params.append(app)
        if action:
            clauses.append("a.action = ?")
            params.append(action)
        if outcome:
            if outcome == "held":
                clauses.append("a.outcome IN ('held_allowed', 'held_denied')")
            else:
                clauses.append("a.outcome = ?")
                params.append(outcome)
        if q:
            pat = f"%{_like_escape(q)}%"
            clauses.append(
                "(a.summary LIKE ? ESCAPE '\\' OR a.action LIKE ? ESCAPE '\\' "
                "OR a.app LIKE ? ESCAPE '\\' OR a.target LIKE ? ESCAPE '\\' "
                "OR a.error LIKE ? ESCAPE '\\' OR COALESCE(r.instruction, '') LIKE ? ESCAPE '\\')"
            )
            params.extend([pat] * 6)
        cond = " AND ".join(clauses)
        a_cols = ", ".join(f"a.{c}" for c in ACTION_COLS)
        with self.lock:
            total = self.db.execute(
                f"SELECT COUNT(*) FROM actions a LEFT JOIN requests r ON r.id = a.request_id WHERE {cond}",
                params,
            ).fetchone()[0]
            rows = self.db.execute(
                f"""SELECT {a_cols}, COALESCE(r.instruction, '')
                FROM actions a LEFT JOIN requests r ON r.id = a.request_id
                WHERE {cond} ORDER BY a.at DESC, a.id DESC LIMIT ? OFFSET ?""",
                params + [limit, offset],
            ).fetchall()
        return {"total": total, "items": [_row_action(r, with_instruction=True) for r in rows]}

    def list_transcripts(self, limit=100, offset=0, kind="", q="", time_range="all", session_id=None):
        limit = max(1, min(500, int(limit)))
        offset = max(0, int(offset))
        where, params = _range_clause("at", time_range, session_id)
        clauses = [where]
        if kind:
            clauses.append("kind = ?")
            params.append(kind)
        if q:
            pat = f"%{_like_escape(q)}%"
            clauses.append("(text LIKE ? ESCAPE '\\' OR stt_model LIKE ? ESCAPE '\\')")
            params.extend([pat, pat])
        cond = " AND ".join(clauses)
        cols = ", ".join(TRANSCRIPT_COLS)
        with self.lock:
            total = self.db.execute(f"SELECT COUNT(*) FROM transcripts WHERE {cond}", params).fetchone()[0]
            rows = self.db.execute(
                f"SELECT {cols} FROM transcripts WHERE {cond} ORDER BY at DESC, id DESC LIMIT ? OFFSET ?",
                params + [limit, offset],
            ).fetchall()
        return {"total": total, "items": [_row_transcript(r) for r in rows]}

    def export_json(self, current_session=None):
        """Full JSON export of summary and all 4 tables."""
        with self.lock:
            requests_rows = self.db.execute(
                f"SELECT {', '.join(REQUEST_COLS)} FROM requests ORDER BY started_at DESC, id DESC"
            ).fetchall()
            call_rows = self.db.execute(
                f"SELECT {', '.join(CALL_COLS)} FROM model_calls ORDER BY at DESC, id DESC"
            ).fetchall()
            action_rows = self.db.execute(
                f"""SELECT {', '.join(f'a.{c}' for c in ACTION_COLS)}, COALESCE(r.instruction, '')
                FROM actions a LEFT JOIN requests r ON r.id = a.request_id
                ORDER BY a.at DESC, a.id DESC"""
            ).fetchall()
            transcript_rows = self.db.execute(
                f"SELECT {', '.join(TRANSCRIPT_COLS)} FROM transcripts ORDER BY at DESC, id DESC"
            ).fetchall()
        return {
            "exported_at": time.time(),
            "summary": self.summary("all", current_session=current_session),
            "requests": [_row_request(r) for r in requests_rows],
            "model_calls": [_row_call(r) for r in call_rows],
            "actions": [_row_action(r, with_instruction=True) for r in action_rows],
            "transcripts": [_row_transcript(r) for r in transcript_rows],
        }

    def export_csv(self, table="requests"):
        """CSV string for one of requests, actions, transcripts, or model_calls."""
        if table not in VALID_TABLES:
            raise ValueError(f"invalid table {table!r}; expected one of {', '.join(VALID_TABLES)}")
        buf = io.StringIO()
        writer = csv.writer(buf)
        with self.lock:
            if table == "requests":
                writer.writerow(REQUEST_COLS)
                for r in self.db.execute(f"SELECT {', '.join(REQUEST_COLS)} FROM requests ORDER BY started_at DESC, id DESC"):
                    d = _row_request(r)
                    writer.writerow([d[c] for c in REQUEST_COLS])
            elif table == "actions":
                cols = ACTION_COLS + ("instruction",)
                writer.writerow(cols)
                a_cols = ", ".join(f"a.{c}" for c in ACTION_COLS)
                for r in self.db.execute(
                    f"SELECT {a_cols}, COALESCE(r.instruction, '') FROM actions a "
                    "LEFT JOIN requests r ON r.id = a.request_id ORDER BY a.at DESC, a.id DESC"
                ):
                    writer.writerow(r)
            elif table == "transcripts":
                writer.writerow(TRANSCRIPT_COLS)
                for r in self.db.execute(f"SELECT {', '.join(TRANSCRIPT_COLS)} FROM transcripts ORDER BY at DESC, id DESC"):
                    writer.writerow(r)
            else:
                writer.writerow(CALL_COLS)
                for r in self.db.execute(f"SELECT {', '.join(CALL_COLS)} FROM model_calls ORDER BY at DESC, id DESC"):
                    writer.writerow(r)
        return buf.getvalue()

    def clear(self):
        """Delete all persisted telemetry rows across all 4 tables."""
        with self.lock:
            self.db.executescript("""
                DELETE FROM requests;
                DELETE FROM model_calls;
                DELETE FROM actions;
                DELETE FROM transcripts;
            """)
