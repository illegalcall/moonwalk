import AppKit
import SwiftUI

/// What the one piece of glass shows. Each answers one question: can I talk, does it hear me, did it understand, what
/// is it doing, what is left, what did I get, what does it need, what went wrong.
enum GlassState: Equatable {
    case ready, listening, heard, working, steps, done, needsYou, typing, problem, notice, voiceSetup, live
}

/// Room around the glass in the panel, for its shadow and the spring's overshoot.
let glassMargin: CGFloat = 22

/// The parts of a capsule around its text: the mic, the gaps, Stop and the padding.
private let capsuleChrome: CGFloat = 8 + 40 + 12 + 12 + 36 + 10

private let choicePadding: CGFloat = 13

extension IslandModel {
    var glassState: GlassState {
        if composing { return .typing }
        if state.voiceSetup != nil { return .voiceSetup }
        if state.confirm != nil { return .needsYou }
        if notice != nil || micBlocked && microphoneBusy { return .problem }
        if liveBar { return .live }
        if state.active {
            // The answer being written shows as it comes, also while the task ends and while the mic is on.
            if let bubble, bubble.streaming { return isQuestion(bubble.body) ? .needsYou : .done }
            // The words of the request come first, then what runs. A status without an activity shows its steps at once.
            if activity != nil || state.activity == nil && (stepTotal != nil || !state.steps.isEmpty) { return stepsOpen ? .steps : .working }
            if state.goal == nil, state.mic { return bubble?.choices.isEmpty == false ? .needsYou : .listening }
            return .heard
        }
        if state.phase == .error || bubble?.error == true { return .problem }
        if bubble?.choices.isEmpty == false { return .needsYou }
        // An answer stays while the mic is on; the card shows that moonwalk listens. After its time, the listening bar.
        if let bubble { return isQuestion(bubble.body) ? .needsYou : .done }
        if state.live.on { return .ready }
        if microphoneBusy { return .listening }
        if handoffText != nil || droppedHintText != nil || state.status == .takeover || state.screenWaits { return .notice }
        return .ready
    }

    /// The glass shows a question with buttons for its answers.
    var choosing: Bool { glassState == .needsYou && state.confirm == nil && bubble?.choices.isEmpty == false }

    /// Side by side in pairs; one below the other when there are one or three or a label needs more than two lines.
    var choiceColumns: Int {
        let choices = bubble?.choices ?? []
        let half = (Look.cardWidth - 2 * Look.cardPadding - Look.space(2)) / 2 - 2 * choicePadding
        let longest = choices.map { drawn($0, font: .systemFont(ofSize: 15, weight: .semibold), color: .black).size().width }.max() ?? 0
        return [1, 3].contains(choices.count) || longest > 1.7 * half ? 1 : 2
    }

    /// The answer is a question for the user.
    func isQuestion(_ text: String) -> Bool {
        let t = plain(text).trimmingCharacters(in: .whitespacesAndNewlines)
        return t.hasSuffix("?") && t.count <= 200 && !t.contains("\n")
    }

