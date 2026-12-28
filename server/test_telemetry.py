"""Comprehensive unit, HTTP API, auth, and end-to-end capture tests for server/telemetry.py."""
import asyncio
import csv
import io
import json
import stat
import sys
import time

from aiohttp.test_utils import TestClient, TestServer

import claude_cli
import codex_cli
import local_voice
import server
import telemetry
from test_claude_cli import FakeChannel, MAIL
from test_codex_cli import FAKE_SERVER
from test_multitask import paced_session, sent, wait_turns


def test_persistence_permissions_and_crash_recovery(tmp_path):
    """DB persists across reopen, uses 0700 dir / 0600 file / WAL / secure_delete, and marks stale running rows interrupted."""
    db_path = tmp_path / "private" / "telemetry.db"
    t = telemetry.Telemetry(db_path)
    assert stat.S_IMODE(db_path.parent.stat().st_mode) == 0o700
    assert stat.S_IMODE(db_path.stat().st_mode) == 0o600
    assert t.db.execute("PRAGMA secure_delete").fetchone()[0] == 1
    assert t.db.execute("PRAGMA journal_mode").fetchone()[0].lower() == "wal"

    r_done = t.begin_request("s1", "Open Calculator", source="typed", mode="plan", provider="claude-cli", model="sonnet")
    t.record_call("s1", provider="claude-cli", model="sonnet", purpose="plan", ttft_ms=820, total_ms=1500,
                  input_tokens=1000, cached_input_tokens=600, output_tokens=120, thinking_tokens=40,
                  reply_preview='{"done":true}', request_id=r_done)
    t.record_action("s1", "open_app", summary="Open Calculator", app="Calculator", target="Calculator",
                    via="plan", outcome="ok", duration_ms=110, settle_ms=80, cmd_id="c1", request_id=r_done, ttfc_ms=900)
    t.end_request(r_done, status="done", reply="Opened Calculator")

    r_running = t.begin_request("s1", "Still running when server died", source="voice", mode="plan")
    t.close()

    # Reopen from disk
    t2 = telemetry.Telemetry(db_path)
    try:
        detail_done = t2.get_request_detail(r_done)
        assert detail_done is not None
        assert detail_done["request"]["status"] == "done"
        assert detail_done["request"]["total_tokens"] == 1120
        assert len(detail_done["model_calls"]) == 1
        assert len(detail_done["actions"]) == 1

        detail_run = t2.get_request_detail(r_running)
        assert detail_run["request"]["status"] == "interrupted"
    finally:
        t2.close()


def test_secret_redaction_everywhere():
    """Passwords, API keys (sk-, ghp_, AKIA, AIza, Bearer, JWT), and card numbers are redacted before persisting."""
    t = telemetry.Telemetry(":memory:")
    try:
        secrets = [
            "sk-ant-api03-secretvalue1234567890",
            "ghp_1234567890abcdef1234567890abcdef",
            "AKIAIOSFODNN7EXAMPLE",
            "AIzaSyD-1234567890abcdefghijklmno",
            "Bearer eyJhbGciOiJIUzI1NiJ9.payload1234567890.sig",
            "4111-2222-3333-4444",
            "s3cr3tP@ss!",
        ]
        rid = t.begin_request(
            "s1",
            "Use key sk-ant-api03-secretvalue1234567890 and my password is s3cr3tP@ss!",
            source="voice",
            transcript_raw="Card 4111-2222-3333-4444 token: ghp_1234567890abcdef1234567890abcdef",
        )
        t.record_call(
            "s1", provider="openai", model="gpt-6.2-sol",
            reply_preview="Bearer eyJhbGciOiJIUzI1NiJ9.payload1234567890.sig AKIAIOSFODNN7EXAMPLE",
            request_id=rid,
        )
        cmd_type = {"action": "type", "text": "AIzaSyD-1234567890abcdefghijklmno"}
        t.record_action(
            "s1", "type",
            summary=telemetry.action_summary(cmd_type),
            target=telemetry.action_target_str(cmd_type),
            error="rejected key sk-ant-api03-secretvalue1234567890",
            request_id=rid,
        )
        t.record_transcript("s1", text="my api key is sk-ant-api03-secretvalue1234567890", kind="final", request_id=rid)
        t.end_request(rid, status="done", reply="saved password = s3cr3tP@ss!")

        dump = json.dumps(t.export_json())
        for secret in secrets:
            assert secret not in dump, f"leaked secret {secret!r} in telemetry export"
        assert "[redacted]" in dump
        assert t.list_actions()["items"][0]["summary"] == "Type [redacted]"
    finally:
        t.close()


def test_retention_caps(monkeypatch):
    """Tables stay bounded at configured KEEP_* caps."""
    monkeypatch.setattr(telemetry, "KEEP_REQUESTS", 5)
    monkeypatch.setattr(telemetry, "KEEP_CALLS", 6)
    monkeypatch.setattr(telemetry, "KEEP_ACTIONS", 7)
    monkeypatch.setattr(telemetry, "KEEP_TRANSCRIPTS", 4)
    t = telemetry.Telemetry(":memory:")
    try:
        for i in range(12):
            rid = t.begin_request("s1", f"req {i}")
            t.record_call("s1", provider="claude-cli", model="sonnet", request_id=rid)
            t.record_action("s1", "click", summary=f"Click {i}", request_id=rid)
            t.record_transcript("s1", text=f"say {i}", request_id=rid)
            t.end_request(rid, status="done")
        # Trimming runs before each insert, so at most KEEP_* + 1 rows exist.
        assert t.list_requests(limit=100)["total"] <= 6
        assert len(t.export_json()["model_calls"]) <= 7
        assert t.list_actions(limit=100)["total"] <= 8
        assert t.list_transcripts(limit=100)["total"] <= 5
    finally:
        t.close()


