import AppKit
import Foundation
import Synchronization

struct InstalledApp: Hashable, Sendable {
    var url: URL
    var bundleID: String
    var fileName: String { url.deletingPathExtension().lastPathComponent }
}

/// Installed apps by every name they go by: file name, CFBundleName, CFBundleDisplayName and the localized names.
/// The server gets the file names to recognise "open <app>"; no model sees the list.
final class AppIndex: Sendable {
    static let shared = AppIndex(roots: [
        "/Applications", "/Applications/Utilities", NSHomeDirectory() + "/Applications",
        "/System/Applications", "/System/Applications/Utilities", "/System/Cryptexes/App/System/Applications",
        "/System/Library/CoreServices", "/System/Library/CoreServices/Applications",
    ])

    enum Match: Equatable { case found(InstalledApp), none, ambiguous([String]) }

    private struct Root { var modified: Date?; var names: [String: Set<InstalledApp>] = [:] }
    private let roots: [String]
    private struct State { var roots: [String: Root] = [:], names: [String: Set<InstalledApp>] = [:] }
    private let state = Mutex(State())

    init(roots: [String]) { self.roots = roots }

    /// Rescans the folders whose modification date changed since the last call, which is when an app was added or removed.
    func refresh() { _ = scanned() }

    var fileNames: [String] { Set(scanned().values.joined().map(\.fileName)).sorted() }

    private func scanned() -> [String: Set<InstalledApp>] {
        state.withLock { s in
            var changed = false
            for r in roots {
                let m = (try? FileManager.default.attributesOfItem(atPath: r))?[.modificationDate] as? Date
                if let old = s.roots[r], old.modified == m { continue }
                s.roots[r] = Root(modified: m, names: AppIndex.scan(r))
                changed = true
            }
            if changed { s.names = s.roots.values.reduce(into: [:]) { $0.merge($1.names) { $0.union($1) } } }
            return s.names
        }
    }

    /// The one app `spoken` names. The full name wins, then the name without "the ... app", then a name whose words
    /// contain the spoken words ("Chrome" for Google Chrome). More than one app at the first level that matches is ambiguous.
    func resolve(_ spoken: String) -> Match {
        let names = scanned()
        var queries = [spoken]
        for q in [AppIndex.bare(spoken), AppIndex.aliases[AppIndex.key(AppIndex.bare(spoken))]] { if let q, !queries.contains(q) { queries.append(q) } }
        for q in queries { if let hit = names[AppIndex.key(q)], !hit.isEmpty { return pick(hit) } }
        let words = AppIndex.words(queries.last!)
        guard !words.isEmpty else { return .none }
        let hits = names.filter { name, _ in AppIndex.contains(name.split(separator: " ").map(String.init), words) }
        return pick(hits.values.reduce(into: []) { $0.formUnion($1) })
    }

    private func pick(_ apps: Set<InstalledApp>) -> Match {
        let current = apps.filter { AppIndex.info($0.url)?["CFBundleIdentifier"] as? String == $0.bundleID }
        // The same app can be in two folders, such as Safari's cryptex and its /Applications entry.
        let ids = Set(current.map(\.bundleID))
        guard let first = current.min(by: { rank($0) < rank($1) }) else { return .none }
        return ids.count == 1 ? .found(first) : .ambiguous(Set(current.map(\.fileName)).sorted())
    }

    private func rank(_ a: InstalledApp) -> Int { roots.firstIndex(of: a.url.deletingLastPathComponent().path) ?? roots.count }

    static let aliases = ["vs code": "Visual Studio Code", "vscode": "Visual Studio Code", "settings": "System Settings",
                          "system preferences": "System Settings", "preferences": "System Settings", "ajustes": "System Settings"]