    /// The request as heard: it widens the capsule up to a card's width, then takes a second line.
    var heardText: String { state.goal ?? statusText }
    var heardWidth: CGFloat {
        let text = (oneLine(heardText) as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 15, weight: .semibold), .kern: Look.whatTracking]).width
        return min(Look.cardWidth, max(Look.working.width, ceil(text) + capsuleChrome))
    }

    var glassWidth: CGFloat {
        switch glassState {
        case .ready: Look.ready.width + (state.live.camera ? cameraWidth : 0)
        case .listening: Look.listening.width
        case .heard: heardWidth
        case .working, .steps, .typing, .notice, .live: Look.working.width
        case .done, .needsYou, .problem: Look.cardWidth
        case .voiceSetup: Look.voiceSetupWidth
        }
    }

    /// Beside the mic as long as Claude looks through the camera.
    static let cameraText = "Claude sees the camera"
    private var cameraWidth: CGFloat {
        ceil((Self.cameraText as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13)]).width) + Look.space(2) + Look.space(4)
    }

    var glassRadius: CGFloat {
        switch glassState {
        case .ready, .listening: Look.ready.height / 2
        case .heard, .working, .steps, .typing, .notice, .live: Look.workingRadius
        case .done, .needsYou, .problem, .voiceSetup: Look.cardRadius
        }
    }

    /// Steps in all, when the server knows; no number and no rim without it.
    var stepTotal: Int? { state.stepCount.flatMap { $0 > 0 ? $0 : nil } }
    var stepsDone: Int { state.steps.filter { $0.status == .done || $0.status == .skipped }.count }
    var showsParts: Bool { !state.parts.isEmpty && !keepsSteps }
    /// The part of the rim drawn: steps done of all, only with a known total.
    var rimProgress: Double? {
        guard let total = stepTotal, state.active, !showsParts else { return nil }
        return min(1, Double(max(stepsDone, (state.stepIndex ?? 1) - 1)) / Double(total))
    }

    /// The current step in plain words.
    var stepTitle: String {
        if let activity { return activity.text }
        if let i = state.stepIndex, i >= 1, i <= state.steps.count { return state.steps[i - 1].label }
        if let running = state.steps.first(where: { $0.status == .running }) { return running.label }
        return state.detail ?? state.goal ?? "Working"
    }

    /// "Step 2 of 3" or "Part 1 of 2", only with a real count and the steps open; and what waits after this task.
    var stepDetail: String? {
        var parts: [String] = []
        if stepsOpen, showsParts { parts.append("Part \(max(1, state.parts.filter { $0.status != .pending }.count)) of \(state.parts.count)") }
        else if stepsOpen, let total = stepTotal, let i = state.stepIndex { parts.append("Step \(min(i, total)) of \(total)") }
        if !state.queue.isEmpty { parts.append(state.queue.count == 1 ? "1 more waiting" : "\(state.queue.count) more waiting") }
        else if state.jobs.count > 1 { parts.append("\(state.jobs.count) tasks") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// The answer's first sentence as the card title, the rest below it.
    var answerParts: (title: String, body: String) { titleAndRest(shownBody) }

    /// The answer card below its title, without the points that stand beside what they are about.
    var cardBlocks: [MarkdownBlock] {
        let (title, body) = answerParts
        if placed.isEmpty { return markdownBlocks(body) }
        var points = underMarkPoints
        if !title.isEmpty, let first = points.first, first.index == 0 {
            points[0].text = titleAndRest(first.text, shortIsTitle: false).body
            if points[0].text.isEmpty { points.removeFirst() }
        }
        return points.count == 1 ? [.paragraph(points[0].text)] : points.map { .bullet($0.text) }
    }

    /// Something in the finished answer to copy: a link, a path or a code.
    var copyable: String? {
        guard let bubble, !bubble.streaming, bubble.agents == nil else { return nil }
        for block in markdownBlocks(bubble.text) {
            if case .code(_, let code) = block { return code }
            guard let found = block.text.firstMatch(of: /https?:\/\/\S+|`[^`]+`|(?:^|\s)(\/[\w.\-]+){2,}/).map({ String($0.output.0) }) else { continue }
            if found.hasPrefix("http"), let link = inline(block.text).runs.lazy.compactMap(\.link).first { return link.absoluteString }
            return found.trimmingCharacters(in: CharacterSet(charactersIn: "` "))
        }
        return nil
    }

    /// What the problem card says and what its button does.
    var problemText: String {
        if let notice { return notice }
        if micBlocked { return "moonwalk needs the microphone to hear you." }
        var text = bubble?.text ?? state.detail ?? "Something went wrong."
        if text.lowercased().hasPrefix("error: ") { text = String(text.dropFirst(7)) }
        return text.prefix(1).uppercased() + text.dropFirst()
    }
    var problemButton: String { asksForMicrophone ? "Allow microphone" : "Show details" }
    var asksForMicrophone: Bool { notice == nil && micBlocked }

    /// The text of a passing notice.
    var noticeText: String {
        if let handoffText { return handoffText }
        if let droppedHintText { return droppedHintText }
        return state.status == .takeover ? "Stopped. You have the controls." : statusText
    }

    /// The glass's tone for the page behind it, kept until the page is clearly lighter or darker.
    func noteBackdrop(_ luminance: Double) {
        backdropLuminance = luminance
        let next = Look.tone(luminance: luminance, previous: tone)
        if next != tone { tone = next }
    }
}

/// The one piece of glass: its shape changes with the state, and the content fades in after it.
struct GlassPiece: View {
    @Bindable var model: IslandModel
    let actions: IslandActions
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let state = model.glassState
        let shape = RoundedRectangle(cornerRadius: model.glassRadius, style: .continuous)
        content(state)
            .id(state == .steps || state == .heard ? GlassState.working : state)  // one capsule from the request to the steps
            .transition(.opacity.animation(Look.fade.delay(reduceMotion ? 0 : 0.12)))
            .frame(width: model.glassWidth, alignment: .top)
            .fixedSize(horizontal: false, vertical: true)
            .clipShape(shape)
            .overlay { if let p = model.rimProgress, state == .steps { Rim(progress: p, radius: model.glassRadius).transition(.opacity.animation(Look.fade)) } }
            .lookGlass(shape)
            .contentShape(shape)
            .environment(\.glassTone, model.tone)
            .environment(\.glassScrim, model.tone == .dark ? Look.scrim(luminance: model.backdropLuminance ?? 0) : 0)
            .animation(.easeInOut(duration: 0.35), value: model.tone)
            .animation(Look.shape(reduceMotion: reduceMotion), value: state)
            .animation(Look.shape(reduceMotion: reduceMotion), value: model.glassWidth)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(islandSpace)) } action: { model.glassFrame = $0 }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("moonwalk")
            .accessibilityValue(model.statusText)
    }

    @ViewBuilder private func content(_ state: GlassState) -> some View {
        switch state {
        case .ready: ReadyContent(model: model, actions: actions)
        case .listening: ListeningContent(model: model, actions: actions)
        case .heard, .working, .steps: WorkingContent(model: model, actions: actions)
        case .done: DoneCard(model: model, actions: actions)
        case .needsYou:
            if model.choosing { ChoiceCard(model: model, actions: actions) } else { NeedsYouCard(model: model, actions: actions) }
        case .typing: TypingContent(model: model, actions: actions)
        case .problem: ProblemCard(model: model, actions: actions)
        case .notice: CapsuleRow(model: model, actions: actions, title: model.noticeText, detail: nil, stop: false, lines: 2)
        case .live: CapsuleRow(model: model, actions: actions, title: model.liveTitle, detail: model.liveDetail, stop: true)
        case .voiceSetup: if let v = model.state.voiceSetup { VoiceSetupCard(setup: v, model: model, actions: actions) }
        }
    }
}

// MARK: Parts

/// The microphone: a filled capsule, its stand and its foot.
struct MicGlyph: View {
    var color: Color?
    var blocked = false
    @Environment(\.glassTone) private var tone
    var body: some View {
        Image(systemName: blocked ? "mic.slash.fill" : "mic.fill")
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(color ?? tone.ink)
            .accessibilityHidden(true)
    }
}