def test_summary_rollups_ranges_filters_and_export():
    t = telemetry.Telemetry(":memory:")
    try:
        # Empty DB shape check (null medians, 0.0 rates, no crash).
        empty = t.summary("all")
        assert empty["totals"]["requests"] == 0
        assert empty["totals"]["cache_hit_rate"] == 0.0
        assert empty["totals"]["fast_path_pct"] == 0.0
        assert empty["totals"]["ttfc_p50_ms"] is None
        assert empty["totals"]["ttft_p50_ms"] is None
        assert empty["totals"]["wall_p50_ms"] is None
        assert empty["current_session"] is None

        now = time.time()
        old_10d = now - 10 * 86400
        old_2d = now - 2 * 86400

        # Request 1 (10 days ago, session s_old, codex-cli, failed)
        r1 = t.begin_request("s_old", "Old search %_test", source="typed", mode="plan",
                             provider="codex-cli", model="gpt-6.2-sol", frontmost_app="Safari", started_at=old_10d)
        t.record_call("s_old", provider="codex-cli", model="gpt-6.2-sol", ttft_ms=1000, total_ms=2000,
                      input_tokens=2000, cached_input_tokens=500, output_tokens=200, thinking_tokens=50,
                      request_id=r1, at=old_10d + 0.1)
        t.record_action("s_old", "click", summary="Click Search", app="Safari", via="plan",
                        outcome="refused", error="app_not_allowed", duration_ms=50, request_id=r1,
                        at=old_10d + 1.0, ttfc_ms=1000)
        t.end_request(r1, status="failed", reply="error: refused", ended_at=old_10d + 2.0, duration_ms=2000)

        # Request 2 (2 days ago, session s_mid, fast_path, voice, done)
        r2 = t.begin_request("s_mid", "Open Calculator", source="voice", transcript_raw="Open Calculator",
                             mode="fast_path", provider="claude-cli", model="claude-sonnet-5-5",
                             frontmost_app="Calculator", started_at=old_2d)
        t.record_transcript("s_mid", text="Open Calculator", kind="final", stt_model="Cohere Transcribe 2 Nano",
                            dbfs=-22.5, decode_ms=1.2, request_id=r2, at=old_2d)
        t.record_action("s_mid", "open_app", summary="Open Calculator", app="Calculator", via="fast_path",
                        outcome="ok", duration_ms=120, request_id=r2, at=old_2d + 0.2, ttfc_ms=200)
        t.end_request(r2, status="done", reply="Done: opened Calculator.", ended_at=old_2d + 0.4, duration_ms=400)

        # Request 3 (today, current session s_now, claude-cli, plan, voice, queued, done)
        r3 = t.begin_request("s_now", "Color this cat", source="voice", transcript_raw="Color this cat",
                             mode="plan", provider="claude-cli", model="claude-sonnet-5-5",
                             frontmost_app="Google Chrome", was_queued=True, started_at=now - 5)
        t.record_transcript("s_now", text="Color this cat", kind="final", stt_model="Cohere Transcribe 2 Nano",
                            dbfs=-25.0, decode_ms=0.8, request_id=r3, at=now - 5)
        t.record_transcript("s_now", text="", kind="dropped_quiet", stt_model="Cohere Transcribe 2 Nano",
                            dbfs=-43.2, decode_ms=None, request_id=None, at=now - 4)
        t.record_call("s_now", provider="claude-cli", model="claude-sonnet-5-5", purpose="plan",
                      ttft_ms=1200, total_ms=2400, input_tokens=10000, cached_input_tokens=7000,
                      output_tokens=500, thinking_tokens=100, request_id=r3, at=now - 4.5)
        t.record_action("s_now", "click", summary="Click Brush", app="Google Chrome", via="plan",
                        outcome="ok", duration_ms=90, settle_ms=60, request_id=r3, at=now - 3, ttfc_ms=1500)
        t.record_action("s_now", "key", summary="Press cmd+s", app="Google Chrome", via="plan",
                        outcome="held_allowed", duration_ms=400, settle_ms=50, request_id=r3, at=now - 2)
        t.record_action("s_now", "click", summary="Click Delete", app="Google Chrome", via="plan",
                        outcome="held_denied", error="user", duration_ms=300, request_id=r3, at=now - 1.5)
        t.record_action("s_now", "click", summary="Click Missing", app="Google Chrome", via="plan",
                        outcome="failed", error="check_failed", duration_ms=80, request_id=r3, at=now - 1, check_failed=True)
        t.end_request(r3, status="done", reply="Colored the cat.", ended_at=now - 0.5, duration_ms=4500)

        # Request 4 (today, current session s_now, directed, interrupted)
        r4 = t.begin_request("s_now", "Scroll down", source="typed", mode="directed",
                             provider="claude-cli", model="claude-sonnet-5-5",
                             frontmost_app="Google Chrome", started_at=now - 0.2)
        t.end_request(r4, status="interrupted", reply="stopped: user takeover", ended_at=now, duration_ms=200)

        # All-time rollups
        s_all = t.summary("all", session_id="s_now")
        tot = s_all["totals"]
        assert tot["requests"] == 4
        assert tot["completed"] == 2
        assert tot["failed"] == 1
        assert tot["interrupted"] == 1
        assert tot["model_calls"] == 2
        assert tot["actions"] == 6
        assert tot["actions_ok"] == 3        # 2 ok + 1 held_allowed
        assert tot["actions_failed"] == 1    # 1 failed
        assert tot["actions_refused"] == 2   # 1 refused + 1 held_denied
        assert tot["actions_held"] == 2      # 1 held_allowed + 1 held_denied
        assert tot["transcripts"] == 2
        assert tot["transcripts_dropped"] == 1
        assert tot["input_tokens"] == 12000
        assert tot["cached_input_tokens"] == 7500
        assert tot["uncached_input_tokens"] == 4500
        assert tot["output_tokens"] == 700
        assert tot["thinking_tokens"] == 150
        assert tot["total_tokens"] == 12700
        assert tot["cache_hit_rate"] == round(7500 / 12000, 4)
        assert tot["fast_path_pct"] == 0.5   # r2 (fast_path) + r4 (directed) out of 4
        assert tot["ttfc_p50_ms"] == 1000    # median([1000, 200, 1500])
        assert tot["ttft_p50_ms"] == 1100    # median([1000, 1200])
        assert tot["wall_p50_ms"] == 1200    # median([2000, 400, 4500, 200])

        assert [m["model"] for m in s_all["by_model"]] == ["claude-sonnet-5-5", "gpt-6.2-sol"]
        assert s_all["by_model"][0]["avg_ttft_ms"] == 1200
        assert s_all["by_app"][0] == {"app": "Google Chrome", "actions": 4, "requests": 2}
        click_row = next(a for a in s_all["by_action"] if a["action"] == "click")
        assert click_row == {"action": "click", "count": 4, "ok": 1, "failed": 1, "refused": 2}
        assert len(s_all["by_day"]) >= 2

        # Range filtering
        assert t.summary("7d", session_id="s_now")["totals"]["requests"] == 3
        assert t.summary("today", session_id="s_now")["totals"]["requests"] == 2
        assert t.summary("session", session_id="s_now")["totals"]["requests"] == 2
        assert t.summary("session", session_id=None)["totals"]["requests"] == 0

        # Request filtering, LIKE escaping, pagination
        assert t.list_requests(q="%_test")["total"] == 1
        assert t.list_requests(model="gpt-6.2-sol")["total"] == 1
        assert t.list_requests(status="done", source="voice")["total"] == 2
        page = t.list_requests(limit=2, offset=1)
        assert page["total"] == 4 and len(page["items"]) == 2
        assert t.get_request_detail(r3)["request"]["was_queued"] is True

        # Actions filtering (including parent instruction and convenience outcome='held')
        held_acts = t.list_actions(outcome="held")
        assert held_acts["total"] == 2
        assert all(it["instruction"] == "Color this cat" for it in held_acts["items"])
        assert t.list_actions(app="Safari", action="click", outcome="refused")["total"] == 1

        # Transcripts filtering
        assert t.list_transcripts(kind="dropped_quiet")["total"] == 1
        assert t.list_transcripts(kind="final", q="cat")["total"] == 1

        # CSV export across all 4 tables
        for tbl in telemetry.VALID_TABLES:
            csv_text = t.export_csv(tbl)
            rows = list(csv.reader(io.StringIO(csv_text)))
            assert len(rows) >= 2, f"empty csv for {tbl}"

        # Clear wipes everything
        t.clear()
        assert t.summary("all")["totals"]["requests"] == 0
        assert t.list_actions()["total"] == 0
        assert t.list_transcripts()["total"] == 0
    finally:
        t.close()


