import Foundation
import Security

/// Decides when to start the server again after it ended by itself.
struct RestartPolicy {
    var failures = 0

    /// Seconds to wait before the next start, nil to give up: after five runs in a row shorter than a minute.
    mutating func ended(ranFor seconds: Double) -> Double? {
        failures = seconds >= 60 ? 1 : failures + 1
        return failures > 5 ? nil : min(pow(2, Double(failures - 1)), 30)
    }
}

/// Starts the Python server, waits until it answers, and starts it again when it ends by itself.
@MainActor public final class ServerSupervisor {
    /// `offline`: the packages wait for the internet connection and go on by themselves.
    public enum State: Equatable, Sendable { case stopped, installing, offline, starting, ready(port: Int), failed(String) }
    public private(set) var state = State.stopped { didSet { if state != oldValue { onState?(state) } } }
    public var onState: ((State) -> Void)?
    /// Added to the server's environment at each start.
    public var environment: [String: String] = [:]
    public let token: String
    public nonisolated let logFile: URL

    let source: URL
    let support: URL
    /// Replaces `python server.py`, and without `install` the installing too, for tests.
    let command: [String]?
    /// Replaces uv, for tests.
    let install: [String]?
    /// Whether the place the packages come from answers. Any answer counts.
    var online: @MainActor () async -> Bool = {
        (try? await URLSession(configuration: .ephemeral).data(for: URLRequest(url: URL(string: "https://files.pythonhosted.org")!, timeoutInterval: 10))) != nil
    }
    var policy = RestartPolicy()
    var installs = RestartPolicy()
    var process: Process?
    var stdin: Pipe?
    var wanted = false
    /// Tells callbacks of an earlier start that they are stale.
    var run = 0

    public init(source: URL, support: URL, command: [String]? = nil, install: [String]? = nil) {
        (self.source, self.support, self.command, self.install) = (source, support, command, install)
        logFile = support.appending(path: "server.log")
        var bytes = [UInt8](repeating: 0, count: 24)
        precondition(SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess)
        // A test that talks to the server too (inject_speech.py) sets its own.
        token = ProcessInfo.processInfo.environment["MOONWALK_TOKEN"] ?? bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// A GUI app gets a bare PATH, without the places uv and the agent CLIs are installed in.
    nonisolated static func searchPath(home: String, inherited: String?) -> String {
        var dirs = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "\(home)/.bun/bin", "\(home)/.npm-global/bin"]
        for d in (inherited ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init) where !dirs.contains(d) { dirs.append(d) }
        return dirs.joined(separator: ":")
    }