/// The round control on the left of the capsule: the microphone, solid while it listens. Click to talk, drag to move.
struct MicDisc: View {
    @Bindable var model: IslandModel
    let actions: IslandActions
    var size: CGFloat
    /// What moonwalk does, in place of the microphone.
    var icon: ActivityKind?
    @Environment(\.glassTone) private var tone
    var body: some View {
        let on = model.microphoneBusy && !model.micBlocked
        ZStack {
            Circle().fill(on ? tone.solid : tone.control)
                .overlay(Circle().strokeBorder(on ? .clear : tone.controlEdge, lineWidth: 0.75))
                .shadow(color: .black.opacity(on ? 0.2 : 0), radius: 4, y: 2)
            if let icon { ActivityIcon(kind: icon, color: on ? tone.onSolid : tone.ink).transition(.handover) } else {
                MicGlyph(color: on ? tone.onSolid : tone.ink, blocked: model.micBlocked)
                    .opacity(model.state.micStarting ? 0.55 : 1)
                    .transition(.handover)
            }
            MicControl(value: model.micValue, clicked: actions.mic, dragged: actions.drag)
        }
        .frame(width: size, height: size)
    }
}

/// Stop: a rounded square in a round control.
struct StopButton: View {
    @Bindable var model: IslandModel
    let actions: IslandActions
    @Environment(\.glassTone) private var tone
    var body: some View {
        Circle().fill(tone.control)
            .overlay(Circle().strokeBorder(tone.controlEdge, lineWidth: 0.75))
            .overlay(RoundedRectangle(cornerRadius: 3, style: .continuous).fill(tone.ink).frame(width: 11, height: 11))
            .frame(width: Look.disc, height: Look.disc)
            .firstClick(model.state.active ? "Stop task" : "Stop listening", action: actions.stop)
    }
}