def test_today_by_hour_has_every_hour_so_far(monkeypatch):
    class Afternoon(telemetry.datetime.datetime):
        @classmethod
        def now(cls, tz=None):
            return cls(2026, 12, 23, 14, 30)

    monkeypatch.setattr(telemetry.datetime, "datetime", Afternoon)
    t = telemetry.Telemetry(":memory:")
    try:
        for hour, tokens in [(9, 100), (9, 50), (14, 7)]:
            t.record_call("s", input_tokens=tokens, at=Afternoon(2026, 12, 23, hour, 59).timestamp())
        hours = t.summary("today")["by_hour"]
        assert [h["hour"] for h in hours] == list(range(15))
        assert {h["hour"]: h["total_tokens"] for h in hours if h["total_tokens"]} == {9: 150, 14: 7}
        assert t.summary("7d")["by_hour"] == [] and t.summary("all")["by_hour"] == []
    finally:
        t.close()


def test_http_endpoints_and_auth(monkeypatch, tmp_path):
    """All 7 /telemetry/* routes honor schemas, filters, exports, DELETE, local_only, and MOONWALK_TOKEN."""
    db_path = tmp_path / "http_telemetry.db"
    monkeypatch.setattr(server, "HOME", tmp_path)
    (tmp_path / "server.log.1").write_text("old words")
    store = telemetry.Telemetry(db_path)

    async def scenario():
        app = server.make_app(server.ScriptedModel, telemetry_store=store)
        s = server.Session(None, server.ScriptedModel, telemetry_store=store)
        s.channel = FakeChannel()
        app[server.SESSIONS].add(s)

        rid = s.begin_telemetry_request("Open Notes", source="typed", mode="plan")
        s.record_model_call(provider="claude-cli", model="claude-sonnet-5-5", purpose="plan",
                            ttft_ms=500, total_ms=1100, input_tokens=4000, cached_input_tokens=2500,
                            output_tokens=200, thinking_tokens=50, reply_preview='{"done":true}', request_id=rid)
        s.record_action_event({"id": "c1", "action": "open_app", "app": "Notes"}, outcome="ok",
                              duration_ms=80, settle_ms=40, via="plan")
        s.record_transcript_event(text="Open Notes", kind="final", dbfs=-20.0, decode_ms=0.7, request_id=rid)
        s.end_telemetry_request(status="done", reply="Opened Notes", request_id=rid)

        async with TestClient(TestServer(app)) as c:
            # 1. Summary
            r = await c.get("/telemetry/summary?range=session")
            assert r.status == 200
            body = await r.json()
            assert body["range"] == "session"
            assert body["totals"]["requests"] == 1
            assert body["totals"]["total_tokens"] == 4200
            assert body["current_session"]["id"] == s.id
            assert body["current_session"]["total_tokens"] == 4200
            assert body["current_session"]["requests"] == 1
            assert body["current_session"]["model_calls"] == 1
            assert body["current_session"]["actions"] == 1

            # Invalid range -> 400
            assert (await c.get("/telemetry/summary?range=bogus")).status == 400

            # 2. List requests & 3. Request detail
            reqs = await (await c.get("/telemetry/requests?limit=10&q=Notes")).json()
            assert reqs["total"] == 1 and reqs["items"][0]["id"] == rid
            detail = await (await c.get(f"/telemetry/requests/{rid}")).json()
            assert detail["request"]["id"] == rid
            assert len(detail["model_calls"]) == 1
            assert len(detail["actions"]) == 1
            assert len(detail["transcripts"]) == 1
            assert (await c.get("/telemetry/requests/999999")).status == 404
            assert (await c.get("/telemetry/requests/notanint")).status == 400

            # 4. Actions & 5. Transcripts
            acts = await (await c.get("/telemetry/actions?app=Notes&outcome=ok")).json()
            assert acts["total"] == 1 and acts["items"][0]["instruction"] == "Open Notes"
            trs = await (await c.get("/telemetry/transcripts?kind=final&q=Notes")).json()
            assert trs["total"] == 1 and trs["items"][0]["dbfs"] == -20.0

            # 6. Export JSON & CSV
            exp_json = await (await c.get("/telemetry/export?format=json")).json()
            assert "exported_at" in exp_json and len(exp_json["requests"]) == 1 and len(exp_json["actions"]) == 1
            r_csv = await c.get("/telemetry/export?format=csv&table=actions")
            assert r_csv.status == 200 and r_csv.content_type == "text/csv"
            assert "Open Notes" in await r_csv.text()
            assert (await c.get("/telemetry/export?format=xml")).status == 400
            assert (await c.get("/telemetry/export?format=csv&table=nope")).status == 400

            # Origin / Host checks (providers.local_only)
            assert (await c.get("/telemetry/summary", headers={"Origin": "https://evil.example"})).status == 403
            assert (await c.get("/telemetry/summary", headers={"Host": "evil.example:8765"})).status == 403

            # MOONWALK_TOKEN auth check across endpoints
            monkeypatch.setenv("MOONWALK_TOKEN", "secret-tok-123")
            for method, path in [
                ("GET", "/telemetry/summary"),
                ("GET", "/telemetry/requests"),
                ("GET", f"/telemetry/requests/{rid}"),
                ("GET", "/telemetry/actions"),
                ("GET", "/telemetry/transcripts"),
                ("GET", "/telemetry/export"),
                ("DELETE", "/telemetry"),
            ]:
                assert (await c.request(method, path)).status == 403
                assert (await c.request(method, path, headers={"X-Moonwalk-Token": "wrong"})).status == 403

            # 7. DELETE /telemetry with valid token clears DB and resets live session counters
            r_del = await c.delete("/telemetry", headers={"X-Moonwalk-Token": "secret-tok-123"})
            assert r_del.status == 200 and await r_del.json() == {"ok": True}
            assert not (tmp_path / "server.log.1").exists()
            assert s.session_requests == 0 and s.session_calls == 0 and s.session_actions == 0 and s.session_input_tokens == 0
            assert s.channel.sent[-1]["type"] == "telemetry.updated"
            after = await (await c.get("/telemetry/summary", headers={"X-Moonwalk-Token": "secret-tok-123"})).json()
            assert after["totals"]["requests"] == 0 and after["current_session"]["requests"] == 0

            app[server.SESSIONS].clear()

    asyncio.run(scenario())


