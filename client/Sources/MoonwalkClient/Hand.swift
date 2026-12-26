import AVFoundation
import CoreImage
import QuartzCore
import Vision

/// A hand in a camera picture. Lengths are in heights of the picture, from its top left corner.
struct Hand: Equatable, Sendable {
    static let names = ["thumb", "index", "middle", "ring", "little"]
    var wrist: CGPoint
    /// Thumb, index, middle, ring and little finger, each from the hand to the tip.
    var fingers: [[CGPoint]]
    var left = false

    /// From the wrist to the knuckle of the middle finger.
    var size: Double { distance(wrist, fingers[2][0]) }

    /// 1 for a straight finger, about 0.5 for a folded one.
    func straight(_ finger: Int) -> Double {
        let f = fingers[finger], way = zip(f, f.dropFirst()).reduce(0) { $0 + distance($1.0, $1.1) }
        return way > 0 ? distance(f[0], f[3]) / way : 0
    }

    /// How far the thumb and index tips are apart, in sizes of the hand.
    var pinch: Double { distance(fingers[0][3], fingers[1][3]) / max(size, 0.001) }
    /// How far the thumb's tip is from the knuckle of the index finger, in sizes of the hand.
    var thumb: Double { distance(fingers[0][3], fingers[1][0]) / max(size, 0.001) }
}

func distance(_ a: CGPoint, _ b: CGPoint) -> Double { hypot(a.x - b.x, a.y - b.y) }

/// Finds hands with Apple's Vision.
final class HandEye {
    private let request = VNDetectHumanHandPoseRequest()
    private static let names: [[VNHumanHandPoseObservation.JointName]] = [
        [.thumbCMC, .thumbMP, .thumbIP, .thumbTip],
        [.indexMCP, .indexPIP, .indexDIP, .indexTip], [.middleMCP, .middlePIP, .middleDIP, .middleTip],
        [.ringMCP, .ringPIP, .ringDIP, .ringTip], [.littleMCP, .littlePIP, .littleDIP, .littleTip],
    ]
    /// Vision loses a hand that the edge of the picture cuts, unless there is a border around the picture.
    private static let border = 0.2

    /// Loads the model, which can take seconds the first time.
    func load() {
        try? VNImageRequestHandler(ciImage: CIImage(color: .gray).cropped(to: CGRect(x: 0, y: 0, width: 640, height: 360))).perform([request])
    }

    /// Mirrored, as the user sees the own hand.
    func hands(in picture: CVPixelBuffer) -> [Hand] {
        let image = CIImage(cvPixelBuffer: picture), size = image.extent.size, b = Self.border
        let padded = image.composited(over: CIImage(color: .gray).cropped(to: image.extent.insetBy(dx: -size.width * b, dy: -size.height * b)))
        try? VNImageRequestHandler(ciImage: padded).perform([request])
        return (request.results ?? []).compactMap { seen in
            guard let points = try? seen.recognizedPoints(.all), let tip = points[.indexTip], tip.confidence > 0.3 else { return nil }
            func at(_ name: VNHumanHandPoseObservation.JointName) -> CGPoint? {
                points[name].map { p in
                    CGPoint(x: (1 - (p.location.x * (1 + 2 * b) - b)) * size.width / size.height, y: 1 - (p.location.y * (1 + 2 * b) - b))
                }
            }
            let fingers = Self.names.map { $0.compactMap(at) }
            guard let wrist = at(.wrist), fingers.allSatisfy({ $0.count == 4 }) else { return nil }
            return Hand(wrist: wrist, fingers: fingers, left: seen.chirality == .left)
        }
    }
}

/// Takes the shake out of a point and lets a fast one through (One Euro filter, Casiez 2012).
struct Steady {
    var slowest = 1.5, perSpeed = 12.0
    private var last: (at: CGPoint, speed: CGVector, t: Double)?