/// A page runs: a ring just inside the glass, thicker for a moment with each step.
struct LiveRing: View {
    let steps: Int
    @Environment(\.glassTone) private var tone
    @State private var strong = false
    var body: some View {
        Circle().strokeBorder(tone.ink, lineWidth: strong ? 5 : 2.5).padding(2)
            .shadow(color: tone.ink.opacity(0.5), radius: strong ? 5 : 2)
            .animation(.easeOut(duration: 0.12), value: strong)
            .task(id: steps) {
                guard steps > 0 else { return }
                strong = true
                try? await Task.sleep(for: .milliseconds(350))
                if !Task.isCancelled { strong = false }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// Progress along the rim: done steps of all, in the glass's ink, so it shows on a light page too.
struct Rim: View {
    let progress: Double
    let radius: CGFloat
    @Environment(\.glassTone) private var tone
    var body: some View {
        let shape = RimPath(radius: radius - 1.3).inset(by: 1.3)
        ZStack {
            shape.trim(from: 0, to: progress).stroke(tone.ink.opacity(tone == .light ? 0.18 : 0.45), style: StrokeStyle(lineWidth: 6, lineCap: .round)).blur(radius: 4)
            shape.trim(from: 0, to: progress).stroke(tone.ink, style: StrokeStyle(lineWidth: 2.4, lineCap: .round))
        }
        .animation(.easeInOut(duration: 0.6), value: progress)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The outline of the glass from the middle of its top edge, clockwise, so progress grows to the right first.
struct RimPath: InsettableShape {
    var radius: CGFloat
    var inset: CGFloat = 0
    func inset(by amount: CGFloat) -> RimPath { RimPath(radius: radius, inset: inset + amount) }
    func path(in rect: CGRect) -> Path {
        let r = rect.insetBy(dx: inset, dy: inset), c = min(radius, r.width / 2, r.height / 2)
        var p = Path()
        p.move(to: CGPoint(x: r.midX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX - c, y: r.minY))
        p.addArc(center: CGPoint(x: r.maxX - c, y: r.minY + c), radius: c, startAngle: .degrees(-90), endAngle: .degrees(0), clockwise: false)
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY - c))
        p.addArc(center: CGPoint(x: r.maxX - c, y: r.maxY - c), radius: c, startAngle: .degrees(0), endAngle: .degrees(90), clockwise: false)
        p.addLine(to: CGPoint(x: r.minX + c, y: r.maxY))
        p.addArc(center: CGPoint(x: r.minX + c, y: r.maxY - c), radius: c, startAngle: .degrees(90), endAngle: .degrees(180), clockwise: false)
        p.addLine(to: CGPoint(x: r.minX, y: r.minY + c))
        p.addArc(center: CGPoint(x: r.minX + c, y: r.minY + c), radius: c, startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false)
        p.closeSubpath()
        return p
    }
}

/// A capsule: the mic, a line of text (or `lines`) with a detail below it, and Stop while a task runs.
struct CapsuleRow: View {
    @Bindable var model: IslandModel
    let actions: IslandActions
    let title: String
    let detail: String?
    let stop: Bool
    var lines = 1
    var icon: ActivityKind?
    var body: some View {
        let title = oneLine(title)
        HStack(spacing: Look.space(3)) {
            MicDisc(model: model, actions: actions, size: Look.working.height - 16, icon: icon)
            VStack(alignment: .leading, spacing: 1) {
                ZStack(alignment: .leading) {
                    Text(title).font(Look.what).tracking(Look.whatTracking).lineLimit(lines).truncationMode(.tail)
                        .fixedSize(horizontal: false, vertical: true).onGlass()
                        // Else the words slide through each other to their new line breaks when the glass changes its width.
                        .contentTransition(.identity)
                        .id(title).transition(.handover)
                }
                if let detail { Text(oneLine(detail)).font(Look.detail).lineLimit(1).onGlass(opacity: Look.detailOpacity) }
            }
            .animation(Look.fade, value: title)
            .glassScrim()
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(title)
            if stop && (model.state.active || model.state.mic || model.state.live.on) { StopButton(model: model, actions: actions) }
        }
        .padding(.leading, 8).padding(.trailing, 10).padding(.vertical, 8)
        .frame(minHeight: Look.working.height)
    }
}

// MARK: States

struct ReadyContent: View {
    @Bindable var model: IslandModel
    let actions: IslandActions
    var body: some View {
        HStack(spacing: Look.space(2)) {
            ZStack {
                MicGlyph(blocked: model.micBlocked).opacity(model.state.status == .connecting ? 0.5 : 1)
                MicControl(value: model.micValue, clicked: actions.mic, dragged: actions.drag)
            }
            .frame(width: Look.ready.width, height: Look.ready.height)
            .overlay { if model.state.live.on { LiveRing(steps: model.state.liveSteps) } }
            if model.state.live.camera {
                Text(IslandModel.cameraText).font(Look.detail).lineLimit(1).fixedSize().onGlass().glassScrim()
                Spacer(minLength: 0)
            }
        }
        .help(model.state.live.on ? "Stop \(model.state.live.plan.title)" : model.state.status == .connecting ? "Connecting" : "Talk (click, or hold Right Option)")
    }
}

/// The wave of the microphone, small and grey while somebody else speaks.
struct Wave: View {
    let model: IslandModel
    var bars = 21
    var body: some View {
        MicWave(levels: model.levels, bars: bars, low: model.state.otherVoice)
            .opacity(model.state.otherVoice ? 0.38 : 1)
            .accessibilityHidden(true)
    }
}

/// The user reads three sentences aloud, so that moonwalk knows the voice.
struct VoiceSetupCard: View {
    let setup: VoiceSetup
    let model: IslandModel
    let actions: IslandActions
    @Environment(\.glassTone) private var tone
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        Group {
            if setup.done { done } else if let why = setup.failed { failed(why) } else { reading }
        }
        .frame(width: Look.voiceSetupWidth, alignment: .leading)
    }

    private var reading: some View {
        VStack(alignment: .leading, spacing: 0) {
            header(setup.sentence.isEmpty ? "One moment" : setup.say.isEmpty ? "Read this aloud" : setup.say)
            sentence.font(Look.sentence).tracking(-0.3).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 52, alignment: .topLeading)
                .shadow(color: tone.textShadow, radius: 1, y: tone == .light ? 0.5 : 1)
                .glassScrim()
                .padding(.top, 13).padding(.bottom, 15)
                .animation(reduceMotion ? nil : Look.fade, value: setup.lit)
            HStack {
                Wave(model: model, bars: 13)
                Spacer()
                HStack(spacing: 5) {
                    ForEach(0..<VoiceSetup.steps, id: \.self) { i in
                        Capsule().fill(tone.ink.opacity(i <= setup.step ? 1 : 0.22)).frame(width: 22, height: 5)
                    }
                }
                .accessibilityElement()
                .accessibilityLabel("Progress")
                .accessibilityValue("Sentence \(setup.step + 1) of \(VoiceSetup.steps)")
            }
        }
        .padding(.top, 17).padding(.horizontal, 18).padding(.bottom, 12)
    }

    /// The words that were heard are bright, the others wait.
    private var sentence: Text {
        if setup.sentence.isEmpty {
            return Text(setup.loading.map { "Getting ready, \($0.formatted(.percent.precision(.fractionLength(0))))" } ?? "Getting ready")
                .foregroundStyle(tone.ink.opacity(Look.unheardOpacity))
        }
        let words = setup.sentence.split(separator: " ")
        let heard = Text(words.prefix(setup.lit).joined(separator: " ")).foregroundStyle(tone.ink)
        let waiting = Text(words.dropFirst(setup.lit).joined(separator: " ")).foregroundStyle(tone.ink.opacity(Look.unheardOpacity))
        return Text("\(heard)\(setup.lit > 0 && setup.lit < words.count ? " " : "")\(waiting)")
    }

    private func header(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 9) {
            Text(text).font(Look.detail).fixedSize(horizontal: false, vertical: true).onGlass(opacity: Look.detailOpacity)
                .glassScrim().frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
            Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(tone.ink)
                .frame(width: 26, height: 26)
                .background(Circle().fill(tone.control)).overlay(Circle().strokeBorder(tone.controlEdge, lineWidth: 0.75))
                .firstClick("Close", hint: "Ends the set-up", action: actions.closeVoiceSetup)
        }
    }

    private var done: some View {
        HStack(spacing: Look.space(3)) {
            Circle().fill(tone.solid).frame(width: Look.disc, height: Look.disc)
                .overlay(Image(systemName: "checkmark").font(.system(size: 15, weight: .bold)).foregroundStyle(tone.onSolid))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text("I know your voice now").font(Look.what).tracking(Look.whatTracking).onGlass()
                Text("Anyone can still say stop").font(Look.detail).onGlass(opacity: Look.detailOpacity)
            }
            .glassScrim()
        }
        .padding(.vertical, 14).padding(.leading, 13).padding(.trailing, 16)
        .accessibilityElement(children: .combine)
    }

    private func failed(_ why: String) -> some View {
        VStack(alignment: .leading, spacing: Look.space(3)) {
            header(why)
            if model.micBlocked { CardButton(title: "Allow microphone", main: true) { actions.closeVoiceSetup(); actions.mic() } }
        }
        .padding(.vertical, 17).padding(.horizontal, 18)
    }
}

