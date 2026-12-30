import AppKit
import SwiftUI

private typealias W = Look.Window

/// The steps of the first start. Permissions come first: they need nothing from the internet, which the others wait for.
enum SetupStep: Int, CaseIterable {
    case permissions, agent, talking, request

    var name: String { ["Permissions", "Agent", "Talking", "First request"][rawValue] }
    var title: String { ["Let moonwalk use your Mac", "Choose who does the thinking", "Talk to it, if you like", "Ask for something"][rawValue] }
    var detail: String {
        ["Allow moonwalk in System Settings, once for each. macOS may open moonwalk again; you go on where you were.",
         "You can change it later in Settings.", "You can also type everything.", "Type a request, or take one of these."][rawValue]
    }
}

extension AppModel {
    func done(_ step: SetupStep) -> Bool {
        switch step {
        case .permissions: missing.isEmpty
        case .agent: agent.connected == true && providers?.inUse?.works == true
        case .talking: voice && granted.contains(.microphone) && voices?.selected != nil && voices?.downloading == nil
        case .request: onboarded
        }
    }

    /// The step to open the window on: where the user was, past permissions that were given meanwhile.
    func resumeSetup() {
        if onboarded { setupStep = .permissions }
        else if setupStep == .permissions, defaults.object(forKey: "setupStep") != nil, missing.isEmpty { setupStep = .agent }
        else { setupStep = setupStep }  // remembers that it was open
    }

    /// Looks for an agent that became ready, such as one the user signs in to in Terminal, and uses it when there is none.
    func findAgent() async {
        guard providers?.inUse?.works != true, let api, let list: ProviderList = try? await api.call("GET", "/providers") else { return }
        await listed(list)
        if list.current.id == nil, let ready = list.providers.first(where: { $0.works && takes.contains($0.id) }) {
            takes.remove(ready.id)
            await select(ready.id)
        }
        guard providers?.inUse?.works == true else { return }
        if setupStep == .agent { setupStep = .talking }
        NSApp?.requestUserAttention(.informationalRequest)  // the user is in Terminal or the browser
    }
}

/// The first start, one thing at a time. No step holds the user up: a download goes on while they do the next one.
struct SetupView: View {
    @Bindable var model: AppModel
    /// Closes the window when the setup is over. Closed before that, it comes again at the next start.
    let close: () -> Void
    @State private var request = ""
    static let size = CGSize(width: 620, height: 600)

