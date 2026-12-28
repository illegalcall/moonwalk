import AppKit
import CoreMedia
import Foundation
import ScreenCaptureKit
import Synchronization
@preconcurrency import WebRTC

func log(_ s: String) {
    print("[moonwalk] \(s)")
    appLog.withLock { $0 }?.write(s)
}

/// One WebRTC session with the server. All mutable state is touched only on `q`.
public final class Session: NSObject, @unchecked Sendable {
    let url: URL
    let live: Bool
    /// `--allow-apps`: when set, commands run only while one of these apps is frontmost.
    let allowedApps: Set<String>?
    let q = DispatchQueue(label: "moonwalk.session", qos: .userInitiated)
    let execQ = DispatchQueue(label: "moonwalk.exec", qos: .userInteractive)
    let backgroundClicks = Mutex(BackgroundClicks<BackgroundClickElement>())

    static let sharedFactory = {
        let factory = RTCPeerConnectionFactory(encoderFactory: RTCDefaultVideoEncoderFactory(), decoderFactory: RTCDefaultVideoDecoderFactory())
        factory.setOptions(RTCPeerConnectionFactoryOptions())  // without options WebRTC leaves out the loopback addresses
        return factory
    }()
    let factory: RTCPeerConnectionFactory
    /// Sent as X-Moonwalk-Token when the server was started with one.
    let token: String?
    var pc: RTCPeerConnection!
    var dc: RTCDataChannel!
    var videoSource: RTCVideoSource!
    var capturer: RTCVideoCapturer!
    var stream: SCStream?
    var tap: TakeoverTap?
    var talkControlKeys = TalkControlKeys()
    lazy var ax = AXTracker(allowedApps: allowedApps,
                            onActivity: { self.q.async { self.axNotified() } }) { text in self.q.async { self.axMessage(text) } }
    var frontmostApp: @Sendable () -> String? = frontmostAppName
    var windowContext: @Sendable (String?) -> WindowContext = liveWindowContext
    var windowGuard: @Sendable () -> WindowGuardState = liveWindowGuardState
    /// Test hook for the page state; nil reads it live.
    var pageReader: (@Sendable () -> PageState)?
    /// Test hook for the browser's Stop command; nil reads it live.
    var stopReader: (() -> Bool)?
    var stopCommand: StopCommand?
    /// Test hook for an element's value; nil reads it live.
    var valueReader: ((AXUIElement) -> String?)?
    /// Test hook for `AXTracker.unlisted`; nil reads the window.
    var unlistedReader: (@Sendable ([Selector]) -> [Selector])?
    /// Test hook for an element's frame; nil reads it live.
    var frameReader: ((AXUIElement) -> CGRect?)?
    /// How long a step waits for a page to finish loading, in seconds.
    var loadLimit = 5.0
    var pointer = PostedPointer.shared
    /// The mouse pointer in global points, also while an app hides it.
    var pointerLocation: @Sendable () -> CGPoint? = { CGEvent(source: nil)?.location }
    var now: @Sendable () -> CFTimeInterval = CACurrentMediaTime
    var lastPartialPrewarm: CFTimeInterval = 0
    var partialPrewarmMaxAge: CFTimeInterval = 0.4

    /// The last captured frame, at native size, and the display it shows.
    var lastFrame: (buffer: CVPixelBuffer, display: CGDirectDisplayID, sentAt: CFTimeInterval)?
    /// What waits for the first picture of a capture that sleeps, restarts or moves to another display, by number.
    var onFirstFrame: [(n: Int, body: () -> Void)] = []
    var firstFrameWaits = 0
    /// When ScreenCaptureKit last delivered a frame. Repeated frames do not count.
    var lastRealFrameAt: CFTimeInterval = 0
    /// When the frontmost app, its window title or its AX tree first changed after the last frame.
    var lastScreenChangeAt: CFTimeInterval = 0
    /// The displays when the capture started.
    var captureDisplays: [DisplayInfo] = []
    /// The display with the front window; its changes show in the video only when that is the captured display.
    var frontDisplayID: CGDirectDisplayID?
    var frontOnCaptured: Bool { frontDisplayID.map { $0 == capturedDisplayID } ?? true }
    /// Test hook for the open windows; nil reads them live.
    var windowEntries: (@Sendable () -> [WindowEntry])?
    var windowRows: (@Sendable () -> [[String: Any]])?
    var sentWindows: [WindowEntry]?
    /// Minimized windows, read again when the visible windows per app change (`visibleKey`).
    var minimizedCache: [WindowEntry] = []
    var visibleKey = ""
    var seenScreen = ""
    /// The display the video shows: the one with the front window, or the one switch_screen chose.
    var capturedDisplayID = CGMainDisplayID()
    /// The display the running stream captures.
    var streamDisplayID: CGDirectDisplayID = 0
    /// `seenScreen` when switch_screen chose a display; the video follows the front window again once it changes.
    var pinnedScreen: String?
    var displays: @Sendable () -> [DisplayInfo] = liveDisplays
    var locked: @Sendable () -> Bool = { mayReachOutside && screenLocked() }
    /// There is no display or it is locked. Read right before an input, so it needs no queue.
    let screenGone = Atomic<Bool>(false)
    /// That was so at some time since the planner's last picture.
    var screenLeft = false
    /// The pictures the server asked for, and whether the screen was there all the time since.
    var stills: [String: Bool] = [:]
    /// Set by `start()`; before it there is no capture to restart.
    var captureWanted = false
    var captureGeneration = 0
    var captureStopping = false
    /// A capture restart waiting to run, or running.
    var restartDue: DispatchWorkItem?
    var restarting = false
    var content: @Sendable () async throws -> sending SCShareableContent = screenContent
    /// Seconds without an answer from macOS after which the bar says so. It gives none while its own question is open.
    var contentLimit = 5.0
    /// Capture starts or streams that failed since the last real frame, for the retry backoff.
    var captureFailures = 0
    var observers: [(NotificationCenter, any NSObjectProtocol)] = []
    /// Counts talk-key presses, so a release does not close a microphone a later press opened.
    var pttRun = 0
    var pttActive = false
    var snapshot: [String: AnyHashable] = [:]
    var pending: [Command] = []
    var outbox: [String] = []
    var busy = false
    var armed = false
    var takenOver = false {
        didSet {
            guard takenOver else { return }
            liveRun.store(-1, ordering: .releasing)
            held.release()
        }
    }
    let held = HeldInput()
    /// What waits until a page, or a plan, holds nothing any more.
    var releaseWaiters: [(page: Bool, body: @Sendable (String?) -> Void)] = []
    /// Counts how often a page had to let go.
    let pageRuns = Atomic(0)
    /// Test hooks for the front app and the focus.
    var heldFront: @Sendable () -> pid_t = workspacePid
    var textFocused: @Sendable () -> Bool = {
        editableRoles.contains(focusedElement().flatMap { attr($0, kAXRoleAttribute) as? String } ?? "")
    }
    var snapshotsSuppressed: Bool { takenOver || closed || idle.sleeping }
    let micTrack: Bool
    var micGeneration = 0
    final class MicRestart: Sendable {
        private let cancelled = Mutex(false)
        var isCancelled: Bool { cancelled.withLock { $0 } }
        func cancel() { cancelled.withLock { $0 = true } }
    }

    var micCapture: MicCapture?
    var micRestart: MicRestart?
    var microphoneHealth: @Sendable (MicCapture) -> MicCaptureHealth = { $0.health }
    var startMicrophone: @Sendable (MicCapture, MicCaptureCallbacks) throws -> Void = { try $0.start(onReady: $1.ready, onPCM: $1.pcm) }
    let levels = MicLevels()
    var sendPCM: @Sendable (RTCDataChannel?, Data) -> Void = { dc, frame in
        guard dc?.readyState == .open else { return }
        dc?.sendData(RTCDataBuffer(data: frame, isBinary: true))
    }
    var preparedMicCapture: MicCapture?
    let micPreparation = DispatchQueue(label: "moonwalk.mic.prepare", qos: .userInitiated)
    var micPreparationRun = 0
    var preparingMicCapture: MicCapture?
    var micAuthorized: @Sendable () -> Bool = { MicCapture.authorized }
    /// The microphone was open before the set-up of Voice ID, so it stays open after it.
    var micBeforeSetup = false
    var prepareMicrophone: @Sendable (MicCapture) throws -> Void = { try $0.prepare() }
    var idle = SessionIdle()
    var composerOpen = false
    var awaitingWakeFrame = false
    var oneFramePending = false
    var lastFrameRequest: CFTimeInterval = 0
    let openMicAtStart: Bool
    var sessionID: String?
    /// Polls in a row with the input device open although there is no capture.
    var strayMic = 0
    var talked = false
    /// Frames of this app's visible windows in top-left points, without the overlay.
    var ownFrames: [CGRect] = []
    /// The island in the list of open windows, nil while it is hidden.
    var micEntry: WindowEntry?
    /// The command waiting for the user's answer, and the app that was in front when it was held.
    var confirming: String?
    var heldApp: pid_t?
    var confirmed: String?
    /// The "Work in background" setting: clicks and typing go through AX when the target allows it.
    var backgroundInput = true
    let inputQuiet = InputActivity()
    var inputContext: InputContext?
    var inputRevision = 0
    var restoreContext: @Sendable (InputContext, Bool) -> Bool = restoreInputContext
    var captureContext: @Sendable () -> InputContext? = captureInputContext
    var focused: @Sendable () -> AXUIElement? = focusedElement
    var role: @Sendable (AXUIElement) -> String = { attr($0, kAXRoleAttribute) as? String ?? "" }
    /// Test hook that replaces `act` and `execute`: gets the action and asks before it types, like `execute`.
    var post: (@Sendable (Action, () -> Bool) -> Bool)?
    var press: @Sendable (AXUIElement, String) -> AXError = axPerform
    /// The last click whose target was off, that target, since when, and the AX updates when it was pressed after all.
    var off: (id: String, target: Resolved?, since: Double, updates: Int) = ("", nil, 0, 0)
    var waitingCommands: Set<String> = []
    /// The command that last waited for the user, and how many polls it has waited in all.
    var inputWait = (id: "", polls: 0)
    var closed = false
    /// Called on `q` once when the connection ends. Without it the process exits, as the CLI wants.
    public var onClosed: (@Sendable () -> Void)?
    /// Called on `q` with the type and JSON of each message that is for the app's settings and not for the session.
    public var onMessage: (@Sendable (String, Data) -> Void)?
    /// Gets the captured frames and stills, for drawings that move with the screen.
    var follower: Follower? {
        didSet {
            follower?.locate = { [weak ax] t in
                if case .found(let r)? = ax?.resolve(t) { return r.node.frame }
                return nil
            }
        }
    }
    /// Called on `q` for what the overlay draws.
    public var onOverlay: (@Sendable (OverlayEvent) -> Void)?
    /// Shows the page of a live step.
    private(set) var livePage: Live?
    private var livePending = 0
    /// Moves the island on the main thread, for move_mic.
    var onMoveMic: (@MainActor @Sendable (MicMove, [DisplayInfo]) -> Ended)?
    /// Called on `q` after each change. Set it before `start()`.
    public var onState: (@Sendable (LauncherState) -> Void)?
    var state = LauncherState() {
        didSet {
            if state.mic || state.micStarting || state.active || state.confirm != nil || oldValue.mic || oldValue.micStarting || oldValue.active || oldValue.confirm != nil {
                if idle.sleeping { wakeNow() } else { idle.wake(at: now()) }
            }
            if state != oldValue { onState?(state) }
        }
    }

    struct PlanRun {
        var id: String
        var steps: [Step]
        var next = 0
        /// Tells a step that is still running whether its plan was cancelled, replaced or taken over.
        var run: Int
        /// What the running step reported, such as a match count.
        var detail: String?
        /// How the running step was delivered: background or foreground.
        var delivery: String?
        /// The front window the pre-action guard compares against; nil until the next step captures it.
        var baseline: WindowGuardState?
        /// The screen was gone since the plan began, or since the picture it was planned on.
        var old = false
        var openedApp = false
        var requiresControlQuiet = false
        /// The clock of the timed steps now running, and when the running one happened on it.
        var clock: TimedRun?
        var ranAt: Int?
        /// macOS's shortcuts for the running step when it has a time, read since the step was taken on.
        var hotkeys: Ahead<[[String]]>?
        /// The seconds between the changes that a `when` step saw repeat.
        var interval: Double?
        /// The captures of its `when` steps are open.
        var eyesOpen = false