struct ListeningContent: View {
    @Bindable var model: IslandModel
    let actions: IslandActions
    @Environment(\.glassTone) private var tone
    var body: some View {
        HStack(spacing: Look.space(3)) {
            MicDisc(model: model, actions: actions, size: Look.listening.height - 8)
            Wave(model: model)
                .opacity(model.waitingDots ? 0 : 1)
                .overlay { if model.waitingDots { BreathingDots(color: tone.ink, size: 5).transition(.opacity) } }
                .animation(.easeInOut(duration: 0.3), value: model.waitingDots)
        }
        .padding(.leading, 4).padding(.trailing, 16)
        .frame(width: Look.listening.width, height: Look.listening.height, alignment: .leading)
    }
}

struct WorkingContent: View {
    @Bindable var model: IslandModel
    let actions: IslandActions
    @Environment(\.glassTone) private var tone
    var body: some View {
        let open = model.glassState == .steps, heard = model.glassState == .heard
        VStack(spacing: 0) {
            // Open, the list says which step runs: the header says what was asked.
            CapsuleRow(model: model, actions: actions, title: heard ? model.heardText : open ? (model.state.goal ?? model.stepTitle) : model.stepTitle,
                       detail: heard ? nil : model.stepDetail, stop: true, lines: heard || open ? 2 : 1, icon: model.activity?.kind)
                .overlay {
                    if !heard {
                        Color.clear.firstClick(model.stepsOpen ? "Hide steps" : "Show steps") { if model.stepsOpen || !model.state.steps.isEmpty { model.stepsOpen.toggle() } }
                    }
                }
            if open {
                Rectangle().fill(tone.hairline).frame(height: 1)
                StepList(steps: model.showsParts ? model.state.parts : model.state.steps, since: model.showsParts ? model.state.partSince : nil,
                         named: model.showsParts) { if !model.showsParts { model.keepsSteps = true } }
                    .glassScrim()
                    .transition(.opacity.animation(Look.fade.delay(0.12)))
            }
        }
    }
}

/// The steps, a few at once. The running one stays in view unless the user has scrolled away from it.
struct StepList: View {
    let steps: [AgentStep]
    /// Since when the running one runs, when its time shows.
    var since: Date?
    /// Whether these are the names of the parts; they fade in once the steps have faded out.
    var named = false
    var scrolled: () -> Void = {}
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The most steps there were: a step that leaves does not make the glass smaller.
    @State private var most = 0
    @State private var touched = false
    /// The way of the list's own last move, at first the one to its place when it opens; none once the user scrolls.
    @State private var way: ClosedRange<CGFloat>?
    @State private var probe = NSView()
    /// Kept as state: a `ScrollViewProxy` can lose a scroll that comes right after the list opened, and reports nothing.
    @State private var position = ScrollPosition()
    @State private var hidden = Hidden()
    private struct Hidden: Equatable { var above = false, below = false }
    private static let top: CGFloat = 2, bottom: CGFloat = 6

    private var rows: Int { min(Look.stepRows, max(1, most, steps.count)) }
    private var height: CGFloat { CGFloat(rows) * Look.stepRow + Self.top + Self.bottom }
    /// The running step, or the last one that ran.
    private var current: Int { steps.firstIndex { $0.status == .running } ?? steps.lastIndex { $0.status != .pending } ?? 0 }
    /// Where the list stands with the running step in the middle.
    private var place: CGFloat { max(0, min(middle(current) - height / 2, CGFloat(steps.count) * Look.stepRow + Self.top + Self.bottom - height)) }
    private func middle(_ step: Int) -> CGFloat { Self.top + (CGFloat(step) + 0.5) * Look.stepRow }

    /// The scroll view, unless the user has scrolled away from the step `old`. Its own position counts: on a busy Mac
    /// SwiftUI can report the end of a scroll with the position from before it.
    private func followed(from old: Int) -> NSScrollView? {
        guard !touched, let scroll = probe.enclosingScrollView, let list = scroll.documentView else { return nil }
        let seen = scroll.contentView.bounds
        let there = way?.contains(seen.minY) == true || (seen.minY...seen.maxY).contains(min(middle(old), list.frame.height))
        return there ? scroll : nil
    }

    private func follow(from old: Int) {
        guard let scroll = followed(from: old) else { return }
        let y = scroll.contentView.bounds.minY
        let to = place
        way = min(y, to) - 2...max(y, to) + 2
        guard abs(to - y) > 1 else { return }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) { position.scrollTo(y: to) }
    }

    var body: some View {
        ScrollView {
            ZStack(alignment: .top) {
                VStack(spacing: 0) {
                    ForEach(steps) { step in StepRow(step: step, since: step.status == .running ? since : nil) }
                }
                .id(named)
                .transition(.asymmetric(insertion: .opacity.animation(Look.fade.delay(0.15)), removal: .opacity.animation(.easeOut(duration: 0.15))))
            }
            .animation(Look.fade, value: named)
            .padding(.horizontal, 18).padding(.top, Self.top).padding(.bottom, Self.bottom)
            .background { Probe(view: probe) }
        }
        .scrollPosition($position)
        .scrollBounceBehavior(.basedOnSize)
        .onScrollPhaseChange { was, new in
            touched = new != .idle && new != .animating
            if touched { way = nil }
            // On a busy Mac a move that the next one overtakes can end at its own step.
            if was == .animating, new == .idle, way != nil { DispatchQueue.main.async { follow(from: current) } }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSScrollView.didLiveScrollNotification)) {
            if let scroll = $0.object as? NSScrollView, scroll == probe.enclosingScrollView { scrolled() }
        }
        .onScrollGeometryChange(for: Hidden.self) {
            Hidden(above: $0.visibleRect.minY > 1, below: $0.visibleRect.maxY < $0.contentSize.height - 1)
        } action: { hidden = $1 }
        .mask {
            VStack(spacing: 0) {
                LinearGradient(colors: [hidden.above ? .clear : .black, .black], startPoint: .top, endPoint: .bottom).frame(height: Look.space(5))
                Color.black
                LinearGradient(colors: [.black, hidden.below ? .clear : .black], startPoint: .top, endPoint: .bottom).frame(height: Look.space(5))
            }
        }
        .frame(height: height)
        .animation(Look.shape(reduceMotion: reduceMotion), value: height)
        .onAppear {
            way = 0...CGFloat.infinity
            position.scrollTo(y: place)
        }
        .onChange(of: steps.count, initial: true) { most = max(most, steps.count) }
        .onChange(of: current) { old, _ in
            guard followed(from: old) != nil else { return }
            // After this update: with new rows in it, the list first goes back to the row it was at.
            DispatchQueue.main.async { follow(from: old) }
        }
    }
}

