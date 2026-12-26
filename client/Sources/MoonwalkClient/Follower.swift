import AppKit
import ScreenCaptureKit

/// The part of the screen a drawing is tied to, in main-display points with a top-left origin.
struct FollowedArea: @unchecked Sendable {
    let id: String
    let outline: CGPath
    /// Bounds of the display it is on.
    let display: CGRect
    /// The `screen.still` the outline was read from; nil when it is where the thing is now.
    var still: String?
    /// The element pointed at.
    var element: Target?
}

enum Followed: Equatable, Sendable {
    /// The thing moved like this since the drawing was made.
    case moved(CGAffineTransform)
    /// The thing is not to be seen, so far.
    case hidden
    /// It did not come back.
    case gone
}

/// Finds where the things under the drawings are, from pictures of the screen. While there are drawings it captures
/// their display at a pixel per point, without this process's windows; ScreenCaptureKit only sends changed frames.
final class Follower: NSObject, @unchecked Sendable {
    /// Called on the follower's queue with the drawings whose place changed.
    var onChange: (@Sendable ([String: Followed]) -> Void)?
    /// The present frame of an element.
    var locate: (@Sendable (Target) -> CGRect?)?

    private struct Thing {
        let area: FollowedArea
        var tracker: PictureTracker
        /// What the tracker's first frame had already moved.
        var before = CGAffineTransform.identity
        var said = Followed.moved(.identity)
        var lostAt: CFTimeInterval?, triedAt: CFTimeInterval = 0
    }
    private struct Frame { let buffer: CVPixelBuffer, display: CGRect }

    let q: DispatchQueue
    private let capture: Bool, patience: Double
    private var things: [String: Thing] = [:]
    /// Ids seen before, also those that cannot be followed.
    private var known: Set<String> = []
    /// The frames since the last still, so that a drawing made from it can catch up.
    private var past: (still: String, display: CGRect, frames: [Pyramid])?
    private static let memory = 30.0  // seconds
    private var latest: Frame?
    private var streams: [(display: CGRect, stream: SCStream, live: Bool)] = []
    private var starting: [CGRect] = []

    /// `patience` is how long a thing may be out of sight, in seconds.
    init(capture: Bool = true, patience: Double = 5) {
        (self.capture, self.patience) = (capture, patience)
        q = DispatchQueue(label: "follower", qos: capture ? .userInteractive : .utility)
    }

    /// The picture sent as still `id`.
    func still(_ id: String, _ buffer: CVPixelBuffer, display: CGRect) {
        nonisolated(unsafe) let buffer = buffer
        q.async {
            guard let p = Self.pyramid(buffer, display) else { return }
            self.past = (id, display, [p])
            self.q.asyncAfter(deadline: .now() + Self.memory) { if self.past?.still == id { self.past = nil } }
        }
    }

    /// A frame of the session's capture, up to 10 a second.
    func see(_ buffer: CVPixelBuffer, display: CGRect) {
        nonisolated(unsafe) let buffer = buffer
        q.async {
            self.latest = Frame(buffer: buffer, display: display)
            let recording = self.past?.display == display
            let tracking = !self.things.isEmpty && !self.streams.contains { $0.display == display && $0.live }
            guard recording || tracking, let p = Self.pyramid(buffer, display) else { return }
            if recording {
                self.past!.frames.append(p)
                // At 4.9 MB each for 2560 x 1440 points, every other one then goes; the first stays.
                if self.past!.frames.count > 32 { self.past!.frames = self.past!.frames.enumerated().filter { $0.offset % 2 == 0 }.map(\.element) }
            }
            if tracking { self.track(p, display) }
        }
    }

    /// Follows exactly these areas. One with a known id goes on as it is.
    func follow(_ areas: [FollowedArea]) {
        q.async {
            let ids = Set(areas.map(\.id))
            self.things = self.things.filter { ids.contains($0.key) }
            self.known.formIntersection(ids)
            for a in areas where self.known.insert(a.id).inserted { self.begin(a) }
            self.updateStreams(self.things.values.map(\.area.display))
        }
    }

    private func begin(_ a: FollowedArea) {
        var frames: [Pyramid] = []
        if let past, past.still == a.still, past.display == a.display {
            frames = past.frames
        } else if let latest, latest.display == a.display, let p = Self.pyramid(latest.buffer, a.display) {
            frames = [p]
        }
        guard let first = frames.first, var tracker = Self.tracker(a.outline, first, a.display) else { return }
        for f in frames.dropFirst() { _ = tracker.step(f) }
        things[a.id] = Thing(area: a, tracker: tracker)
        report([a.id: check(a.id, tracker.lost ? nil : tracker.motion, frames.last!)].compactMapValues { $0 })
    }

    private func track(_ p: Pyramid, _ display: CGRect) {
        var changes: [String: Followed] = [:]
        let now = CACurrentMediaTime()
        var searched = false
        for (id, t) in things where t.area.display == display {
            if t.lostAt != nil {  // the search is costly, so not in every frame
                guard now - t.triedAt > 0.1, !searched else { continue }
                things[id]!.triedAt = now
                searched = true
            }
            let m = things[id]!.tracker.step(p)
            if let c = check(id, m, p) { changes[id] = c }
        }
        report(changes)
    }

