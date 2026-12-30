import SwiftUI

private typealias W = Look.Window

/// Every setting on one page. `AppModel.tab` names the group to scroll to.
struct SettingsPage: View {
    @Bindable var model: AppModel

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Settings").font(W.pageTitle).accessibilityAddTraits(.isHeader)
                    if let p = model.problem, model.trouble == nil {
                        Notice(title: "That did not work", detail: p, bad: true) { Button("OK") { model.problem = nil }.buttonStyle(PillStyle()) }
                    }
                    group("Agent", id: "providers") { AgentPane(model: model) }
                    group("Talking", id: "General") { TalkingPane(model: model) }
                    group("On your Mac") { MacPane(model: model) }
                    group("Permissions") { PermissionsPane(model: model) }
                }
                .padding(W.pagePadding)
                .id("Agent")
            }
            .onChange(of: model.tab, initial: true) {
                proxy.scrollTo(model.tab, anchor: .top)
                model.tab = ""  // so that the same group can be asked for again
            }
        }
    }

    private func group(_ title: String, id: String? = nil, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            GroupTitle(title)
            content()
        }
        .padding(.top, 24)
        .id(id ?? title)
    }
}

/// The agent in use with its model, and the others that can take its place.
struct AgentPane: View {
    let model: AppModel
    /// The first setup names Claude also when another agent is in use.
    var setup = false
    @State var open = false
    /// A closed window keeps its view, and with it the task below.
    private var visible: Bool { setup ? model.setupVisible : model.telemetry.windowVisible }

    var body: some View {
        let list = model.providers?.providers ?? [], current = model.providers?.inUse
        let shown = Self.shown(list, current, setup: setup), others = list.filter { p in !shown.contains { $0.id == p.id } }
        Rows {
            ForEach(shown) { ProviderRow(model: model, provider: $0, open: current?.available != true && $0.id == shown.first?.id) }
            if list.isEmpty {
                let waiting = Self.waiting(model)
                SettingRow(title: waiting.title, detail: waiting.detail) {
                    if case .failed = model.server { Button("Try again") { model.restart?() }.buttonStyle(PillStyle()) }
                    else if model.problem == nil { ProgressView().controlSize(.small) }
                }
            } else if !others.isEmpty {
                SettingRow(title: "Other agents", detail: Self.names(others)) {
                    Button(open ? "Hide" : "Show") { open.toggle() }.buttonStyle(PillStyle())
                }
            }
            if open { ForEach(others) { ProviderRow(model: model, provider: $0) } }
        }
        .task(id: model.server) {
            guard case .ready = model.server else { return }
            await model.provider("GET", "/providers")
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                if visible { await model.findAgent() }
            }
        }
        // The user may come back from installing an agent or signing in.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if visible, case .ready = model.server { Task { await model.provider("GET", "/providers") } }
        }
    }

    /// The agent in use. Without one that works, those that are ready and Claude.
    static func shown(_ list: [ProviderList.Provider], _ current: ProviderList.Provider?, setup: Bool) -> [ProviderList.Provider] {
        let works = current?.works == true, claude = list.filter { $0.id == "claude-cli" && $0.id != current?.id && (setup || !works) }
        let ready = works ? [] : list.filter { $0.works && $0.id != "claude-cli" && $0.id != current?.id }
        return (current.map { [$0] } ?? []) + claude + ready
    }

    static func names(_ list: [ProviderList.Provider]) -> String {
        let kinds = Set(list.map(\.kind))
        return (list.filter { $0.kind == "subscription" }.map(\.title) + (kinds.contains("local") ? ["local models"] : []) + (kinds.contains("api") ? ["API keys"] : []))
            .joined(separator: ", ")
    }

    /// What stands there until the server has listed the agents.
    static func waiting(_ model: AppModel) -> (title: String, detail: String?) {
        switch model.server {
        case .installing: ("Getting ready", AppModel.firstStartText)
        case .offline: ("No internet connection", AppModel.offlineText)
        case .failed(let why): ("moonwalk could not get ready", why)
        default: (model.problem == nil ? "Looking for agents" : "No agents found", nil)
        }
    }
}