        var running: Step? { next > 0 ? steps[next - 1] : nil }
        var following: Step? { next < steps.count ? steps[next] : nil }
        /// The page load of the running step, and when its action ended.
        var load = LoadWatch()
        /// The page was not read before the action, so the first reading after it counts as the state before.
        var pageUnread = false
        var actedAt: CFTimeInterval = 0
        var actedFrame = 0
        var startedAt: CFTimeInterval = 0
        /// What `Glances.ownChange` gave for the running step, up to the picture taken at `seen`.
        var own: (seen: CFTimeInterval, at: CFTimeInterval?) = (0, nil)
        /// The running step's check has failed so far.
        var checking = false
        var opensPage = false
        /// The address the step asks for, as given or typed.
        var asked: String?
        /// The step's check was false before its action, so a pass shows that the action worked.
        var checkProves = false
        /// `frames` when a frame was requested after the load.
        var loadFrame: Int?
        /// Whether the browser's Stop command was enabled before the step, and whether it showed that a page is coming.
        var stopBefore = true, pageComing = false
        /// When the step last waited for its page.
        var pageWaitEnd: CFTimeInterval = 0
        /// The elements before the step and their references.
        var earlier: [(AXNode, AXUIElement)] = []
        /// What its check waits for that a window with too many elements for the walk did not show before the step, what of
        /// that came, and when to look again.
        var unlisted: (texts: [Selector], came: [Selector], next: CFTimeInterval) = ([], [], 0)
        /// Set while a scroll step runs whose movement is not measured yet.
        var scroll: ScrollTrace?
    }
    var plan: PlanRun? {
        didSet {
            guard plan?.run != oldValue?.run else { return }
            closeEyes()
            held.release(page: false)
            // Without this the system may delay the timers of an app that is not in front.
            if let activity { ProcessInfo.processInfo.endActivity(activity) }
            activity = plan == nil ? nil : ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                                                                                 reason: "running steps")
        }
    }
    var activity: (any NSObjectProtocol)?
    /// The captures of the plan's `when` steps by step id, and that of the last one that ran.
    var eyes: [String: Eye] = [:]
    var lastEye: Eye?
    /// The captured display over the last minute of the task, for `answer`; the inputs since then, and when the picture that
    /// Claude got last was on the display.
    var glances = Glances()
    var inputs: [(t: CFTimeInterval, points: [CGPoint], click: Bool)] = []
    /// The click of the running plan step, to tell when it has settled whether anything changed.
    var clickWatch: ClickWatch?
    /// Pictures of the other displays while a task runs, and how they are taken.
    var elsewhere: [CGDirectDisplayID: OtherDisplay] = [:]
    var lookingSince: CFTimeInterval?
    var otherPicture: @Sendable (DisplayInfo, Int, Int) async -> [UInt8]? = { await displayCells($0, cols: $1, rows: $2) }
    /// The `when` steps that go on after their plan, and how their windows are pictured and found.
    var later: [LaterWait] = []
    var laterPicture: @Sendable (LaterWait) async -> [UInt8]? = { await laterCells($0) }
    var laterWindowExists: (@Sendable (CGWindowID) -> Bool)?
    var pictureAt: CFTimeInterval = 0
    /// The same of its last second look at a wait. That picture counts once a plan written for it replaces the wait.
    var lookedAt: CFTimeInterval = 0
    var answering: Answer?
    /// Tests show pictures to this instead of having the screen captured.
    var openEye: ((Eye) -> Void)?
    var planRuns = 0 { didSet { liveRun.store(planRuns, ordering: .releasing) } }
    /// `planRuns` for other queues, -1 from the moment the user stops it.
    let liveRun = Atomic(0)
    /// When the last action happened, on the clock of CACurrentMediaTime.
    var actedAt: CFTimeInterval = 0
    var watching: Watch?
    let captureFps: Int32 = 10
    var captureConfig: SCStreamConfiguration?
    /// The stream runs faster than `captureFps`, for a watch or an answer.
    var capturedFast = false
    /// This task waits for answers. An answer can come within 100 ms of the input.
    var awaitsAnswers = false
    var videoSentAt = -CFTimeInterval.infinity
    /// Tests get the action here instead of having it posted.
    var perform: (@Sendable (Action) -> Void)?
    /// Counters and time for the settle rule.
    var frames = 0, axUpdates = 0
    /// The settle values of a step in a text field that ended when the field showed it, until the screen has settled too.
    var unsettled: (since: CFTimeInterval, ax: Int, frame: Int)?
    /// The fields that `type` steps with a target filled.
    var filled: [FilledField] = []
    /// The ids that were there before the first of them was clicked, and the inputs Claude was told of since.
    var known: Set<String> = []
    /// The ids that were there when the last of them was typed, nil after a scroll: what is new then belongs to what opened.
    var beforeOpening: Set<String>?
    /// A press since the last check can have turned the page.
    var turned = false
    /// The step that moved the focus out of the last filled field.
    var leftFor = ""
    /// Test hooks: whether all text of a field got selected, whether the focus left the fields of the page, and what lies
    /// over an element at a point.
    var selectAll: @Sendable (AXUIElement) -> Bool = selectAllText
    var fieldReader: @Sendable (AXUIElement) -> TypingField? = typingField
    var leaveFields: (() -> Bool)?
    /// Test hook for `focusDirectly`.
    var focusField: ((AXUIElement) -> Bool)?
    var cover: @Sendable (AXUIElement, CGPoint) -> String? = covering
    var axAt: CFTimeInterval = 0
    var activityDue = false

    /// With `micTrack` the microphone may be opened: at once if `mic`, else by setMic. The process exits if the input
    /// device is open at any other time.
    public convenience init(url: URL, live: Bool, allowedApps: Set<String>? = nil, mic: Bool = true, micTrack: Bool = false,
                            token: String? = nil) {
        self.init(url: url, live: live, allowedApps: allowedApps, mic: mic, micTrack: micTrack, token: token,
                  factory: Self.sharedFactory)
    }

    init(url: URL, live: Bool, allowedApps: Set<String>?, mic: Bool, micTrack: Bool, token: String?, factory: RTCPeerConnectionFactory) {
        self.factory = factory
        self.token = token
        self.micTrack = micTrack
        self.url = url
        self.live = live
        self.allowedApps = allowedApps
        state.mic = false
        openMicAtStart = mic && micTrack
    }

    public func setTalkHotkey(_ hotkey: String?) {
        q.async { self.talkControlKeys = TalkControlKeys(hotkey: hotkey) }
    }

    public func start() async throws {
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.tcpCandidatePolicy = .disabled
        pc = factory.peerConnection(with: config, constraints: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil), delegate: self)

        videoSource = factory.videoSource(forScreenCast: true)
        capturer = RTCVideoCapturer(delegate: videoSource)
        let sendOnly = RTCRtpTransceiverInit()
        sendOnly.direction = .sendOnly
        sendOnly.streamIds = ["moonwalk"]
        let video = pc.addTransceiver(with: factory.videoTrack(with: videoSource, trackId: "screen"), init: sendOnly)
        // Keep rtx: without it libwebrtc sends probe padding on the H.264 SSRC, and aiortc turns
        // padding into an empty packet that puts its decoder into EOF state.
        let codecs = factory.rtpSenderCapabilities(forKind: kRTCMediaStreamTrackKindVideo).codecs.filter { $0.name == "H264" || $0.name == "rtx" }
        try video?.setCodecPreferences(codecs, error: ())
        log("audio input: \(openMicAtStart ? "\(inputDeviceName() ?? "unknown device") (--mic)" : "none")")

        let dcConfig = RTCDataChannelConfiguration()
        dcConfig.isOrdered = true
        dc = pc.dataChannel(forLabel: "events", configuration: dcConfig)
        dc.delegate = self

        // Not awaited: macOS may not answer before the user does.
        q.async {
            self.captureWanted = true
            self.restartNow("start")
            self.repeatFrame()
        }
        let ws = NSWorkspace.shared.notificationCenter
        let events: [(NotificationCenter, Notification.Name, String)] = [
            (ws, NSWorkspace.didWakeNotification, "wake"), (ws, NSWorkspace.activeSpaceDidChangeNotification, "Space changed"),
            (.default, NSApplication.didChangeScreenParametersNotification, "displays changed"),
            (DistributedNotificationCenter.default(), Notification.Name("com.apple.screenIsLocked"), "screen locked"),
            (DistributedNotificationCenter.default(), Notification.Name("com.apple.screenIsUnlocked"), "screen unlocked"),
        ]
        // Posted on the main thread, where NSScreen may be read.
        let names = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                           object: nil, queue: .main) { _ in MainActor.assumeIsolated { refreshDisplayNames() } }
        nonisolated(unsafe) let tokens = events.map { center, name, why in
            (center, center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                guard let session = self else { return }
                session.q.async { session.checkDisplay() }
                session.q.asyncAfter(deadline: .now() + 0.5) {
                    guard !session.screenGone.load(ordering: .relaxed) else { return }
                    // It also comes when the displays are as they were.
                    if name == NSApplication.didChangeScreenParametersNotification, session.stream != nil,
                       session.displays() == session.captureDisplays { return }
                    session.captureAgain(why)
                }
            })
        }
        nonisolated(unsafe) let all = tokens + [(NotificationCenter.default, names)]
        q.async { self.observers = all }
        await MainActor.run { refreshDisplayNames() }

        tap = await MainActor.run {
            TakeoverTap(talkControls: self.q.sync { self.talkControlKeys }, input: self.inputQuiet) { i in self.q.async { self.localInput(i) } }
        }
        if tap == nil { log("takeover detection off: event tap needs Input Monitoring") }

        try await signal(pc, ["stills": true])
        log("signaling done, answer from \(url)")

        // ponytail: 1 s poll for display and frontmost-app changes; switch to notifications if latency matters.
        q.async { self.prepareMic(); self.pollSnapshot() }
    }

    /// Sends the offer of `pc` to the server and applies the answer. `extra` goes into the request.
    func signal(_ pc: RTCPeerConnection, _ extra: [String: any Sendable] = [:]) async throws {
        let offer = try await pc.offer(for: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
        try await pc.setLocalDescription(offer)
        // One POST carries all candidates, so wait for gathering to finish.
        for _ in 0..<500 where pc.iceGatheringState != .complete { try await Task.sleep(for: .milliseconds(10)) }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token { req.setValue(token, forHTTPHeaderField: "X-Moonwalk-Token") }
        req.httpBody = try JSONSerialization.data(withJSONObject: extra.merging(["sdp": onlyThisMac(pc.localDescription!.sdp), "type": "offer"]) { _, b in b })
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj["type"] as? String == "answer", let sdp = obj["sdp"] as? String
        else { throw URLError(.badServerResponse, userInfo: [NSLocalizedDescriptionKey: "bad answer: \(String(decoding: data, as: UTF8.self))"]) }
        try await pc.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: sdp))
    }

    /// Closes the peer connection so the server ends the session now instead of after the ICE timeout.
    /// ponytail: a closed session is never freed (its AX observer and event tap point at it); it only stops working.
    public func close() {
        held.close()
        q.async { self.stopWork() }
        pc?.close()
    }

    func stopWork() {
        guard !closed else { return }
        closed = true
        stream?.stopCapture { _ in }
        restartDue?.cancel()
        for (center, token) in observers { center.removeObserver(token) }
        tap?.stop()
        ax.stop()
        closeMic()
        micPreparationRun += 1
        preparedMicCapture = nil
        preparingMicCapture = nil
    }

    /// The server went away or the network path failed.
    func lost() {
        held.close()
        guard !closed else { return }
        guard let onClosed else {
            log("connection lost, exiting")
            exit(1)
        }
        log("connection lost")
        stopWork()
        onClosed()
    }

    public func wake() { q.async { self.wakeNow() } }

    public func setComposerOpen(_ on: Bool) {
        q.async {
            let changed = self.composerOpen != on
            self.composerOpen = on
            if on && changed { self.wakeNow() }
            else if changed { self.idle.wake(at: self.now()) }
        }
    }

    func wakeNow(refresh: Bool = true) {
        guard !closed else { return }
        let sleeping = idle.sleeping
        idle.wake(at: now())
        if sleeping {
            awaitingWakeFrame = true
            restartCapture(reason: "activity", delay: 0)
        }
        guard refresh, !snapshotsSuppressed else { return }
        ax.setPaused(false)
        snapshot = [:]
        checkSnapshot()
        if ax.isStarted { ax.snapshotNow() }
    }

    func updateIdle() {
        let was = snapshotsSuppressed
        let sleeping = idle.sleeping
        idle.update(at: now(), active: state.mic || state.micStarting || state.active || state.confirm != nil || composerOpen || busy || plan != nil)
        guard idle.sleeping != sleeping else { return }
        if idle.sleeping {
            restartDue?.cancel()
            restartDue = nil
            captureGeneration += 1
            let old = stream
            stream = nil
            if let old {
                captureStopping = true
                old.stopCapture { _ in
                    self.q.async {
                        self.captureStopping = false
                        if !self.idle.sleeping { self.restartCapture(reason: "activity", delay: 0) }
                    }
                }
            }
            lastFrame = nil
            ax.setPaused(true)
        } else {
            awaitingWakeFrame = true
            restartCapture(reason: "activity", delay: 0)
            syncSnapshotSuppression(wasSuppressed: was)
        }
    }

    /// Whether the user can see an artifact: `id`, `state` and, when it failed, `reason`.
    func artifactPreview(_ fields: [String: String]) {
        q.async { self.send("artifact.preview", fields) }
    }

    /// Typed instruction from stdin or the launcher.
    public func sendText(_ text: String) {
        q.async {
            if !self.state.active, self.live, let context = self.captureContext() {
                self.inputContext = context
                self.inputRevision = self.inputQuiet.withLock { $0.revision }
            }
            let was = self.snapshotsSuppressed
            self.takenOver = false
            self.wakeNow(refresh: !was)
            self.state.submittedText(text)
            // The chat window records instructions from every source, so it sees this one as the server will.
            if let data = try? JSONSerialization.data(withJSONObject: ["text": text]) { self.onMessage?("input.text.append", data) }
            if was && !self.snapshotsSuppressed {
                self.checkSnapshot()
                if self.ax.isStarted {
                    self.ax.setPaused(false, sync: true)
                    self.q.async { self.send("input.text.append", ["text": text]) }
                    return
                }
                self.ax.setPaused(false)
            }
            self.send("input.text.append", ["text": text])
        }
    }

    func syncSnapshotSuppression(wasSuppressed: Bool) {
        let now = snapshotsSuppressed
        if now {
            snapshot = [:]
            ax.setPaused(true)
        } else if wasSuppressed {
            ax.setPaused(false)
            checkSnapshot()
        }
    }

    /// Stop from the launcher: same as local input during commands, even when none are active.
    public func stop() {
        liveRun.store(-1, ordering: .releasing)
        held.release()
        q.async {
            self.armed = true
            self.userInput("launcher stop")
        }
    }

    /// A message from the settings window; dropped while there is no connection.
    public func request(_ type: String, _ fields: [String: any Sendable] = [:]) {
        q.async { if self.dc?.readyState == .open { self.send(type, fields) } }
    }

    /// The user's answer to the held command.
    /// `always`: the user also allowed this kind of command from now on.
    public func decide(_ allowed: Bool, always: Bool = false) {
        q.async {
            guard let id = self.confirming else { return }
            self.confirming = nil
            self.send("computer.safety.decision", ["id": id, "allowed": allowed].merging(always ? ["always": true] : [:]) { a, _ in a })
        }
    }

    public func toggleMic() {
        q.async { self.setMic(self.micCapture == nil) }
    }

    /// Opens or closes the microphone. `ptt`: the user holds the talk key, so the server keeps the turn open until
    /// `endPTT`.
    public func setMic(_ on: Bool, ptt: Bool = false) {
        q.async {
            guard on else { return self.closeMic() }
            guard self.micTrack else { return log("mic stays off: start with --mic to use the microphone") }
            if ptt, !self.closed {
                self.pttRun += 1
                self.pttActive = true
                if self.state.mic { self.send("voice.ptt", ["active": true]) }
            }
            guard !self.closed else { return }
            self.wakeNow()
            guard self.micCapture == nil, self.sessionID != nil else { return }
            let capture = self.preparedMicCapture ?? self.makeMicCapture()
            self.preparedMicCapture = nil
            self.micPreparationRun += 1
            self.preparingMicCapture = nil
            let generation = self.beginMicOpening()
            self.micCapture = capture
            do {
                try self.startMicrophone(capture, self.micCallbacks(generation))
            } catch {
                log("microphone start failed: \(error.localizedDescription)")
                self.closeMic()
                self.state.reply = "The microphone could not be opened."
                return
            }
            self.talked = true
        }
    }

    /// Opens the set-up of Voice ID and the microphone for it. The server names the sentences.
    public func startVoiceSetup() {
        q.async {
            guard self.sessionID != nil, !self.closed, self.state.voiceSetup?.open != true else { return }
            self.micBeforeSetup = self.micCapture != nil
            self.state.voiceSetup = VoiceSetup()
            self.send("voice.id.start")
            self.setMic(true)
        }
    }

    /// Closes the set-up of Voice ID. Nothing is saved unless all sentences were read.
    public func closeVoiceSetup() { q.async { self.endVoiceSetup(nil) } }

    /// Ends the set-up of Voice ID, with a line that says why when it cannot go on.
    public func failVoiceSetup(_ why: String) { q.async { self.endVoiceSetup(VoiceSetup(failed: why)) } }

    func endVoiceSetup(_ last: VoiceSetup?) {
        let running = state.voiceSetup?.open == true
        state.voiceSetup = last
        guard running else { return }
        send("voice.id.cancel")
        if !micBeforeSetup { closeMic() }
    }

    private func makeMicCapture() -> MicCapture {
        let id = UUID()
        return MicCapture(id: id, onConfigurationChange: { [weak self] in
            guard let self else { return }
            self.q.async { self.micConfigurationChanged(id) }
        }) { _ in }
    }

    func prepareMic(_ capture: MicCapture? = nil) {
        guard live, micTrack, !closed, micCapture == nil, preparedMicCapture == nil, preparingMicCapture == nil, micAuthorized() else { return }
        micPreparationRun += 1
        let run = micPreparationRun, capture = capture ?? makeMicCapture(), prepare = prepareMicrophone
        preparingMicCapture = capture
        micPreparation.async { [weak self] in
            let result = Result { try prepare(capture) }
            guard let self else { return }
            self.q.async {
                guard self.micPreparationRun == run else { return }
                self.preparingMicCapture = nil
                guard !self.closed, self.micCapture == nil, self.micAuthorized() else { return }
                switch result {
                case .success: self.preparedMicCapture = capture
                case .failure(let error): log("microphone preparation failed: \(error.localizedDescription)")
                }
            }
        }
    }

    private func micCallbacks(_ generation: Int) -> MicCaptureCallbacks {
        MicCaptureCallbacks(ready: { [weak self] in
            guard let self else { return }
            self.q.async { self.micReady(generation) }
        }, pcm: { [weak self] frame in
            guard let self else { return }
            self.levels.add(frame)
            self.q.async {
                guard self.micGeneration == generation, self.micCapture != nil, self.state.mic else { return }
                self.sendPCM(self.dc, frame)
            }
        })
    }

    func micConfigurationChanged(_ id: UUID) {
        if let capture = micCapture, capture.id == id {
            guard micRestart == nil else { return }
            checkMicConfiguration(capture, generation: micGeneration, changedAt: now())
        } else if let capture = preparedMicCapture ?? preparingMicCapture, capture.id == id {
            preparedMicCapture = nil
            preparingMicCapture = nil
            micPreparationRun += 1
            prepareMic(capture)
        }
    }

    private func checkMicConfiguration(_ capture: MicCapture, generation: Int, changedAt: Double) {
        guard micCapture === capture, micGeneration == generation, micRestart == nil else { return }
        let health = microphoneHealth(capture)
        if health.running, let lastPCMAt = health.lastPCMAt, lastPCMAt >= changedAt {
            capture.acceptConfigurationChange()
            log("mic configuration changed: capture still running and receiving PCM")
        } else if health.running, now() - changedAt < 0.4 {
            q.asyncAfter(deadline: .now() + 0.05) { self.checkMicConfiguration(capture, generation: generation, changedAt: changedAt) }
        } else {
            log("mic configuration changed: restarting capture")
            micGeneration += 1
            let generation = micGeneration, restart = MicRestart(), callbacks = micCallbacks(micGeneration)
            micRestart = restart
            let prepare = prepareMicrophone, start = startMicrophone
            micPreparation.async { [weak self] in
                capture.stop()
                let result = Result {
                    guard !restart.isCancelled else { return }
                    try prepare(capture)
                    guard !restart.isCancelled else { return }
                    try start(capture, callbacks)
                }
                guard let self else { return }
                self.q.async {
                    guard self.micCapture === capture, self.micGeneration == generation, !restart.isCancelled else { return }
                    self.micRestart = nil
                    if case .failure(let error) = result {
                        log("microphone restart failed: \(error.localizedDescription)")
                        self.closeMic()
                        self.state.reply = "The microphone could not be reopened."
                    }
                }
            }
        }
    }

    func beginMicOpening() -> Int {
        micGeneration += 1
        state.micStarting = true
        return micGeneration
    }

    func micReady(_ generation: Int) {
        guard micGeneration == generation, micCapture != nil, !closed, !state.mic else { return }
        state.mic = true
        if pttActive { send("voice.ptt", ["active": true]) }
        send("voice.listening", ["on": true])
    }

    /// The talk key was released: tells the server, then closes the microphone 220 ms later so the last words still
    /// arrive. A new press in between keeps it open.
    public func endPTT() {
        q.async {
            self.pttActive = false
            self.send("voice.ptt", ["active": false])
            if self.state.micStarting || self.micRestart != nil { return self.closeMic() }
            let run = self.pttRun
            self.q.asyncAfter(deadline: .now() + 0.22) { if self.pttRun == run { self.closeMic() } }
        }
    }

    /// Closes the microphone when another app records, such as a dictation app or a call. True when it did.
    func handOffMic(to other: (pid: pid_t, name: String)?) -> Bool {
        guard micCapture != nil, let other else { return false }
        log("mic handed off to \(other.name) (pid \(other.pid))")
        // Hands-free, the unfinished speech was dictation for that app; with the talk key held it was for moonwalk.
        if !pttActive { send("voice.listening", ["on": false, "discard": true]) }
        endVoiceSetupForMic("\(other.name) uses the microphone now. Try again after that.")
        closeMic()
        // A short notice in the pill, not a reply that opens the card.
        state.received("voice.handoff", ["app": other.name])
        return true
    }

    private func endVoiceSetupForMic(_ why: String) {
        guard state.voiceSetup?.open == true else { return }
        micBeforeSetup = true  // the caller closes it
        endVoiceSetup(VoiceSetup(failed: why))
    }

    /// Stops capture and releases the input device.
    func closeMic() {
        endVoiceSetupForMic("The microphone is closed. Try again.")
        pttActive = false
        pttRun += 1
        micGeneration += 1
        if let capture = micCapture {
            if let restart = micRestart {
                restart.cancel()
                micRestart = nil
                micPreparation.async { capture.stop() }
            } else { capture.stop() }
            micCapture = nil
            send("voice.listening", ["on": false])
            log("mic off")
            prepareMic(capture)
        }
        state.mic = false
        state.dropped = nil
    }

    public func setBackgroundInput(_ on: Bool) {
        q.async { self.backgroundInput = on }
    }

    /// Tells the server what is drawn on the screen now.
    func sendDrawings(_ drawings: [Overlay.Drawing]) {
        q.async {
            self.send("overlay.state", ["drawings": drawings.map { d -> [String: Any] in
                let f = d.frame
                return ["id": d.id, "kind": d.kind, "text": d.text, "keep": d.keep,
                        "frame": [f.minX, f.minY, f.width, f.height].map { $0.rounded() }]
            }])
        }
    }

    func setOwnFrames(_ frames: [CGRect], mic: WindowEntry? = nil) {
        q.async {
            (self.ownFrames, self.micEntry) = (frames, mic)
            self.updateShownWindows()
        }
    }

    /// The shortcuts in the menus of the app with this pid.
    var frontMenus: @Sendable (pid_t) -> MenuShortcuts = { menuShortcuts($0) }
    /// A test run sends only the keys that `keyAllowed` lets through.
    lazy var strictKeys = scopeGuard != nil || allowedApps != nil
    /// Test hook for macOS's own shortcuts. Reading them can take 0.3 s on a busy Mac.
    var systemHotkeys: @Sendable () -> [[String]] = { readSymbolicHotkeys().compactMap { $0["keys"] as? [String] } }
    /// Test hook for the windows on the screen: one of macOS's shortcuts that changes none of them may not have worked.
    var windowOrder: @Sendable () -> [String] = { MoonwalkClient.windowOrder() }
    /// This app's own menu items by their keys.
    var ownMenu: @Sendable () -> [[String]: OwnMenuItem] = { MoonwalkClient.ownMenu() }

    /// This app's windows that the stream shows, when it last got them.
    var shownOwnWindows: Set<CGWindowID> = []

    /// Gives the stream this app's windows again when they changed: now, and once more when a menu window that is
    /// still opening has appeared.
    func updateShownWindows(again: Bool = true) {
        let shown = ownShownWindows(onScreenWindowList())
        if shown != shownOwnWindows, let s = stream {
            shownOwnWindows = shown
            nonisolated(unsafe) let stream = s
            let wanted = capturedDisplayID
            Task {
                guard let content = try? await screenContent(),
                      let display = content.displays.first(where: { $0.displayID == wanted }) else { return }
                try? await stream.updateContentFilter(captureFilter(content, display: display))
            }
        }
        if again { q.asyncAfter(deadline: .now() + 0.3) { self.updateShownWindows(again: false) } }
    }

    /// `capturedDisplayID` (the main display once it is gone) without this app's floating parts, at native size.
    func captureSetup() async throws -> (filter: SCContentFilter, config: SCStreamConfiguration, display: CGDirectDisplayID) {
        let late = DispatchWorkItem { if !self.closed { self.state.screenWaits = true } }
        q.asyncAfter(deadline: .now() + contentLimit, execute: late)
        defer {
            q.async {
                late.cancel()
                if !self.closed { self.state.screenWaits = false }
            }
        }
        let content = try await content()
        let wanted = q.sync { capturedDisplayID }
        guard let display = content.displays.first(where: { $0.displayID == wanted })
                ?? content.displays.first(where: { $0.displayID == CGMainDisplayID() }) else {
            throw URLError(.resourceUnavailable, userInfo: [NSLocalizedDescriptionKey: "main display not found"])
        }
        let screen = displayScreen(display.displayID)
        let cfg = SCStreamConfiguration()
        cfg.width = Int(screen.points.width * screen.scale) / 2 * 2
        cfg.height = Int(screen.points.height * screen.scale) / 2 * 2
        cfg.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_601_4  // the one JPEG uses
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: captureFps)
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        cfg.queueDepth = 5
        q.sync { shownOwnWindows = ownShownWindows(onScreenWindowList()) }
        return (captureFilter(content, display: display), cfg, display.displayID)
    }

    func startCapture() async throws {
        let generation = q.sync { captureGeneration }
        let (filter, cfg, display) = try await captureSetup()
        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: q)
        q.sync { if generation == captureGeneration { streamDisplayID = display } }  // frames may come before startCapture returns
        try await s.startCapture()
        let closedMeanwhile = q.sync {
            if !closed && !idle.sleeping && generation == captureGeneration {
                (stream, capturedDisplayID, captureConfig, capturedFast) = (s, display, cfg, false)
                captureDisplays = displays()
            }
            return closed || idle.sleeping || generation != captureGeneration
        }
        if closedMeanwhile { try? await s.stopCapture() }
        log("capturing display \(display) at \(cfg.width)x\(cfg.height), up to 10 fps, without this app's floating parts")
    }

    /// Seconds before the next capture restart: short at first, doubling up to a minute while capture keeps failing.
    var restartDelay: Double { captureFailures == 0 ? 0.5 : min(60, pow(2, Double(captureFailures))) }

    /// Restarts screen capture after `delay` seconds. While one is due or running, further requests are dropped, so a
    /// burst of wake, Space and display notifications restarts once and a failing capture keeps its backoff.
    func restartCapture(reason: String, delay: Double = 0.5) {
        guard captureWanted, !closed, !idle.sleeping, !captureStopping, !restarting, restartDue == nil else { return }
        let work = DispatchWorkItem { self.restartNow(reason) }
        restartDue = work
        q.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Restarts the capture now, also when the next try after a failure is due later.
    func captureAgain(_ reason: String) {
        if !restarting {
            restartDue?.cancel()
            restartDue = nil
        }
        restartCapture(reason: reason, delay: 0)
    }

    func restartNow(_ reason: String) {
        guard !closed, !idle.sleeping else { restartDue = nil; return }
        restarting = true
        log("restarting screen capture: \(reason)")
        nonisolated(unsafe) let old = stream
        stream = nil
        Task {
            try? await old?.stopCapture()
            let failure: String?
            do {
                try await self.startCapture()
                failure = nil
            } catch { failure = error.localizedDescription }
            self.q.async {
                (self.restarting, self.restartDue) = (false, nil)
                guard let failure else {
                    // The display was switched while this restart ran.
                    if self.stream == nil || self.streamDisplayID != self.capturedDisplayID { self.restartCapture(reason: "display changed", delay: 0) }
                    return
                }
                self.captureFailures += 1
                log("screen capture restart failed: \(failure); next try in \(Int(self.restartDelay)) s")
                self.restartCapture(reason: "retry", delay: self.restartDelay)
            }
        }
    }

    /// Sends `buffer`, a native-size picture of `display`, as the next video frame. `fresh`: it came from
    /// ScreenCaptureKit now, not a repeat. `shown`: when it was on the display.
    func emit(_ buffer: CVPixelBuffer, display: CGDirectDisplayID, fresh: Bool, shown: CFTimeInterval? = nil) {
        guard !closed, !idle.sleeping, !screenGone.load(ordering: .relaxed) else { return }
        if fresh { sendWatched(before: shown ?? CACurrentMediaTime()) }
        if fresh { awaitingWakeFrame = false }
        let now = CACurrentMediaTime()
        lastFrame = (buffer, display, now)
        if fresh, display == capturedDisplayID, !onFirstFrame.isEmpty {
            let waiting = onFirstFrame
            onFirstFrame = []
            waiting.forEach { $0.body() }
        }
        if fresh, state.active || plan != nil { glance(buffer, display, at: shown ?? now) }
        if fresh, let follower, let b = bounds(display) { follower.see(buffer, display: b) }
        if fresh {
            lastRealFrameAt = shown ?? now
            frames += 1
            captureFailures = 0
        }
        if capturedFast, now - videoSentAt < 0.9 / Double(captureFps) { return }  // the video needs no more
        videoSentAt = now
        guard let videoSource, let capturer else { return }
        let frame = RTCVideoFrame(buffer: videoBuffer(buffer), rotation: ._0, timeStampNs: Int64(now * 1e9))
        videoSource.capturer(capturer, didCapture: frame)
    }

    private func bounds(_ display: CGDirectDisplayID) -> CGRect? { displays().first { $0.id == display }?.bounds }

    /// ScreenCaptureKit sends no frames while the screen is static; resend the last one to keep at least 2 fps.
    func repeatFrame() {
        guard !closed else { return }
        if !idle.sleeping, let f = lastFrame, CACurrentMediaTime() - f.sentAt >= 0.5 { emit(f.buffer, display: f.display, fresh: false) }
        if captureWanted, !idle.sleeping, state.active || plan != nil { lookElsewhere() } else { elsewhere = [:] }
        q.asyncAfter(deadline: .now() + 0.5) { self.repeatFrame() }
    }

    /// Records the front app and window as `key`; a change counts for `videoStale`.
    func noteScreen(_ key: String) {
        guard key != seenScreen else { return }
        seenScreen = key
        screenChanged()
        checkFreshness()
    }

    /// When the screen changed but ScreenCaptureKit sent nothing, takes one frame now and restarts the stream.
    // ponytail: an app whose AX tree changes with no pixel change restarts the stream every few seconds; compare the
    // one-shot frame with the last one if that shows up.
    func checkFreshness() {
        guard captureWanted, !closed, !idle.sleeping, !restarting, restartDue == nil,
              videoStale(now: CACurrentMediaTime(), lastRealFrame: lastRealFrameAt, lastScreenChange: lastScreenChangeAt) else { return }
        log(String(format: "no video frame for %.1f s although the screen changed; taking one and restarting capture",
                   CACurrentMediaTime() - lastRealFrameAt))
        captureOneFrame()
        restartCapture(reason: "video went stale", delay: 0)
    }

    /// Sends one frame of the captured display now, without waiting for the stream.
    func captureOneFrame() {
        guard captureWanted, !closed, !idle.sleeping, !oneFramePending else { return }
        oneFramePending = true
        Task {
            defer { self.q.async { self.oneFramePending = false } }
            guard let (filter, cfg, display) = try? await self.captureSetup(),
                  let sb = try? await SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: cfg),
                  let buffer = sb.imageBuffer else { return log("one-shot frame failed") }
            nonisolated(unsafe) let b = buffer
            self.q.async { self.emit(b, display: display, fresh: true) }
        }
    }

    /// Runs `body` with the first picture of the captured display, waking a sleeping capture; `late` after 1 s without one.
    func afterFirstFrame(_ body: @escaping () -> Void, else late: @escaping @Sendable () -> Void) {
        if idle.sleeping { wakeNow() }
        firstFrameWaits += 1
        let n = firstFrameWaits
        onFirstFrame.append((n, body))
        q.asyncAfter(deadline: .now() + 1) {
            guard let i = self.onFirstFrame.firstIndex(where: { $0.n == n }) else { return }
            self.onFirstFrame.remove(at: i)
            late()
        }
    }

    /// Why nothing may be sent to an app now, nil when there is a display and it is not locked.
    func noScreen() -> String? { displays().isEmpty ? "no_display" : locked() ? "locked" : nil }

    /// When the screen is gone, ends a step that waits for something on it. When it is back, takes a new picture, so
    /// that the next request finds one.
    func checkDisplay() {
        guard noScreen() != nil else {
            guard screenGone.exchange(false, ordering: .relaxed), !idle.sleeping else { return }
            if !snapshotsSuppressed { ax.refreshIfStale(maxAge: 0) }
            return captureOneFrame()
        }
        screenGone.store(true, ordering: .relaxed)
        onLive { $0.end("the screen is locked or asleep") }
        (screenLeft, lastFrame) = (true, nil)
        stills = stills.mapValues { _ in false }
        plan?.old = true
        guard let step = plan?.running, ["when", "wait", "watch"].contains(step.command.action) else { return }
        nack(step.command.id, "screen_away", nil)
        cancelPlan()
    }

    /// Answers `screen.still` with a picture from after the screen was gone, however long it stays gone. `told`: what
    /// the server knows of it. `back`: since when the screen is there.
    func stillWhenBack(_ id: String, look: Bool, told: String? = nil, back: CFTimeInterval? = nil) {
        guard !closed else { return }
        checkDisplay()
        let away = noScreen(), now = CACurrentMediaTime()
        if away == nil, lastFrame?.display == capturedDisplayID || now - (back ?? now) > 10 {
            log("the screen is back" + (lastFrame == nil ? ", without a picture" : ""))
            (screenLeft, stills[id]) = (false, true)
            if told != nil { send("screen.still.pending", ["id": id, "away": false]) }
            return sendStill(id, look: look)
        }
        let why = away ?? "no_picture"
        if why != told { send("screen.still.pending", ["id": id, "away": why]) }
        if away == nil {
            if idle.sleeping { wakeNow() }
            if stream == nil, !restarting { captureAgain("the screen is back") }
            captureOneFrame()
        }
        q.asyncAfter(deadline: .now() + (away == nil ? 0.01 : 0.1)) {
            self.stillWhenBack(id, look: look, told: why, back: away == nil ? back ?? now : nil)
        }
    }

    func sendStill(_ id: String, look: Bool = false) {
        guard let req = stillRequest(id) else { return log("no still to send") }
        if let f = lastFrame { glance(f.buffer, f.display, at: lastRealFrameAt) }
        if look { lookedAt = lastRealFrameAt } else { pictureAt = lastRealFrameAt }
        if let f = lastFrame, let b = bounds(f.display) { follower?.still(id, f.buffer, display: b) }
        URLSession.shared.dataTask(with: req) { _, resp, error in
            let status = (resp as? HTTPURLResponse)?.statusCode
            if status != 200 { log("still not taken: \(error?.localizedDescription ?? "status \(status ?? 0)")") }
        }.resume()
    }

    /// The POST that answers `screen.still` with the last frame, nil while there is none of the captured display.
    /// `atMs`: the time of a picture of a `watch` step.
    func stillRequest(_ id: String, atMs: Int? = nil) -> URLRequest? {
        guard let f = lastFrame, f.display == capturedDisplayID, let body = nv12Bytes(f.buffer),
              let b = bounds(f.display) else { return nil }
        let size = "width=\(CVPixelBufferGetWidth(f.buffer))&height=\(CVPixelBufferGetHeight(f.buffer))"
        let points = "x=\(Int(b.minX))&y=\(Int(b.minY))&points_wide=\(Int(b.width))&points_high=\(Int(b.height))"
        let at = pointerLocation().map { "&pointer_x=\(Int($0.x))&pointer_y=\(Int($0.y))" } ?? ""
        let time = atMs.map { "&at_ms=\($0)" } ?? ""
        guard let to = URL(string: "still?id=\(id)&\(size)&\(points)\(at)\(time)", relativeTo: url)?.absoluteURL else { return nil }
        var req = URLRequest(url: to, timeoutInterval: 2)
        req.httpMethod = "POST"
        if let token { req.setValue(token, forHTTPHeaderField: "X-Moonwalk-Token") }
        req.httpBody = body
        return req
    }

    /// Shows display `which` in the video until the front app or window changes.
    func switchScreen(_ which: String) -> Outcome {
        let all = displays()
        guard all.count > 1 else { return .failed("only one display is connected") }
        guard let d = resolveDisplay(which, displays: all, current: capturedDisplayID) else {
            return .failed("no display matches \"\(which)\"; connected: \(all.map(\.name).joined(separator: ", "))")
        }
        capturedDisplayID = d.id
        pinnedScreen = seenScreen
        if captureWanted {
            captureOneFrame()
            restartCapture(reason: "switched to \(d.name)", delay: 0)
        }
        checkSnapshot()
        return .ok(detail: "switched view to \(d.name) (\(Int(d.bounds.width))x\(Int(d.bounds.height)))")
    }

    func send(_ type: String, _ fields: [String: Any] = [:]) {
        sendRaw(message(type, fields))
    }

    func sendRaw(_ text: String) {
        guard dc?.readyState == .open else { outbox.append(text); log("not connected yet, queued: \(text)"); return }
        dc.sendData(RTCDataBuffer(data: Data(text.utf8), isBinary: false))
        log("-> \(text.count > 300 ? "\(text.prefix(300))... (\(text.utf8.count) bytes)" : text)")
    }

    func axActivity() {
        axUpdates += 1
        axAt = CACurrentMediaTime()
        screenChanged()
    }

    /// Notes a change that the video must show. This app's own windows are not in it.
    func screenChanged() {
        if frontOnCaptured, lastScreenChangeAt <= lastRealFrameAt + 0.5 { lastScreenChangeAt = CACurrentMediaTime() }
    }

    /// Tells the server's settle too, 50 ms after the first notification so that a burst sends one message.
    func axNotified() {
        guard !snapshotsSuppressed else { return }
        axActivity()
        guard !activityDue else { return }
        activityDue = true
        q.asyncAfter(deadline: .now() + 0.05) {
            self.activityDue = false
            guard !self.snapshotsSuppressed, appAllowed(self.frontmostApp(), allowedApps: self.allowedApps) else { return }
            guard self.dc?.readyState == .open else { return }
            self.dc.sendData(RTCDataBuffer(data: Data(message("ax.activity").utf8), isBinary: false))
        }
    }

    func axMessage(_ text: String) {
        guard !snapshotsSuppressed else { return }
        axActivity()
        noteShowed()
        sendRaw(text)
    }

    func pollSnapshot() {
        guard !closed else { return }
        // The device takes a moment to close after talking; without a talk before, the first sight is enough.
        if micCapture != nil { _ = handOffMic(to: otherProcessUsingAudioInput()) }
        strayMic = micCapture == nil && processUsesAudioInput(getpid()) ? strayMic + 1 : 0
        if strayMic > (talked ? 2 : 0) {
            log("audio input opened without \(micTrack ? "the user talking" : "--mic"), exiting")
            held.close()
            exit(3)
        }
        updateIdle()
        if !idle.sleeping { checkSnapshot(); checkWindows(); checkFreshness() }
        if awaitsAnswers, !state.active { pump() }
        q.asyncAfter(deadline: .now() + (idle.sleeping ? 2 : 1)) { self.pollSnapshot() }
    }

    func checkSnapshot(connected: Bool? = nil) {
        guard !snapshotsSuppressed else { return }
        let front = frontmostApp()
        guard appAllowed(front, allowedApps: allowedApps) else {
            snapshot = [:]
            return noteScreen(front ?? "")
        }
        let ctx = windowContext(front)
        let all = displays()
        let frontFrame = ctx.frame.flatMap { $0.count == 4 ? CGRect(x: $0[0], y: $0[1], width: $0[2], height: $0[3]) : nil }
        frontDisplayID = frontFrame.map {
            activeDisplayID(frontWindowFrame: $0, displays: all.map { ($0.id, $0.bounds) }, main: all.first { $0.main }?.id ?? CGMainDisplayID())
        }
        noteScreen("\(front ?? "")\n\(ctx.title)")
        followFrontWindow(frontFrame, displays: all)
        let shown = all.first { $0.id == capturedDisplayID } ?? all.first { $0.main }
        var snap: [String: AnyHashable] = [
            "screen": shown.map { $0.json(active: true) } ?? [:],
            "displays": all.map { $0.json(active: $0.id == capturedDisplayID) },
            "frontmost_app": front ?? "",
            "window_title": ctx.title,
            "tabs": Array(ctx.tabs.prefix(12)),
            "symbolic_hotkeys": readSymbolicHotkeys(),
        ]
        if let frame = ctx.frame, frame.count == 4, frame[2] > 0, frame[3] > 0 { snap["window_frame"] = frame }
        // This app's windows (the island), which the planner should not draw or click behind.
        if let allowedApps { snap["allowed_apps"] = allowedApps.sorted() } else { snap["installed_apps"] = AppIndex.shared.fileNames }
        if snap != snapshot, connected ?? (dc?.readyState == .open) {
            snapshot = snap
            send("state_snapshot", snap.merging(["view": ax.nextView()]) { a, _ in a })
        }
    }

    /// Sends the open windows when they changed since the last `windows` message.
    func checkWindows(connected: Bool? = nil) {
        guard !snapshotsSuppressed else { return }
        let list = windowEntries?() ?? liveWindowList()
        guard list != sentWindows, connected ?? (dc?.readyState == .open) else { return }
        sentWindows = list
        send("windows", ["windows": list.map(\.json)])
    }

    func liveWindowList() -> [WindowEntry] {
        let all = displays()
        let visible = visibleWindows(onScreenWindowList(), displays: all)
        let key = visible.map(\.app).sorted().joined(separator: "\n")
        if key != visibleKey { (visibleKey, minimizedCache) = (key, minimizedWindows(displays: all)) }
        return (micEntry.map { [$0] } ?? []) + windowList(visible: visible, minimized: minimizedCache, allowedApps: allowedApps,
                                                          hideTitle: { scopeGuard != nil && Scope.apps.contains($0) })
    }

    /// The latest AX walk with the open windows and displays, for checks.
    func checkScreen() -> Screen {
        var s = ax.screen()
        let all = displays()
        (s.windows, s.displays, s.shownDisplay) = ({ [minimizedCache, allowedApps] in
            windowList(visible: visibleWindows(onScreenWindowList(), displays: all), minimized: minimizedCache,
                       allowedApps: allowedApps, hideTitle: { _ in false })
        }, all, capturedDisplayID)
        s.earlierValues = { [earlier = plan?.earlier ?? [], valueReader] sel in
            earlier.compactMap { sel.matches($0.0) ? (valueReader ?? axValue)($0.1) : nil }
        }
        s.unlisted = plan?.unlisted.came ?? []
        return s
    }

    /// Reads which of `texts` the window shows beyond the listed elements, beside `q`, and gives them to `then` on `q`.
    func readUnlisted(_ texts: [Selector], then: @escaping @Sendable ([Selector]) -> Void) {
        let read = unlistedReader ?? ax.unlisted
        DispatchQueue.global(qos: .userInitiated).async {
            let there = read(texts)
            self.q.async { then(there) }
        }
    }

    /// Proactively refreshes AX and window/tab context while the user speaks (`transcript.partial`) when stale,
    /// strictly respecting `--allow-apps` and takeover privacy guards.
    func prewarmOnPartial() {
        guard !snapshotsSuppressed else { return }
        guard appAllowed(frontmostApp(), allowedApps: allowedApps) else { return }
        let t = now()
        guard lastPartialPrewarm == 0 || t - lastPartialPrewarm >= partialPrewarmMaxAge else { return }
        lastPartialPrewarm = t
        if ax.isStarted { ax.refreshIfStale(maxAge: partialPrewarmMaxAge) }
        checkSnapshot()
    }

    /// A message for the log, without the texts that the server marked as typed into a password field.
    func shown(_ obj: [String: Any], _ data: Data) -> String {
        var obj = obj, hides = false
        for key in ["steps", "commands"] {
            guard var steps = obj[key] as? [[String: Any]] else { continue }
            for i in steps.indices where steps[i]["hidden"] != nil { (steps[i]["text"], hides) = ("[hidden]", true) }
            obj[key] = steps
        }
        return String(decoding: hides ? (try? JSONSerialization.data(withJSONObject: obj)) ?? Data() : data, as: UTF8.self)
    }

    func handle(_ data: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let type = obj["type"] as? String else {
            log("ignored non-JSON message: \(String(decoding: data, as: UTF8.self))")
            return
        }
        log("<- \(shown(obj, data))")
        if ["computer.commands", "computer.plan", "transcript.final"].contains(type) {
            if idle.sleeping { wakeNow() } else { idle.wake(at: now()) }
            if awaitingWakeFrame { captureOneFrame() }
        }
        switch type {
        case "session.created":
            log("session \(obj["session_id"] ?? "?")")
            sessionID = obj["session_id"] as? String
            sendLive()
            if openMicAtStart { setMic(true) }
        case "pointer.get":
            if let p = pointerLocation() { send("pointer", ["x": Int(p.x), "y": Int(p.y)]) }
        case "screen.still":
            guard let id = obj["id"] as? String else { return }
            guard calm() else {
                if obj["told"] == nil { send("screen.still.pending", ["id": id]) }
                let again = try? JSONSerialization.data(withJSONObject: obj.merging(["told": true]) { $1 })
                return q.asyncAfter(deadline: .now() + 0.01) { self.handle(again ?? data) }
            }
            let look = obj["look"] as? Bool == true
            stills[id] = true
            if screenLeft || noScreen() != nil { return stillWhenBack(id, look: look) }
            guard lastFrame?.display == capturedDisplayID else {
                // The server waits for it, up to 1 s.
                send("screen.still.pending", ["id": id])
                let since = now()
                return afterFirstFrame({
                    log("still after the capture restart in \(Int((self.now() - since) * 1000)) ms")
                    self.sendStill(id, look: look)
                }, else: { log("no still: no picture of the captured display within 1 s") })
            }
            sendStill(id, look: look)
        case "computer.commands":
            // Decode one at a time so a malformed command gets a result with its id.
            for raw in obj["commands"] as? [Any] ?? [] {
                guard let d = raw as? [String: Any], let id = d["id"] as? String else { log("ignored command without id"); continue }
                guard let json = try? JSONSerialization.data(withJSONObject: d),
                      var c = try? JSONDecoder().decode(Command.self, from: json) else {
                    send("computer.command.results", ["id": id, "ok": false, "error": "bad argument types"])
                    continue
                }
                c.still = obj["still"] as? String
                if takenOver { send("computer.input.nack", ["id": c.id, "reason": "user_takeover"]) } else { pending.append(c) }
            }
            if !takenOver { armed = true }
            pump()
        case "computer.plan":
            guard let pid = obj["plan_id"] as? String, let ds = obj["steps"] as? [[String: Any]],
                  ds.allSatisfy({ $0["id"] is String }) else {
                log("ignored plan without plan_id, or with a step without id")
                return
            }
            var steps: [Step] = []
            for d in ds {
                do { steps.append(try Step(d)) } catch {
                    send("plan.step_result", ["plan_id": pid, "id": d["id"]!, "ok": false, "error": "\(error)"])
                    return
                }
            }
            if takenOver, let first = steps.first {
                nack(first.command.id, "user_takeover", nil)
                return
            }
            if let old = plan { log("plan \(old.id) replaced by \(pid)") }
            planRuns += 1
            plan = PlanRun(id: pid, steps: steps, run: planRuns)
            plan!.old = (obj["still"] as? String).flatMap { stills[$0] } == false
            armed = true
            pump()
        case "plan.append":
            // The steps come while the plan's last step still runs. After that the server sends them as a new plan.
            guard let p = plan, p.id == obj["plan_id"] as? String, let ds = obj["steps"] as? [[String: Any]],
                  let steps = try? ds.map(Step.init) else { break }
            plan!.steps += steps
        case "plan.background":
            if let p = obj["plan_id"] as? String, let id = obj["id"] as? String, !background(p, id, ms: obj["ms"] as? Int) {
                send("plan.background_refused", ["plan_id": p, "id": id])
            }
        case "later.cancel":
            later.removeAll { $0.id == obj["id"] as? String && $0.planID == obj["plan_id"] as? String }
        case "plan.cancel":
            if let p = plan, p.id == obj["plan_id"] as? String {
                // A new plan replaces a wait only while it waits, and another step only while its check runs: once one has
                // seen something, the steps after it run.
                if let id = obj["waiting"] as? String {
                    guard let step = p.running, step.command.id == id, eyes[id]?.fired != true,
                          p.checking || ["when", "wait"].contains(step.command.action) else { break }
                    nack(id, "replaced", nil)
                    pictureAt = max(pictureAt, lookedAt)
                }
                cancelPlan()
            }
        case "transcript.final":
            onMessage?(type, data)
            // The server drops a filler final ("mm-hmm"), so it ends no takeover or pause. A late one only brings the
            // words of a final that was already acted on.
            if obj["filler"] as? Bool == true || obj["late"] as? Bool == true { break }
            if !state.active, live, let context = captureContext() {
                inputContext = context
                inputRevision = inputQuiet.withLock { $0.revision }
            }
            // The server acts on a final like an input.text.append.
            let was = snapshotsSuppressed
            takenOver = false
            syncSnapshotSuppression(wasSuppressed: was)
            onLive { [text = obj["text"] as? String ?? ""] in $0.heard(text, done: true) }
        case "computer.safety.started":
            // The user may answer, which takes the mouse, so only Escape and Stop take over until then.
            (confirming, heldApp) = (obj["id"] as? String, focusedApp()?.pid)
        case "overlay.annotate":
            let shapes = overlayShapes(obj) { t in
                if case .found(let r) = self.ax.resolve(t) { return r.node.frame }
                return nil
            }
            let ms = obj["ms"] as? Int ?? 6000
            if let f = lastFrame, let b = bounds(f.display), let detail = Detail(f.buffer, display: b) { onOverlay?(.under(detail)) }
            onOverlay?(obj["append"] as? Bool == true ? .annotateAppend(shapes, ms: ms) : .annotate(shapes, ms: ms))
        case "voice.models", "voice.id", "memory.state", "provider.changed", "models.changed", "telemetry.updated", "artifact.writing", "artifact.created", "chat.open":
            onMessage?(type, data)
        case "voice.listening":
            if obj["on"] as? Bool == false { setMic(false) }
        case "overlay.look":
            if let f = obj["frame"] as? [Double], f.count == 4 { onOverlay?(.look(CGRect(x: f[0], y: f[1], width: f[2], height: f[3]))) }
        case "overlay.size":
            if let size = obj["size"] as? String { onOverlay?(.textSize(size)) }
        case "overlay.keep":
            onOverlay?(.keep(obj["ids"] as? [String] ?? []))
        case "overlay.clear":
            onOverlay?((obj["ids"] as? [String]).map(OverlayEvent.remove) ?? (obj["all"] as? Bool == true ? .clearAll : .clear))
        case "computer.safety.finished":
            confirming = nil
            if obj["allowed"] as? Bool == true {
                confirmed = obj["id"] as? String
                if !takenOver { armed = true }
            } else {
                if obj["reason"] as? String == "user_takeover" {
                    let was = snapshotsSuppressed
                    takenOver = true
                    syncSnapshotSuppression(wasSuppressed: was)
                }
                log("safety denied \(obj["id"] ?? "?"): \(obj["reason"] as? String ?? "no reason given")")
            }
        case "agent.message":
            print("agent: \(obj["text"] as? String ?? "")")
            onMessage?(type, data)
        case "error":
            log("server error: \(obj["message"] as? String ?? "")")
            onMessage?(type, data)
        case "transcript.partial":
            prewarmOnPartial()
            onLive { [text = obj["text"] as? String ?? ""] in $0.heard(text, done: false) }
        case "live.plan":
            guard let d = liveDisplay(nil) else { break }
            let plan = LivePlan(title: obj["title"] as? String ?? "", how: obj["how"] as? String ?? "", uses: obj["uses"] as? [String] ?? [])
            let changing = obj["changing"] as? Bool == true
            onLive { $0.prepare(plan, changing: changing, screen: d) }
        case "live.stop": onLive { $0.end("stopped") }
        case "live.snapshot":
            guard let id = obj["id"] as? String else { break }
            guard !snapshotsSuppressed, noScreen() == nil else { break }
            onLive { page in
                Task {
                    nonisolated(unsafe) let snapshot = await page.snapshot()
                    self.q.async {
                        guard !self.snapshotsSuppressed, self.noScreen() == nil,
                              let to = URL(string: "live-snapshot?id=\(id)", relativeTo: self.url)?.absoluteURL,
                              let body = try? JSONSerialization.data(withJSONObject: snapshot) else { return }
                        var request = URLRequest(url: to, timeoutInterval: 2)
                        request.httpMethod = "POST"
                        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                        if let token = self.token { request.setValue(token, forHTTPHeaderField: "X-Moonwalk-Token") }
                        request.httpBody = body
                        URLSession.shared.dataTask(with: request).resume()
                    }
                }
            }
        case "live.seen":
            nonisolated(unsafe) let answer = obj
            onLive { $0.seen(answer) }
        case "transcript.dropped":
            onMessage?(type, data)
        case "agent.status", "voice.other", "voice.id.setup", "agent.message.partial":
            break
        default:
            log("unknown message type \(type)")
        }
        let settingUp = state.voiceSetup?.open == true
        state.received(type, obj)
        if type == "agent.status", [.done, .error].contains(state.phase) { filled = [] }  // the task has ended
        if settingUp, let v = state.voiceSetup, !v.open {
            if !micBeforeSetup { closeMic() }
            if v.done { q.asyncAfter(deadline: .now() + 3) { if self.state.voiceSetup?.done == true { self.state.voiceSetup = nil } } }
        }
        if type == "agent.message" || type == "agent.message.partial" { state.replyAnchors = replyAnchors(obj["points"]) }
    }

    /// The reply's points with what each is about, checked now: an element id must still be on screen, and the target
    /// must be in a window that is on screen.
    func replyAnchors(_ raw: Any?) -> [ReplyAnchor] {
        guard let points = raw as? [[String: Any]] else { return [] }
        let all = displays(), frames = windowFrames(onScreenWindowList(), own: getpid())  // front to back
        let elements = ax.q.sync { ax.state.order.compactMap { ax.state.nodes[$0]?.frame } }
        return points.map { p in
            var a = ReplyAnchor(text: p["text"] as? String ?? "")
            var target: CGRect?
            if let id = p["target"] as? String {
                if case .found(let r) = ax.resolve(.id(id)) { target = r.node.frame }
            } else if let f = p["frame"] as? [Double], f.count == 4 {
                target = CGRect(x: f[0], y: f[1], width: f[2], height: f[3])
            }
            guard let t = target, let i = frames.firstIndex(where: { $0.contains(CGPoint(x: t.midX, y: t.midY)) }),
                  let d = all.first(where: { $0.bounds.contains(CGPoint(x: t.midX, y: t.midY)) }) else { return a }
            let area = d.visible ?? d.bounds, window = frames[i]
            (a.target, a.window, a.display) = (t, window, area)
            (a.front, a.behind) = (frames[..<i].filter { $0.intersects(area) }, frames[(i + 1)...].filter { $0.intersects(area) })
            a.obstacles = elements.filter { window.contains(CGPoint(x: $0.midX, y: $0.midY)) && $0 != t }
            return a
        }
    }

    enum Outcome {
        case ok(focusedValue: String? = nil, detail: String? = nil, delivery: String? = nil)
        case nack(reason: String, detail: String?)
        case failed(String)
    }

    /// Runs a plan step, else pending commands one at a time, in order.
    func pump() {
        guard !busy else { return }
        // Not between timed steps, since the change takes time.
        awaitsAnswers = plan?.steps.contains { $0.seen == .answer } == true || awaitsAnswers && state.active
        let watches = awaitsAnswers || plan.map { p in
            p.steps[p.next...].contains { $0.command.action == "watch" } || capturedFast && p.following?.timed == true
        } ?? false
        if watches != capturedFast, stream != nil {
            busy = true
            return capture(fps: watches ? 60 : captureFps) {
                self.busy = false
                self.pump()
            }
        }
        if let p = plan {
            if !p.eyesOpen, p.steps.contains(where: { $0.seen != nil }) {
                (busy, plan!.eyesOpen) = (true, true)
                return openEyes(p.steps) {
                    self.busy = false
                    self.pump()
                }
            }
            if !calm(), p.next < p.steps.count, !needsOnlyItsField(p.steps[p.next]) {
                return q.asyncAfter(deadline: .now() + 0.01) { self.pump() }
            }
            state.status = .acting
            return planStep()
        }
        guard let c = pending.first else {
            if state.status == .acting { state.status = .thinking }
            return
        }
        state.status = .acting
        pending.removeFirst()
        busy = true
        run(c) { o in
            self.busy = false
            switch o {
            case .ok(let value, let detail, let delivery):
                var m: [String: Any] = ["id": c.id, "ok": true]
                (m["focused_value"], m["detail"], m["delivery"]) = (value, detail, delivery)
                self.send("computer.command.results", m)
            case .nack(let reason, let detail):
                self.nack(c.id, reason, detail)
            case .failed(let error):
                self.send("computer.command.results", ["id": c.id, "ok": false, "error": error])
            }
            self.pump()
        }
    }

    func cancelPlan() {
        log("plan \(plan?.id ?? "?") cancelled")
        plan = nil
        planRuns += 1
        for id in Array(waitingCommands) { finishInputWait(id) }
    }

    private func onLive(_ body: @escaping @MainActor @Sendable (Live) -> Void) {
        guard let livePage else { return }
        DispatchQueue.main.async { MainActor.assumeIsolated { body(livePage) } }
    }

    private func liveDisplay(_ name: String?) -> CGRect? {
        let all = displays()
        return (name.map { resolveDisplay($0, displays: all, current: capturedDisplayID) } ?? all.first { $0.id == capturedDisplayID } ?? all.first)?.bounds
    }

    /// Lets the page ask for steps, which run while no plan does.
    @MainActor func use(_ live: Live) {
        livePage = live
        live.levels = levels
        live.onState = { s in
            self.q.async {
                self.state.live = s
                self.sendLive()
            }
        }
        live.onStepShown = { self.q.async { self.state.liveSteps += 1 } }
        live.onTell = { text in self.q.async { self.send("live.tell", ["text": text]) } }
        live.onLog = { text in self.q.async { self.send("live.log", ["text": text]) } }
        live.onLook = { look in
            nonisolated(unsafe) let look = look
            self.q.async { self.send("live.look", look.merging(["type": "live.look"]) { $1 }) }
        }
        live.onPicture = { jpeg in self.q.async { self.dc?.sendData(RTCDataBuffer(data: Data(message("live.picture", ["jpeg": jpeg.base64EncodedString()]).utf8), isBinary: false)) } }
        live.onClicked = { jpeg in self.q.async { self.send("live.clicked", ["jpeg": jpeg.base64EncodedString()]) } }
        live.onRelease = { self.releasePage(all: $0) }
        live.onStep = { self.liveStep($0) }
    }

    /// Lets a client without the app's windows run pages too.
    @MainActor public func usePages() { use(Live()) }

    /// Tells the server that pages can run here, and which one does.
    func sendLive() {
        guard livePage != nil else { return }
        let l = state.live
        var m: [String: Any] = ["on": l.on, "ready": l.ready, "title": l.plan.title, "lost": l.lost, "failed": l.failed]
        m["generation"] = l.generation
        m["ink_epoch"] = l.inkEpoch
        (m["refused"], m["why"]) = (l.refused, l.why)
        send("live.state", m)
    }

    /// A step of the page. It is dropped while a plan acts, and a move while two others wait.
    func liveStep(_ c: Command) {
        let run = pageRuns.load(ordering: .sequentiallyConsistent)
        q.async {
            // After the steps before it, which may still be under way.
            if c.action == "release" { return self.execQ.async { self.held.releaseButton(page: true) } }
            let press = c.action == "click" && c.hold_ms != nil, smooth = c.action == "move" || c.action == "scroll"
            let acts = self.confirming != nil || self.planActs
            guard !acts, self.livePending < (smooth ? 2 : c.action == "key" ? LiveSteps.keys : 5) else {
                let why = acts ? "a plan of yours is acting" : "too many steps wait"
                self.onLive { live in
                    if press { live.letGo() }
                    if !smooth { live.refused(why) }
                }
                return
            }
            // It acts on what the user has in front now.
            (self.inputContext, self.inputRevision) = (nil, self.inputQuiet.withLock { $0.revision })
            if !press { self.livePending += 1 }
            self.run(c, due: CACurrentMediaTime(), hurried: true, page: run) { outcome in
                if !press { self.livePending -= 1 }
                if case .nack(let why, let detail) = outcome {
                    log("live step \(c.action) refused: \(why) \(detail ?? "")")
                    self.onLive { live in
                        if press { live.letGo() }
                        live.refused(detail ?? why)
                    }
                }
            }
        }
    }

    func nack(_ id: String, _ reason: String, _ detail: String?) {
        send("computer.input.nack", ["id": id, "reason": reason].merging(detail.map { ["detail": $0] } ?? [:]) { a, _ in a })
    }

    /// Resolves the target, applies the guards and executes `cmd`. Calls `done` on `q`. `planGuard` is the plan's
    /// baseline window and whether it ran open_app, for `preActionAbort`.
    /// `due`: when a timed step happens. `hurried`: it follows another timed step, whose guards still hold, so it asks
    /// the front app nothing.
    /// `page`: a page asked for it, in this one of `pageRuns`, so it is not drawn or logged.
    func run(_ cmd: Command, planGuard: (baseline: WindowGuardState, openedApp: Bool)? = nil, inputRun: Int? = nil,
             due: CFTimeInterval? = nil, hurried: Bool = false, page: Int? = nil, done: @escaping @Sendable (Outcome) -> Void) {
        let token = inputRun ?? planRuns
        let typing = ["type", "key", "shortcut", "clipboard_paste"].contains(cmd.action)
        guard !takenOver, !closed, page != nil || token == planRuns else {
            finishInputWait(cmd.id)
            return done(.nack(reason: "user_takeover", detail: nil))
        }
        var replaces: String?  // what the field holds that is typed over
        var unclicked: ClickedField?  // the field, when it got the focus without a click
        if !noInputActions.contains(cmd.action) {
            // A timed step has no time to ask macOS.
            if due == nil { checkDisplay() }
            if plan?.old ?? (cmd.still.flatMap { stills[$0] } == false) || screenGone.load(ordering: .relaxed) {
                finishInputWait(cmd.id)
                return done(.nack(reason: "screen_away", detail: nil))
            }
            if inputContext == nil, live, !hurried, inputQuiet.withLock({ $0.revision }) == inputRevision {
                inputContext = captureContext()
            }
            // Opening something posts no input. It only must not take the focus from the user's typing.
            let opens = openActions.contains(cmd.action)
            let again: @Sendable () -> Void = { self.run(cmd, planGuard: planGuard, inputRun: token, due: due, hurried: hurried, page: page, done: done) }
            if waitForInput(cmd.id, keysOnly: opens, retry: again) { return }
            let revision = inputQuiet.withLock { $0.revision }
            // With only this app in front there is nothing to go back to: a click brings its window to the front itself.
            func ready() -> Bool { hurried ? workspacePid() == plan?.baseline?.pid : !typing && windowGuard().pid == 0 }
            if revision != inputRevision, !opens, !ready() {
                guard let context = inputContext, typing ? restored(context, for: cmd) : restoreContext(context, false) else {
                    if live { inputContext = captureContext() }
                    inputRevision = revision
                    ax.flush()
                    return q.async { done(.nack(reason: "window_changed", detail: "the expected window or field could not be restored")) }
                }
                ax.flush()
            }
            inputRevision = revision
            let named = cmd.action == "type" && cmd.target != nil, clicked = inputContext?.clicked
            if typing, live, named || clicked != nil, case let focus = focused(), clicked?.has(focus, role: role, only: named) != true {
                if let clicked, CACurrentMediaTime() < clicked.until { return q.asyncAfter(deadline: .now() + 0.01, execute: again) }
                // Some apps do not report where the focus is. A paste then goes ahead, typing needs to know it.
                let at = focus.map(role) ?? "", unknown = ["", "AXApplication", "AXWindow", "AXWebArea", "AXScrollArea", "AXGroup"].contains(at)
                if cmd.action == "type" || cmd.action == "clipboard_paste" && editableRoles.contains(at) {
                    ax.flush()
                    captureOneFrame()
                    return q.async { done(.failed("Nothing was typed: " + (unknown ? "the clicked field did not report the focus. If it is active, use clipboard_paste."
                                                                                   : "the focus is not in the clicked field. Click the field to type into."))) }
                }
            }
            // Text goes to what has the focus now: it can have moved since the last step.
            if cmd.action == "type", live, let now = captureContext(), inputQuiet.withLock({ $0.revision }) == revision {
                guard !named || clicked?.has(now.focus, role: role, only: true) == true else { return self.run(cmd, planGuard: planGuard, inputRun: token, due: due, hurried: hurried, page: page, done: done) }
                inputContext = now
            }
            if page == nil, opens { turned = true }
            if cmd.action == "scroll" || cmd.keys?.contains(where: ["pageup", "pagedown", "home", "end"].contains) == true { beforeOpening = nil }
            if named, clicked?.direct == true { unclicked = clicked }
            if named, let field = inputContext?.focus ?? clicked?.ref, let text = cmd.text {
                let was = willFill(field, text) ?? "", password = isPassword(field)
                if !password, fieldHolds(was, text) { return done(.ok()) }
                if was.contains(where: { !$0.isWhitespace }) {
                    let old = password ? "a password" : String(was.prefix(200))
                    replaces = old
                    // What is in a box of several lines can be worth keeping.
                    if role(field) == "AXTextArea" { return q.async { done(.failed("Nothing was typed: the box is not empty, it holds \"\(old)\".")) } }
                }
            } else if typing, page == nil, ["type", "clipboard_paste"].contains(cmd.action), let focus = focused() {
                noteText(cmd.text ?? "", in: focus)
            }
        }
        if cmd.action == "screenshot", cmd.copy != true {
            guard !snapshotsSuppressed else { return done(.nack(reason: "safety", detail: "snapshots paused")) }
            ax.flush()
            captureOneFrame()
            return done(.ok(detail: "Requested a fresh screen frame; clipboard unchanged."))

        }
        if cmd.action == "watch" {
            guard !snapshotsSuppressed else { return done(.nack(reason: "safety", detail: "snapshots paused")) }
            return wake(at: due ?? 0, token) { self.watch(cmd, token, done: done) }
        }
        if cmd.action == "read_text" {
            guard !snapshotsSuppressed else { return done(.nack(reason: "safety", detail: "snapshots paused")) }
            guard ax.readText() else { return done(.nack(reason: "safety", detail: "text unavailable in this window")) }
            // AX messages reach q before the result, so the next planner turn sees the text.
            q.async { done(.ok(detail: "Read front-window text through accessibility.")) }
            return
        }
        var c = cmd
        var eye: Eye?
        if case .id("seen")? = cmd.target {
            eye = lastEye
            guard let p = lastEye?.place(at: max(due ?? 0, CACurrentMediaTime())) ?? answering?.place else {
                return done(.nack(reason: "target_not_found", detail: "no place was seen"))
            }
            (c.target, c.x, c.y) = (nil, p.x, p.y)
        }
        if c.action == "type" { c.target = nil }  // it only names the field that must have the focus
        let raw = c.target == nil && (c.x != nil || c.points != nil)
        var resolved: Resolved?
        var targetNode: AXNode?, dropNode: AXNode?
        if c.action == "scroll", c.target == nil, c.x == nil, c.y == nil, let w = ax.q.sync(execute: { ax.window.flatMap(frameOf) }) {
            (c.x, c.y) = (w.midX, w.midY)
        }
        // For a file drop the only place to point at is the destination.
        if c.files != nil, c.to_target == nil { (c.to_target, c.target) = (c.target, nil) }
        if let t = c.to_target {
            guard c.action == "drag" else { return done(.nack(reason: "unsupported", detail: "to_target on \(c.action)")) }
            guard case .found(let r) = ax.resolve(t) else { return done(.nack(reason: "target_not_found", detail: "to_target")) }
            (c.to_x, c.to_y) = (r.node.frame.midX, r.node.frame.midY)
            dropNode = r.node
        }
        if let t = c.target {
            guard ["move", "click", "drag", "scroll", "zoom"].contains(c.action) else {
                return done(.nack(reason: "unsupported", detail: "target on \(c.action)"))
            }
            let r: Resolved
            switch off.id == c.id ? off.target.flatMap(ax.again).map(AXTracker.Resolution.found) ?? ax.resolve(t) : ax.resolve(t) {
            case .found(let found): r = found
            case .notFound:
                log("\(c.id) target \(t) not found")
                return done(.nack(reason: "target_not_found", detail: nil))
            case .ambiguous:
                log("\(c.id) target \(t) matches more than one element")
                return done(.nack(reason: "target_not_found", detail: "ambiguous"))
            }
            // Some controls are switched on a moment after what they act on is selected. A timed click has no time to wait.
            if c.action == "click", c.button != "right", due == nil, interactiveRoles.contains(r.node.role) {
                let now = CACurrentMediaTime()
                if !r.node.enabled {
                    if off.id != c.id { off = (c.id, r, now, 0) }
                    guard now - off.since >= switchOnSeconds else {
                        return q.asyncAfter(deadline: .now() + 0.02) {
                            self.run(cmd, planGuard: planGuard, inputRun: token, hurried: hurried, page: page, done: done)
                        }
                    }
                    log("\(c.id) target \(t) is off")
                    off = ("", nil, 0, 0)
                    ax.flush()
                    return q.async { done(.failed("Not clicked: \(r.node.role) \"\(r.node.name)\" is off, for \(switchOnSeconds) s now. If it looks on, click its place with x and y.")) }
                }
                if off.id == c.id { off.updates = axUpdates }
            }
            c = c.aimed(at: r.node.frame)
            targetNode = r.node
            if c.hit_test == true, let what = cover(r.ref, CGPoint(x: c.x!, y: c.y!)) {
                log("\(c.id) target \(t) is covered at (\(c.x!), \(c.y!))")
                return done(.nack(reason: "target_not_found", detail: "covered by \(what)"))
            }
            // A second click on the same field does not hide what the first one brought.
            if c.action == "click", page == nil, editableRoles.contains(r.node.role),
               inputContext?.clicked.map({ CFEqual($0.ref, r.ref) }) != true { beforeField() }
            resolved = r
            if c.action == "click" { ax.clicked(r) }
            log("\(c.id) target \(t) -> \(r.id) \(r.node.role) \"\(r.node.name)\" frame \(r.node.frame)")
        }
        let action: Action
        do throws(CommandError) {
            action = try c.parse(displays: displays().map(\.bounds))
        } catch {
            switch error {
            case .unsupported(let why):
                log("unsupported \(c.id): \(why)")
                return done(.nack(reason: "unsupported", detail: why))
            case .invalid(let why):
                return done(.failed(why))
            }
        }
        if let g = planGuard, !isStill(action),
           let why = preActionAbort(action, at: action.points.first, raw: raw, baseline: g.baseline, now: hurried ? g.baseline.with(pid: workspacePid()) : windowGuard(),
                                    openedApp: g.openedApp) {
            log("refused \(c.id): \(why.reason), \(why.detail)")
            // The snapshot is queued on q before the nack, so the planner sees the new window when it replans.
            if ax.isStarted { ax.snapshotNow() }
            return q.async { done(.nack(reason: why.reason, detail: why.detail)) }
        }
        if c.id == confirmed, let heldApp, focusedApp()?.pid != heldApp {
            log("refused \(c.id): another app came to the front while the user decided")
            return done(.nack(reason: "safety", detail: "app_changed"))
        }
        if case .clipboardPaste = action, islandFocused.load(ordering: .sequentiallyConsistent) {
            log("refused \(c.id): launcher_panel, the paste would go into the launcher panel")
            return done(.nack(reason: "safety", detail: "launcher_panel"))
        }
        if let why = panelGuard(action, key: islandFocused.load(ordering: .sequentiallyConsistent)) {
            log("refused \(c.id): \(why), the command would act on the launcher panel")
            return done(.nack(reason: "safety", detail: why))
        }
        if case .openApp(let name) = action, let allowed = allowedApps, !allowed.contains(name), !allowed.contains(resolvedAppName(name)) {
            log("refused \(c.id): app_not_allowed, open_app \(name)")
            return done(.nack(reason: "safety", detail: "app_not_allowed"))
        }
        if case .openURL(let url, let app) = action, let allowed = allowedApps,
           !urlAppAllowed(app: app, handler: app.map(resolvedAppName) ?? defaultHandler(url), allowed: allowed) {
            log("refused \(c.id): app_not_allowed, open_url in \(app ?? defaultHandler(url) ?? "no app")")
            return done(.nack(reason: "safety", detail: "app_not_allowed"))
        }
        if case .moveWindow(let app, _, _, _) = action, let allowed = allowedApps, let name = app ?? frontmostAppName(),
           !allowed.contains(name), !allowed.contains(resolvedAppName(name)) {
            log("refused \(c.id): app_not_allowed, move_window \(name)")
            return done(.nack(reason: "safety", detail: "app_not_allowed"))
        }
        // open_app and open_url are how the agent reaches an allowed app, so they do not need one in front.
        if let allowed = allowedApps, !isOpenApp(action),
           let why = appGuardNow(allowed: allowed, pointOwners: action.points.map(appNameAt)) {
            log("refused \(c.id): \(why), frontmost \(frontmostAppName() ?? "none")")
            return done(.nack(reason: "safety", detail: why))
        }
        var macOS: String?  // the shortcut of macOS that the keys are
        for case .key(let code, let own) in action.parts {
            let flags = own.union(held.flags)
            let front = hurried ? workspaceFront() : focusedApp()
            lazy var symbolic = (due == nil ? nil : plan?.hotkeys?.value) ?? systemHotkeys()
            let keys = cocoaModifiers(Int(flags.rawValue)) + [keyNames[Int(code)] ?? ""]
            if due == nil, !strictKeys, let known = knownHotkeys.values.first(where: { $0.keys == keys }), symbolic.contains(keys) { macOS = known.name }
            func may(_ menus: Set<[String]> = []) -> Bool {
                strictKeys ? keyAllowed(code: code, flags: flags, symbolic: symbolic, app: front?.name, menus: menus)
                    : !losesWork.contains(keys.filter { $0 != "fn" })
            }
            let mine = !may() || !strictKeys && flags.contains(.maskCommand) ? ownMenu() : [:]
            if !may() || mine[keys]?.quits == true || mine[keys]?.opensPage == true {
                // Refused, unless the front app's menus list it or this app has it as a menu item or hotkey.
                let ownFront = front?.pid == getpid()
                if ownFront, mine[keys]?.quits == true {
                    log("refused \(c.id): quit_moonwalk")
                    return done(.nack(reason: "safety", detail: "quit_moonwalk"))
                }
                let read = ownFront ? MenuShortcuts(keys: Set(mine.keys), complete: true) : front.map { frontMenus($0.pid) } ?? MenuShortcuts()
                var menus = registeredHotkeys.withLock { $0 }.union(read.keys)
                // From another app only an item that opens one of this app's pages, and only when that app's menus were
                // read whole and do not have the keys: a key meant for it must not act on moonwalk.
                if !ownFront, read.complete, !menus.contains(keys), let item = mine[keys], item.opensPage,
                   appAllowed(appName(getpid()), allowedApps: allowedApps), !symbolic.contains(keys), may([keys]) {
                    item.run()
                    log("\(c.id): \(keys.joined(separator: "+")) ran moonwalk's menu item \(item.title)")
                    return done(.ok(detail: "Chose moonwalk's menu item \"\(item.title)\"."))
                }
                menus.formIntersection([keys])
                guard may(menus) else {
                    log("refused \(c.id): key_not_allowed \(c.keys ?? [])")
                    return done(.nack(reason: "safety", detail: "key_not_allowed"))
                }
            }
        }
        if case .dropFiles(let files, _) = action, let why = files.lazy.compactMap({ f in sensitive(f).map { "\(f.lastPathComponent): \($0)" } }).first {
            log("refused \(c.id): sensitive_file, \(why)")
            return done(.nack(reason: "safety", detail: "sensitive_file, \(why)"))
        }
        let front = hurried ? workspaceFront() : focusedApp()
        if case .shortcut(let s) = action, !s.works(in: front.flatMap { bundleID($0.pid) } ?? "") {
            return done(.nack(reason: "unsupported", detail: "\(s.rawValue) in \(front?.name ?? "no app")"))
        }
        if let g = scopeGuard, let front, let why = action.parts.lazy.compactMap({ g.refuse($0, app: front, target: targetNode, drop: dropNode) }).first {
            log("refused \(c.id): \(why) in \(front.name)")
            return done(.nack(reason: "safety", detail: why))
        }
        if page == nil { onOverlay?(.act(action, name: targetNode?.name)) }
        guard live else {
            log("dry-run, not executing \(c.id): \(action)")
            return done(.nack(reason: "dry_run", detail: nil))
        }
        if case .switchScreen(let which) = action { return done(switchScreen(which)) }
        if case .wait(let ms) = action {
            let before = plan.flatMap { p in p.next > 1 ? p.steps[p.next - 2] : nil }
            let from = before?.takesWait == true ? actedAt : CACurrentMediaTime()
            return wake(at: from + Double(ms) / 1000, token) { done(.ok()) }
        }
        if case .moveWindow(let app, let title, let which, let position) = action {
            let all = displays()
            guard let d = resolveDisplay(which, displays: all, current: capturedDisplayID) else {
                return done(.failed("no display matches \"\(which)\"; connected: \(all.map(\.name).joined(separator: ", "))"))
            }
            execQ.async {
                let ended = moveWindow(app: app, title: title, to: d, position: position, front: front)
                self.q.async {
                    switch ended {
                    case .ok(let detail): done(.ok(detail: detail, delivery: "background"))
                    case .failed(let why): done(.failed(why))
                    }
                }
            }
            return
        }
        if case .live(let order) = action {
            guard let livePage, let d = liveDisplay(order.display) else { return done(.failed("pages cannot run here")) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    livePage.show(order, screen: d) { ended in
                        self.q.async {
                            switch ended {
                            case .ok(let detail): done(.ok(detail: detail, delivery: "background"))
                            case .failed(let why): done(.failed(why))
                            }
                        }
                    }
                }
            }
            return
        }
        if case .moveMic(let move) = action {
            guard let onMoveMic else { return done(.failed("the mic is not shown")) }
            let all = displays()
            DispatchQueue.main.async {
                let ended = MainActor.assumeIsolated { onMoveMic(move, all) }
                self.q.async {
                    switch ended {
                    case .ok(let detail): done(.ok(detail: detail, delivery: "background"))
                    case .failed(let why): done(.failed(why))
                    }
                }
            }
            return
        }
        let pressed = page != nil || c.action != "click" ? nil : (resolved?.node ?? action.points.first.flatMap { control(at: $0, in: ax.elements())?.0 })?.role
        let guarded = page == nil && !filled.isEmpty && (c.action != "click" || !editableRoles.contains(pressed ?? ""))
        // An open list closes when its field loses the focus.
        let opened = resolved.map { r in beforeOpening.map { !$0.contains(r.id) } ?? false } ?? false
        let picks = c.action == "click" && (opened || listRoles.contains(pressed ?? "") && resolved.map { known.contains($0.id) } != true)
        // Some fields change their text only when the focus leaves them, which the click would do too late.
        if guarded, resolved != nil, !picks, !choosingRoles.contains(pressed ?? ""), leftFor != c.id,
           let focus = focused(), filled.contains(where: { CFEqual($0.ref, focus) }) {
            leftFor = c.id
            let before = (CACurrentMediaTime(), axUpdates, frames)
            if (leaveFields ?? leaveWebFields)() {
                unsettled = before
                return whenCalm(token) { self.run(cmd, planGuard: planGuard, inputRun: token, due: due, hurried: hurried, page: page, done: done) }
            }
        }
        var bg: AXUIElement?
        if due != nil {
            // A press through AX takes as long as the app likes. A posted event has an exact time.
        } else if case .type = action, backgroundInput, let e = cmd.target == nil ? focused() : inputContext?.focus {
            if canDeliverInBackground(action, target: backgroundTarget(e), enabled: true) { bg = e }
        } else if let r = resolved,
                  canDeliverInBackground(action, target: BackgroundTarget(role: r.node.role, actions: r.actions), enabled: backgroundInput) {
            bg = r.ref
        }
        if page == nil { log("\(c.id) delivery \(bg != nil ? "background" : "foreground")") }
        let (allowedApps, display) = (allowedApps, capturedDisplayID)
        nonisolated(unsafe) let bgRef = bg  // AX elements may be used from any thread
        let expected = inputContext
        let checkedRevision = inputRevision
        let buttons = inputQuiet.withLock { $0.buttonRevision }
        let opens = openActions.contains(cmd.action)
        let waitedLongEnough = waitedLongEnough(cmd.id)
        let more = page != nil || due != nil && plan?.following?.timed == true
        nonisolated(unsafe) var textField: AXUIElement?
        if due == nil || resolved != nil {
            for case .click(let p, .left, _) in action.parts {
                let hit = resolved.map { ($0.node, $0.ref) } ?? control(at: p, in: ax.elements())
                textField = hit.flatMap { editableRoles.contains($0.0.role) ? $0.1 : nil }
            }
        }
        if due == nil, plan != nil, case .scroll(let p, let dx, let dy) = action { traceScroll(CGFloat(dx), CGFloat(dy), at: p) }
        clickWatch = nil
        if due == nil, plan?.running?.command.id == cmd.id, let p = action.parts.lazy.compactMap({ part -> CGPoint? in
            if case .click(let p, _, _) = part { p } else { nil }
        }).first {
            let elements = ax.elements(), hit = control(at: p, in: elements)
            let target = resolved?.ref ?? hit?.1
            let focus = focused()
            // Nothing has to change for a click into what has the focus already, or on what is already selected.
            let needless = target.map { t in focus.map { CFEqual($0, t) } == true || attr(t, kAXSelectedAttribute) as? Bool == true
                || ["AXRadioButton", "AXTab"].contains(role(t)) && attr(t, kAXValueAttribute) as? Int == 1 } ?? false
            clickWatch = ClickWatch(step: cmd.id, point: p, focus: focus, windows: windowEntries?() ?? liveWindowList(), needless: needless,
                                    elements: elements.map(\.0.unfocused), target: resolved?.node.frame ?? hit?.0.frame,
                                    field: focus.flatMap { editableRoles.contains(role($0)) ? frameOf($0) : nil })
            q.asyncAfter(deadline: .now() + 0.2) { self.lookElsewhere() }
        }
        // Of a step that fills several fields. Its text follows, which goes only into the field that has the focus.
        let direct = due == nil && c.hit_test == true && plan?.following?.command.action == "type" && plan?.following?.command.target == cmd.target
        let under = page == nil && c.action == "click" && c.hit_test != true && !filled.isEmpty ? resolved : nil
        let shown = bg == nil || textField == nil ? [] : Set(ax.elements().map { BackgroundClickElement(value: $0.1) })
        execQ.async { [c, ownFrames, eye, macOS, replaces, unclicked] in
            let interactive = !["wait", "screenshot"].contains(cmd.action) && !opens
            if interactive, !waitedLongEnough, !self.inputQuiet.unchanged(at: CACurrentMediaTime(), revision: checkedRevision) {
                return self.q.async { self.run(cmd, planGuard: planGuard, inputRun: token, due: due, hurried: hurried, page: page, done: done) }
            }
            let before = textField == nil ? nil : self.focused()
            func saveContext(direct: Bool = false) {
                guard !more || textField != nil, opens || interactive && self.inputQuiet.withLock({ $0.revision }) == checkedRevision else { return }
                var context = self.captureContext()
                context?.clicked = textField.map { ClickedField(ref: $0, before: before, direct: direct) } ?? (typing ? expected?.clicked : nil)
                self.q.sync { self.inputContext = context }
            }
            let field = bgRef ?? expected?.field
            if replaces == nil, ["type", "clipboard_paste"].contains(cmd.action), page == nil, let field, self.role(field) != "AXTextArea",
               let text = cmd.text, self.fieldReader(field).map({ isWholeValue(text, for: $0) }) == true {
                _ = self.selectAll(field)
            }
            if let replaces, field.map(self.selectAll) != true {
                return self.q.async { done(.failed("Nothing was typed: the field holds \"\(replaces)\", which could not be selected.")) }
            }
            // Only a text field shows what was typed. A list that picks by letters does not.
            var expectedField = field.map { editableRoles.contains(self.role($0)) } == true ? typingField(field) : nil
            var validatedRevision = checkedRevision
            // Asked now: an element that is gone has neither.
            let fieldRole = typing ? field.map(self.role) ?? "" : "", fieldWindow = typing ? field.flatMap { attr($0, kAXTopLevelUIElementAttribute) } : nil
            func allowCharacter() -> Bool {
                while true {
                    guard self.q.sync(execute: { !self.takenOver && !self.closed && self.planRuns == token }) else { return false }
                    let mayWait = self.q.sync { !self.waitedLongEnough(c.id) }
                    if mayWait, self.inputQuiet.withLock({ $0.waiting(at: CACurrentMediaTime()) }) {
                        _ = self.q.sync { self.keepWaiting(c.id) }
                        usleep(20_000)
                        continue
                    }
                    let revision = self.inputQuiet.withLock { $0.revision }
                    if revision != validatedRevision {
                        guard let expected, self.restoreContext(expected, true),
                              let expectedField, typingField(field) == expectedField else { return false }
                    }
                    guard let field, let focus = self.focused() else {
                        log("\(c.id) typing stopped: no focus known, before: \(fieldRole)")
                        return false
                    }
                    if !CFEqual(focus, field) {
                        let window = attr(focus, kAXTopLevelUIElementAttribute), role = self.role(focus)
                        guard typingGoesOn(from: fieldRole, to: role, readable: expectedField != nil && typingField(field) != nil,
                                           sameWindow: window.map { w in fieldWindow.map { CFEqual(w, $0) } ?? false } ?? false) else {
                            log("\(c.id) typing stopped: the focus went from \(fieldRole) to \(role)")
                            return false
                        }
                    }
                    if mayWait, !self.inputQuiet.unchanged(at: CACurrentMediaTime(), revision: revision) { continue }
                    validatedRevision = revision
                    self.q.sync { self.finishInputWait(c.id) }
                    return true
                }
            }
            // A drag moves to its start first, and presses there when it is due.
            let lead = due != nil && c.action == "drag" ? Double(DragProfile.fastStroke.settle) / 1000 : 0
            if let due, page == nil, !self.hold(until: due - lead, token) {
                return self.q.async { done(.nack(reason: "user_takeover", detail: nil)) }
            }
            if interactive, self.screenGone.load(ordering: .relaxed) {
                return self.q.async { done(.nack(reason: "screen_away", detail: nil)) }
            }
            // A stop that came while the step was prepared waits on `q` before this.
            if due == nil, page == nil, !self.q.sync(execute: { self.runs(token) }) {
                return self.q.async { done(.nack(reason: "user_takeover", detail: nil)) }
            }
            var action = action
            // So that a test can prove which window got its input.
            let windows = scopeGuard == nil || self.perform != nil ? nil : onScreenWindowList()
            if let eye {
                // It can have moved on while the guards ran. The click comes about 20 ms from now.
                // The next picture can end the wait early, or show that it takes longer.
                let limit = CACurrentMediaTime() + 0.4
                while case let wait = eye.untilFollowed(), wait > 0, case let now = CACurrentMediaTime(), now < limit {
                    guard self.hold(until: min(limit, now + min(wait, 0.015)), token) else {
                        return self.q.async { done(.nack(reason: "user_takeover", detail: nil)) }
                    }
                }
                var there = c
                if let p = eye.place(at: CACurrentMediaTime() + 0.02) { (there.x, there.y) = (p.x, p.y) }
                action = (try? there.parse(displays: self.displays().map(\.bounds))) ?? action
            }
            let now = CACurrentMediaTime() + lead
            self.q.async { [action] in
                self.actedAt = now
                if !isStill(action) { 
                    let click = action.parts.contains { if case .click = $0 { true } else { false } }
                    self.inputs = self.inputs.suffix(20) + [(now, action.points, click)]
                }
            }
            if action.parts.contains(where: \.usesClipboard) { Clipboard.general.settle() }
            if page != nil, self.held.planHolds(action) {
                return self.q.async { done(.nack(reason: "held", detail: "a plan of yours holds that key or button")) }
            }
            /// Why the click must not be posted: something lies over its target.
            func covered() -> Outcome? {
                guard let under, let p = action.points.first, let what = self.cover(under.ref, p) else { return nil }
                return .failed("Not clicked: \(what) lies over \(under.node.role) \"\(under.node.name)\".")
            }
            if bgRef == nil, let why = covered() { return self.q.async { done(why) } }
            if guarded, let why = self.q.sync(execute: { self.checkFields(before: c, on: pressed, picks: picks) }) {
                return self.q.async { done(.failed(why)) }
            }
            if direct, let textField, (self.focusField ?? self.focusDirectly)(textField) {
                guard self.inputQuiet.withLock({ $0.revision }) == checkedRevision else {
                    return self.q.async { done(.failed("Local input overlapped the action. Inspect its result before continuing.")) }
                }
                saveContext(direct: true)
                return self.q.async { done(.ok(delivery: "background")) }
            }
            if case .hold(let hold) = action { return self.press(hold, token, page: page, done: done) }
            self.held.makeWay(for: action)
            if case .move(let p) = action, self.held.drag(to: p, page: page != nil) { return self.q.async { done(.ok()) } }
            if case .turn(let dx, let dy) = action {
                let whole = self.turn(dx, dy, token, page: page != nil)
                return self.q.async { done(whole ? .ok(delivery: "foreground") : .nack(reason: "user_takeover", detail: nil)) }
            }
            if let perform = self.perform {
                perform(action)
                return self.q.async { done(.ok()) }
            }
            let interrupted: @Sendable () -> Bool = { self.inputQuiet.withLock { $0.buttonRevision != buttons } }
            // Not for use on `q`.
            let stopped: @Sendable () -> Bool = { self.liveRun.load(ordering: .acquiring) != token && !self.q.sync { self.runs(token) } }
            // Our windows under the action's points let it through until its events have been delivered.
            let ours = action.points.isEmpty || self.post != nil ? nil : DispatchQueue.main.sync { MainActor.assumeIsolated { letClicksThrough(action.points) } }
            if ours?.waits == true { usleep(20_000) }
            defer { if let restore = ours?.restore { DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { MainActor.assumeIsolated { restore() } } } }
            if let windows { for p in action.points { log("\(c.id) at (\(Int(p.x)), \(Int(p.y))): \(windowsAt(p, in: windows))") } }
            // Only Chromium keeps a series of events where it began. Elsewhere a list that comes under the pointer takes the rest.
            let smooth = c.action == "scroll" && due == nil && front.map { isChromium($0.pid) } == true
            if self.post == nil, let ended = act(action, front: front, avoid: ownFrames, onlyApps: allowedApps, display: display, smooth: smooth,
                                              interrupted: { c.action == "clipboard_paste" ? stopped() : interrupted() || c.action == "scroll" && stopped() }) {
                saveContext()
                return self.q.async {
                    if interrupted(), ["drag", "draw_path"].contains(c.action) {
                        self.ax.flush()
                        self.captureOneFrame()
                        return self.q.async {
                            if let plan = self.plan, plan.next > 0,
                               plan.steps[plan.next - 1].command.id == c.id,
                               let check = plan.steps[plan.next - 1].check, check.passes(self.checkScreen()) {
                                return done(.ok(detail: "Verified drag result after local input.", delivery: "foreground"))
                            }
                            done(.failed("Local mouse button input interrupted the drag. Inspect the item location before continuing."))
                        }
                    }
                    if interactive, self.inputQuiet.withLock({ $0.revision }) != checkedRevision {
                        self.ax.flush()
                        self.captureOneFrame()
                        return self.q.async { done(.failed("Local input overlapped the action. Inspect its result before continuing.")) }
                    }
                    switch ended {
                    case .ok(let detail): done(.ok(detail: detail, delivery: "foreground"))
                    case .failed(let why): done(.failed(why))
                    }
                }
            }
            let delivery = bgRef.map { element in
                self.backgroundClicks.withLock { deliverInBackground(action, to: element, clicks: &$0, press: self.press) }
            } ?? .refused
            if delivery == .unverified {
                let detail = unverifiedDeliveryDetail(action) {
                    guard appAllowed(frontmostAppName(), allowedApps: allowedApps), let element = bgRef,
                          attr(element, kAXRoleAttribute) as? String != "AXSecureTextField",
                          attr(element, kAXSubroleAttribute) as? String != "AXSecureTextField" else { return nil }
                    return axValue(element)
                }
                saveContext()
                return self.q.async {
                    self.ax.flush()
                    self.captureOneFrame()
                    self.q.async { done(.failed(detail)) }
                }
            }
            var background = delivery == .applied
            if background, let textField, let p = action.points.first,
               self.ignoredPress(ClickedField(ref: textField, before: before), at: p, shown: shown, revision: checkedRevision, token) {
                if let why = covered() { return self.q.async { done(why) } }
                log("\(c.id) the press brought no focus, posting a click")
                background = false
            }
            if bgRef != nil, delivery != .applied {
                log("\(c.id) refused through AX, posting events")
            }
            // In a scoped app, text goes only to the element the guard checked: stop when focus moves.
            let scoped = front.flatMap { f in scopeGuard != nil && Scope.apps.contains(f.name) ? scopeFocusedElement(f) : nil }
            let typing: Bool
            if case .type = action { typing = true } else { typing = false }
            var characters = 0
            if background, case .type(let text) = action { characters = text.count }
            let hasReadback = expectedField != nil
            let readback: (() -> TypingField?)? = hasReadback ? { typingField(field) } : nil
            func allowed() -> Bool {
                guard !self.screenGone.load(ordering: .relaxed) else { return false }
                if typing, !allowCharacter() { return false }
                guard allowedApps.map({ appGuardNow(allowed: $0) == nil }) ?? true else { return false }
                guard let scoped, let front, case .type = action else { return true }
                return scopeFocusedElement(front).map { CFEqual($0, scoped) } ?? false
            }
            let windowsBefore = macOS == nil ? [] : self.windowOrder()
            var ok = background || !self.screenGone.load(ordering: .relaxed) && (self.post.map { $0(action, allowed) } ?? execute(action, completed: { chunk in
                characters += chunk.count
                expectedField?.append(chunk)
            }, readField: readback, allowed: allowed))
            if ok, typing, self.inputQuiet.withLock({ $0.revision }) != validatedRevision {
                if background, case .type(let text) = action { expectedField?.append(text) }
                ok = allowCharacter()
            }
            var isType = false
            if case .type = action { isType = true }
            if ok && isType && (background || !hasReadback) { usleep(50_000) }  // let the app insert the text before reading it back
            let value = ok && isType ? field.flatMap(axValue).flatMap { isDots($0) ? nil : String($0.suffix(200)) } : nil
            if !typing { saveContext() }
            var ignored = false
            if ok, macOS != nil {
                let end = CACurrentMediaTime() + 1
                repeat { usleep(50_000); ignored = self.windowOrder() == windowsBefore } while ignored && CACurrentMediaTime() < end
            }
            let attemptedCharacters = characters, noReaction = ignored
            let delivered = ok, inBackground = background
            self.q.async {
                self.finishInputWait(c.id)
                if !typing, interactive, self.inputQuiet.withLock({ $0.revision }) != checkedRevision {
                    self.ax.flush()
                    self.captureOneFrame()
                    return self.q.async { done(.failed("Local input overlapped the action. Inspect its result before continuing.")) }
                }
                if noReaction {
                    self.ax.flush()
                    self.captureOneFrame()
                    return self.q.async { done(.failed("Pressed \((c.keys ?? []).joined(separator: "+")), macOS's shortcut for \"\(macOS!)\", but no window changed. Look whether it worked. If not, do it another way or say that it did not work.")) }
                }
                if delivered { return done(.ok(focusedValue: value, detail: replaces.map { "replaced \"\($0)\"" }, delivery: inBackground ? "background" : "foreground")) }
                // Some fields take text only after a real click.
                if let unclicked, attemptedCharacters == 0, self.inputQuiet.withLock({ $0.revision }) == checkedRevision,
                   (self.valueReader ?? axValue)(unclicked.ref)?.allSatisfy(\.isWhitespace) == true {
                    log("\(c.id) the field took no text, clicking it")
                    var click = cmd
                    (click.action, click.text, click.button, click.count, click.hit_test) = ("click", nil, "left", 1, true)
                    return self.run(click, planGuard: planGuard, inputRun: token) { o in
                        guard case .ok = o else { return done(o) }
                        self.run(cmd, planGuard: planGuard, inputRun: token, done: done)
                    }
                }
                if typing {
                    self.ax.flush()
                    self.captureOneFrame()
                    let progress = hasReadback ? "confirming" : "sending"
                    return self.q.async { done(.failed("Typing stopped after \(progress) \(attemptedCharacters) characters. The last chunk may also have arrived. Read the field before continuing. Do not repeat the full text.")) }
                }
                log("refused \(c.id) while posting: frontmost \(frontmostAppName() ?? "none")")
                if self.screenGone.load(ordering: .relaxed) { return done(.nack(reason: "screen_away", detail: nil)) }
                done(.nack(reason: "safety", detail: "app_not_allowed"))
            }
        }
    }

    /// Runs the next plan step: execute, settle, check. The step holds `busy` until it ends.
    func planStep() {
        let p = plan!
        guard p.next < p.steps.count else {
            plan = nil
            send("plan.completed", ["plan_id": p.id])
            return pump()
        }
        let idx = p.next
        plan!.next += 1
        (plan!.startedAt, plan!.own) = (CACurrentMediaTime(), (0, nil))
        plan!.checking = false
        if planActs, p.steps[idx].command.hold_ms == nil {
            releasePage()
            onLive { $0.letGo() }
        }
        busy = true
        let (run, pid) = (p.run, p.id)
        // Counted from here, since typing posts its AX notifications before the step ends.
        let ax0 = axUpdates
        let front = frontmostApp()
        let fastStroke = isFastStrokeStep(p.steps, at: idx, frontmostApp: front)
        var cmd = p.steps[idx].command
        // An input right after a `when` step happens as soon as that has seen it.
        let answers = idx > 0 && p.steps[idx - 1].seen != nil && timedActions.contains(cmd.action)
        let at = p.steps[idx].at(p.interval) ?? (answers ? 0 : nil)
        if fastStroke || at != nil { cmd.fast = true }
        let fastSettle = fastStroke && p.steps[idx].check == nil
        plan!.requiresControlQuiet = cmd.action == "click" && (p.steps[idx].check?.pendingControlValue(ax.screen()) ?? false)
        // Opening the app that is already in front changes nothing, so there is nothing to wait for.
        let still = stillSteps.contains(cmd.action) || cmd.action == "open_app" && cmd.app == front
        (plan!.load, plan!.loadFrame, plan!.pageWaitEnd, plan!.pageUnread) = (LoadWatch(), nil, 0, true)
        (plan!.earlier, plan!.checkProves, plan!.opensPage, plan!.stopBefore, plan!.pageComing) = ([], false, false, true, false)
        plan!.asked = nil
        (plan!.scroll, plan!.unlisted) = (nil, ([], [], 0))
        if at == nil, p.steps[idx].seen == nil {  // reading takes time, which a timed step does not have
            let before = page()
            (plan!.load, plan!.pageUnread) = (LoadWatch(before: before), false)
            plan!.earlier = p.steps[idx].check == nil ? [] : ax.elements()
            plan!.checkProves = p.steps[idx].check.map { !$0.passes(checkScreen()) } ?? false
            let browser = before.area == nil ? nil : focusedApp().flatMap { a in bundleID(a.pid).flatMap { browsers.contains($0) ? a.pid : nil } }
            let link = cmd.action == "click" ? cmd.target.flatMap(ax.link) : nil
            plan!.opensPage = opensPage(cmd, page: before, link: link,
                                        browser: browser != nil,
                                        addressField: cmd.action == "key" && before.area != nil && focusedElement().map {
                                            editableRoles.contains(attr($0, kAXRoleAttribute) as? String ?? "") && !inWebArea($0)
                                                && matchCount(near: $0) == nil  // the find bar
                                        } ?? false)
            // A folder or a document in another app is no page to wait for.
            if let file = cmd.url.flatMap(localDocument), !opensInBrowser(file, app: cmd.app) { plan!.opensPage = false }
            plan!.asked = cmd.url
            if plan!.opensPage, cmd.url == nil {
                plan!.asked = link?.absoluteString ?? (cmd.action == "key" ? focusedElement().flatMap(axValue) : nil)
            }
            if plan!.opensPage, let browser {
                if stopCommand?.pid != browser { stopCommand = StopCommand(pid: browser) }
                plan!.stopBefore = stopEnabled()
            }
        }
        let settleFrame = confirmedSteps.contains(cmd.action) || cmd.action == "scroll" ? frames : nil
        let opens = ["open_app", "open_url"].contains(cmd.action)
        let now = CACurrentMediaTime()
        let due = at.map { plan!.clock?.next($0, now: now, interval: p.interval) ?? now }
        // A step soon after another must not wait for the app in front, which can take long to answer.
        let hurried = due.map { d in plan!.clock?.last.map { d - $0.t < 2 } ?? false } ?? false
        // A baseline without an app was taken while only this app was in front.
        if plan!.baseline?.pid ?? 0 == 0, cmd.action != "wait", !opens {
            plan!.baseline = hurried ? plan!.baseline?.with(pid: workspacePid()) : windowGuard()
        }
        let planGuard = perform == nil ? plan!.baseline.map { ($0, plan!.openedApp) } : nil  // recorded actions reach no window
        if opens { (plan!.baseline, plan!.openedApp) = (nil, true) }
        if at == nil { plan!.clock = nil }
        plan!.ranAt = nil
        let finished: @Sendable (Outcome) -> Void = { o in
            guard let step = self.step(run) else { return }
            switch o {
            case .ok(_, let detail, let delivery):
                (self.plan!.detail, self.plan!.delivery) = (detail, delivery)
                // The movement of a scroll counts as a part of the wait after it.
                let now = CACurrentMediaTime(), acted = step.command.action == "scroll" ? max(self.actedAt, now - 0.1) : now
                (self.plan!.actedAt, self.plan!.actedFrame) = (acted, self.frames)
                if let at {
                    if self.plan!.clock == nil { self.plan!.clock = TimedRun(zero: self.actedAt, first: at) }
                    self.plan!.ranAt = self.plan!.clock!.ran(at, at: self.actedAt)
                }
                // Nothing comes between timed steps. The check is for the screen after the last one.
                if at != nil, self.plan!.following?.timed == true { return self.pass(step, settleMs: 0, checkMs: 0) }
                if step.seen != nil, self.plan!.following != nil { return self.pass(step, settleMs: 0, checkMs: 0) }
                if ["wait", "watch", "when"].contains(step.command.action) { return self.check(run, settleMs: 0, since: CACurrentMediaTime()) }
                // That the target was switched on is no effect of the click.
                self.settle(run, since: acted, ax: self.off.id == step.command.id ? self.off.updates : ax0, frame: settleFrame ?? self.frames, still: still, fastStroke: fastSettle)
            case .nack(let reason, let detail):
                self.nack(step.command.id, reason, detail)
                self.endStep(stop: true)
            case .failed(let error):
                self.send("plan.step_result", ["plan_id": pid, "id": step.command.id, "ok": false, "error": error])
                self.endStep(stop: true)
            }
        }
        if p.steps[idx].seen != nil {
            guard !snapshotsSuppressed else { return finished(.nack(reason: "safety", detail: "snapshots paused")) }
            return when(p.steps[idx], run, done: finished)
        }
        guard let due else {
            let texts = p.steps[idx].check?.appearing ?? []
            guard !texts.isEmpty, plan!.checkProves, ax.isFull else { return self.run(cmd, planGuard: planGuard, done: finished) }
            // A text that is there before the step does not show that it worked.
            return readUnlisted(texts) { [cmd] there in
                guard self.step(run) != nil else { return }
                self.plan!.unlisted.texts = texts.filter { !there.contains($0) }
                self.run(cmd, planGuard: planGuard, done: finished)
            }
        }
        plan!.hotkeys = !strictKeys ? nil : cmd.keys.flatMap { $0.allSatisfy(navigationKeys.contains) ? nil : Ahead(systemHotkeys) }
        // The target is looked up and the guards run shortly before the step is due, not at its time.
        wake(at: due - 0.15, run) { [cmd] in self.run(cmd, planGuard: planGuard, inputRun: run, due: self.followed(due), hurried: hurried, done: finished) }
    }

    /// Reports the running step as done and goes on with the next one. `times` replaces the two times given.
    func pass(_ step: Step, settleMs: Int, checkMs: Int, _ times: [String: Any] = [:]) {
        var m: [String: Any] = ["plan_id": plan!.id, "id": step.command.id, "ok": true, "settle_ms": settleMs, "check_ms": checkMs]
            .merging(times) { $1 }
        (m["detail"], m["delivery"], m["at_ms"]) = (plan!.detail, plan!.delivery, plan!.ranAt)
        send("plan.step_result", m)
        endStep(stop: false)
    }

    /// The running step of plan run `run`, or nil after the plan was cancelled, replaced or taken over;
    /// then the step gives up `busy`.
    func step(_ run: Int) -> Step? {
        guard let p = plan, p.run == run else {
            busy = false
            pump()
            return nil
        }
        return p.steps[p.next - 1]
    }

    func endStep(stop: Bool) {
        if stop { plan = nil }
        busy = false
        pump()
    }

    /// `still`: the step causes no change to look for. `fastStroke`: batched canvas drag with ~40 ms inter-stroke settle.
    func settle(_ run: Int, since t0: CFTimeInterval, ax ax0: Int, frame frame0: Int, still: Bool, fastStroke: Bool = false) {
        guard let current = step(run) else { return }
        if held.holds(page: false) {
            return whenReleased { _ in self.settle(run, since: CACurrentMediaTime(), ax: ax0, frame: frame0, still: still, fastStroke: fastStroke) }
        }
        if current.takesWait, let next = plan!.following, next.command.action == "wait" {
            return pass(current, settleMs: Int((CACurrentMediaTime() - t0) * 1000), checkMs: 0)
        }
        if !noInputActions.union(openActions).contains(current.command.action), waitForInput(current.command.id, retry: {
            self.settle(run, since: CACurrentMediaTime(), ax: ax0, frame: frame0, still: still, fastStroke: fastStroke)
        }) { return }
        /// After the last of several fields: whether they are not as filled, which ends the step.
        func wrong() -> Bool {
            guard current.command.action == "type", current.command.target != nil, plan!.following == nil, let why = wrongFields(new: false) else { return false }
            send("plan.step_result", ["plan_id": plan!.id, "id": current.command.id, "ok": false, "error": why])
            endStep(stop: true)
            return true
        }
        if current.check == nil, fieldShows(current.command) {
            (clickWatch, unsettled) = (nil, (t0, ax0, frame0))
            if wrong() { return }
            return pass(current, settleMs: Int((CACurrentMediaTime() - t0) * 1000), checkMs: 0)
        }
        let now = CACurrentMediaTime()
        let action = current.command.action
        // These two ask for a frame, which arrives a moment later.
        let shows = captureWanted && ["screenshot", "switch_screen"].contains(action)
        guard settled(elapsed: now - t0, axChanged: still || axUpdates != ax0, frameChanged: still && !shows || frames != frame0,
                      sinceAX: now - axAt, sinceFrame: axUpdates == ax0 && !still && !fastStroke ? pictureQuiet(action, now) : now - lastRealFrameAt,
                      fastStroke: fastStroke,
                      minimum: still || confirmedSteps.contains(action) ? 0 : 0.15,
                      quiet: stillSteps.contains(action) ? 0 : 0.1) else {
            q.asyncAfter(deadline: .now() + 0.01) {
                self.settle(run, since: t0, ax: ax0, frame: frame0, still: still, fastStroke: fastStroke)
            }
            return
        }
        if let w = clickWatch, w.step == current.command.id, current.check == nil {
            clickWatch = nil
            // Before a timed step there is no time to look.
            if plan!.following?.timed != true, clickEffect(w, ax: ax0) != .something {
                return lookAround(run, w, ax: ax0, settleMs: Int((now - t0) * 1000))
            }
        }
        if wrong() { return }
        check(run, settleMs: Int((now - t0) * 1000), since: now)
    }

    /// Whether the effect of `cmd` is there: the clicked text field has the focus, or the focused one shows the text.
    func fieldShows(_ cmd: Command) -> Bool {
        guard ["click", "type", "clipboard_paste"].contains(cmd.action), let focus = focused() else { return false }
        if cmd.action == "click" {
            guard cmd.button != "right", inputContext?.clicked?.has(focus, role: role) == true, !plan!.opensPage else { return false }
            plan!.load.update(page(), at: CACurrentMediaTime() - plan!.actedAt)
            return !plan!.load.moved
        }
        return editableRoles.contains(role(focus)) && cmd.text.map { (valueReader ?? axValue)(focus)?.contains($0) == true } == true
    }

    /// Whether the screen has settled after a step that ended early.
    func calm() -> Bool {
        guard let u = unsettled else { return true }
        let now = CACurrentMediaTime()
        guard settled(elapsed: now - u.since, axChanged: axUpdates != u.ax, frameChanged: frames != u.frame,
                      sinceAX: now - axAt, sinceFrame: now - lastRealFrameAt) else { return false }
        unsettled = nil
        return true
    }

    /// Whether `step` can run while the rest of the page still changes: a wait, text for the clicked field that has the
    /// focus, or a click on a text field that is where the last walk saw it.
    func needsOnlyItsField(_ step: Step) -> Bool {
        let c = step.command
        switch c.action {
        case "wait": return true
        case "type", "clipboard_paste": return inputContext?.clicked?.has(focused(), role: role) == true
        case "click" where c.button != "right" && !step.timed:
            let elements = ax.elements()
            var hit: (AXNode, AXUIElement)?
            if let t = c.target {
                if case .found(let r) = ax.resolve(t) { hit = elements.first { CFEqual($0.1, r.ref) } }
            } else if let x = c.x, let y = c.y {
                hit = control(at: CGPoint(x: x, y: y), in: elements)
            }
            return hit.map { editableRoles.contains($0.0.role) && ax.elementReader($0.1)?.frame == $0.0.frame } ?? false
        default: return false
        }
    }

    /// The smallest control of `elements` at `p`.
    func control(at p: CGPoint, in elements: [(AXNode, AXUIElement)]) -> (AXNode, AXUIElement)? {
        elements.filter { interactiveRoles.contains($0.0.role) && $0.0.frame.contains(p) }
            .min { $0.0.frame.width * $0.0.frame.height < $1.0.frame.width * $1.0.frame.height }
    }

    /// How long the picture has been quiet, apart from what moved already before the running step. For a click that
    /// changed nothing of its own yet this is 0, so that it gets the full time.
    func pictureQuiet(_ action: String, _ now: CFTimeInterval) -> Double {
        let quiet = now - lastRealFrameAt
        let since = confirmedSteps.contains(action) ? plan!.startedAt : plan!.actedAt
        guard let first = glances.all.first?.t, first <= since, let last = glances.all.last?.t, last > since || action == "click" else { return quiet }
        if last != plan!.own.seen { plan!.own = (last, glances.ownChange(since: since, start: plan!.startedAt)) }
        guard let at = plan!.own.at else { return action == "click" ? 0 : quiet }
        return max(quiet, now - at)
    }

    /// What the click `w` watched changed: the elements, the focus, the windows of its display, a page, or the picture in
    /// its window and around it. That the focus left a field for the clicked button is no change.
    func clickEffect(_ w: ClickWatch, ax ax0: Int) -> ClickEffect {
        if w.needless || plan!.load.started || plan!.load.moved { return .something }
        if axUpdates != ax0, ax.elements().map(\.0.unfocused) != w.elements { return .something }
        if let f = focused(), w.focus.map({ !CFEqual($0, f) }) ?? true, !["AXButton", "AXWebArea", "AXWindow"].contains(role(f)) { return .something }
        let here = displays().first { $0.bounds.contains(w.point) }?.id
        func shown(_ all: [WindowEntry]) -> [WindowEntry] { all.filter { here == nil || $0.display == here } }
        if shown(windowEntries?() ?? liveWindowList()) != shown(w.windows) { return .something }
        let around = CGRect(x: w.point.x - 150, y: w.point.y - 150, width: 300, height: 300)
        let window = windowFrames(onScreenWindowList(), own: getpid()).first { $0.contains(w.point) }
        guard let new = newInPicture(window.map { $0.union(around) } ?? around, since: inputs.last?.t ?? plan!.actedAt) else { return .unknown }
        func outside(_ r: CGRect?) -> [Int] {
            guard let r = r?.insetBy(dx: -Glances.cell, dy: -Glances.cell) else { return new }
            return new.filter { !r.intersects(glances.frame(of: [$0])) }
        }
        let others = Set(outside(w.field))
        return others.isEmpty ? .nothing : others.isDisjoint(with: outside(w.target)) ? .onlyItself : .something
    }

    /// A click that changed nothing around it: its result says so, with what showed up `elsewhere`. A plan with more steps
    /// stops there, unless the next step has a check of its own to tell whether to go on; moonwalk never clicks again by
    /// itself.
    func unchanged(_ step: Step, settleMs: Int, elsewhere: String?) {
        let said = elsewhere.map { "nothing changed around it, but \($0) after it" } ?? "nothing changed on the screen after it"
        plan!.detail = [plan!.detail, said].compactMap { $0 }.joined(separator: "; ")
        let changed: [String: Any] = elsewhere == nil ? ["changed": false] : [:]
        guard plan!.following.map({ $0.check == nil }) == true else { return pass(step, settleMs: settleMs, checkMs: 0, changed) }
        var m: [String: Any] = ["plan_id": plan!.id, "id": step.command.id, "ok": true, "settle_ms": settleMs, "check_ms": 0].merging(changed) { $1 }
        (m["detail"], m["delivery"]) = (plan!.detail, plan!.delivery)
        send("plan.step_result", m)
        send("plan.stopped", ["plan_id": plan!.id, "id": step.command.id, "reason": "unchanged"])
        endStep(stop: true)
    }

    /// Control values can change before their actions finish, so selected checks also wait for AX quiet.
    func check(_ run: Int, settleMs: Int, since t0: CFTimeInterval, passedAt: CFTimeInterval? = nil) {
        guard let step = step(run), let pid = plan?.id else { return }
        if held.holds(page: false) { return whenReleased { _ in self.check(run, settleMs: settleMs, since: CACurrentMediaTime()) } }
        if !noInputActions.union(openActions).contains(step.command.action), waitForInput(step.command.id, retry: {
            self.check(run, settleMs: settleMs, since: CACurrentMediaTime())
        }) { return }
        let now = CACurrentMediaTime(), acted = now - plan!.actedAt
        let state = page()
        if plan!.pageUnread { (plan!.load, plan!.pageUnread) = (LoadWatch(before: state), false) }
        plan!.load.update(state, at: acted)
        let screen = step.check == nil ? nil : checkScreen()
        let loaded = screen.map { loadIsOver(at: now) && step.check!.isOverAfterLoad($0) } ?? false
        let over = loaded || now - t0 >= Double(step.timeoutMs) / 1000
        if screen.map({ step.check!.passes($0) || over && step.check!.passes($0.titled(by: state.url, asked: plan!.asked)) }) ?? true {
            let firstPass = passedAt ?? now
            if plan!.requiresControlQuiet && !settled(elapsed: now - firstPass, axChanged: true, frameChanged: true,
                                                     sinceAX: now - axAt, minimum: controlChangeSettleSeconds, quiet: controlChangeSettleSeconds) {
                q.asyncAfter(deadline: .now() + 0.01) {
                    self.check(run, settleMs: settleMs, since: t0, passedAt: firstPass)
                }
                return
            }
            let hurry = plan!.following?.timed == true  // a wait would start that step late
            if !hurry, awaitingPage(at: now) {
                plan!.pageWaitEnd = now
                q.asyncAfter(deadline: .now() + 0.03) { self.check(run, settleMs: settleMs, since: t0, passedAt: passedAt) }
                return
            }
            if !hurry, !scrollMeasured(after: acted, page: state) {
                q.asyncAfter(deadline: .now() + 0.03) { self.check(run, settleMs: settleMs, since: t0, passedAt: passedAt) }
                return
            }
            let checkMs = Int((now - t0) * 1000)
            guard plan!.load.started, !hurry else {
                return pass(step, settleMs: settleMs, checkMs: checkMs, times(settleMs: settleMs, since: t0, acted: acted, passed: true))
            }
            // The new page's elements are queued on q before the result.
            ax.flush()
            return q.async {
                guard let step = self.step(run) else { return }
                self.pass(step, settleMs: settleMs, checkMs: checkMs, self.times(settleMs: settleMs, since: t0, acted: acted, passed: true))
            }
        }
        plan!.checking = true
        if !plan!.unlisted.texts.isEmpty, now >= plan!.unlisted.next {
            plan!.unlisted.next = .infinity
            readUnlisted(plan!.unlisted.texts) { [id = step.command.id] came in
                guard self.plan?.run == run, self.plan?.running?.command.id == id else { return }
                (self.plan!.unlisted.came, self.plan!.unlisted.next) = (came, CACurrentMediaTime() + 0.5)
            }
        }
        guard over else {
            q.asyncAfter(deadline: .now() + 0.05) { self.check(run, settleMs: settleMs, since: t0) }
            return
        }
        _ = scrollMeasured(after: .infinity, page: state)
        // flush() queues its ax.diff on q, so check_failed goes out after it.
        ax.flush()
        q.async {
            guard let step = self.step(run) else { return }
            var seen = observed(self.ax.screen())
            if scopeGuard == nil, !state.url.isEmpty { seen["url"] = state.url }
            var m: [String: Any] = ["plan_id": pid, "id": step.command.id, "check": step.checkJSON, "observed": seen]
                .merging(self.times(settleMs: settleMs, since: t0, acted: acted, passed: false)) { a, _ in a }
            if loaded { m["early"] = true }
            let news = self.clickWatch.flatMap { w in
                w.step == step.command.id ? self.elsewhereNews(since: self.inputs.last?.t ?? self.plan!.actedAt, windows: w.windows, here: false).text : nil
            }
            let said = [self.plan!.detail, news.map { "\($0) after it" }].compactMap { $0 }
            m["detail"] = said.isEmpty ? nil : said.joined(separator: "; ")
            self.send("plan.check_failed", m)
            self.endStep(stop: true)
        }
    }

    func stopEnabled() -> Bool { stopReader?() ?? stopCommand?.enabled ?? false }

    func page() -> PageState { pageReader?() ?? ax.page() }

    /// Whether the running step, whose check passes, should still wait for its page, or for a frame of it.
    func awaitingPage(at now: CFTimeInterval) -> Bool {
        let p = plan!, acted = now - p.actedAt, quiet = now - axAt
        let proven = p.checkProves && quiet >= 0.3
        if p.load.loading, !proven, acted < loadLimit { return true }
        if !p.load.started {
            guard p.opensPage, !p.load.moved, !proven else { return false }
            if acted < pageStartSeconds { return true }
            // The server has not answered, but the browser is still waiting for it.
            plan!.pageComing = !p.stopBefore && stopEnabled()
            return plan!.pageComing && acted < loadLimit
        }
        // The tree of the new page follows the load.
        if let done = p.load.finishedAt, quiet < 0.1, acted - done < 1 { return true }
        guard captureWanted else { return false }
        guard let asked = p.loadFrame else {
            plan!.loadFrame = frames
            lastFrameRequest = now
            captureOneFrame()
            return true
        }
        return frames == asked && now - lastFrameRequest < 0.5
    }

    /// Whether the load the running step started has ended and nothing moves any more.
    func loadIsOver(at now: CFTimeInterval) -> Bool {
        guard let done = plan!.load.finishedAt else { return false }
        let since = now - plan!.actedAt - done
        // A video or animation never stops, so frames hold the check only for a while.
        return since >= loadedQuietSeconds && now - axAt >= loadedQuietSeconds
            && (pictureQuiet("", now) >= loadedQuietSeconds || since >= 2.5)
    }

    /// The running step's times for its result. Waiting for a page counts as settling, not as checking.
    func times(settleMs: Int, since t0: CFTimeInterval, acted: Double, passed: Bool) -> [String: Any] {
        let p = plan!, total = settleMs + Int((CACurrentMediaTime() - t0) * 1000)
        // A passed check may end the step before its page has loaded; the page is not late then.
        let seen = p.load.started && !(passed && p.load.loading && acted < loadLimit) || p.pageComing
        let loadMs = seen ? Int((p.load.finishedAt ?? acted) * 1000) : 0
        let settle = min(total, max(settleMs, loadMs, p.pageWaitEnd == 0 ? 0 : Int((p.pageWaitEnd - p.actedAt) * 1000)))
        var m: [String: Any] = ["settle_ms": settle, "check_ms": total - settle]
        if seen { m["load"] = ["state": p.load.finishedAt == nil ? "loading" : "done", "ms": loadMs] }
        if frames != p.actedFrame { m["frame_ms"] = max(0, Int((lastRealFrameAt - p.actedAt) * 1000)) }
        return m
    }

    /// An event from the keyboard, mouse or trackpad that the agent did not post.
    func localInput(_ i: LocalInput) {
        if i.escape, state.voiceSetup != nil { return endVoiceSetup(nil) }
        if i.escape, armed || state.live.on || confirming != nil || [.thinking, .acting, .held].contains(state.status) {
            armed = true
            return userInput("escape")
        }
        if state.live.on { onLive { $0.userActed() } }
        held.pressAgain(i)
        if !i.recorded { inputQuiet.withLock { $0.observe(i, at: CACurrentMediaTime()) } }
    }

    /// Brings back what `cmd` types into. Keys that were not meant for a text field need only the window: a page may
    /// report no focus, or a new element each time. They must not end up in a text field the user went to.
    func restored(_ context: InputContext, for cmd: Command) -> Bool {
        if ["key", "shortcut"].contains(cmd.action), !context.text, context.clicked == nil, restoreContext(context, false),
           !(focused().map { editableRoles.contains(role($0)) } ?? false) { return true }
        return restoreContext(context, true)
    }

    func waitForInput(_ id: String, keysOnly: Bool = false, retry: @escaping @Sendable () -> Void) -> Bool {
        guard inputQuiet.withLock({ $0.waiting(at: CACurrentMediaTime(), keysOnly: keysOnly) }), keepWaiting(id) else {
            finishInputWait(id)
            return false
        }
        q.asyncAfter(deadline: .now() + 0.02, execute: retry)
        return true
    }

    /// Counts one more poll of command `id`, false when it has waited long enough.
    func keepWaiting(_ id: String) -> Bool {
        guard !waitedLongEnough(id) else { return false }
        inputWait = (id, inputWait.id == id ? inputWait.polls + 1 : 1)
        if waitingCommands.insert(id).inserted {
            send("computer.input.waiting", ["id": id, "waiting": true])
        }
        return true
    }

    func waitedLongEnough(_ id: String) -> Bool { inputWait.id == id && inputWait.polls >= inputWaitPolls }

    func finishInputWait(_ id: String) {
        if waitingCommands.remove(id) != nil {
            send("computer.input.waiting", ["id": id, "waiting": false])
        }
    }

    func userInput(_ why: String) {
        guard armed else { return }
        pointer.point.withLock { $0 = nil }
        log("takeover trigger: \(why)")
        let was = snapshotsSuppressed
        armed = false
        takenOver = true
        onLive { $0.end("stopped") }
        syncSnapshotSuppression(wasSuppressed: was)
        confirming = nil
        state.takenOver()
        abortDrag.store(true, ordering: .sequentiallyConsistent)
        for id in waitingCommands { send("computer.input.waiting", ["id": id, "waiting": false]) }
        waitingCommands.removeAll()
        // Takeover first, so the server stops before it sees the nacks.
        send("user.takeover")
        if let p = plan {
            log("plan \(p.id) ended by takeover")
            plan = nil
        }
        for c in pending { send("computer.input.nack", ["id": c.id, "reason": "user_takeover"]) }
        pending.removeAll()
    }
}