    mutating func callAsFunction(_ p: CGPoint, at t: Double) -> CGPoint {
        guard let l = last, t > l.t, t - l.t < 0.5 else {
            last = (p, .zero, t)
            return p
        }
        let dt = t - l.t
        func share(_ hz: Double) -> Double { 1 / (1 + 1 / (2 * .pi * hz * dt)) }
        let a = share(1)
        let v = CGVector(dx: l.speed.dx + a * ((p.x - l.at.x) / dt - l.speed.dx), dy: l.speed.dy + a * ((p.y - l.at.y) / dt - l.speed.dy))
        let b = share(slowest + perSpeed * hypot(v.dx, v.dy))
        let q = CGPoint(x: l.at.x + b * (p.x - l.at.x), y: l.at.y + b * (p.y - l.at.y))
        last = (q, v, t)
        return q
    }
}

/// Turns the hands of each picture into what a page gets of them.
struct HandReader {
    /// The part of the picture that covers the page, in heights of the picture. It has the shape of the page, so that
    /// a circle stays a circle.
    let area: CGRect
    let page: CGSize

    private struct Known {
        var id: Int, wrist: CGPoint, t: Double
        var steady = [Steady](repeating: Steady(), count: 21)
        var up = [Bool](repeating: false, count: 5), other = [Int](repeating: 0, count: 5)
        var pinch = false
    }
    private var known: [Known] = [], ids = 0
    /// How long a hand may be out of sight and keep its id.
    static let gap = 0.25
    /// A finger goes up above the first and down below the second.
    static let straight = (0.93, 0.85), thumb = (0.75, 0.6), pinch = (0.3, 0.45)
    /// So many pictures in a row show a finger changed before it counts.
    static let sure = 2

    init(page: CGSize, picture: CGSize) {
        let wide = picture.width / picture.height, shape = page.width / page.height
        let h = min(0.62, 0.8 * wide / shape)
        self.page = page
        area = CGRect(x: (wide - h * shape) / 2, y: 0.45 - h / 2, width: h * shape, height: h)
    }

    /// The hands in view, with their ids.
    mutating func see(_ hands: [Hand], at t: Double) -> [(id: Int, value: [String: Any])] {
        known.removeAll { t - $0.t > Self.gap }
        var free = Set(known.indices), out: [(Int, [String: Any])] = []
        for hand in hands {
            let i: Int
            if let near = free.min(by: { distance(known[$0].wrist, hand.wrist) < distance(known[$1].wrist, hand.wrist) }),
               distance(known[near].wrist, hand.wrist) < 0.3 {
                free.remove(near)
                i = near
            } else {
                ids += 1
                known.append(Known(id: ids, wrist: hand.wrist, t: t))
                i = known.count - 1
                known[i].up = (0..<5).map { raised(hand, $0, was: false) }
            }
            (known[i].wrist, known[i].t) = (hand.wrist, t)
            for f in 0..<5 {
                let now = raised(hand, f, was: known[i].up[f])
                known[i].other[f] = now == known[i].up[f] ? 0 : known[i].other[f] + 1
                if known[i].other[f] >= Self.sure { (known[i].up[f], known[i].other[f]) = (now, 0) }
            }
            // In a fist the thumb lies on the folded index finger, whose tip is nearer the wrist than its knuckle.
            known[i].pinch = hand.pinch < (known[i].pinch ? Self.pinch.1 : Self.pinch.0)
                && distance(hand.wrist, hand.fingers[1][3]) > distance(hand.wrist, hand.fingers[1][0])
            let k = page.height / area.height
            func place(_ p: CGPoint, _ n: Int) -> [Double] {
                let s = known[i].steady[n](p, at: t)
                return [((s.x - area.minX) * k * 10).rounded() / 10, ((s.y - area.minY) * k * 10).rounded() / 10]
            }
            var joints: [String: Any] = ["wrist": place(hand.wrist, 0)]
            for f in 0..<5 { joints[Hand.names[f]] = (0..<4).map { place(hand.fingers[f][$0], 1 + f * 4 + $0) } }
            var up = known[i].up
            if known[i].pinch { (up[0], up[1]) = (false, false) }
            let tip = (joints["index"] as! [[Double]])[3], count = up.count { $0 }
            out.append((known[i].id, [
                "id": known[i].id, "side": hand.left ? "left" : "right", "x": tip[0], "y": tip[1],
                "up": Dictionary(uniqueKeysWithValues: zip(Hand.names, up)), "count": count, "pinch": known[i].pinch,
                "open": count >= 4, "fist": count == 0 && !known[i].pinch, "size": (hand.size * k).rounded(), "joints": joints,
            ]))
        }
        return out
    }