struct ProviderRow: View {
    let model: AppModel
    let provider: ProviderList.Provider
    /// How to get it ready is shown from the start.
    var open = false
    @State private var help: Bool?
    @State private var key = ""
    @State private var address = ""
    @State private var picking = false

    private var current: ProviderList.Current? { model.providers?.current.id == provider.id ? model.providers?.current : nil }
    private var needsAddress: Bool { provider.id == "openai-compatible" }
    private var path: String { "/providers/\(provider.id)/key" }

    /// The command that installs it or signs in, and the page of one without a command.
    private var line: String? { provider.available ? nil : provider.get.flatMap { $0.hasPrefix("https:") ? nil : $0 } }
    private var page: URL? { provider.available || line != nil ? nil : provider.get.flatMap(URL.init(string:)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            row
            if let line, help ?? open { TerminalLine(line: line, installed: provider.problem == "signed_out") }
        }
        .padding(.vertical, 8)
    }

    private var row: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(provider.title).font(W.body)
                    if provider.id == "claude-cli", !provider.available { Text("Recommended").font(W.small).foregroundStyle(W.dim) }
                }
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if current != nil {
                        Circle().fill(provider.works ? Look.connected : Look.failure).frame(width: 8, height: 8).accessibilityHidden(true)
                    }
                    Text(provider.works ? (current == nil ? "Ready" : "Connected") : provider.trouble)
                        .foregroundStyle(W.dim).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                .font(W.secondary)
                if provider.kind == "local" {
                    Text("The small model we tried was slow and made serious mistakes. Larger ones are not measured. Watch it while it works.")
                        .font(W.secondary).foregroundStyle(W.dim).fixedSize(horizontal: false, vertical: true)
                }
                if current != nil || provider.needsModel, let problem = model.models[provider.id]?.problem, !problem.isEmpty {
                    Text(problem).font(W.secondary).foregroundStyle(W.dim).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            if provider.available {
                if provider.kind == "api" {
                    Button("Remove key") { Task { await model.provider("DELETE", path) } }.buttonStyle(PillStyle()).accessibilityLabel("Remove the key of \(provider.title)")
                }
                if current != nil || provider.needsModel { modelMenu } else {
                    Button("Use") { select(nil) }.buttonStyle(PillStyle()).accessibilityLabel("Use \(provider.title)")
                }
            } else if provider.kind == "api" {
                if needsAddress { field { TextField("Address", text: $address, prompt: Text(verbatim: "")).prompt("Address", shown: address.isEmpty) } }
                field {
                    SecureField("API key for \(provider.title)", text: $key, prompt: Text(verbatim: "")).prompt("API key", shown: key.isEmpty).onSubmit(connect)
                }
                Button("Connect", action: connect).buttonStyle(PillStyle()).disabled(needsAddress ? address.isEmpty : key.isEmpty)
            } else if line != nil {
                if !open { Button(help == true ? "Hide" : "Set up") {
                    help = help != true
                    model.takes.insert(provider.id)
                }.buttonStyle(PillStyle()).accessibilityLabel("Set up \(provider.title)") }
            } else if let page {
                Button("Get it") { openOutside(page) }.buttonStyle(PillStyle()).accessibilityLabel("Get \(provider.title)")
            }
        }
        .frame(minHeight: W.row - 16)
    }

    private func field(_ content: () -> some View) -> some View {
        content().labelsHidden().textFieldStyle(.plain).lineLimit(1).font(W.secondary).padding(.horizontal, 12).frame(width: 136, height: W.control)
            .background(W.tile, in: Capsule()).overlay { Capsule().strokeBorder(W.lit) }
    }

    @ViewBuilder private var modelMenu: some View {
        let list = model.models[provider.id], more = list?.models.filter { $0.more == true } ?? []
        let title = current?.name ?? (current?.model).map(formatModelName) ?? "Choose a model", name = "Model of \(provider.title)"
        if provider.needsModel || list?.long == true {
            Button(action: pick) { PillMenuLabel(title: title) }
                .buttonStyle(PillStyle()).fixedSize().accessibilityLabel("\(name): \(title)")
                .popover(isPresented: $picking, arrowEdge: .bottom) {
                    if let list { ModelPicker(list: list) { picking = false; select($0) } }
                }
        } else {
            PillMenu(title: title, name: name) {
                ForEach(list?.models.filter { $0.more != true } ?? []) { choice($0, list) }
                if !more.isEmpty { Menu("More models") { ForEach(more) { choice($0, list) } } }
            }
        }
    }

    private func choice(_ m: ModelList.Model, _ list: ModelList?) -> some View {
        Toggle(isOn: Binding(get: { m.id == list?.current }, set: { _ in select(m.id) })) {
            Text(m.name)
            if !m.description.isEmpty { Text(m.description) }
        }
    }

    private func pick() {
        Task {
            if model.models[provider.id]?.models.isEmpty != false { await model.loadModels(provider.id) }
            picking = model.models[provider.id]?.models.isEmpty == false
        }
    }

    private func select(_ m: String?) {
        Task { await model.select(provider.id, m) }
    }

    private func connect() {
        guard needsAddress ? !address.isEmpty : !key.isEmpty else { return }
        var body = ["key": key.trimmingCharacters(in: .whitespacesAndNewlines)]
        if needsAddress { body["base_url"] = address.trimmingCharacters(in: .whitespaces) }
        key = ""
        Task { picking = await model.connect(provider.id, body) }
    }
}

