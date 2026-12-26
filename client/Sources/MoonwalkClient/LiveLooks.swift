import CoreImage
import QuartzCore
import ScreenCaptureKit
import Vision

/// What a page asked to see of the screen, read from each new picture. Places in and out are in the page's pixels.
struct LiveLooks {
    private struct Part { var area: CGRect, width: Int, before: [UInt8] = [] }
    private var parts: [Int: Part] = [:], movers: [Int: (area: CGRect, movers: Movers)] = [:]
    private var follows: [Int: (area: CGRect, tracker: PictureTracker?, asked: Bool)] = [:]
    private(set) var finders: [Int: LiveFinder] = [:], readers: [Int: LiveReader] = [:]
    private let page: CGSize, ci = CIContext(options: [.cacheIntermediates: false])
    fileprivate static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    var empty: Bool { count == 0 }
    private var count: Int { parts.count + movers.count + follows.count + finders.count + readers.count }

    init(page: CGSize) { self.page = page }

    mutating func ask(_ kind: String, _ id: Int, region: [Double], width: Int, look: [String: Any]? = nil) {
        guard region.count == 4, region.allSatisfy(\.isFinite) else { return }
        let area = CGRect(x: region[0], y: region[1], width: region[2], height: region[3]).intersection(CGRect(origin: .zero, size: page))
        guard area.width >= 1, area.height >= 1, count < 12 else { return }
        switch kind {
        case "screen": parts[id] = Part(area: area, width: min(max(width, 1), 320))
        case "moving": movers[id] = (area, Movers())
        case "find": finders[id] = look.flatMap { LiveFinder($0, area, page: page.width) }
        case "text": readers[id] = LiveReader(area, page: page.width)
        default: follows[id] = (area, nil, false)
        }
    }

    /// `picture` is the page's part of the screen. Returns a value for each id, and which followed things are in view.
    mutating func look(_ picture: CVPixelBuffer, at t: Double) -> (values: [Int: Any], followed: [Int]) {
        var out: [Int: Any] = [:], followed: [Int] = []
        let k = Double(CVPixelBufferGetWidth(picture)) / page.width
        let image = CIImage(cvPixelBuffer: picture, options: [.colorSpace: Self.sRGB])
        for (id, part) in parts {
            let (h, rgb) = Self.small(ci, image, part.area, part.width, k), n = part.width * h
            var changed = 0, sum = [0, 0, 0]
            for i in 0..<n {
                for c in 0..<3 { sum[c] += Int(rgb[i * 3 + c]) }
                if part.before.count == rgb.count, (0..<3).contains(where: { abs(Int(rgb[i * 3 + $0]) - Int(part.before[i * 3 + $0])) > 24 }) { changed += 1 }
            }
            parts[id]!.before = rgb
            let mean = sum.map { $0 / n }
            let light: Double = 0.299 * Double(mean[0]) + 0.587 * Double(mean[1]) + 0.114 * Double(mean[2])
            out[id] = ["t": (t * 1000).rounded(), "w": part.width, "h": h, "color": mean, "light": light / 255,
                       "changed": Double(changed) / Double(n), "b": Data(rgb).base64EncodedString()] as [String: Any]
        }
        for (id, m) in movers {
            let w = max(16, Int(m.area.width / 4)), (h, rgb) = Self.small(ci, image, m.area, w, k), cell = m.area.width / Double(w)
            out[id] = movers[id]!.movers.add(rgb, w, h, at: t).map { thing -> [String: Any] in
                Self.box(CGRect(x: m.area.minX + thing.box.minX * cell, y: m.area.minY + thing.box.minY * cell,
                                width: thing.box.width * cell, height: thing.box.height * cell)).merging(["id": thing.id, "color": thing.color]) { $1 }
            }
        }
        if !follows.isEmpty, let p = Pyramid(picture) {
            let scale = CGAffineTransform(scaleX: k, y: k)
            for (id, f) in follows {
                let area = f.area.applying(scale)
                if !f.asked { follows[id] = (f.area, PictureTracker(p, outline: CGPath(rect: area, transform: nil)), true) }
                let at = f.asked ? follows[id]!.tracker?.step(p) : follows[id]!.tracker?.motion
                out[id] = at.map { Self.box(area.applying($0).applying(scale.inverted())) } ?? NSNull()
                if at != nil { followed.append(id) }
            }
        }
        return (out, followed)
    }

    static func box(_ r: CGRect) -> [String: Any] { ["x": Double(r.minX), "y": Double(r.minY), "w": Double(r.width), "h": Double(r.height)] }

