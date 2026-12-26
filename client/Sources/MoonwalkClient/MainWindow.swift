import AppKit
import SwiftUI

private typealias W = Look.Window

/// The pages of the app window.
enum Page: String, CaseIterable, Identifiable {
    case tasks = "Tasks", memory = "Memory", usage = "Usage", settings = "Settings"
    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .tasks: "checklist"
        case .memory: "bookmark"
        case .usage: "chart.bar"
        case .settings: "slider.horizontal.3"
        }
    }
}

/// The app window: a glass sidebar and one page.
struct MainView: View {
    @Bindable var model: AppModel

    var body: some View {
        HStack(spacing: 0) {
            sidebar.frame(width: W.sidebarWidth)
            VStack(spacing: 0) {
                if let trouble = model.trouble {
                    TroubleNotice(trouble: trouble, model: model).padding([.horizontal, .top], W.pagePadding)
                }
                switch model.page {
                case .tasks: TasksPage(model: model)
                case .memory: MemoryPage(model: model)
                case .usage: UsagePage(model: model.telemetry, app: model)
                case .settings: SettingsPage(model: model)
                }
            }
            .pageSurface()
            .padding([.vertical, .trailing], W.pageInset)
        }
        .glassWindow()
        .onChange(of: model.page) {
            model.telemetry.page = model.page
            Task { await model.telemetry.refreshIfVisible() }
        }
    }

    static let minSize = CGSize(width: 900, height: 540)

    private var sidebar: some View {
        VStack(spacing: 3) {
            ForEach(Array(Page.allCases.enumerated()), id: \.element) { i, page in
                let selected = model.page == page
                Button { model.page = page } label: {
                    HStack(spacing: 10) {
                        Image(systemName: page.symbol).font(.system(size: 14, weight: .medium)).frame(width: 20).accessibilityHidden(true)
                        Text(page.rawValue)
                        Spacer(minLength: 0)
                    }
                    .font(W.body)
                    .padding(.horizontal, 11)
                    .frame(height: W.sidebarRow)
                }
                .buttonStyle(RowStyle(selected: selected))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: .command)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.top, 52)  // below the window's buttons
    }
}

/// Why moonwalk cannot work right now, and what helps.
struct Trouble: Equatable {
    enum Help: Equatable { case wait, restart, settings(String) }
    var title: String
    var detail = ""
    var help: Help
}

extension AppModel {
    /// The name of an agent as the settings show it.
    func agentTitle(_ id: String) -> String { providers?.providers.first { $0.id == id }?.title ?? id }

    static let firstStartText = "moonwalk gets its parts from the internet. This happens once and can take a few minutes."
    static let offlineText = "moonwalk goes on by itself when it is back."

    /// The server writes telemetry.db as soon as it runs. A new Mac starts with English, because the speech model it gets
    /// knows no Hindi; without the file the server takes English and Hindi, as on a Mac set up before.
    func beginsInstalling(in support: URL) {
        let languages = support.appending(path: "voice-languages").path
        firstStart = !FileManager.default.fileExists(atPath: support.appending(path: "telemetry.db").path)
        if firstStart, !FileManager.default.fileExists(atPath: languages) { FileManager.default.createFile(atPath: languages, contents: Data("en\n".utf8), attributes: [.posixPermissions: 0o600]) }
    }

    var trouble: Trouble? {
        switch server {
        case .installing where firstStart, .starting where firstStart: return Trouble(title: "Getting ready", detail: Self.firstStartText, help: .wait)
        case .installing, .starting: return Trouble(title: "Starting", help: .wait)
        case .offline: return Trouble(title: "No internet connection", detail: Self.offlineText, help: .wait)
        case .stopped: return Trouble(title: "moonwalk is not running", detail: "Your tasks and settings are safe.", help: .restart)
        case .failed(let why): return Trouble(title: "moonwalk could not start", detail: why, help: .restart)
        case .ready: break
        }
        if page != .settings {
            if !missing.isEmpty {
                return Trouble(title: "moonwalk needs a permission", detail: missing.map(\.rawValue).formatted() + " in System Settings", help: .settings("Permissions"))
            }
            if agent.connected == false { return Trouble(title: "\(agent.title) is not connected", detail: agent.text, help: .settings("Agent")) }
        }
        return nil
    }
}

private struct TroubleNotice: View {
    let trouble: Trouble
    let model: AppModel

    var body: some View {
        Notice(title: trouble.title, detail: trouble.detail, bad: trouble.help != .wait) {
            switch trouble.help {
            case .wait: ProgressView().controlSize(.small)
            case .restart: Button("Try again") { model.restart?() }.buttonStyle(PillStyle())
            case .settings(let tab): Button("Open settings") { model.openSettings?(tab) }.buttonStyle(PillStyle())
            }
        }
    }
}

/// A window whose content draws its own glass and shape.
@MainActor func glassNSWindow(_ view: some View, title: String, size: CGSize, minSize: CGSize) -> NSWindow {
    let w = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                     backing: .buffered, defer: true)
    w.title = title
    w.titleVisibility = .hidden
    w.titlebarAppearsTransparent = true
    // An empty toolbar puts the window's buttons where a sidebar has them.
    w.toolbar = NSToolbar()
    w.toolbarStyle = .unified
    w.titlebarSeparatorStyle = .none
    w.isOpaque = false
    w.backgroundColor = .clear
    w.isMovableByWindowBackground = true
    w.isReleasedWhenClosed = false
    let host = NSHostingView(rootView: view)
    host.sizingOptions = []
    // The toolbar's area counts as unsafe; a scroll view would grow into it and take the clicks of what stands there.
    host.safeAreaRegions = []
    w.contentView = host
    w.setContentSize(size)
    w.contentMinSize = minSize
    return w
}