/// A list of models, with a search field if it is long. Return takes the first model found.
struct ModelPicker: View {
    let list: ModelList
    @State var search = ""
    let choose: (String) -> Void
    @FocusState private var typing: Bool

    var body: some View {
        let found = list.matching(search), used = found.filter { $0.used == true }
        VStack(alignment: .leading, spacing: 8) {
            if list.long {
                TextField("Search models", text: $search, prompt: Text(verbatim: "")).prompt("Search \(list.models.count) models", shown: search.isEmpty, W.ink)
                    .labelsHidden().textFieldStyle(.plain).font(W.body).focused($typing)
                    .onSubmit { if !search.isEmpty, let m = found.first { choose(m.id) } }
                    .padding(.horizontal, 12).frame(height: W.control)
                    .background(W.tile, in: Capsule()).overlay { Capsule().strokeBorder(W.lit) }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if !used.isEmpty {
                        GroupTitle("Used before").padding(8)
                        ForEach(used, content: row)
                        if used.count < found.count { GroupTitle("All models").padding(8) }
                    }
                    ForEach(found.filter { $0.used != true }, content: row)
                    if found.isEmpty { Text("No model found").font(W.secondary).foregroundStyle(W.dim).padding(8) }
                }
            }
        }
        .padding(12)
        .frame(width: 380, height: list.long ? 420 : nil)
        .frame(maxHeight: 420)
        .fixedSize(horizontal: false, vertical: true)
        .foregroundStyle(W.ink)
        .onAppear { typing = true }
    }

    private func row(_ m: ModelList.Model) -> some View {
        Button { choose(m.id) } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(m.name).font(W.body)
                    if !m.description.isEmpty { Text(m.description).font(W.secondary).foregroundStyle(W.dim) }
                }
                .lineLimit(1)
                Spacer(minLength: 0)
                if m.id == list.current { Image(systemName: "checkmark").font(W.button).accessibilityHidden(true) }
            }
            .padding(8)
        }
        .buttonStyle(RowStyle())
        .help(m.id)
        .accessibilityAddTraits(m.id == list.current ? .isSelected : [])
    }
}

