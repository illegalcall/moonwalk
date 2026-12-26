import AppKit
import SwiftUI
import Testing
@testable import MoonwalkClient

private let sampleSummaryJSON = """
{
  "range": "all",
  "totals": {
    "requests": 42,
    "completed": 36,
    "failed": 2,
    "interrupted": 4,
    "model_calls": 61,
    "actions": 118,
    "actions_ok": 111,
    "actions_failed": 3,
    "actions_refused": 2,
    "actions_held": 2,
    "transcripts": 39,
    "transcripts_dropped": 4,
    "input_tokens": 412500,
    "cached_input_tokens": 248000,
    "uncached_input_tokens": 164500,
    "output_tokens": 18200,
    "thinking_tokens": 6400,
    "total_tokens": 430700,
    "cache_hit_rate": 0.601,
    "ttfc_p50_ms": 1451,
    "ttft_p50_ms": 1220,
    "wall_p50_ms": 3420,
    "fast_path_pct": 0.285
  },
  "current_session": {
    "id": "e0e6517a5396",
    "started_at": 1797634245.0,
    "provider": "claude-cli",
    "model": "claude-sonnet-5-5",
    "stt_model": "Cohere Transcribe 2 Nano",
    "requests": 12,
    "model_calls": 18,
    "actions": 31,
    "input_tokens": 102000,
    "cached_input_tokens": 64000,
    "output_tokens": 4900,
    "thinking_tokens": 1200,
    "total_tokens": 106900
  },
  "by_model": [
    {
      "provider": "claude-cli",
      "model": "claude-sonnet-5-5",
      "requests": 30,
      "calls": 52,
      "input_tokens": 350000,
      "cached_input_tokens": 210000,
      "output_tokens": 15000,
      "thinking_tokens": 5200,
      "total_tokens": 365000,
      "avg_ttft_ms": 1410
    }
  ],
  "by_purpose": [
    {"purpose": "plan", "calls": 40, "requests": 30, "errors": 1, "input_tokens": 400000, "output_tokens": 18000, "ttft_ms_avg": 1500},
    {"purpose": "judge", "calls": 21, "requests": 0, "errors": 0, "input_tokens": 12500, "output_tokens": 200, "ttft_ms_avg": null}
  ],
  "by_app": [
    {"app": "Google Chrome", "actions": 45, "requests": 14}
  ],
  "by_action": [
    {"action": "click", "count": 52, "ok": 50, "failed": 1, "refused": 1}
  ],
  "by_day": [
    {"day": "2026-12-19", "requests": 18, "actions": 54, "input_tokens": 180000, "output_tokens": 7500, "total_tokens": 187500}
  ]
}
"""

private let sampleRequestsJSON = """
{
  "total": 2,
  "items": [
    {
      "id": 42,
      "session_id": "e0e6517a5396",
      "started_at": 1797634820.38,
      "ended_at": 1797634826.98,
      "duration_ms": 6599,
      "source": "voice",
      "instruction": "Can you color this cat?",
      "transcript_raw": "Can you color this cat?",
      "status": "done",
      "mode": "plan",
      "provider": "claude-cli",
      "model": "claude-sonnet-5-5",
      "frontmost_app": "Google Chrome",
      "was_queued": false,
      "planner_calls": 1,
      "action_count": 3,
      "refused_count": 0,
      "held_count": 0,
      "check_failures": 0,
      "ttfc_ms": 4968,
      "ttft_ms": 4164,
      "input_tokens": 15010,
      "cached_input_tokens": 8152,
      "output_tokens": 657,
      "thinking_tokens": 424,
      "total_tokens": 15667,
      "reply": "Colored the cat yellow."
    },
    {
      "id": 43,
      "session_id": "e0e6517a5396",
      "started_at": 1797634830.0,
      "ended_at": null,
      "duration_ms": null,
      "source": "typed",
      "instruction": "Draw the rest of the body",
      "transcript_raw": null,
      "status": "running",
      "mode": "fast_path",
      "provider": null,
      "model": null,
      "frontmost_app": "Preview",
      "was_queued": true,
      "planner_calls": 0,
      "action_count": 2,
      "refused_count": 0,
      "held_count": 1,
      "check_failures": 0,
      "ttfc_ms": null,
      "ttft_ms": null,
      "input_tokens": 0,
      "cached_input_tokens": 0,
      "output_tokens": 0,
      "thinking_tokens": 0,
      "total_tokens": 0,
      "reply": null
    }
  ]
}
"""