def test_e2e_capture_claude_plan_invalid_held_refused_and_tokens(monkeypatch, tmp_path):
    """ClaudeCLI captures invalid+correction calls, plan steps, held allowed/denied, refused nack & telemetry.updated."""
    monkeypatch.setattr(server, "SAFETY_HOLD_S", 0.5)
    monkeypatch.setattr(server, "SAFETY_ALLOW", False)
    s, _ = paced_session(monkeypatch, tmp_path, [
        "not json at all",  # invalid -> correction turn!
        '{"plan":[{"action":"click","target":"e1"},{"action":"click","target":"e5"}]}',  # e1 ok, e5 ("Send") held!
        '{"done":true,"message":"done after hold"}',
    ])
    # Replace default auto-ok client handler so we also test check_failed, held decision, and client refused nack.
    held_decisions = iter([True])

    def handle_msg(msg):
        if msg["type"] == "computer.plan":
            step = msg["steps"][0]
            s.on_message(json.dumps({"type": "plan.step_result", "plan_id": msg["plan_id"],
                                     "id": step["id"], "ok": True, "settle_ms": 45,
                                     "load": {"state": "done", "ms": 1840}, "frame_ms": 1900}))
            s.on_message(json.dumps({"type": "plan.completed", "plan_id": msg["plan_id"]}))
        elif msg["type"] == "computer.safety.started":
            allow = next(held_decisions, False)
            s.on_message(json.dumps({"type": "computer.safety.decision", "id": msg["id"], "allowed": allow}))
        elif msg["type"] == "computer.commands":
            cid = msg["commands"][0]["id"]
            s.on_message(json.dumps({"type": "computer.command.results", "id": cid, "ok": True}))

    def custom_send(raw):
        msg = json.loads(raw)
        s.channel.sent.append(msg)
        handle_msg(msg)
    s.channel.send = custom_send

    async def scenario():
        s.model.start()
        s.instruct("Click To and Send")
        await asyncio.wait_for(s.model_task, 10)
        # Also test a denied hold and a client-refused nack directly via run_command
        rid2 = s.begin_telemetry_request("Refusal test", source="typed", mode="plan")
        res_denied = await s.run_command({"action": "type", "text": "delete everything"}, None, via="plan")
        assert res_denied["reason"] == "safety"

        def refuse_send(raw):
            msg = json.loads(raw)
            s.channel.sent.append(msg)
            if msg["type"] == "computer.commands":
                s.on_message(json.dumps({"type": "computer.input.nack", "id": msg["commands"][0]["id"],
                                         "reason": "app_not_allowed", "detail": "Safari not allowed"}))
        s.channel.send = refuse_send
        res_refused = await s.run_command({"action": "click", "target": "e1"}, None, via="plan")
        assert res_refused["reason"] == "app_not_allowed"
        s.end_telemetry_request(status="failed", reply="stopped", request_id=rid2)
        await s.model.close()

    asyncio.run(scenario())

    reqs = s.telemetry.list_requests()
    assert reqs["total"] == 2
    r1 = next(r for r in reqs["items"] if r["instruction"] == "Click To and Send")
    detail = s.telemetry.get_request_detail(r1["id"])
    assert detail["request"]["status"] == "done"
    assert detail["request"]["planner_calls"] == 3  # invalid + correction + done
    assert detail["request"]["input_tokens"] > 0
    assert detail["request"]["output_tokens"] > 0
    assert detail["request"]["total_tokens"] == detail["request"]["input_tokens"] + detail["request"]["output_tokens"]
    assert detail["request"]["held_count"] == 1
    assert [c["status"] for c in detail["model_calls"]] == ["invalid", "ok", "ok"]
    assert [c["purpose"] for c in detail["model_calls"]] == ["plan", "correction", "plan"]
    assert [a["outcome"] for a in detail["actions"]] == ["ok", "held_allowed"]
    assert detail["actions"][0]["settle_ms"] == 45
    assert (detail["actions"][0]["load_ms"], detail["actions"][0]["frame_ms"]) == (1840, 1900)

    r2 = next(r for r in reqs["items"] if r["instruction"] == "Refusal test")
    d2 = s.telemetry.get_request_detail(r2["id"])
    assert [a["outcome"] for a in d2["actions"]] == ["held_denied", "refused"]
    assert "Safari not allowed" in d2["actions"][1]["error"]

    assert sent(s, "telemetry.updated")
    assert s.session_calls >= 3 and s.session_input_tokens + s.session_output_tokens > 0