/// A key or key combination, as on a keyboard.
private struct KeyCap: View {
    let text: String

    var body: some View {
        Text(text).font(W.button).lineLimit(1).fixedSize().padding(.horizontal, 10).frame(height: 26)
            .background(W.tile, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(W.lit) }
    }
}

struct TalkingPane: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VoicePane(model: model)
            W.line.frame(height: 1)
            Rows {
                if model.voice {
                    SettingRow(title: "Hold to talk", detail: "Press twice to keep listening") { KeyCap(text: "Right Option") }
                }
                shortcut("Talk", "talk", "Turns the microphone on and off", first: "Control + Space")
                shortcut("Type", "type", "Opens a field to type in", first: "Command + Shift + J")
                SettingRow(title: "Stop", detail: "Or say stop") { KeyCap(text: "Escape") }
            }
        }
    }

    private func shortcut(_ title: String, _ name: String, _ what: String, first: String) -> some View {
        let keys = (model.hotkeys[name] ?? nil).map(hotkeyLabel)
        return SettingRow(title: title, detail: keys == nil ? "Another app uses every shortcut for this" : keys != first ? "\(what). Another app uses \(first)." : what) {
            if let keys { KeyCap(text: keys) } else { Text("None").font(W.secondary).foregroundStyle(W.dim) }
        }
    }
}

func languageName(_ code: String) -> String { Locale(identifier: "en").localizedString(forLanguageCode: code) ?? code }

/// The languages of the speech models with a two-letter code, and `spoken`, by name.
func languageChoices(_ spoken: [String]) -> [String] {
    let known = "ar bg bn cs da de el en es et fa fi fr gu hi hr hu id it ja kn ko lt lv mk ml mr ms mt nl pa pl pt ro ru sk sl sv ta te th tr uk ur vi zh"
    return Set(known.split(separator: " ").map(String.init) + spoken).sorted { languageName($0) < languageName($1) }
}

/// Voice on or off, the languages and the speech model, in Settings and in the setup.
struct VoicePane: View {
    /// The one model the first setup shows: after a failed download it can be tried again there.
    static func next(_ v: VoiceModels) -> [VoiceModels.Model] { v.models.filter { $0.id == v.downloading?.id ?? v.selected ?? v.chosen } }

    /// What turning it on gets from the internet.
    static func download(_ v: VoiceModels?) -> String {
        guard let m = v?.models.first(where: { $0.id == v?.chosen }) else { return " This downloads a speech model." }
        return m.installed ? "" : " This downloads a speech model, \(ByteCountFormatter.string(fromByteCount: Int64(m.size), countStyle: .file))."
    }

    @Bindable var model: AppModel
    /// The first setup shows only what the first words need.
    var setup = false

