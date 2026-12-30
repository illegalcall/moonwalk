import AppKit
import IOKit.pwr_mgt
import Sparkle

/// Fetches new versions from the feed named in Info.plist. The app says when to install one; Sparkle does it when the app
/// quits. A build without a feed gets no updates.
@MainActor final class Updates: NSObject {
    /// Puts the fetched version in place and starts it. Nil while there is none.
    private(set) var install: (() -> Void)?
    /// `install` was called and the app is about to be told to quit.
    var installing = false
    /// Called with a new version that this copy cannot install by itself.
    var stuck: (String) -> Void = { _ in }
    /// `install` was called at least once.
    private var asked = false
    private var updater: SPUUpdater?

    var available: Bool { updater != nil }

    /// `bundle` is the app to replace.
    func start(_ bundle: Bundle, on: Bool) {
        guard updater == nil, bundle.object(forInfoDictionaryKey: "SUFeedURL") != nil else { return }
        let u = SPUUpdater(hostBundle: bundle, applicationBundle: bundle, userDriver: self, delegate: self)
        if u.automaticallyChecksForUpdates != on { u.automaticallyChecksForUpdates = on }
        do {
            try u.start()
            updater = u
        } catch { log("updates: \(error.localizedDescription)") }
    }

    func set(on: Bool) {
        if let updater, updater.automaticallyChecksForUpdates != on { updater.automaticallyChecksForUpdates = on }
    }

    func check() { updater?.checkForUpdatesInBackground() }

    func installNow() {
        guard let install else { return }
        log("updates: installing while nobody uses the app")
        (installing, asked) = (true, true)
        install()
    }

    /// Once `install` was called, Sparkle starts the app again after any quit, also after one by the user who was busy at
    /// first. That start ends at once, see `quitAgain`.
    func willQuit(_ d: UserDefaults) {
        if asked, !installing { d.set(Date(), forKey: "quitAt") }
    }

    /// Whether this start is only Sparkle's, after the user quit.
    static func quitAgain(_ d: UserDefaults) -> Bool {
        let at = d.object(forKey: "quitAt") as? Date
        d.removeObject(forKey: "quitAt")
        return at.map { $0.timeIntervalSinceNow > -60 } ?? false
    }
}

extension Updates: @preconcurrency SPUUpdaterDelegate {
    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem, immediateInstallationBlock install: @escaping () -> Void) -> Bool {
        log("updates: \(item.displayVersionString) is ready")
        self.install = install
        return true
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        installing = false
        if (error as NSError).code != Int(SUError.noUpdateError.rawValue) { log("updates: \(error.localizedDescription)") }
    }
}

/// Sparkle's windows and questions, none of which moonwalk shows.
extension Updates: @preconcurrency SPUUserDriver {
    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        reply(SUUpdatePermissionResponse(automaticUpdateChecks: true, sendSystemProfile: false))
    }

    /// Only comes for what cannot be installed silently, as when this user may not replace the app.
    func showUpdateFound(with item: SUAppcastItem, state: SPUUserUpdateState, reply: @escaping (SPUUserUpdateChoice) -> Void) {
        if state.stage != .installing { stuck(item.displayVersionString) }
        reply(.dismiss)
    }

    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) { reply(.dismiss) }
    func showUpdateNotFoundWithError(_ error: any Error, acknowledgement: @escaping () -> Void) { acknowledgement() }
    func showUpdaterError(_ error: any Error, acknowledgement: @escaping () -> Void) { acknowledgement() }
    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) { acknowledgement() }
    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {}
    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}
    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: any Error) {}
    func showDownloadInitiated(cancellation: @escaping () -> Void) {}
    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {}
    func showDownloadDidReceiveData(ofLength length: UInt64) {}
    func showDownloadDidStartExtractingUpdate() {}
    func showExtractionReceivedProgress(_ progress: Double) {}
    func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool, retryTerminatingApplication: @escaping () -> Void) {}
    func dismissUpdateInstallation() {}
}

/// Seconds since the user last touched the mouse or the keyboard. What moonwalk clicks and types does not count.
func secondsWithoutInput() -> Double {
    CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: CGEventType(rawValue: ~0)!)
}

/// Whether an app keeps the display on, as a film, a call or a presentation does. Services of macOS, which do it for hours, do not count.
func displayKeptOn(isApp: (pid_t) -> Bool = { NSRunningApplication(processIdentifier: $0)?.activationPolicy == .regular }) -> Bool {
    var list: Unmanaged<CFDictionary>?
    guard IOPMCopyAssertionsByProcess(&list) == kIOReturnSuccess else { return true }
    let held = list?.takeRetainedValue() as? [pid_t: [[String: Any]]] ?? [:]
    return held.contains { pid, assertions in
        isApp(pid) && assertions.contains {
            [kIOPMAssertPreventUserIdleDisplaySleep, kIOPMAssertionTypeNoDisplaySleep].contains($0[kIOPMAssertionTypeKey] as? String ?? "")
        }
    }
}

/// When nothing has been in use for `rest`.
struct Rest {
    static let rest = Duration.seconds(300)
    private(set) var since: ContinuousClock.Instant?

    /// True once `used` was false at every call for `rest`.
    mutating func over(used: Bool, now: ContinuousClock.Instant = .now) -> Bool {
        guard !used else {
            since = nil
            return false
        }
        since = since ?? now
        return since!.duration(to: now) >= Self.rest
    }
}

/// The line about version `version` in whats-new.txt, for a user who had another version before.
func whatsNew(_ text: String, version: String, told: String?, usedBefore: Bool) -> String? {
    let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return told != version && (told != nil || usedBefore) && line.hasPrefix("Moonwalk \(version):") ? line : nil
}