def test_e2e_capture_codex_cli(monkeypatch, tmp_path):
    """CodexCLI records model_calls with provider='codex-cli' and exact Codex token usage."""
    log = tmp_path / "codex.jsonl"
    monkeypatch.setattr(codex_cli, "CODEX", [sys.executable, "-c", FAKE_SERVER])
    monkeypatch.setattr(codex_cli, "mcp_servers", lambda: [])
    monkeypatch.setenv("FAKE_LOG", str(log))
    monkeypatch.setenv("FAKE_REPLIES", json.dumps(['{"done":true,"message":"codex ok"}']))
    monkeypatch.setattr(server, "DIRECTED", False)

    s = server.Session(None, codex_cli.CodexCLI)
    s.channel = FakeChannel()
    s.on_message(json.dumps(MAIL))

    async def scenario():
        s.model.start()
        s.instruct("Check Mail")
        await asyncio.wait_for(s.model_task, 10)
        await s.model.close()

    asyncio.run(scenario())
    reqs = s.telemetry.list_requests()
    assert reqs["total"] == 1
    d = s.telemetry.get_request_detail(reqs["items"][0]["id"])
    assert d["request"]["provider"] == "codex-cli"
    assert d["request"]["model"] == "fake-codex"
    assert d["request"]["status"] == "done"
    assert len(d["model_calls"]) == 1
    call = d["model_calls"][0]
    assert call["provider"] == "codex-cli"
    assert call["input_tokens"] == 100 and call["cached_input_tokens"] == 90 and call["output_tokens"] == 9
    assert call["total_tokens"] == 109
    assert s.session_input_tokens == 100 and s.session_output_tokens == 9