    var body: some View {
        Rows {
            SettingRow(title: "Talk to moonwalk", detail: "Speech becomes text on this Mac.\(model.voice ? "" : Self.download(model.voices))") {
                Toggle("Talk to moonwalk", isOn: Binding { model.voice } set: { on in
                    model.voice = on
                    if setup, on, !model.granted.contains(.microphone) { model.allow(.microphone) }
                }).toggleStyle(SwitchStyle())
            }
            if setup, model.voice, !model.granted.contains(.microphone) {
                SettingRow(title: Permission.microphone.rawValue, detail: Permission.microphone.why) {
                    Button("Allow…") { model.allow(.microphone) }.buttonStyle(PillStyle(strong: true)).accessibilityLabel("Allow Microphone")
                }
            }
            if setup, model.voice, model.voices == nil, model.missing.isEmpty {
                SettingRow(title: model.server == .offline ? "No internet connection" : "Getting ready", detail: model.server == .offline ? AppModel.offlineText : nil) { ProgressView().controlSize(.small) }
            }
            if !setup, model.voice, let id = model.voiceID { OnlyMyVoice(model: model, id: id) }
            if !setup || model.voice, let spoken = model.voices?.languages {
                SettingRow(title: "Languages", detail: spoken.map(languageName).formatted()) {
                    PillMenu(title: "Change", name: "Languages") {
                        ForEach(languageChoices(spoken), id: \.self) { code in
                            Toggle(languageName(code), isOn: Binding { spoken.contains(code) } set: { on in
                                model.request("voice.languages.set", ["languages": spoken.filter { $0 != code } + (on ? [code] : [])])
                            })
                            .disabled(spoken == [code])
                        }
                    }
                }
            }
            if !setup || model.voice, let v = model.voices {
                ForEach(setup ? Self.next(v) : v.models) { m in
                    SettingRow(title: setup ? "Speech model" : m.name, detail: v.downloading?.id == m.id && v.downloading?.waiting == true ? "The connection was lost. The download goes on by itself when it is back." : setup && v.downloading != nil ? "You can go on meanwhile" : "\(m.note), \(ByteCountFormatter.string(fromByteCount: Int64(m.size), countStyle: .file))") {
                        if let d = v.downloading, d.id == m.id {
                            HStack(spacing: 10) {
                                Text(d.fraction.formatted(.percent.precision(.fractionLength(0)))).font(W.secondary).foregroundStyle(W.dim)
                                Capsule().fill(W.track).overlay(alignment: .leading) { Capsule().fill(W.barStrong).frame(width: max(5, 100 * d.fraction)) }
                                    .frame(width: 100, height: 5)
                            }
                            .accessibilityElement().accessibilityLabel("Downloading \(m.name)").accessibilityValue(d.fraction.formatted(.percent))
                        } else if m.installed, v.selected == m.id {
                            Text("In use").font(W.secondary).foregroundStyle(W.dim)
                        } else {
                            Button(m.installed ? "Use" : "Download") { model.request("voice.model.set", ["id": m.id]) }
                                .buttonStyle(PillStyle())
                                .disabled(v.downloading != nil && v.downloading?.waiting != true)
                                .accessibilityLabel("\(m.installed ? "Use" : "Download") \(m.name)")
                        }
                    }
                }
                if let e = v.error { SettingRow(title: "The speech model does not work", detail: e) { EmptyView() } }
            }
        }
    }
}

/// Voice ID: other voices are ignored while the microphone is open.
private struct OnlyMyVoice: View {
    let model: AppModel
    let id: VoiceID

    var body: some View {
        let reading = model.chat.state.voiceSetup?.open == true
        SettingRow(title: "Only my voice", detail: id.on ? "Other voices are ignored, except for stop"
            : id.trouble ? "Your voice has to be read again" : id.ready ? "Everybody is heard" : "Read three sentences, about 15 seconds") {
            HStack(spacing: Look.space(3)) {
                if id.on {
                    Button("Read again") { model.setUpVoice() }.buttonStyle(PillStyle()).disabled(reading)
                        .accessibilityHint("Learns your voice again from three sentences")
                }
                Toggle("Only my voice", isOn: Binding { id.on || reading } set: { on in
                    if reading { model.closeVoiceSetup() } else if on, !id.ready { model.setUpVoice() } else { model.request("voice.id.set", ["on": on]) }
                })
                .toggleStyle(SwitchStyle())
            }
        }
    }
}

struct MacPane: View {
    @Bindable var model: AppModel

    var body: some View {
        Rows {
            row("Work in the background", "You keep your mouse and keyboard while moonwalk works", $model.backgroundInput)
            row("Pointer and drawings", "Shows where moonwalk is on the screen", $model.overlay)
            row("Dock icon", "The microphone and the menu bar stay without it", Binding { !model.hideDockIcon } set: { model.hideDockIcon = !$0 })
            if model.hasUpdates { row("Automatic updates", "New versions go in while you do not use moonwalk", $model.updates) }
            SettingRow(title: "Status", detail: status) {
                if model.restart != nil { Button("Restart") { model.restart?() }.buttonStyle(PillStyle()).help("Starts moonwalk's server again") }
            }
        }
    }