private struct Probe: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ view: NSView, context: Context) {}
}

struct StepRow: View {
    let step: AgentStep
    var since: Date?
    var body: some View {
        HStack(spacing: Look.space(3)) {
            StepMark(status: step.status).frame(width: 19, height: 19)
            Text(oneLine(step.label)).font(step.status == .pending ? .system(size: 15) : Look.what).tracking(Look.whatTracking).lineLimit(1)
                .onGlass(opacity: step.status == .pending ? Look.pendingOpacity : 1)
            Spacer(minLength: 0)
            if let since {
                Text(since, style: .timer).font(Look.detail).monospacedDigit().onGlass(opacity: Look.detailOpacity).fixedSize()
            }
        }
        .frame(height: Look.stepRow)
        .accessibilityElement(children: .combine)
        .accessibilityValue(step.status.rawValue)
    }
}

/// Done: a solid disc with a tick. Running: a ring that turns. Still to come: a thin circle.
struct StepMark: View {
    let status: AgentStep.Status
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.glassTone) private var tone
    @State private var turn = false
    var body: some View {
        switch status {
        case .done, .skipped:
            Circle().fill(tone.solid).overlay(Image(systemName: "checkmark").font(.system(size: 9.5, weight: .heavy)).foregroundStyle(tone.onSolid))
        case .running:
            ZStack {
                Circle().stroke(tone.ink.opacity(0.3), lineWidth: 2.2)
                Circle().trim(from: 0, to: 0.25).stroke(tone.ink, style: StrokeStyle(lineWidth: 2.4, lineCap: .round))
                    .rotationEffect(.degrees(turn ? 360 : 0))
            }
            .padding(1)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.linear(duration: Look.ringPeriod).repeatForever(autoreverses: false)) { turn = true }
            }
        case .failed:
            Circle().fill(Look.failure).overlay(Image(systemName: "exclamationmark").font(.system(size: 10, weight: .heavy)).foregroundStyle(.white))
        case .pending:
            Circle().stroke(tone.ink.opacity(0.6), lineWidth: 1.6).padding(1)
        }
    }
}

/// A button in a card: solid for the main one, glass-coloured for the others.
struct CardButton: View {
    let title: String
    var main = false
    let action: () -> Void
    @Environment(\.glassTone) private var tone
    var body: some View {
        Text(title).font(Look.what).tracking(Look.whatTracking)
            .foregroundStyle(main ? tone.onSolid : tone.ink)
            .padding(.horizontal, 18).frame(height: 38)
            .background(Capsule().fill(main ? tone.solid : tone.control)
                .shadow(color: .black.opacity(main ? 0.18 : 0), radius: 6, y: 3))
            .overlay(Capsule().strokeBorder(main ? .clear : tone.controlEdge, lineWidth: 0.75))
            .firstClick(title, action: action)
    }
}

/// A card's text, scrolled when it is taller than its share of the screen.
struct CardText: View {
    let title: String
    let blocks: [MarkdownBlock]
    let streaming: Bool
    var maxHeight: CGFloat
    let open: (URL) -> Void
    @Environment(\.glassTone) private var tone
    var body: some View {
        let text = VStack(alignment: .leading, spacing: Look.space(1)) {
            if !title.isEmpty {
                glassText(inline(title)).font(Look.title).tracking(-0.3).fixedSize(horizontal: false, vertical: true).onGlass()
            }
            ForEach(Array(blocks.enumerated()), id: \.offset) { i, block in
                line(block, last: i == blocks.count - 1).padding(.top, i > 0 && startsPart(block) ? Look.space(1) : 0)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .linkClicks(open)
        ViewThatFits(in: .vertical) {
            text
            // The text fades out at the lower edge, where it goes on.
            ScrollView { text.padding(.bottom, Look.space(6)) }.scrollIndicatorsFlash(onAppear: true)
                .mask { VStack(spacing: 0) { Color.black; LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: Look.space(8)) } }
        }
        .frame(maxHeight: maxHeight)
        .glassScrim()
    }

    private func startsPart(_ block: MarkdownBlock) -> Bool {
        switch block {
        case .bullet, .numbered: false
        case .heading, .code, .paragraph, .picture, .table: true
        }
    }

    @ViewBuilder private func line(_ block: MarkdownBlock, last: Bool) -> some View {
        let words = glassText(inline(block.text + (streaming && last ? " \u{25CF}" : "")))
        switch block {
        case .heading: detail(words.fontWeight(.semibold), opacity: 1)
        case .paragraph, .picture: detail(words)
        case .table(let rows): TableRows(rows: rows, line: tone.ink.opacity(0.2)) { cell, name in detail(name ? glassText(inline(cell)).fontWeight(.semibold) : glassText(inline(cell))) }
        case .bullet:
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Circle().fill(tone.ink.opacity(Look.detailOpacity)).frame(width: 4, height: 4).alignmentGuide(.firstTextBaseline) { $0.height + 1 }
                detail(words)
            }
        case .numbered(let n, _): HStack(alignment: .firstTextBaseline, spacing: 6) { detail(Text("\(n).")); detail(words) }
        case .code(_, let code): detail(Text(code).monospaced()).padding(.leading, Look.space(3))
        }
    }