def test_e2e_capture_fastpath_directed_and_stt_transcripts(monkeypatch, tmp_path):
    """Fast path, directed actions, and STT transcripts (final, filler, status_check, command, dropped_quiet) all record cleanly."""
    s, _ = paced_session(monkeypatch, tmp_path, [
        '{"done":true,"message":"queued planner done"}',
    ])
    s.allowed_apps, s.frontmost_app, s.ax_app = ["Calculator", "TextEdit", "Mail"], "Calculator", "Calculator"
    s.on_message(json.dumps({"type": "ax.snapshot", "app": "Calculator", "window": "Calculator", "elements": [
        {"id": "e1", "role": "AXButton", "name": "Swap", "frame": [0, 0, 9, 9], "enabled": True}]}))
    monkeypatch.setattr(local_voice, "CALC_WAIT_S", 0.05)
    monkeypatch.setattr(server, "DIRECTED", True)

    class FakeSTT:
        final_started = 100.0
        last_dbfs = -24.5
        last_decode_ms = 0.9
    s.stt = FakeSTT()

    async def scenario():
        s.model.start()
        # 1. Dropped quiet utterance
        s.on_dropped(-44.3, -37.0)
        # 2. Fast-path voice calculation
        s.stt.last_dbfs, s.stt.last_decode_ms = -21.2, 0.6
        s.on_final("Open Calculator and multiply 3 by 5.")
        await asyncio.sleep(0.25)
        # 3. Directed local shortcut (no model call)
        s.on_message(json.dumps({"type": "state_snapshot", "frontmost_app": "Mail"}))
        s.on_message(json.dumps(MAIL))
        s.instruct("copy", source="typed")
        await asyncio.wait_for(s.model_task, 5)
        # 4. Spoken command ("stop listening")
        s.stt.last_dbfs, s.stt.last_decode_ms = -26.0, 0.4
        s.on_final("Stop listening.")
        await s.model.close()

    asyncio.run(scenario())

    summary = s.telemetry.summary("all")
    assert summary["totals"]["transcripts_dropped"] == 1
    assert summary["totals"]["transcripts"] == 2  # final + command
    assert summary["totals"]["fast_path_pct"] == 1.0  # 1 fast_path + 1 directed, both planner_calls=0

    reqs = s.telemetry.list_requests()["items"]
    modes = {r["mode"] for r in reqs}
    assert modes == {"fast_path", "directed"}
    fp_req = next(r for r in reqs if r["mode"] == "fast_path")
    fp_detail = s.telemetry.get_request_detail(fp_req["id"])
    assert fp_detail["request"]["planner_calls"] == 0
    assert len(fp_detail["actions"]) >= 5 and all(a["via"] == "fast_path" for a in fp_detail["actions"])
    assert len(fp_detail["transcripts"]) == 1 and fp_detail["transcripts"][0]["dbfs"] == -21.2

    dir_req = next(r for r in reqs if r["mode"] == "directed")
    dir_detail = s.telemetry.get_request_detail(dir_req["id"])
    assert dir_detail["request"]["planner_calls"] == 0
    assert len(dir_detail["actions"]) == 1 and dir_detail["actions"][0]["via"] == "directed"

    trs = s.telemetry.list_transcripts()["items"]
    kinds = {tr["kind"] for tr in trs}
    assert kinds == {"dropped_quiet", "final", "command"}
    dropped_tr = next(tr for tr in trs if tr["kind"] == "dropped_quiet")
    assert dropped_tr["dbfs"] == -44.3
    assert dropped_tr["stt_model"] != ""