    private func row(_ title: String, _ detail: String, _ on: Binding<Bool>) -> some View {
        SettingRow(title: title, detail: detail) { Toggle(title, isOn: on).toggleStyle(SwitchStyle()) }
    }

    private var status: String {
        switch model.server {
        case .stopped: "Stopped"
        case .installing: "Installing packages"
        case .offline: "No internet connection"
        case .starting: "Starting"
        case .ready: "Running"
        case .failed(let why): why
        }
    }
}

/// The way through the page of macOS 27.3, where the app has to be added by hand and the choice macOS offers first is not enough.
struct OverrideSteps: View {
    let chosenAppsOnly: Bool

    static func lines(chosenAppsOnly: Bool) -> [String] {
        [chosenAppsOnly ? "Remove moonwalk with −, then click + and choose it again." : "Click + and choose moonwalk, or Choose App if it is not there.",
         "Click Override System Protections, not Choose Apps.",
         "Click OK at each of the five warnings, then Allow System & App Protection Override.",
         "Enter your password and click Modify Settings."]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if chosenAppsOnly { Text("moonwalk cannot work in your other apps").font(W.body) }
            ForEach(Array(Self.lines(chosenAppsOnly: chosenAppsOnly).enumerated()), id: \.offset) { i, line in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("\(i + 1)").font(W.secondary.monospacedDigit()).foregroundStyle(W.dim).accessibilityHidden(true)
                    Text(line).font(W.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Text("Override: full control of your Mac. Choose Apps: only the apps you pick.").font(W.small).foregroundStyle(W.dim)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(padding: 14)
    }
}

struct PermissionsPane: View {
    let model: AppModel
    /// The first setup asks for the microphone with the talking, and points at one permission after the other.
    var setup = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Rows {
                ForEach(Permission.allCases.filter { !setup || $0.required }) { p in
                    VStack(alignment: .leading, spacing: 0) {
                        SettingRow(title: p.name(on: model.system), detail: p.why) {
                            if model.granted.contains(p) {
                                Label(p == .accessibility && model.chosenAppsOnly ? "Chosen apps only" : "Allowed", systemImage: "checkmark").font(W.secondary).foregroundStyle(W.dim).fixedSize()
                            } else {
                                Button("Allow…") { model.allow(p) }.buttonStyle(PillStyle(strong: !setup || p == model.missing.first)).accessibilityLabel("Allow \(p.name(on: model.system))")
                            }
                            Button { openOutside(p.settingsURL) } label: { Image(systemName: "arrow.up.forward") }
                                .buttonStyle(RoundStyle())
                                .help("Open System Settings")
                                .accessibilityLabel("Open System Settings at \(p.name(on: model.system))")
                        }
                        if p == .accessibility, model.system.hasOverride, model.chosenAppsOnly || !model.granted.contains(p) {
                            OverrideSteps(chosenAppsOnly: model.chosenAppsOnly).padding(.bottom, 12)
                        }
                    }
                }
            }
            if !model.stale.isEmpty {
                Notice(title: "Is moonwalk allowed there already?", detail: "Then macOS still has the entry of an older version. This removes it and asks again.") {
                    Button("Ask again") { Task { await model.clearStale() } }.buttonStyle(PillStyle()).accessibilityLabel("Remove moonwalk's old entries and ask again")
                }
                .padding(.vertical, 8)
            }
            if setup || !model.missing.isEmpty {
                Text(setup ? "After Screen Recording, macOS asks once more whether moonwalk may directly access your screen and audio. Choose Allow."
                     : "macOS may ask you to open moonwalk again after you allow Screen Recording.").font(W.small).foregroundStyle(W.dim)
            }
        }
    }
}