    private static func small(_ ci: CIContext, _ image: CIImage, _ area: CGRect, _ w: Int, _ k: Double) -> (Int, [UInt8]) {
        let (h, px) = rgba(ci, image, area, w, k)
        var rgb = [UInt8](repeating: 0, count: w * h * 3)
        for i in 0..<(w * h) { for c in 0..<3 { rgb[i * 3 + c] = px[i * 4 + c] } }
        return (h, rgb)
    }

    /// `area` of the page, `w` pixels wide, from a picture with `k` pixels for each of the page's.
    fileprivate static func rgba(_ ci: CIContext, _ image: CIImage, _ area: CGRect, _ w: Int, _ k: Double) -> (Int, [UInt8]) {
        let r = area.applying(CGAffineTransform(scaleX: k, y: k)), tall = image.extent.height
        let h = max(1, Int((Double(w) * r.height / r.width).rounded()))
        let s = image.cropped(to: CGRect(x: r.minX, y: tall - r.maxY, width: r.width, height: r.height))
            .transformed(by: CGAffineTransform(translationX: -r.minX, y: r.maxY - tall))
            .applyingFilter("CILanczosScaleTransform", parameters: ["inputScale": Double(h) / r.height, "inputAspectRatio": Double(w) / r.width * r.height / Double(h)])
        var px = [UInt8](repeating: 0, count: w * h * 4)
        ci.render(s, toBitmap: &px, rowBytes: w * 4, bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .RGBA8, colorSpace: sRGB)
        return (h, px)
    }
}

/// Finds the thing Claude marked in one region of the screen, on a queue of its own.
final class LiveFinder: @unchecked Sendable {
    /// For the caller: a picture is being looked at, and the time of that picture.
    var busy = false, at = -Double.infinity
    private let q = DispatchQueue(label: "moonwalk.finder", qos: .userInteractive), ci = CIContext(options: [.cacheIntermediates: false])
    let area: CGRect
    private let finder = ThingFinder(), marked: CGImage, box: CGRect, turns: Bool, page: Double
    private var knows: Bool?

    /// `look`: a picture as a data URL in the page's pixels, the box in it, and whether the thing can stand at any angle.
    init?(_ look: [String: Any], _ area: CGRect, page: Double) {
        guard let box = look["box"] as? [Double], box.count == 4, box.allSatisfy(\.isFinite), let url = look["pic"] as? String, let comma = url.firstIndex(of: ","),
              let data = Data(base64Encoded: String(url[url.index(after: comma)...])), let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        (self.box, marked, self.area) = (CGRect(x: box[0], y: box[1], width: box[2], height: box[3]), image, area)
        (turns, self.page) = (look["turns"] as? Bool == true, page)
        q.async { _ = ThingFinder.metal }
    }

    /// `done` gets the things in the page's pixels, nil when the marked thing cannot be told from what is around it, and
    /// whether that is all. The first time it is called twice: at once with the marked thing if it is still there.
    func find(_ picture: CVPixelBuffer, at t: Double, done: @escaping @Sendable ([ThingFinder.Found]?, Bool) -> Void) {
        nonisolated(unsafe) var picture = Optional(picture)
        q.async { [self] in
            let k = Double(CVPixelBufferGetWidth(picture!)) / page, scale = min(1, k), w = Int((area.width * scale).rounded())
            let (h, px) = LiveLooks.rgba(ci, CIImage(cvPixelBuffer: picture!, options: [.colorSpace: LiveLooks.sRGB]), area, w, k)
            picture = nil  // the capture has only a few
            if knows == nil { knows = learn(scale) }
            guard knows == true else { return done(nil, true) }
            func found() -> [ThingFinder.Found] {
                finder.find(ThingFinder.Pixels(w: w, h: h, rgba: px), at: t).map {
                    var f = $0
                    f.box = CGRect(x: area.minX + f.box.minX / scale, y: area.minY + f.box.minY / scale, width: f.box.width / scale, height: f.box.height / scale)
                    return f
                }
            }
            if finder.isReading {
                let marked = found()
                if !marked.isEmpty { done(marked, false) }
                finder.waitForText()
            }
            done(found(), true)
        }
    }

    private func learn(_ scale: Double) -> Bool {
        let w = Int((Double(marked.width) * scale).rounded()), h = Int((Double(marked.height) * scale).rounded())
        guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: LiveLooks.sRGB,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
        c.interpolationQuality = .high
        c.draw(marked, in: CGRect(x: 0, y: 0, width: w, height: h))
        let px = [UInt8](UnsafeRawBufferPointer(start: c.data!, count: w * h * 4))
        return finder.learn(ThingFinder.Pixels(w: w, h: h, rgba: px), box.applying(CGAffineTransform(scaleX: scale, y: scale)), turns: turns)
    }
}