    private var step: SetupStep { model.setupStep }
    /// What a request needs and is not there yet.
    private var open: [SetupStep] { [.permissions, .agent].filter { !model.done($0) } }
    private var connected: Bool { model.chat.state.status == .connected }
    private var detail: String { step != .request ? step.detail : !open.isEmpty ? "This is needed first." : connected ? step.detail : "One moment, moonwalk is starting." }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(spacing: 4) { ForEach(SetupStep.allCases, id: \.self, content: tab) }.padding(.leading, -10)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(step.title).font(W.pageTitle).accessibilityAddTraits(.isHeader)
                        Text(detail).font(W.text).foregroundStyle(W.dim).fixedSize(horizontal: false, vertical: true)
                    }
                    if let p = model.problem { Notice(title: "That did not work", detail: p, bad: true) { EmptyView() } }
                    switch step {
                    case .permissions: PermissionsPane(model: model, setup: true)
                    case .agent: AgentPane(model: model, setup: true)
                    case .talking: VoicePane(model: model, setup: true)
                    case .request: firstRequest
                    }
                }
                .padding(W.pagePadding)
            }
            W.line.frame(height: 1)
            HStack(spacing: 8) {
                if step != .permissions { Button("Back") { go(-1) }.buttonStyle(PillStyle()) }
                Spacer(minLength: 8)
                if model.firstStart, step == .permissions { Text([.installing, .starting].contains(model.server) ? "Getting ready meanwhile" : AgentPane.waiting(model).title).font(W.small).foregroundStyle(W.dim) }
                if step == .request { Button("Done", action: close).buttonStyle(PillStyle()) }
                else {
                    let on = step == .talking || model.done(step)
                    Button(on ? "Continue" : "Skip") { go(1) }.buttonStyle(PillStyle(strong: on)).keyboardShortcut(.defaultAction)
                }
            }
            .padding(.horizontal, W.pagePadding).frame(height: 60)
        }
        .pageSurface()
        .padding([.horizontal, .bottom], W.pageInset)
        .padding(.top, 44)
        .glassWindow()
    }

    private func go(_ by: Int) { if let s = SetupStep(rawValue: step.rawValue + by) { model.setupStep = s } }

    private func tab(_ s: SetupStep) -> some View {
        Button { model.setupStep = s } label: {
            HStack(spacing: 5) {
                if model.done(s) { Image(systemName: "checkmark").accessibilityLabel("Ready") }
                Text(s.name)
            }
            .font(W.button).foregroundStyle(s == step ? W.ink : W.dim).padding(.horizontal, 10).frame(height: 26)
        }
        .buttonStyle(RowStyle(selected: s == step, radius: 13))
        .accessibilityAddTraits(s == step ? .isSelected : [])
    }

    /// Requests that change nothing and work on every Mac.
    static let examples = ["What is on my screen?", "In Calculator, work out 18 times 24", "Show me where to change the wallpaper"]

    @ViewBuilder private var firstRequest: some View {
        if open.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    TextField("Your request", text: $request, prompt: Text(verbatim: "")).prompt("Your request", shown: request.isEmpty)
                        .labelsHidden().textFieldStyle(.plain).font(W.body).onSubmit { send(request) }
                        .padding(.horizontal, 14).frame(height: 36).background(W.tile, in: Capsule()).overlay { Capsule().strokeBorder(W.lit) }
                    Button("Send") { send(request) }.buttonStyle(PillStyle(strong: true)).disabled(!connected || request.isEmpty)
                }
                Rows { ForEach(Self.examples, id: \.self) { e in SettingRow(title: e) { Button("Try") { send(e) }.buttonStyle(PillStyle()).disabled(!connected).accessibilityLabel("Try \(e)") } } }
                Text(Self.later(model)).font(W.secondary).foregroundStyle(W.dim).fixedSize(horizontal: false, vertical: true)
            }
        } else {
            Rows {
                ForEach(open, id: \.self) { s in
                    SettingRow(title: s == .agent ? "An agent is still missing" : "Still needed: \(model.missing.map { $0.name(on: model.system) }.formatted())") {
                        Button("Go there") { model.setupStep = s }.buttonStyle(PillStyle(strong: true)).accessibilityLabel("Go to \(s.name)")
                    }
                }
            }
        }
    }

    /// How to ask again when the window is gone.
    static func later(_ model: AppModel) -> String {
        let keys = [model.voice ? "hold the right Option key to talk" : nil, (model.hotkeys["type"] ?? nil).map { "press \(hotkeyLabel($0)) to type" }].compactMap { $0 }
        return (keys.isEmpty ? "" : "Later, \(keys.joined(separator: ", or ")). ") + "Escape stops a request."
    }

    private func send(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, connected else { return }
        close()  // first, so that moonwalk sees the screen without this window
        model.chat.send(text)
    }
}

/// The line to paste into Terminal that installs an agent or signs in to it.
struct TerminalLine: View {
    let line: String
    /// The program is there and only the sign-in is missing.
    let installed: Bool
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(line).font(W.code).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12).padding(.vertical, 9).frame(maxWidth: .infinity, alignment: .leading)
                .background(W.tile, in: RoundedRectangle(cornerRadius: W.tileRadius, style: .continuous))
            Text(installed ? "Paste it in Terminal and press Return. Your browser opens to sign in."
                : "Paste it in Terminal and press Return. It downloads for a few minutes and shows nothing meanwhile. Then your browser opens to sign in.")
                .font(W.secondary).foregroundStyle(W.dim).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button("Copy and open Terminal") {
                    copy()
                    openOutside(URL(filePath: "/System/Applications/Utilities/Terminal.app"))
                }
                .buttonStyle(PillStyle(strong: true))
                Button(copied ? "Copied" : "Copy", action: copy).buttonStyle(PillStyle())
                Spacer(minLength: 0)
                ProgressView().controlSize(.small)
                Text("Turns ready by itself").font(W.small).foregroundStyle(W.dim)
            }
        }
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        copied = NSPasteboard.general.setString(line, forType: .string)
    }
}