    private func detail(_ text: Text, opacity: Double = Look.detailOpacity) -> some View {
        text.font(Look.detail).lineSpacing(2).fixedSize(horizontal: false, vertical: true).onGlass(opacity: opacity)
    }
}

private var cardMaxHeight: CGFloat { (NSScreen.main?.visibleFrame.height ?? 900) * Look.maxHeightShare - 120 }

/// What the answer brought: one picture large, or up to five as a collage with a count of the rest, its corners
/// concentric with the card's.
struct ResultPictures: View {
    let images: [NSImage]
    var body: some View {
        let shown = Array(images.prefix(5)), more = images.count - shown.count
        let gap: CGFloat = 4
        HStack(spacing: gap) {
            tile(shown[0])
            if shown.count > 1 {
                let rest = Array(shown.dropFirst())
                let columns = rest.count > 2 ? 2 : 1
                Grid(horizontalSpacing: gap, verticalSpacing: gap) {
                    ForEach(0..<((rest.count + columns - 1) / columns), id: \.self) { row in
                        GridRow {
                            ForEach(0..<columns, id: \.self) { c in
                                let i = row * columns + c
                                if i < rest.count {
                                    tile(rest[i]).overlay {
                                        if more > 0, i == rest.count - 1 {
                                            Text("+\(more)").font(Look.title).monospacedDigit().foregroundStyle(.white)
                                                .frame(maxWidth: .infinity, maxHeight: .infinity).background(Look.navy.opacity(0.48))
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                .frame(width: (Look.cardWidth - 2 * Look.cardPadding) * (columns == 2 ? 0.55 : 0.4))
            }
        }
        .frame(height: 150)
        .clipShape(RoundedRectangle(cornerRadius: Look.cardInner, style: .continuous))
    }

    private func tile(_ image: NSImage) -> some View {
        Color.clear.overlay(Image(nsImage: image).resizable().scaledToFill()).clipped()
    }
}

struct DoneCard: View {
    @Bindable var model: IslandModel
    let actions: IslandActions
    var body: some View {
        let parts = model.answerParts
        let blocks = model.cardBlocks
        VStack(alignment: .leading, spacing: 0) {
            if !model.artifactImages.isEmpty {
                ResultPictures(images: model.artifactImages).padding(.bottom, 14)
            }
            VStack(alignment: .leading, spacing: Look.space(3)) {
                if let agents = model.bubble?.agents {
                    AgentsList(agents: agents)
                } else if parts.title.isEmpty, blocks.isEmpty, let notes = model.bubble?.notes {
                    NotesCard(changes: notes.changes, open: actions.memory)
                } else {
                    CardText(title: parts.title, blocks: blocks, streaming: model.bubble?.streaming == true, maxHeight: cardMaxHeight, open: actions.link)
                }
                if model.artifact != nil || model.copyable != nil {
                    HStack(spacing: Look.space(2)) {
                        if let a = model.artifact { CardButton(title: "Open", main: true) { actions.chat?(a.id) } }
                        if let c = model.copyable {
                            CardButton(title: "Copy", main: model.artifact == nil) { actions.copy(c) }
                        }
                    }
                }
                if let notes = model.bubble?.notes, !notes.body.isEmpty {
                    ForEach(Array(notes.changes.enumerated()), id: \.offset) { _, c in NoteLine(change: c, open: actions.memory) }
                        .zIndex(-1)  // its shade goes under the text above
                }
            }
            .padding(.horizontal, 8)
        }
        .padding(Look.cardPadding)
        .padding(.top, model.artifactImages.isEmpty ? 6 : 0).padding(.bottom, 6)
        .frame(width: Look.cardWidth, alignment: .leading)
        .contentShape(Rectangle())
        .firstClick("Answer", hint: "Opens Chat") { actions.chat?(model.artifact?.id) }
        .listening(model, actions)
        .overlay(alignment: .topTrailing) { CardClose(model: model) }
        .onHover { model.hovering = $0 }
    }
}

extension View {
    /// While the mic is on: its lit disc in the card's lower corner, as in the listening bar; a click turns it off.
    func listening(_ model: IslandModel, _ actions: IslandActions) -> some View {
        let on = model.microphoneBusy && !model.micBlocked
        return padding(.bottom, on ? Look.listening.height - 8 : 0)
            .overlay(alignment: .bottomTrailing) {
                if on { MicDisc(model: model, actions: actions, size: Look.listening.height - 16).padding(12) }
            }
    }
}

/// The answers to a question as tiles.
struct ChoiceTiles: View {
    let choices: [String]
    let columns: Int
    let choose: (String) -> Void
    @Environment(\.glassTone) private var tone
    var body: some View {
        VStack(spacing: Look.space(2)) {
            ForEach(Array(stride(from: 0, to: choices.count, by: columns)), id: \.self) { i in
                HStack(spacing: Look.space(2)) {
                    ForEach(choices[i..<min(i + columns, choices.count)], id: \.self, content: tile)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func tile(_ choice: String) -> some View {
        let shape = RoundedRectangle(cornerRadius: Look.cardInner, style: .continuous)
        return glassText(styled(choice)).font(Look.what).tracking(Look.whatTracking).lineLimit(3).onGlass()
            .padding(.horizontal, choicePadding).padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: columns == 1 ? 44 : 64, maxHeight: .infinity, alignment: columns == 1 ? .leading : .bottomLeading)
            .background(shape.fill(tone.control)).overlay(shape.strokeBorder(tone.controlEdge, lineWidth: 0.75))
            .firstClick(plain(choice)) { choose(choice) }
    }
}

/// The round close button in a card's corner.
struct CardClose: View {
    @Bindable var model: IslandModel
    @Environment(\.glassTone) private var tone
    var body: some View {
        if model.hovering {
            Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(tone.ink)
                .frame(width: 22, height: 22).background(Circle().fill(tone.control))
                .firstClick("Close") { model.closeBubble() }
                .padding(10)
        }
    }
}

/// A question with its answers as tiles. Clicks beside the tiles go to what is below the glass.
struct ChoiceCard: View {
    @Bindable var model: IslandModel
    let actions: IslandActions
    var body: some View {
        VStack(alignment: .leading, spacing: Look.space(3)) {
            HStack(alignment: .firstTextBaseline, spacing: Look.space(3)) {
                glassText(styled(model.shownText)).font(Look.title).tracking(-0.3).fixedSize(horizontal: false, vertical: true).onGlass()
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(model.state.partial ? model.statusText : "Say it, or click").font(Look.detail).lineLimit(1).fixedSize()
                    .onGlass(opacity: Look.detailOpacity).opacity(model.hovering ? 0 : 1)
            }
            .glassScrim()
            .padding(.horizontal, 8)
            ChoiceTiles(choices: model.bubble?.choices ?? [], columns: model.choiceColumns, choose: actions.send)
        }
        .padding(Look.cardPadding).padding(.top, 5)
        .frame(width: Look.cardWidth, alignment: .leading)
        .listening(model, actions)
        .overlay(alignment: .topTrailing) { CardClose(model: model) }
    }
}

/// One question, answered in words, or with Allow and Deny for a held step.
struct NeedsYouCard: View {
    @Bindable var model: IslandModel
    let actions: IslandActions
    var body: some View {
        let asking = model.state.confirm != nil
        VStack(alignment: .leading, spacing: Look.space(3)) {
            VStack(alignment: .leading, spacing: 2) {
                (asking ? Text(model.approvalText) : glassText(styled(model.shownText))).font(Look.title).tracking(-0.3)
                    .fixedSize(horizontal: false, vertical: true).onGlass()
                Text(asking ? "Say it, or click" : "Say it, or type").font(Look.detail).onGlass(opacity: Look.detailOpacity)
            }
            .glassScrim()
            if asking {
                HStack(spacing: Look.space(2)) {
                    CardButton(title: "Allow", main: true) { actions.decide(true, false) }
                    CardButton(title: "Deny") { actions.decide(false, false) }
                }
            }
        }
        .padding(.horizontal, Look.cardPadding + 8).padding(.vertical, Look.cardPadding + 6)
        .frame(width: Look.cardWidth, alignment: .leading)
        .contentShape(Rectangle())
        .firstClick(asking ? "Question" : "Answer", hint: asking ? nil : "Type a reply") { if !asking { actions.compose() } }
        .listening(model, actions)
        .onHover { model.hovering = $0 }
    }
}

struct ProblemCard: View {
    @Bindable var model: IslandModel
    let actions: IslandActions
    var body: some View {
        VStack(alignment: .leading, spacing: Look.space(3)) {
            glassText(styled(model.problemText)).font(Look.what).tracking(Look.whatTracking).lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true).onGlass().glassScrim()
            CardButton(title: model.problemButton, main: true) {
                if model.asksForMicrophone { actions.mic() } else { actions.chat?(nil) }
            }
        }
        .padding(.horizontal, Look.cardPadding + 8).padding(.vertical, Look.cardPadding + 6)
        .frame(width: Look.cardWidth, alignment: .leading)
        .listening(model, actions)
        .onHover { model.hovering = $0 }
    }
}

struct TypingContent: View {
    @Bindable var model: IslandModel
    let actions: IslandActions
    @Environment(\.glassTone) private var tone
    var body: some View {
        HStack(alignment: .center, spacing: Look.space(2)) {
            ComposerField(text: $model.text, placeholder: model.composerPlaceholder, font: .systemFont(ofSize: 15),
                          height: model.composerHeight, focus: model.focus, onSubmit: submit, onEscape: actions.escape)
                .colorScheme(tone == .light ? .light : .dark)
                .glassScrim()
            Circle().fill(model.canSubmit ? tone.solid : tone.control)
                .overlay(Image(systemName: "arrow.up").font(.system(size: 15, weight: .bold))
                    .foregroundStyle(model.canSubmit ? tone.onSolid : tone.ink.opacity(0.5)))
                .frame(width: Look.disc, height: Look.disc)
                .firstClick(model.submitButtonTitle, action: submit)
        }
        .padding(.leading, 20).padding(.trailing, 10).padding(.vertical, 10)
        .frame(minHeight: Look.working.height)
    }

    private func submit() {
        let text = model.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        model.text = ""
        actions.send(text)
    }
}