    static func words(_ s: String) -> [String] {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    static func key(_ s: String) -> String {
        let w = words(s)
        return w.isEmpty ? s : w.joined(separator: " ")
    }

    static func contains(_ name: [String], _ part: [String]) -> Bool {
        part.count <= name.count && (0...(name.count - part.count)).contains { Array(name[$0..<($0 + part.count)]) == part }
    }

    /// `spoken` without a leading article and the word "app" on either side.
    static func bare(_ spoken: String) -> String {
        let s = spoken.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            .replacingOccurrences(of: #"(?i)^(the|my|an?|la|el|mi)\s+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)^(app|application|aplicaci[oó]n(\s+de)?)\s+|\s+(app|application)$"#, with: "", options: .regularExpression)
        return s.isEmpty ? spoken : s
    }

    /// Info.plist read from disk: Bundle caches it, which would hide an app replaced at the same path.
    static func info(_ app: URL) -> [String: Any]? { plist(app.appending(path: "Contents/Info.plist")) }

    private static func plist(_ url: URL) -> [String: Any]? {
        (try? Data(contentsOf: url)).flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) } as? [String: Any]
    }

    private static func scan(_ root: String) -> [String: Set<InstalledApp>] {
        let dir = URL(filePath: root, directoryHint: .isDirectory)
        let apps = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "app" }
        let found = Mutex<[String: Set<InstalledApp>]>([:])
        DispatchQueue.concurrentPerform(iterations: apps.count) { i in
            let url = apps[i]
            guard let info = info(url), let id = info["CFBundleIdentifier"] as? String else { return }
            // CoreServices holds system helpers; Finder is the one people open.
            if root.hasSuffix("/CoreServices"), info["CFBundlePackageType"] as? String != "FNDR" { return }
            let app = InstalledApp(url: url, bundleID: id)
            let keys = Set(allNames(url, info).map(key))
            found.withLock { for k in keys { $0[k, default: []].insert(app) } }
        }
        return found.withLock { $0 }
    }

    private static func allNames(_ app: URL, _ info: [String: Any]) -> [String] {
        func names(_ d: [String: Any]) -> [String] { ["CFBundleName", "CFBundleDisplayName"].compactMap { d[$0] as? String } }
        let res = app.appending(path: "Contents/Resources")
        var out = [app.deletingPathExtension().lastPathComponent] + names(info)
        if let table = plist(res.appending(path: "InfoPlist.loctable")) {
            for case let d as [String: Any] in table.values { out += names(d) }
        } else {
            let dirs = (try? FileManager.default.contentsOfDirectory(at: res, includingPropertiesForKeys: nil)) ?? []
            for d in dirs where d.pathExtension == "lproj" { out += plist(d.appending(path: "InfoPlist.strings")).map(names) ?? [] }
        }
        return out.filter { !$0.isEmpty && $0.count <= 128 }
    }
}

/// Launches `app` or brings it to the front, then waits up to 3 s until the app with its bundle id is frontmost.
/// Returns nil on success, else why it failed.
func launch(_ app: InstalledApp) -> String? {
    guard mayReachOutside else {
        refuseOutside("start \(app.fileName)")
        return "not started by a test"
    }
    let config = NSWorkspace.OpenConfiguration()
    config.activates = true
    let done = DispatchSemaphore(value: 0)
    let result = Mutex<(pid: pid_t, id: String?, error: String?)>((0, nil, nil))
    NSWorkspace.shared.openApplication(at: app.url, configuration: config) { running, error in
        result.withLock { $0 = (running?.processIdentifier ?? 0, running?.bundleIdentifier, error?.localizedDescription) }
        done.signal()
    }
    guard done.wait(timeout: .now() + 10) == .success else { return "\(app.fileName) did not launch within 10 s" }
    let r = result.withLock { $0 }
    if let e = r.error { return "could not open \(app.fileName): \(e)" }
    guard r.id == app.bundleID else { return "opened \(r.id ?? "an unknown app") instead of \(app.bundleID)" }
    for _ in 0..<150 {
        if let f = focusedApp(), f.pid == r.pid || NSRunningApplication(processIdentifier: f.pid)?.bundleIdentifier == app.bundleID { return nil }
        usleep(20_000)
    }
    return "\(app.fileName) is running but did not come to the front"
}