private let sampleRequestDetailJSON = """
{
  "request": {
    "id": 42,
    "session_id": "e0e6517a5396",
    "started_at": 1797634820.38,
    "ended_at": 1797634826.98,
    "duration_ms": 6599,
    "source": "voice",
    "instruction": "Can you color this cat?",
    "transcript_raw": "Can you color this cat?",
    "status": "done",
    "mode": "plan",
    "provider": "claude-cli",
    "model": "claude-sonnet-5-5",
    "frontmost_app": "Google Chrome",
    "was_queued": false,
    "planner_calls": 1,
    "action_count": 3,
    "refused_count": 0,
    "held_count": 0,
    "check_failures": 0,
    "ttfc_ms": 4968,
    "ttft_ms": 4164,
    "input_tokens": 15010,
    "cached_input_tokens": 8152,
    "output_tokens": 657,
    "thinking_tokens": 424,
    "total_tokens": 15667,
    "reply": "Colored the cat yellow."
  },
  "model_calls": [
    {
      "id": 101,
      "request_id": 42,
      "session_id": "e0e6517a5396",
      "at": 1797634820.4,
      "provider": "claude-cli",
      "model": "claude-sonnet-5-5",
      "purpose": "plan",
      "ttft_ms": 4164,
      "total_ms": 5389,
      "input_tokens": 15010,
      "cached_input_tokens": 8152,
      "output_tokens": 657,
      "thinking_tokens": 424,
      "total_tokens": 15667,
      "status": "ok",
      "reply_preview": "{\\"plan\\":[{\\"action\\":\\"click\\"}]}"
    }
  ],
  "actions": [
    {
      "id": 201,
      "request_id": 42,
      "session_id": "e0e6517a5396",
      "at": 1797634825.35,
      "cmd_id": "c38",
      "action": "click",
      "summary": "Click Color in Google Chrome",
      "app": "Google Chrome",
      "target": "e68",
      "via": "plan",
      "outcome": "ok",
      "error": "",
      "duration_ms": 182,
      "settle_ms": 120
    }
  ],
  "transcripts": [
    {
      "id": 301,
      "request_id": 42,
      "session_id": "e0e6517a5396",
      "at": 1797634820.38,
      "text": "Can you color this cat?",
      "kind": "final",
      "stt_model": "Cohere Transcribe 2 Nano",
      "dbfs": -28.9,
      "decode_ms": 0.5
    }
  ]
}
"""

private let sampleActionsJSON = """
{
  "total": 2,
  "items": [
    {
      "id": 201,
      "request_id": 42,
      "session_id": "e0e6517a5396",
      "at": 1797634825.35,
      "cmd_id": "c38",
      "action": "click",
      "summary": "Click Color in Google Chrome",
      "app": "Google Chrome",
      "target": "e68",
      "via": "plan",
      "outcome": "ok",
      "error": "",
      "duration_ms": 182,
      "settle_ms": 120,
      "instruction": "Can you color this cat?"
    },
    {
      "id": 202,
      "request_id": 43,
      "session_id": "e0e6517a5396",
      "at": 1797634832.10,
      "cmd_id": "c39",
      "action": "click",
      "summary": "Click Send",
      "app": "Mail",
      "target": "e12",
      "via": "plan",
      "outcome": "held_denied",
      "error": "user denied",
      "duration_ms": null,
      "settle_ms": null,
      "instruction": "Send draft"
    }
  ]
}
"""