def test_e2e_capture_midtask_filler_status_check_queued_voice_and_check_failed(monkeypatch, tmp_path):
    """Mid-task voice filler/status_check, queued voice linkage, plan.check_failed, and memory commands all record."""
    import memory
    monkeypatch.setattr(memory, "PATH", str(tmp_path / "mem.db"))
    s, log = paced_session(monkeypatch, tmp_path, [
        '{"plan":[{"action":"click","target":"e1","check":{"contains":"nope"}}]}',
        '{"done":true,"message":"task 1 finished"}',
        '{"done":true,"message":"task 2 finished"}',
    ], delays={"0": 0.35})

    class FakeSTT:
        final_started = 100.0
        last_dbfs = -25.0
        last_decode_ms = 0.5
    s.stt = FakeSTT()

    # Fail the first plan step's check, then allow subsequent steps.
    def custom_send(raw):
        msg = json.loads(raw)
        s.channel.sent.append(msg)
        if msg["type"] == "computer.plan":
            step = msg["steps"][0]
            s.on_message(json.dumps({"type": "plan.check_failed", "plan_id": msg["plan_id"],
                                     "id": step["id"], "reason": "text not found", "settle_ms": 30}))
    s.channel.send = custom_send

    async def scenario():
        s.model.start()
        s.on_final("Draft a reply to Alice in Mail.")
        await wait_turns(log, 1)
        await asyncio.sleep(0.05)
        s.stt.last_dbfs, s.stt.last_decode_ms = -28.0, 0.3
        s.on_final("Okay, um...")
        s.stt.last_dbfs, s.stt.last_decode_ms = -23.0, 0.4
        s.on_final("What are you doing?")
        s.stt.last_dbfs, s.stt.last_decode_ms = -22.0, 0.7
        s.on_final("Also add Bob in Cc.")  # no app of its own, so it waits for task 1 (see parallel.py)
        await asyncio.wait_for(s.model_task, 10)
        # Also verify a memory command records as mode="memory"
        s.instruct("Remember my favorite editor is Neovim", source="typed")
        await asyncio.wait_for(s.model_task, 5)
        await s.model.close()

    asyncio.run(scenario())

    reqs = s.telemetry.list_requests()["items"]
    assert len(reqs) == 3
    r1 = next(r for r in reqs if "Draft a reply" in r["instruction"])
    r2 = next(r for r in reqs if "Bob in Cc" in r["instruction"])
    r3 = next(r for r in reqs if "Neovim" in r["instruction"])
    assert r1["was_queued"] is False and r1["check_failures"] == 1
    assert r2["was_queued"] is True and r2["source"] == "voice"
    assert r3["mode"] == "memory" and r3["status"] == "done" and "Neovim" in r3["reply"]

    d1 = s.telemetry.get_request_detail(r1["id"])
    assert len(d1["actions"]) == 1
    assert d1["actions"][0]["outcome"] == "failed" and "check_failed" in d1["actions"][0]["error"]
    assert {tr["kind"] for tr in d1["transcripts"]} == {"final", "filler", "status_check"}

    d2 = s.telemetry.get_request_detail(r2["id"])
    assert len(d2["transcripts"]) == 1 and d2["transcripts"][0]["text"] == "Also add Bob in Cc."
    assert d2["transcripts"][0]["dbfs"] == -22.0


def test_e2e_capture_api_model(monkeypatch, tmp_path):
    """APIModel (streaming HTTP) records provider, model, and token counts in telemetry."""
    import api
    from test_api import Service, serve

    monkeypatch.setattr(server, "DIRECTED", False)

    async def scenario():
        service = Service("openai", ['{"done":true,"message":"api ok"}'])
        remote = await serve(service)
        try:
            spec = {**api.APIS["openai"], "base": f"http://127.0.0.1:{remote.port}/v1"}
            s_api = server.Session(None, lambda sess: api.APIModel(sess, "openai", spec, "gpt-6.2-sol", "sk-test"))
            s_api.channel = FakeChannel()
            s_api.on_message(json.dumps(MAIL))
            s_api.model.start()
            s_api.instruct("Check inbox via API")
            await asyncio.wait_for(s_api.model_task, 10)
            await s_api.model.close()
        finally:
            await remote.close()

        return s_api.telemetry.summary("all")

    api_sum = asyncio.run(scenario())
    assert api_sum["totals"]["requests"] == 1 and api_sum["totals"]["model_calls"] == 1
    assert api_sum["by_model"][0]["provider"] == "openai"
    assert api_sum["totals"]["input_tokens"] == 100 and api_sum["totals"]["output_tokens"] == 9


class FullDisk:
    """Stands in for a sqlite3 connection on a full disk: every statement raises."""

    def execute(self, *args, **kwargs):
        import sqlite3
        raise sqlite3.OperationalError("database or disk is full")
    executemany = executescript = execute

    def close(self):
        pass


def test_writes_on_a_full_disk_do_not_raise(monkeypatch, capsys):
    import memory
    monkeypatch.setattr(memory, "_warned", {})
    store = telemetry.Telemetry(":memory:")
    store.db = FullDisk()
    rid = store.begin_request("s1", "play this video", frontmost_app="Google Chrome")
    assert rid is None
    assert store.record_call("s1", purpose="plan", request_id=rid) is None
    assert store.record_action("s1", "click", request_id=rid) is None
    assert store.record_transcript("s1", text="hi") is None
    store.update_request(1, status="done")
    store.end_request(1)
    store.update_call_status(1, "invalid")
    store.link_transcript(1, 1)
    store.record_action("s1", "click")  # the second failure within WARN_S prints nothing
    warned = [line for line in capsys.readouterr().out.splitlines() if line.startswith("warning:")]
    assert len(warned) == 8
    assert "warning: Telemetry.record_action failed, continuing without it: database or disk is full" in warned
    m = memory.Memory(":memory:")
    m.db = FullDisk()
    task = m.begin("play this video")
    m.end(task, "done", "ok")
    assert (task, m.notes(), m.lines("video"), m.tasks(), m.last_task(), m.note("I like jazz")) == (None, [], [], [], None, None)