    /// What to say about a thing that `motion` was found for, nil when nothing changed.
    private func check(_ id: String, _ motion: CGAffineTransform?, _ p: Pyramid) -> Followed? {
        guard var t = things[id] else { return nil }
        defer { things[id] = t }
        let a = t.area, now: Followed
        if let motion {
            t.lostAt = nil
            now = .moved(t.before.concatenating(Self.points(motion, p, a.display)))
        } else {
            // An element that is still in its place only shows something else.
            if t.lostAt == nil, let e = a.element, let frame = locate?(e) {
                let at = t.before.concatenating(Self.points(t.tracker.motion, p, a.display)), was = a.outline.boundingBoxOfPath.applying(at)
                if abs(frame.midX - was.midX) < 8, abs(frame.midY - was.midY) < 8 {
                    if let new = Self.tracker(a.outline.copy(using: [at]) ?? a.outline, p, a.display) { (t.tracker, t.before) = (new, at) }
                    return nil
                }
            }
            if t.lostAt == nil {
                let lostAt = CACurrentMediaTime()
                t.lostAt = lostAt
                q.asyncAfter(deadline: .now() + patience) { [weak self] in
                    if self?.things[id]?.lostAt == lostAt { self?.report([id: .gone]) }
                }
            }
            now = .hidden
        }
        guard now != t.said else { return nil }
        t.said = now
        return now
    }

    private func report(_ changes: [String: Followed]) {
        if !changes.isEmpty { onChange?(changes) }
    }

    /// `outline` with room around it when it is too thin or small to hold enough detail, on a frame of `display`.
    private static func tracker(_ outline: CGPath, _ p: Pyramid, _ display: CGRect) -> PictureTracker? {
        var toPixels = pixels(p, display)
        let box = outline.boundingBoxOfPath, least: CGFloat = 32
        let area = min(box.width, box.height) >= least ? outline
            : CGPath(rect: box.insetBy(dx: min(0, (box.width - least) / 2), dy: min(0, (box.height - least) / 2)), transform: nil)
        return area.copy(using: &toPixels).flatMap { PictureTracker(p, outline: $0) }
    }

    /// From points to the pixels of `p`, a frame of `display`.
    private static func pixels(_ p: Pyramid, _ display: CGRect) -> CGAffineTransform {
        CGAffineTransform(translationX: -display.minX, y: -display.minY)
            .concatenating(CGAffineTransform(scaleX: CGFloat(p.levels[0].w) / display.width, y: CGFloat(p.levels[0].h) / display.height))
    }

    private static func points(_ m: CGAffineTransform, _ p: Pyramid, _ display: CGRect) -> CGAffineTransform {
        let k = pixels(p, display)
        return k.concatenating(m).concatenating(k.inverted())
    }

    /// `buffer` at a pixel per point.
    private static func pyramid(_ buffer: CVPixelBuffer, _ display: CGRect) -> Pyramid? {
        Pyramid(buffer, halvings: max(0, Int(log2(CGFloat(CVPixelBufferGetWidth(buffer)) / display.width).rounded())))
    }
}

extension Follower: SCStreamOutput, SCStreamDelegate {
    private func updateStreams(_ wanted: [CGRect]) {
        guard capture else { return }
        for s in streams where !wanted.contains(s.display) { s.stream.stopCapture { _ in } }
        streams.removeAll { !wanted.contains($0.display) }
        for d in Set(wanted.map(NSStringFromRect)).map(NSRectFromString) where !starting.contains(d) && !streams.contains(where: { $0.display == d }) {
            starting.append(d)
            Task {
                var started: SCStream?
                do { started = try await start(d) } catch { log("following: no capture: \(error.localizedDescription)") }
                nonisolated(unsafe) let s = started
                q.async {
                    self.starting.removeAll { $0 == d }
                    guard let s else { return }
                    self.streams.append((d, s, false))
                    self.updateStreams(self.things.values.map(\.area.display))
                }
            }
        }
    }

    private func start(_ d: CGRect) async throws -> SCStream? {
        let content = try await screenContent()
        guard let display = content.displays.first(where: { $0.frame == d }) else { return nil }
        let cfg = SCStreamConfiguration()
        (cfg.width, cfg.height) = (Int(d.width), Int(d.height))
        cfg.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_601_4
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        cfg.showsCursor = false
        cfg.queueDepth = 3  // drops frames instead of falling behind
        let s = SCStream(filter: captureFilter(content, display: display), configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: q)
        try await s.startCapture()
        return s
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard let info = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              info[.status] as? Int == SCFrameStatus.complete.rawValue, let buffer = sb.imageBuffer,
              let i = streams.firstIndex(where: { $0.stream === stream }) else { return }
        streams[i].live = true
        latest = Frame(buffer: buffer, display: streams[i].display)
        if let p = Self.pyramid(buffer, streams[i].display) { track(p, streams[i].display) }
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        nonisolated(unsafe) let stopped = stream
        // The session's own frames go on until the next drawing starts a capture again.
        q.async { self.streams.removeAll { $0.stream === stopped } }
    }
}