func observed(_ s: Screen) -> [String: Any] {
    let f = s.focused() ?? Focused()
    return ["frontmost_app": s.app, "window": s.window, "focused": ["role": f.role, "name": f.name, "value": f.value]]
}

func mainScreen() -> (points: CGSize, scale: CGFloat) {
    let id = CGMainDisplayID()
    let points = CGDisplayBounds(id).size
    let scale = CGDisplayCopyDisplayMode(id).map { CGFloat($0.pixelWidth) / CGFloat($0.width) } ?? 1
    return (points, scale)
}

extension Session: RTCPeerConnectionDelegate {
    public func peerConnection(_ pc: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    public func peerConnection(_ pc: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    public func peerConnection(_ pc: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    public func peerConnectionShouldNegotiate(_ pc: RTCPeerConnection) {}
    public func peerConnection(_ pc: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        log("ice \(newState.rawValue)")
        // .closed comes only from close().
        if newState == .failed || newState == .disconnected { q.async { self.lost() } }
    }
    public func peerConnection(_ pc: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    public func peerConnection(_ pc: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
    public func peerConnection(_ pc: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    public func peerConnection(_ pc: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
}

extension Session: RTCDataChannelDelegate {
    public func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        if dataChannel.readyState == .closed { return q.async { self.lost() } }
        guard dataChannel.readyState == .open else { return }
        log("data channel events open")
        q.async {
            if self.state.status == .connecting { self.state.status = .connected }
            self.ax.setPaused(self.snapshotsSuppressed)
            self.ax.start()
            DispatchQueue.global(qos: .utility).async { AppIndex.shared.refresh() }
            DispatchQueue.global(qos: .utility).async { ThingFinder.reader }
            (self.snapshot, self.sentWindows) = ([:], nil)
            self.checkSnapshot()
            let queued = self.outbox
            self.outbox.removeAll()
            for text in queued { self.dc.sendData(RTCDataBuffer(data: Data(text.utf8), isBinary: false)); log("-> \(text)") }
        }
    }
    public func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        let data = buffer.data
        q.async { self.handle(data) }
    }
}

/// `buffer` scaled down to the video size while it is encoded.
func videoBuffer(_ buffer: CVPixelBuffer) -> RTCCVPixelBuffer {
    let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
    let size = videoSize(points: CGSize(width: w, height: h), scale: 1)
    return RTCCVPixelBuffer(pixelBuffer: buffer, adaptedWidth: Int32(size.width), adaptedHeight: Int32(size.height),
                            cropWidth: Int32(w), cropHeight: Int32(h), cropX: 0, cropY: 0)
}

/// The rows of an NV12 buffer without padding, luma then chroma; nil for other formats.
func nv12Bytes(_ buffer: CVPixelBuffer) -> Data? {
    guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
          CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
    var data = Data(capacity: w * h * 3 / 2)
    for (plane, rows) in [(0, h), (1, h / 2)] {
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else { return nil }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
        for y in 0..<rows { data.append(base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self), count: w) }
    }
    return data
}

extension Session: SCStreamOutput {
    public func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard let info = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              info[.status] as? Int == SCFrameStatus.complete.rawValue,
              let buffer = sb.imageBuffer else { return }
        emit(buffer, display: streamDisplayID, fresh: true, shown: shownAt(info))
    }
}

extension Session: SCStreamDelegate {
    public func stream(_ stream: SCStream, didStopWithError error: any Error) {
        let why = error.localizedDescription
        nonisolated(unsafe) let stopped = stream
        q.async {
            guard stopped === self.stream else { return }
            log("screen capture stopped: \(why)")
            self.stream = nil
            self.checkDisplay()
            self.captureFailures += 1
            self.restartCapture(reason: "stream stopped", delay: self.restartDelay)
        }
    }
}

extension Session {
    /// Moves the video to the display with the front window, unless switch_screen chose one for this app and window.
    func followFrontWindow(_ frontWindow: CGRect?, displays all: [DisplayInfo]) {
        if let pinned = pinnedScreen {
            guard pinned != seenScreen else { return }
            pinnedScreen = nil
        }
        guard let frontWindow else { return }
        let id = activeDisplayID(frontWindowFrame: frontWindow, displays: all.map { ($0.id, $0.bounds) },
                                 main: all.first { $0.main }?.id ?? CGMainDisplayID())
        guard id != capturedDisplayID, all.contains(where: { $0.id == id }) else { return }
        log("the front window moved to display \(id); the video follows it")
        capturedDisplayID = id
        restartCapture(reason: "front window on display \(id)", delay: 0)
        checkWindows()  // now, so a turn that begins during the switch has the windows of the new display
    }
}

/// One connected display, bounds in global top-left points.
struct DisplayInfo: Equatable, Sendable {
    var id: CGDirectDisplayID
    var name: String
    var bounds: CGRect
    var scale: CGFloat
    var main = false
    var builtIn = false
    /// Bounds without the menu bar and the Dock, from NSScreen.
    var visible: CGRect?

    func json(active: Bool) -> [String: AnyHashable] {
        ["id": Int(id), "name": name, "main": main, "active": active, "x": bounds.minX, "y": bounds.minY,
         "width": bounds.width, "height": bounds.height, "scale": scale]
    }
}

/// Display names and visible areas from NSScreen, which is read on the main thread only.
let displayNames = Mutex<[CGDirectDisplayID: String]>([:])
let displayVisible = Mutex<[CGDirectDisplayID: CGRect]>([:])

@MainActor func refreshDisplayNames() {
    var names: [CGDirectDisplayID: String] = [:], visible: [CGDirectDisplayID: CGRect] = [:]
    let primary = NSScreen.screens.first?.frame.height ?? 0
    for s in NSScreen.screens {
        guard let n = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { continue }
        (names[n.uint32Value], visible[n.uint32Value]) = (s.localizedName, topLeft(s.visibleFrame, primaryHeight: primary))
    }
    displayNames.withLock { $0 = names }
    displayVisible.withLock { $0 = visible }
}

func displayScreen(_ id: CGDirectDisplayID) -> (points: CGSize, scale: CGFloat) {
    let points = CGDisplayBounds(id).size
    let scale = CGDisplayCopyDisplayMode(id).map { CGFloat($0.pixelWidth) / CGFloat($0.width) } ?? 1
    return (points, scale)
}

func liveDisplays() -> [DisplayInfo] {
    let names = displayNames.withLock { $0 }, visible = displayVisible.withLock { $0 }
    return activeDisplays().map { id, bounds in
        let builtIn = CGDisplayIsBuiltin(id) != 0
        return DisplayInfo(id: id, name: names[id] ?? (builtIn ? "Built-in Display" : "Display \(id)"), bounds: bounds,
                           scale: displayScreen(id).scale, main: CGDisplayIsMain(id) != 0, builtIn: builtIn, visible: visible[id])
    }
}

/// The display `which` names: `next` (after `current`), `main`, `secondary` (the first that is not main), `built-in`
/// or `external`, a display id, or part of a display's name.
func resolveDisplay(_ which: String, displays: [DisplayInfo], current: CGDirectDisplayID) -> DisplayInfo? {
    guard !displays.isEmpty else { return nil }
    var w = which.trimmingCharacters(in: .whitespaces).lowercased()
    for suffix in [" screen", " display"] where w.hasSuffix(suffix) { w.removeLast(suffix.count) }
    switch w {
    case "", "next", "other":
        let i = displays.firstIndex { $0.id == current } ?? -1
        return displays[(i + 1) % displays.count]
    case "main", "primary": return displays.first { $0.main }
    case "secondary": return displays.first { !$0.main }
    case "built-in", "builtin", "internal", "laptop", "retina": return displays.first { $0.builtIn }
    case "external", "monitor": return displays.first { !$0.builtIn }
    default:
        if let id = UInt32(w), let d = displays.first(where: { $0.id == id }) { return d }
        return displays.first { $0.name.lowercased().contains(w) }
    }
}

/// Whether the video may be frozen: the screen changed after the last real frame, and none came for 2.5 s.
func videoStale(now: CFTimeInterval, lastRealFrame: CFTimeInterval, lastScreenChange: CFTimeInterval) -> Bool {
    lastScreenChange > lastRealFrame + 0.5 && now - lastRealFrame > 2.5 && now - lastScreenChange > 1
}

/// The display whose bounds contain the center of `frontWindowFrame` (global top-left points), else `main`.
func activeDisplayID(frontWindowFrame: CGRect?, displays: [(id: CGDirectDisplayID, bounds: CGRect)],
                     main: CGDirectDisplayID) -> CGDirectDisplayID {
    guard let f = frontWindowFrame else { return main }
    return displays.first { $0.bounds.contains(CGPoint(x: f.midX, y: f.midY)) }?.id ?? main
}

/// Whether the screen is locked or another user has it.
func screenLocked() -> Bool {
    let s = CGSessionCopyCurrentDictionary() as? [String: Any]
    return s?["CGSSessionScreenIsLocked"] as? Bool == true || s?[kCGSessionOnConsoleKey as String] as? Bool == false
}

func activeDisplays() -> [(id: CGDirectDisplayID, bounds: CGRect)] {
    var ids = [CGDirectDisplayID](repeating: 0, count: 16)
    var n: UInt32 = 0
    guard CGGetActiveDisplayList(16, &ids, &n) == .success else { return [] }
    return ids.prefix(Int(n)).map { ($0, CGDisplayBounds($0)) }
}

/// Actions that post no input events.
func isStill(_ a: Action) -> Bool {
    switch a {
    case .wait, .openApp, .screenshot, .openURL, .switchScreen, .moveWindow, .moveMic, .live: true
    default: false
    }
}

/// Steps that send no input but take the focus, so they wait only for the user's typing.
let openActions: Set<String> = ["open_app", "open_url"]
/// Steps that send no input, so they need not wait for the user's input to end.
let noInputActions: Set<String> = ["wait", "read_text", "screenshot", "switch_screen", "move_mic", "live", "watch", "when"]

func isOpenApp(_ a: Action) -> Bool {
    switch a {
    case .openApp, .openURL, .moveWindow, .moveMic, .live: true
    default: false
    }
}

/// Whether open_url may open in `app` (as named) or `handler` (its installed file name, or the default browser's).
func urlAppAllowed(app: String?, handler: String?, allowed: Set<String>) -> Bool {
    app.map(allowed.contains) == true || handler.map(allowed.contains) == true
}

/// File name of the app `spoken` names, else `spoken`.
func resolvedAppName(_ spoken: String) -> String {
    if case .found(let app) = AppIndex.shared.resolve(spoken) { return app.fileName }
    return spoken
}

struct SessionIdle {
    private(set) var lastActivityAt: CFTimeInterval = CACurrentMediaTime()
    private(set) var sleeping = false

    mutating func wake(at time: CFTimeInterval) {
        lastActivityAt = time
        sleeping = false
    }

    mutating func update(at time: CFTimeInterval, active: Bool) {
        if active { wake(at: time) }
        else { sleeping = time - lastActivityAt > 10 }
    }
}

/// A click of a plan step and what was there before it.
struct ClickWatch: @unchecked Sendable {
    var step: String
    var point: CGPoint
    var focus: AXUIElement?
    var windows: [WindowEntry]
    /// The target had the focus or was selected already, so nothing has to change.
    var needless: Bool
    /// The elements without their focus, the frame of the target, and that of the text field which had the focus.
    var elements: [AXNode]
    var target, field: CGRect?
}

enum ClickEffect { case something, onlyItself, nothing, unknown }

extension AXNode {
    var unfocused: AXNode {
        var n = self
        n.focused = nil
        return n
    }
}