def test_a_database_that_cannot_be_opened_falls_back_to_memory(tmp_path, capsys):
    import memory
    blocker = tmp_path / "file"
    blocker.write_text("not a folder")
    store = telemetry.Telemetry(str(blocker / "telemetry.db"))
    assert store.begin_request("s1", "x") == 1 and store.summary()["totals"]["requests"] == 1
    m = memory.Memory(str(blocker / "memory.db"))
    assert m.note("I like jazz")["text"] == "I like jazz" and not m.readable()
    assert capsys.readouterr().out.count("keeping this session's data in memory") == 2


def test_a_full_disk_never_stops_a_session(monkeypatch, tmp_path):
    """The live failure: every telemetry and memory write fails during plans, and a failed call stays in inflight."""
    import memory
    from test_plan import plan_session
    monkeypatch.setattr(claude_cli, "SETTLE_MAX_S", 0)
    monkeypatch.setattr(server, "DIRECTED", False)
    s = plan_session(monkeypatch, tmp_path, [
        {"plan": [{"action": "click", "target": "e1", "check": {"contains": "To"}}], "finish": "clicked To"},
        {"plan": [{"action": "click", "target": "e3", "check": {"contains": "Subject"}}], "finish": "clicked Subject"}])
    s.telemetry.db = FullDisk()
    s.memory = memory.Memory(":memory:")
    s.memory.db = FullDisk()

    async def go():
        s.model.start()
        try:
            await asyncio.wait_for(s.handle("click To"), 30)
            failed = asyncio.get_running_loop().create_future()
            failed.set_exception(__import__("sqlite3").OperationalError("database or disk is full"))
            s.model.inflight = failed  # an earlier call that failed must not fail the next one
            await asyncio.wait_for(s.handle("click Subject"), 30)
        finally:
            await s.model.close()
    asyncio.run(go())
    assert [m["text"] for m in s.channel.sent if m["type"] == "agent.message"] == ["clicked To", "clicked Subject"]
    assert [m["steps"][0]["target"] for m in s.channel.sent if m["type"] == "computer.plan"] == ["e1", "e3"]


def test_drain_survives_a_failed_instruction():
    import sqlite3

    class Flaky:
        def __init__(self, s):
            self.calls = []

        def start(self):
            pass

        async def close(self):
            pass

        async def on_text(self, text):
            self.calls.append(text)
            await asyncio.sleep(0.02)
            if len(self.calls) <= 2:  # also when it goes on once
                raise sqlite3.OperationalError("database or disk is full")
            server_session.send({"type": "agent.message", "text": "done " + text})

    server_session = s = server.Session(None, Flaky)
    s.channel = FakeChannel()
    s.channel.session = s

    async def go():
        s.instruct("play this video")
        s.instruct("open Notes")  # queued behind the first, which fails
        await s.model_task
    asyncio.run(go())
    assert s.model.calls == ["play this video", "play this video", "open Notes"]
    msgs = [m for m in s.channel.sent if m["type"] in ("agent.message", "agent.status")]
    assert any(m["type"] == "agent.status" and m["phase"] == "error" for m in msgs)
    assert [m["text"] for m in msgs if m["type"] == "agent.message"] == [
        "Something went wrong on my side, so I stopped.", "done open Notes"]


def test_a_short_model_name_counts_under_the_full_name_of_its_session():
    """Speech checks were stored as "sonnet" beside planner calls of the same model."""
    t = telemetry.Telemetry(":memory:")
    now = time.time()
    for sid, model, ttft, days in [("s1", "claude-sonnet-5-6", 1000, 2), ("s1", "sonnet", None, 0), ("s1", "claude-sonnet-5-6", 2000, 0),
                                   ("s2", "claude-sonnet-5-5", 500, 0), ("s2", "sonnet", None, 0), ("s3", "sonnet", None, 0)]:
        t.record_call(sid, provider="claude-cli", model=model, ttft_ms=ttft, input_tokens=10, output_tokens=1, at=now - days * 86400)
    rows = {m["model"]: (m["calls"], m["total_tokens"], m["avg_ttft_ms"]) for m in t.summary("all")["by_model"]}
    assert rows == {"claude-sonnet-5-6": (3, 33, 1500), "claude-sonnet-5-5": (2, 22, 500), "sonnet": (1, 11, None)}
    # Also when the call with the full name is older than the range.
    assert [m["calls"] for m in t.summary("today")["by_model"] if m["model"] == "claude-sonnet-5-6"] == [2]
    t.close()


def test_database_from_before_load_times_gets_the_columns(tmp_path):
    path = tmp_path / "telemetry.db"
    t = telemetry.Telemetry(path)
    t.db.execute("ALTER TABLE actions DROP COLUMN load_ms")
    t.db.execute("ALTER TABLE actions DROP COLUMN frame_ms")
    rid = t.begin_request("s", "old")
    t.db.execute("INSERT INTO actions (request_id, session_id, at) VALUES (?, 's', 1)", (rid,))
    t.close()
    for _ in range(2):  # the second open finds the columns
        t = telemetry.Telemetry(path)
        t.record_action("s", "click", request_id=rid, load_ms=700, frame_ms=20)
        t.close()
    t = telemetry.Telemetry(path)
    assert [(a["load_ms"], a["frame_ms"]) for a in t.get_request_detail(rid)["actions"]] == [(None, None), (700, 20), (700, 20)]
    t.close()