    private func raised(_ hand: Hand, _ f: Int, was: Bool) -> Bool {
        f == 0 ? hand.straight(0) > 0.85 && hand.thumb > (was ? Self.thumb.1 : Self.thumb.0)
            : hand.straight(f) > (was ? Self.straight.1 : Self.straight.0)
    }
}

/// The camera, from `start` to `stop`. macOS asks the user the first time.
final class Camera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    static let refused = "macOS does not let moonwalk use the camera"
    private let q = DispatchQueue(label: "moonwalk.camera", qos: .userInteractive)
    private var capture: AVCaptureSession?, eye: HandEye?, run = 0
    private var onHands: (@Sendable ([Hand], CGSize, Double) -> Void)?
    private var onPicture: (@Sendable (Data) -> Void)?, pictureAt = 0.0
    private lazy var ci = CIContext()

    /// `body` gets about 10 small JPEG pictures a second; nil ends that.
    func setPictures(_ body: (@Sendable (Data) -> Void)?) { q.async { self.onPicture = body } }

    /// `onHands`: the hands of each picture, its size and when it was taken. `failed`: why there is no picture.
    func start(onHands: @escaping @Sendable ([Hand], CGSize, Double) -> Void, failed: @escaping @Sendable (String) -> Void) {
        guard mayReachOutside else { return refuseOutside("open the camera") }
        q.async { [self] in
            run += 1
            self.onHands = onHands
            let run = run
            AVCaptureDevice.requestAccess(for: .video) { ok in
                self.q.async {
                    guard self.run == run else { return }
                    if let why = ok ? self.open() : Self.refused { failed(why) }
                }
            }
        }
    }

    func stop() {
        q.async { [self] in
            run += 1
            capture?.stopRunning()
            (capture, eye, onHands, onPicture) = (nil, nil, nil, nil)
        }
    }

    /// Returns why the camera did not start.
    private func open() -> String? {
        guard let device = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: device) else { return "there is no camera to use" }
        let s = AVCaptureSession(), out = AVCaptureVideoDataOutput()
        guard s.canAddInput(input), s.canAddOutput(out) else { return "the camera did not start" }
        out.setSampleBufferDelegate(self, queue: q)
        s.addInput(input)
        s.addOutput(out)
        if s.canSetSessionPreset(.hd1280x720) { s.sessionPreset = .hd1280x720 }
        (capture, eye) = (s, HandEye())
        eye?.load()
        s.startRunning()
        return s.isRunning ? nil : "the camera did not start"
    }

    func captureOutput(_: AVCaptureOutput, didOutput sample: CMSampleBuffer, from _: AVCaptureConnection) {
        guard let picture = CMSampleBufferGetImageBuffer(sample), let eye else { return }
        onHands?(eye.hands(in: picture), CGSize(width: CVPixelBufferGetWidth(picture), height: CVPixelBufferGetHeight(picture)),
                 CMSampleBufferGetPresentationTimeStamp(sample).seconds)
        let now = CACurrentMediaTime()
        guard let onPicture, now - pictureAt > 0.095 else { return }
        pictureAt = now
        let image = CIImage(cvPixelBuffer: picture), k = min(1, 640 / image.extent.width)
        if let jpeg = ci.jpegRepresentation(of: image.transformed(by: CGAffineTransform(scaleX: k, y: k)), colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!) {
            onPicture(jpeg)
        }
    }
}