private let sampleTranscriptsJSON = """
{
  "total": 2,
  "items": [
    {
      "id": 301,
      "request_id": 42,
      "session_id": "e0e6517a5396",
      "at": 1797634820.38,
      "text": "Can you color this cat?",
      "kind": "final",
      "stt_model": "Cohere Transcribe 2 Nano",
      "dbfs": -28.9,
      "decode_ms": 0.5
    },
    {
      "id": 302,
      "request_id": null,
      "session_id": "e0e6517a5396",
      "at": 1797634829.10,
      "text": "",
      "kind": "dropped_quiet",
      "stt_model": "Cohere Transcribe 2 Nano",
      "dbfs": -38.4,
      "decode_ms": null
    }
  ]
}
"""

@MainActor private func filled(_ section: TelemetryModel.Section = .overview) throws -> TelemetryModel {
    let m = TelemetryModel()
    m.section = section
    m.summary = try decodeTelemetry(Data(sampleSummaryJSON.utf8))
    m.requests = try decodeTelemetry(Data(sampleRequestsJSON.utf8))
    m.selectedRequestId = 42
    m.selectedDetail = try decodeTelemetry(Data(sampleRequestDetailJSON.utf8))
    m.actions = try decodeTelemetry(Data(sampleActionsJSON.utf8))
    m.transcripts = try decodeTelemetry(Data(sampleTranscriptsJSON.utf8))
    return m
}