    nonisolated static func find(_ tool: String, path: String) -> String? {
        path.split(separator: ":").map { "\($0)/\(tool)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// The uv inside the app, else the one of this Mac. The one inside also gets its own Python, and keeps all in `support`.
    nonisolated static func uv(path: String, app: URL, support: URL) -> (program: String, environment: [String: String])? {
        guard let inside = find("uv", path: app.appending(path: "Contents/Helpers").path) else { return find("uv", path: path).map { ($0, [:]) } }
        return (inside, ["UV_PYTHON_PREFERENCE": "only-managed", "UV_PYTHON": "3.14", "UV_PYTHON_INSTALL_DIR": support.appending(path: "python").path,
                         "UV_CACHE_DIR": support.appending(path: "uv-cache").path])
    }

    nonisolated static func freePort() -> Int? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { Darwin.close(fd) }
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET)
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &a) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) == 0 && getsockname(fd, $0, &len) == 0 }
        }
        return ok ? Int(UInt16(bigEndian: a.sin_port)) : nil
    }

    public func start() {
        guard !wanted else { return }
        wanted = true
        (policy, installs) = (RestartPolicy(), RestartPolicy())
        launch()
    }

    /// Applies a changed `environment`.
    public func restart() {
        stop()
        start()
    }

    /// Asks the server to end and kills it after 3 s.
    public func stop() {
        wanted = false
        run += 1
        if let p = process, p.isRunning {
            p.interrupt()
            let pid = p.processIdentifier
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { if p.isRunning { kill(pid, SIGKILL) } }
        }
        (process, stdin) = (nil, nil)
        state = .stopped
    }

    /// Waits for the process to end, for use while the app quits.
    public func stopAndWait() {
        let p = process
        stop()
        let end = Date().addingTimeInterval(3.5)
        while p?.isRunning == true, Date() < end { usleep(20_000) }
    }

    private func launch() {
        run += 1
        let path = Self.searchPath(home: NSHomeDirectory(), inherited: ProcessInfo.processInfo.environment["PATH"])
        do {
            try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: support.path)
        } catch {
            return state = .failed("Cannot create \(support.path): \(error.localizedDescription)")
        }
        rename(logFile.path, logFile.path + ".1")  // the last run's log shows why it failed
        if let command, install == nil { return serve(command, path) }
        guard let uv = install.map({ ($0[0], [:]) }) ?? Self.uv(path: path, app: Bundle.main.bundleURL, support: support) else {
            return state = .failed("uv is not installed. Install it from https://docs.astral.sh/uv and try again.")
        }
        state = .installing
        let venv = support.appending(path: "venv")
        // Takes under a second when the packages are already there.
        let environment = uv.environment.merging(["PATH": path, "UV_PROJECT_ENVIRONMENT": venv.path]) { _, b in b }
        spawn(install ?? [uv.program, "sync", "--frozen", "--no-dev", "--project", source.path], environment) { [weak self] status in
            guard let self else { return }
            guard status == 0 else {
                self.process = nil
                return self.installAgain()
            }
            self.serve(self.command ?? [venv.appending(path: "bin/python").path, "server.py"], path)
        }
    }

    /// Installing failed: waits for the connection when it is gone, else tries a few times more and then says why.
    private func installAgain() {
        let id = run
        Task {
            if await online() {
                guard run == id else { return }
                guard let delay = installs.ended(ranFor: 0) else { return state = .failed("Could not get the parts moonwalk needs. \(installError())") }
                try? await Task.sleep(for: .seconds(delay))
            } else {
                guard run == id else { return }
                state = .offline
                installs = RestartPolicy()
                var pause = 1
                repeat {
                    try? await Task.sleep(for: .seconds(pause))
                    guard run == id else { return }
                    pause = min(2 * pause, 30)
                } while await !online()
            }
            if run == id { launch() }
        }
    }

    private func serve(_ command: [String], _ path: String) {
        guard let port = Self.freePort() else { return state = .failed("No free local port") }
        state = .starting
        let began = Date()
        let env = ["PATH": path, "PYTHONUNBUFFERED": "1", "PYTHONPYCACHEPREFIX": support.appending(path: "pycache").path, "MOONWALK_PORT": "\(port)", "MOONWALK_TOKEN": token,
                   "MOONWALK_EXIT_WITH_STDIN": "1",
                   "MOONWALK_HOME": support.path, "MOONWALK_MEMORY": support.appending(path: "memory.db").path,
                   "MOONWALK_PROVIDERS_FILE": support.appending(path: "providers.json").path, "MOONWALK_SAFETY_HOLD_S": "60", "MOONWALK_SAFETY_DEFAULT": "deny", "MOONWALK_REVIEW": "off", "MOONWALK_PLUGINS": source.appending(path: "plugins").path].merging(environment) { _, b in b }
        let id = run
        spawn(command, env) { [weak self] status in
            guard let self else { return }
            log("server ended with status \(status)")
            (self.process, self.stdin) = (nil, nil)
            guard let delay = self.policy.ended(ranFor: Date().timeIntervalSince(began)) else {
                self.wanted = false
                return self.state = .failed("The server keeps stopping. \(self.lastLine())")
            }
            self.state = .starting
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                MainActor.assumeIsolated { if self.wanted, self.run == id { self.launch() } }
            }
        }
        waitUntilReady(port, id)
    }

    /// Runs `command` with its output in the log file. `ended` is called unless stop() or another start came first.
    private func spawn(_ command: [String], _ env: [String: String], ended: @escaping @MainActor (Int32) -> Void) {
        let p = Process(), input = Pipe()
        p.executableURL = URL(filePath: command[0])
        p.arguments = Array(command.dropFirst())
        p.currentDirectoryURL = source
        p.environment = ProcessInfo.processInfo.environment.merging(env) { _, b in b }
        p.standardInput = input
        FileManager.default.createFile(atPath: logFile.path, contents: nil, attributes: [.posixPermissions: 0o600])
        if let out = try? FileHandle(forWritingTo: logFile) { (p.standardOutput, p.standardError) = (out, out) }
        let id = run
        p.terminationHandler = { p in
            let status = p.terminationStatus
            DispatchQueue.main.async { MainActor.assumeIsolated { if self.run == id { ended(status) } } }
        }
        do { try p.run() } catch { return state = .failed("Cannot start \(command[0]): \(error.localizedDescription)") }
        (process, stdin) = (p, input)
    }

    private func waitUntilReady(_ port: Int, _ id: Int) {
        Task {
            let api = ServerAPI(port: port, token: token)
            while run == id, process?.isRunning == true {
                if await api.healthy() {
                    if run == id { state = .ready(port: port) }
                    return
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    /// uv's error and the last of its causes, else the last line.
    private func installError() -> String {
        let lines = ((try? String(contentsOf: logFile, encoding: .utf8)) ?? "").split(separator: "\n")
        guard let error = lines.last(where: { $0.hasPrefix("error: ") }) else { return lastLine() }
        return [error.dropFirst(7), lines.last { $0.hasPrefix("  cause: ") }?.dropFirst(9)].compactMap { $0?.prefix(200) }.joined(separator: ": ")
    }

    func lastLine() -> String {
        let text = (try? String(contentsOf: logFile, encoding: .utf8)) ?? ""
        return String((text.split(separator: "\n").last { !$0.allSatisfy(\.isWhitespace) } ?? "").prefix(200))
    }
}

/// GET /providers
public struct ProviderList: Codable, Equatable, Sendable {
    public struct Current: Codable, Equatable, Sendable {
        public var id, model: String?
        /// The name of the model that answers.
        public var name: String?
    }
    public struct Provider: Codable, Identifiable, Equatable, Sendable {
        public var id, title, kind: String
        public var available: Bool
        /// Why it is not available.
        public var reason: String
        public var model: String?
        /// missing, signed_out, limit or not_running, and what to do about it.
        var problem, fix: String?
        /// The line for Terminal that gets it ready, or a page.
        var get: String?
        /// The account it takes.
        var needs: String?
        /// It can answer now. An agent at its limit is available and does not work.
        var works: Bool { available && problem == nil }
        /// It goes into use when one of its models is chosen.
        var needsModel: Bool { available && kind != "subscription" && model == nil }
        /// Why it is not available, without what the line for Terminal does.
        var trouble: String {
            guard let get, !get.hasPrefix("https:") else { return fix?.isEmpty == false ? fix! : reason }
            return [problem == "signed_out" ? "Not signed in." : "Not installed.", needs].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
        }
    }
    public var current: Current
    public var providers: [Provider]
    var inUse: Provider? { providers.first { $0.id == current.id } }
}

/// GET /providers/{id}/models
struct ModelList: Codable, Equatable, Sendable {
    struct Model: Codable, Identifiable, Equatable, Sendable {
        var id, name, description: String
        /// An older model, shown apart from the others.
        var more: Bool?
        /// Used before; the server puts these first.
        var used: Bool?
    }
    var models: [Model]
    /// The id of the model in use.
    var current: String?
    /// Why the list is missing or old, empty if it is neither.
    var problem: String?
    /// Too long for a menu.
    var long: Bool { models.count > 20 }

    /// The models that have every word of `text` in the name, id or description.
    func matching(_ text: String) -> [Model] {
        let words = text.split(separator: " ")
        return models.filter { m in words.allSatisfy { "\(m.name) \(m.id) \(m.description)".localizedCaseInsensitiveContains($0) } }
    }
}

/// `voice.id` message
struct VoiceID: Codable, Equatable {
    /// Only the user's voice is listened to.
    var on: Bool
    /// The user's voice is known.
    var ready: Bool
    /// It was known, but cannot be used any more.
    var trouble: Bool
}

/// `voice.models` message
public struct VoiceModels: Codable, Equatable, Sendable {
    public struct Model: Codable, Identifiable, Equatable, Sendable {
        public var id, name, note: String
        /// Download size in bytes.
        public var size: Double
        public var installed: Bool
    }
    public struct Download: Codable, Equatable, Sendable {
        public var id: String
        public var fraction: Double
        /// The connection was lost; the server tries again by itself.
        public var waiting: Bool?
    }
    public var models: [Model]
    /// nil until a model was loaded.
    public var selected: String?
    /// The one that is loaded when talking is turned on.
    var chosen: String?
    public var downloading: Download?
    public var error: String?
    /// The languages the user speaks as two-letter codes, most used first. nil from an older server.
    public var languages: [String]?
}

/// `memory.state` message
public struct MemoryState: Codable, Equatable, Sendable {
    public struct Note: Codable, Identifiable, Equatable, Sendable {
        public var id: Int
        public var text: String
        /// When the user said it, 0 when that is not known.
        public var at: Double?
        /// asked, request, summary or typed (see protocol.md), nil for a note of an older version.
        public var origin: String?
        /// The user's words it comes from.
        public var quote: String?
        public var subject: String?
    }
    public struct Past: Codable, Identifiable, Equatable, Sendable { public var id: Int; public var instruction, state: String }
    public var notes: [Note]
    public var tasks: [Past]
    /// The summary of earlier requests while facts can be in it that are not in `notes`.
    public var summary: String?
    /// False when the file with the notes cannot be read.
    public var readable: Bool?
    /// The last change was not kept.
    public var refused: Bool?
}

/// HTTP side of the server, for the settings window and onboarding.
public struct ServerAPI: Sendable {
    public enum Failure: LocalizedError, Equatable {
        case missing, refused(String)
        public var errorDescription: String? {
            switch self {
            case .missing: "This server version does not offer this."
            case .refused(let why): why
            }
        }
    }
    let port: Int
    let token: String

    func healthy() async -> Bool {
        struct Health: Decodable { var ok: Bool }
        return (try? await call("GET", "/health") as Health)?.ok == true
    }

    /// Whether the server can stop without cutting anything off; false when it does not answer.
    func unused() async -> Bool {
        struct Health: Decodable { var in_use: Bool }
        return (try? await call("GET", "/health") as Health)?.in_use == false
    }

    @discardableResult public func call<T: Decodable>(_ method: String, _ path: String, body: [String: String]? = nil) async throws -> T {
        let data = try await raw(method, path, body: body)
        return try JSONDecoder().decode(T.self, from: data)
    }

    /// Raw HTTP response body for JSON/CSV exports or custom decoding.
    public func raw(_ method: String, _ path: String, body: [String: String]? = nil) async throws -> Data {
        var r = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!, timeoutInterval: 30)
        r.httpMethod = method
        r.setValue(token, forHTTPHeaderField: "X-Moonwalk-Token")
        if let body {
            r.httpBody = try JSONEncoder().encode(body)
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, resp) = try await URLSession.shared.data(for: r)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 404 || code == 405 { throw Failure.missing }
        guard code == 200 else {
            throw Failure.refused((try? JSONDecoder().decode([String: String].self, from: data))?["message"] ?? "The server answered \(code).")
        }
        return data
    }
}