/// Reads the text in one region of the screen, on a queue of its own.
final class LiveReader: @unchecked Sendable {
    /// For the caller: a picture is being read, and the time of that picture.
    var busy = false, at = -Double.infinity
    private let q = DispatchQueue(label: "moonwalk.reader", qos: .userInteractive), ci = CIContext(options: [.cacheIntermediates: false])
    private let area: CGRect, page: Double

    init(_ area: CGRect, page: Double) { (self.area, self.page) = (area, page) }

    /// `done` gets the lines with their boxes in the page's pixels.
    func read(_ picture: CVPixelBuffer, done: @escaping @Sendable ([(text: String, box: CGRect)]) -> Void) {
        nonisolated(unsafe) var picture = Optional(picture)
        q.async { [self] in
            let k = Double(CVPixelBufferGetWidth(picture!)) / page, r = area.applying(CGAffineTransform(scaleX: k, y: k)).integral
            let big = max(1, min(2, 2600 / r.width))  // small text is read far better when it is enlarged, a whole large screen would take too long
            let image = CIImage(cvPixelBuffer: picture!), at = CGRect(x: r.minX, y: image.extent.height - r.maxY, width: r.width, height: r.height)
            let part = ci.createCGImage(image.applyingFilter("CILanczosScaleTransform", parameters: ["inputScale": big]), from: at.applying(CGAffineTransform(scaleX: big, y: big)).integral)
            picture = nil  // the capture has only a few
            guard let part else { return done([]) }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .fast
            request.usesLanguageCorrection = false
            try? VNImageRequestHandler(cgImage: part).perform([request])
            done((request.results ?? []).compactMap { line in
                let b = line.boundingBox
                return line.topCandidates(1).first.map {
                    ($0.string, CGRect(x: (r.minX + b.minX * r.width) / k, y: (r.minY + (1 - b.maxY) * r.height) / k, width: b.width * r.width / k, height: b.height * r.height / k))
                }
            })
        }
    }
}

/// Pictures of a display without moonwalk's own windows, one for each change, from `start` to `stop`.
final class LiveScreen: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let q = DispatchQueue(label: "moonwalk.live", qos: .userInteractive)
    private var stream: SCStream?, run = 0
    private var onPicture: ((CVPixelBuffer, Double) -> Void)?, failed: ((String) -> Void)?

    /// The time between two pictures of a display that shows `hz` a second. A limit of 60 makes those of a 60 Hz display
    /// come later. More than 60 would keep the graphics chip busy.
    static func interval(_ hz: Double) -> CMTime { hz > 0 && hz < 61 ? .zero : CMTime(value: 1, timescale: 60) }

    /// `onPicture` is called on `q`.
    func start(_ display: CGRect, onPicture: @escaping @Sendable (CVPixelBuffer, Double) -> Void, failed: @escaping @Sendable (String) -> Void) {
        q.async { [self] in
            run += 1
            (self.onPicture, self.failed) = (onPicture, failed)
            let run = run
            Task {
                do {
                    let content = try await screenContent()
                    guard let shown = content.displays.first(where: { $0.frame == display }) else { throw URLError(.resourceUnavailable) }
                    let cfg = SCStreamConfiguration()
                    (cfg.width, cfg.height) = (Int(display.width), Int(display.height))
                    cfg.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_601_4
                    cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                    cfg.colorSpaceName = CGColorSpace.sRGB
                    cfg.minimumFrameInterval = Self.interval(CGDisplayCopyDisplayMode(shown.displayID)?.refreshRate ?? 0)
                    cfg.showsCursor = false
                    cfg.queueDepth = 4  // `Live` keeps one
                    let s = SCStream(filter: captureFilter(content, display: shown), configuration: cfg, delegate: self)
                    try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: q)
                    try await s.startCapture()
                    nonisolated(unsafe) let started = s
                    q.async { if self.run == run { self.stream = started } else { started.stopCapture { _ in } } }
                } catch { failed("the screen cannot be seen: \(error.localizedDescription)") }
            }
        }
    }

    func stop() {
        q.async { [self] in
            run += 1
            stream?.stopCapture { _ in }
            (stream, onPicture, self.failed) = (nil, nil, nil)
        }
    }

    func stream(_: SCStream, didStopWithError error: any Error) {
        q.async { self.failed?("the screen cannot be seen: \(error.localizedDescription)") }
    }

    func stream(_: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of _: SCStreamOutputType) {
        guard let info = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              info[.status] as? Int == SCFrameStatus.complete.rawValue, let buffer = sb.imageBuffer else { return }
        onPicture?(buffer, sb.presentationTimeStamp.seconds)
    }
}