private func providers(current: String, available: Bool, reason: String = "") throws -> ProviderList {
    try JSONDecoder().decode(ProviderList.self, from: Data(#"""
    {"current":{"id":\#(current),"model":"sonnet"},"providers":[
      {"id":"claude-cli","title":"Claude","kind":"subscription","available":\#(available),"reason":"\#(reason)","model":"sonnet"},
      {"id":"openai","title":"OpenAI","kind":"api","available":false,"reason":"Add an API key","model":null}]}
    """#.utf8))
}

@MainActor @Test func usageDecodesWhatTheServerSends() throws {
    let m = try filled(), s = try #require(m.summary)
    #expect(s.totals.requests == 42 && s.totals.totalTokens == 430_700 && s.totals.uncachedInputTokens == 164_500)
    #expect(s.totals.ttfcP50Ms == 1451 && s.totals.ttftP50Ms == 1220 && s.totals.fastPathPct == 0.285)
    #expect(s.currentSession?.totalTokens == 106_900 && s.currentSession?.sttModel == "Cohere Transcribe 2 Nano")
    #expect(s.byModel[0].avgTtftMs == 1410 && s.byModel[0].thinkingTokens == 5200 && s.byDay[0].day == "2026-12-19")
    #expect(s.byPurpose.map(\.purpose) == ["plan", "judge"] && s.byPurpose[0].errors == 1 && s.byPurpose[1].ttftMsAvg == nil)
    // 61 calls in all, 52 of them by Claude: the box of the connected agent says where the rest is.
    #expect(s.others(than: "claude-cli") == "The totals also include 9 calls by other agents.")
    var all = s
    all.byModel[0].calls = 60
    #expect(all.others(than: "claude-cli") == "The totals also include 1 call by other agents.")
    all.byModel[0].calls = 61
    #expect(all.others(than: "claude-cli") == nil)
    let requests = try #require(m.requests?.items), detail = try #require(m.selectedDetail)
    #expect(requests[0].uncachedInputTokens == 6858 && requests[0].thinkingTokens == 424 && requests[0].duration == "6.6 s")
    #expect(requests[1].wasQueued && requests[1].duration == "In progress" && requests[1].reply == nil)
    #expect(detail.modelCalls[0].replyPreview == #"{"plan":[{"action":"click"}]}"# && detail.transcripts.count == 1)
    #expect(detail.copyText == "Can you color this cat?\n\nColored the cat yellow.\n\nClick Color in Google Chrome (ok)")
    #expect(m.actions?.items[1].outcome == "held_denied" && m.transcripts?.items[1].decodeMs == nil)
}

@Test func telemetryFormattingHelpers() {
    #expect(formatTokens(-10) == "0")
    #expect(formatTokens(0) == "0")
    #expect(formatTokens(657) == "657")
    #expect(formatTokens(1_000) == "1.0k")
    #expect(formatTokens(1_250) == "1.3k")
    #expect(formatTokens(15_667) == "15.7k")
    #expect(formatTokens(99_950) == "100k")
    #expect(formatTokens(430_700) == "431k")
    #expect(formatTokens(1_240_000) == "1.2M")

    #expect(formatCount(0) == "0")
    #expect(formatCount(42) == "42")
    #expect(formatCount(430_700) == "430,700")
    #expect(formatCount(1_234_567) == "1,234,567")

    #expect(formatPercent(nil) == "-")
    #expect(formatPercent(0.0) == "0%")
    #expect(formatPercent(0.601) == "60%")
    #expect(formatPercent(0.285) == "29%")
    #expect(formatPercent(1.5) == "100%")

    #expect(formatOptionalDuration(ms: nil) == "-")
    #expect(formatOptionalDuration(ms: 310) == "310 ms")
    #expect(formatOptionalDuration(ms: 1240) == "1.2 s")
    #expect(formatOptionalDuration(ms: 64_000) == "1 min 4 s")

    #expect(formatDecodeMs(nil) == "-")
    #expect(formatDecodeMs(0.5) == "0.5 ms")
    #expect(formatDecodeMs(142.4) == "142 ms")

    #expect(formatDbfs(nil) == "-")
    #expect(formatDbfs(-28.9) == "-28.9 dB")

    #expect(formatDayLabel("2026-12-19") == "Dec 19")
    #expect(formatDayLabel("2026-01-05") == "Jan 5")
    #expect(formatDayLabel("custom") == "custom")

    let now = Date(timeIntervalSince1970: 1_800_000_000)
    #expect(formatUptime(since: nil, now: now) == "-")
    #expect(formatUptime(since: now.timeIntervalSince1970 - 42, now: now) == "42 s")
    #expect(formatUptime(since: now.timeIntervalSince1970 - 845, now: now) == "14 min 5 s")
    #expect(formatUptime(since: now.timeIntervalSince1970 - 8100, now: now) == "2 h 15 min")

    #expect(telemetryQueryPath("/telemetry/summary", params: [("range", "7d"), ("q", "")]) == "/telemetry/summary?range=7d")
    #expect(telemetryQueryPath("/telemetry/requests", params: [("q", "color cat"), ("status", "done")]) == "/telemetry/requests?q=color%20cat&status=done")

    #expect(outcomeLabel("ok") == "Done" && outcomeLabel("held_allowed") == "Allowed" && outcomeLabel("held_denied") == "You said no")
    #expect(transcriptKindLabel("dropped_quiet") == "Too quiet" && transcriptKindLabel("final") == "Heard")
    #expect(transcriptKindLabel("heard_no") == "Not for moonwalk" && purposeLabel("judge") == "Speech checks")
    #expect(purposeLabel("plan") == "Planning" && purposeLabel("compact") == "Shortening" && purposeLabel("hybrid_fast") == "Hybrid Fast")
    #expect(formatModelName("claude-sonnet-5-6") == "Sonnet 5.6" && formatModelName("sonnet") == "Sonnet")
    #expect(formatModelName("claude-newname-7-20270101") == "Newname 7" && formatModelName("claude-3-5-sonnet-20241022") == "Sonnet 3.5")
    #expect(formatModelName("gemma-4-e2b") == "Gemma 4 E2B" && formatModeLabel("fast_path") == "Fast path" && formatModeLabel("") == nil)
    #expect(actionIcon("click") == "cursorarrow.click" && actionIcon("open_app") == "app.badge")
}

@MainActor @Test func connectedAgentIsReadFromTheProviderList() throws {
    let app = AppModel(defaults: TestDefaults())
    #expect(app.agent.text == "The server is not running." && app.agent.connected == false)
    app.server = .ready(port: 1)
    #expect(app.agent.connected == nil)
    app.providers = try providers(current: #""claude-cli""#, available: true)
    #expect(app.agent == AgentStatus(id: "claude-cli", title: "Claude", model: "Sonnet", text: "Connected", connected: true))
    app.providers!.current.name = "Sonnet 5.6"
    #expect(app.agent.model == "Sonnet 5.6")
    app.providers = try providers(current: #""claude-cli""#, available: false, reason: "Run claude auth login")
    #expect(app.agent.text == "Run claude auth login" && app.agent.connected == false)
    app.providers = try providers(current: "null", available: true)
    #expect(app.agent.id == nil && app.agent.connected == false)
}

private let fakeTelemetryServer = """
import http.server, json, os, sys, threading, time, urllib.parse

STATE = {
    "summary": json.loads(r'''\(sampleSummaryJSON)'''),
    "requests": json.loads(r'''\(sampleRequestsJSON)'''),
    "detail": json.loads(r'''\(sampleRequestDetailJSON)'''),
    "actions": json.loads(r'''\(sampleActionsJSON)'''),
    "transcripts": json.loads(r'''\(sampleTranscriptsJSON)'''),
    "last_paths": [],
}

class H(http.server.BaseHTTPRequestHandler):
    def _auth(self):
        if self.headers.get("X-Moonwalk-Token") != os.environ["MOONWALK_TOKEN"]:
            self.send_response(403); self.end_headers()
            self.wfile.write(b'{"type":"error","message":"bad token"}')
            return False
        return True

    def do_GET(self):
        if not self._auth(): return
        STATE["last_paths"].append(self.path)
        u = urllib.parse.urlsplit(self.path)
        qs = urllib.parse.parse_qs(u.query)
        if u.path == "/health":
            self._json({"ok": True})
        elif STATE.get("fail"):
            self.send_response(500); self.end_headers()
            self.wfile.write(b'{"message":"Could not load."}')
        elif u.path == "/telemetry/summary":
            if qs["range"] == ["today"]: time.sleep(0.4)
            out = dict(STATE["summary"], range=qs.get("range", ["all"])[0])
            self._json(out)
        elif u.path == "/telemetry/requests":
            self._json(STATE["requests"])
        elif u.path == "/telemetry/requests/42":
            self._json(STATE["detail"])
        elif u.path == "/telemetry/actions":
            self._json(STATE["actions"])
        elif u.path == "/telemetry/transcripts":
            self._json(STATE["transcripts"])
        elif u.path == "/telemetry/export":
            if qs["format"] == ["csv"]:
                self.send_response(200); self.send_header("Content-Type", "text/csv"); self.end_headers()
                self.wfile.write(b"id,action,outcome\\n201,click,ok\\n")
            else:
                self._json({"exported_at": 1797634900})
        elif u.path == "/paths":
            self._json([p for p in STATE["last_paths"] if p.startswith("/telemetry")])
        elif u.path == "/fail":
            STATE["fail"] = True
            self._json({"ok": True})
        else:
            self.send_response(404); self.end_headers()

    def do_DELETE(self):
        if not self._auth(): return
        if self.path == "/telemetry":
            STATE["summary"] = {"range": "all", "totals": {k: 0 for k in STATE["summary"]["totals"]}, "current_session": None, "by_model": [], "by_purpose": [], "by_app": [], "by_action": [], "by_day": []}
            STATE["requests"] = {"total": 0, "items": []}
            STATE["actions"] = {"total": 0, "items": []}
            STATE["transcripts"] = {"total": 0, "items": []}
            self._json({"ok": True})
        else:
            self.send_response(404); self.end_headers()

    def _json(self, obj):
        self.send_response(200); self.send_header("Content-Type", "application/json"); self.end_headers()
        self.wfile.write(json.dumps(obj).encode())

    def log_message(self, *a): pass

def bye(): sys.stdin.read(); os._exit(0)
threading.Thread(target=bye, daemon=True).start()
http.server.ThreadingHTTPServer(("127.0.0.1", int(os.environ["MOONWALK_PORT"])), H).serve_forever()
"""

@MainActor @Test func usageLoadsOnlyTheOpenSectionAndNothingWhileClosed() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "mw-usage-\(UUID())")
    defer { try? FileManager.default.removeItem(at: dir) }
    let server = ServerSupervisor(source: FileManager.default.temporaryDirectory, support: dir,
                                  command: ["/usr/bin/python3", "-c", fakeTelemetryServer])
    defer { server.stopAndWait() }
    server.start()
    var port = 0
    #expect(await until { if case .ready(let p) = server.state { port = p; return true }; return false })
    let api = ServerAPI(port: port, token: server.token)
    func paths() async throws -> [String] { try await api.call("GET", "/paths") }

    let app = AppModel(defaults: TestDefaults()), model = app.telemetry
    model.range = .all
    await model.refresh()
    #expect(model.error == "The server is not running." && model.summary == nil)
    model.api = api
    await model.refreshIfVisible()
    model.receivedLiveUpdate()
    try await Task.sleep(for: .milliseconds(700))
    #expect(try await paths().isEmpty)

    // Several updates make one refresh; closing the window drops the one that waits.
    model.windowVisible = true
    for _ in 0..<5 { model.receivedLiveUpdate() }
    for _ in 0..<50 where model.summary == nil { try await Task.sleep(for: .milliseconds(100)) }
    #expect(try await paths() == ["/telemetry/summary?range=all"] && model.error == nil)
    model.receivedLiveUpdate()
    model.windowVisible = false
    try await Task.sleep(for: .milliseconds(700))
    #expect(try await paths().count == 1)

    // Each section loads its own list, with its filters.
    (model.section, model.requestQuery, model.requestSource) = (.requests, "color cat", "voice")
    await model.refresh()
    #expect(model.selectedRequestId == 42 && model.selectedDetail?.modelCalls.count == 1)
    #expect(try await paths().suffix(3) == ["/telemetry/summary?range=all",
                                            "/telemetry/requests?limit=50&range=all&q=color%20cat&source=voice", "/telemetry/requests/42"])
    (model.section, model.actionApp) = (.actions, "Mail")
    await model.refresh()
    #expect(try await paths().last == "/telemetry/actions?limit=100&range=all&app=Mail" && model.actions?.total == 2)
    #expect(model.availableApps == ["Google Chrome", "Mail"] && model.availableActionTypes == ["click"])
    (model.section, model.transcriptKind) = (.transcripts, "final")
    await model.refresh()
    #expect(try await paths().last == "/telemetry/transcripts?limit=100&range=all&kind=final" && model.transcripts?.total == 2)

    // Older rows come on a click. A request opened from the Tasks page stays open without the filters, also when it is not in the list.
    model.showOlder()
    await model.refresh()
    #expect(try await paths().contains("/telemetry/transcripts?limit=200&range=all&kind=final"))
    #expect(model.hasOlder(100, of: 101) && !model.hasOlder(2, of: 2) && !model.hasOlder(500, of: 900))
    model.showRequest(7)
    await model.refresh()
    #expect(model.selectedRequestId == 7)
    #expect(try await paths().suffix(2) == ["/telemetry/requests?limit=50&range=all", "/telemetry/requests/7"])
    model.requestSource = "voice"
    await model.refresh()
    #expect(model.selectedRequestId == 42)

    // A slow answer for the range chosen before does not replace the newer one.
    model.section = .overview
    model.range = .today
    let slow = Task { await model.refresh() }
    try await Task.sleep(for: .milliseconds(100))
    model.range = .week
    await model.refresh()
    await slow.value
    #expect(model.summary?.range == "7d")

    #expect(String(decoding: try await model.exportData(format: "json"), as: UTF8.self).contains("exported_at"))
    #expect(String(decoding: try await model.exportData(format: "csv", table: "actions"), as: UTF8.self).contains("201,click,ok"))
    app.chat.messages = [ChatMessage(role: .user, text: "Hello")]
    var clears = 0
    model.clearLog = { clears += 1 }
    await model.clearAll()
    #expect(clears == 1 && app.chat.messages.isEmpty && app.chat.thread.isEmpty)
    #expect(model.summary?.totals.requests == 0 && model.requests == nil && model.selectedDetail == nil && model.notice == "The history is cleared")
    let _: Ignored = try await api.call("GET", "/fail")
    await model.refresh()
    #expect(model.error == "Could not load." && model.summary != nil && !model.isLoading)
}

@MainActor @Test func usageWindowRendersEverySectionEmptyAndFilled() throws {
    let app = AppModel(defaults: TestDefaults())
    app.server = .ready(port: 1)
    app.providers = try providers(current: #""claude-cli""#, available: true)
    for section in TelemetryModel.Section.allCases {
        let empty = TelemetryModel()
        empty.section = section
        for model in [empty, try filled(section)] {
            let host = NSHostingView(rootView: UsagePage(model: model, app: app))
            host.frame = CGRect(x: 0, y: 0, width: 980, height: 680)
            host.layoutSubtreeIfNeeded()
            // Everything fits in the smallest window.
            let page = CGSize(width: MainView.minSize.width - Look.Window.sidebarWidth - Look.Window.pageInset, height: MainView.minSize.height - 2 * Look.Window.pageInset)
            let small = NSHostingController(rootView: UsagePage(model: model, app: app)).sizeThatFits(in: page)
            #expect(small.width <= page.width && small.height <= page.height, "\(section) needs \(small)")
        }
    }
}

@MainActor @Test func menuAndSettingsLeadToTheUsageWindowAndBack() throws {
    let dir = FileManager.default.temporaryDirectory
    let c = AppController(source: dir, defaults: TestDefaults(), environment: ["MOONWALK_SUPPORT_DIR": dir.appending(path: "mw-usage-menu-\(UUID())").path])
    let menu = NSMenu()
    c.menuNeedsUpdate(menu)
    let item = try #require(menu.items.first { $0.title == "Agents & Usage…" })
    #expect(item.keyEquivalent == "a" && item.keyEquivalentModifierMask == [.command, .shift])
    #expect(item.action == #selector(AppController.telemetryItem) && item.target === c)
    let titles = menu.items.map(\.title), memory = try #require(menu.items.first { $0.title == "Memory…" })
    #expect(titles.firstIndex(of: "Memory…") == titles.firstIndex(of: "Tasks…").map { $0 + 1 } && memory.action == #selector(AppController.memoryItem) && memory.target === c)
}

/// The right-click menu of the floating mic, read without opening it.
@MainActor @Test func theMicsMenuLeadsToTasksAndMemory() throws {
    var opened: [String] = []
    var actions = IslandActions()
    actions.tasks = { opened.append("tasks") }
    actions.memory = { id, edit in opened.append(id == nil && !edit ? "memory" : "note") }
    (actions.telemetry, actions.settings, actions.chat) = ({}, {}, { _ in })
    let model = IslandModel()
    (model.state.status, model.micBlocked) = (.connected, false)
    let host = NSHostingView(rootView: IslandView(model: model, actions: actions))
    let w = NSWindow(contentRect: CGRect(origin: .zero, size: host.fittingSize), styleMask: .borderless, backing: .buffered, defer: false)
    w.isReleasedWhenClosed = false
    w.contentView = host
    host.layoutSubtreeIfNeeded()
    let centre = CGPoint(x: host.bounds.midX, y: host.bounds.midY)
    let click = try #require(NSEvent.mouseEvent(with: .rightMouseDown, location: centre, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    let menu = try #require((host.hitTest(centre) ?? host).menu(for: click) ?? host.menu(for: click))
    menu.delegate?.menuNeedsUpdate?(menu)
    #expect(menu.items.map(\.title) == ["Type…", "Tasks…", "Memory…", "Agents & Usage…", "Chat…", "Settings…"])
    for title in ["Tasks…", "Memory…"] { menu.performActionForItem(at: menu.indexOfItem(withTitle: title)) }
    #expect(opened == ["tasks", "memory"])
}

/// A click on the Dock icon opens Chat when no window is open.
@MainActor @Test func theDockIconOpensChat() {
    let dir = FileManager.default.temporaryDirectory
    let c = AppController(source: dir, defaults: TestDefaults(), environment: ["MOONWALK_SUPPORT_DIR": dir.appending(path: "mw-dock-\(UUID())").path])
    c.model.onboarded = true
    var opened: [String?] = []
    c.model.chat.open = { artifact, focus in opened.append(focus ? artifact ?? "chat" : nil) }
    c.island.panel.alphaValue = 0
    defer { c.island.hide() }
    #expect(c.applicationShouldHandleReopen(NSApplication.shared, hasVisibleWindows: true) && opened == ["chat"])
}

@MainActor @Test func theMenuOffersEveryModelOfTheAgent() throws {
    let dir = FileManager.default.temporaryDirectory
    let c = AppController(source: dir, defaults: TestDefaults(), environment: ["MOONWALK_SUPPORT_DIR": dir.appending(path: "mw-model-menu-\(UUID())").path])
    let menu = NSMenu()
    c.menuNeedsUpdate(menu)
    #expect(!menu.items.contains { $0.title == "Model" })
    c.model.providers = try providers(current: #""claude-cli""#, available: true)
    c.model.models["claude-cli"] = ModelList(models: [
        .init(id: "opus", name: "Opus 5.6", description: "For hard work"), .init(id: "sonnet", name: "Sonnet 5.6", description: "For most work"),
        .init(id: "claude-opus-4-6", name: "Opus 4.6", description: "", more: true)], current: "sonnet")
    c.menuNeedsUpdate(menu)
    let items = try #require(menu.items.first { $0.title == "Model" }?.submenu).items
    #expect(items.map(\.title) == ["Opus 5.6", "Sonnet 5.6", "", "More models"] && items.prefix(2).map(\.state) == [.off, .on])
    #expect(items[0].subtitle == "For hard work" && items[0].representedObject as? [String] == ["claude-cli", "opus"] && items[0].target === c)
    #expect(items[3].submenu?.items.map(\.title) == ["Opus 4.6"])
}

@MainActor @Test func aLongListIsSearchedInSettingsAndTheMenuHasTheUsedModels() throws {
    let list = ModelList(models: [.init(id: "lab/used-1", name: "Used 1", description: "", used: true), .init(id: "lab/inkling-4", name: "Lab: Inkling 4", description: "Reads pictures")]
        + (1...30).map { .init(id: "other/m\($0)", name: "Model \($0)", description: "") }, current: "other/m3")
    #expect(list.long && !ModelList(models: Array(list.models.prefix(20))).long)
    #expect(list.matching(" ") == list.models && list.matching("4 INKLING").map(\.id) == ["lab/inkling-4"])
    #expect(list.matching("lab/").map(\.id) == ["lab/used-1", "lab/inkling-4"] && list.matching("pictures").count == 1 && list.matching("inkling 5").isEmpty)

    let dir = FileManager.default.temporaryDirectory
    let c = AppController(source: dir, defaults: TestDefaults(), environment: ["MOONWALK_SUPPORT_DIR": dir.appending(path: "mw-long-menu-\(UUID())").path])
    c.model.providers = try providers(current: #""claude-cli""#, available: true)
    c.model.models["claude-cli"] = list
    let menu = NSMenu()
    c.menuNeedsUpdate(menu)
    let items = try #require(menu.items.first { $0.title == "Model" }?.submenu).items
    #expect(items.map(\.title) == ["Used 1", "Model 3", "", "All models…"] && items.prefix(2).map(\.state) == [.off, .on])
    #expect(items[3].action == #selector(AppController.modelsItem) && items[3].target === c)
}

@Test func aRefusedModelIsSaidInTheIsland() {
    var s = LauncherState()
    s.received("provider.changed", ["id": "claude-cli", "model": "sonnet"])
    #expect(s.handoffNotice == nil)
    s.received("provider.changed", ["id": "claude-cli", "model": "sonnet", "problem": "Claude did not accept opus, so Sonnet 5.6 stays in use."])
    #expect(s.handoffNotice == "Claude did not accept opus, so Sonnet 5.6 stays in use.")
}
