import AppKit
import Testing
@testable import MoonwalkClient

/// A light page of 400 x 300 with an arrow at each place, 40 wide: its colour, angle and whether its head is missing.
private func arrows(_ all: [(x: Double, y: Double, light: Double, angle: Double, head: Bool)]) -> ThingFinder.Pixels {
    var px = [UInt8](repeating: 0, count: 400 * 300 * 4)
    px.withUnsafeMutableBytes { b in
        let c = CGContext(data: b.baseAddress, width: 400, height: 300, bitsPerComponent: 8, bytesPerRow: 1600, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        c.translateBy(x: 0, y: 300)
        c.scaleBy(x: 1, y: -1)
        c.setFillColor(CGColor(srgbRed: 0.9, green: 0.92, blue: 0.95, alpha: 1))
        c.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
        for a in all {
            c.saveGState()
            c.translateBy(x: a.x, y: a.y)
            c.rotate(by: a.angle)
            c.setFillColor(CGColor(srgbRed: 0.8, green: a.light, blue: 0.2, alpha: 1))
            c.fill(CGRect(x: -20, y: -5, width: 24, height: 10))
            if a.head { c.move(to: CGPoint(x: 2, y: -14)); c.addLine(to: CGPoint(x: 20, y: 0)); c.addLine(to: CGPoint(x: 2, y: 14)); c.fillPath() }
            c.restoreGState()
        }
    }
    return ThingFinder.Pixels(w: 400, h: 300, rgba: px)
}

private func places(_ f: [ThingFinder.Found]) -> [[Int]] { f.map { [Int($0.box.midX.rounded()), Int($0.box.midY.rounded())] }.sorted { $0[0] < $1[0] } }

@Test func aMarkedThingIsFoundWhereverItIsAndNotWhatLooksLikeIt() throws {
    let f = ThingFinder(), first = arrows([(80, 80, 0.2, 0, true), (200, 200, 0.2, 0, false), (300, 80, 0.45, 0, true)])
    try #require(f.learn(first, CGRect(x: 58, y: 64, width: 45, height: 33)))
    f.waitForText()
    let found = places(f.find(arrows([(150, 150, 0.2, 0, true), (300, 220, 0.2, 0, true), (60, 60, 0.2, 0, false), (320, 60, 0.45, 0, true)]), at: 1))
    try #require(found.count == 2, "\(found)")
    #expect(abs(found[0][0] - 150) < 3 && abs(found[0][1] - 150) < 3 && abs(found[1][0] - 300) < 3 && abs(found[1][1] - 220) < 3, "\(found)")
    #expect(f.find(arrows([(60, 60, 0.2, 0, false), (320, 60, 0.45, 0, true)]), at: 2).isEmpty, "a miss is no other thing")
}

@Test func moreOfTheSameInTheFirstPictureAreFoundToo() throws {
    let all = [(80, 80, 0.2, 0, true), (200.4, 90.3, 0.2, 0, true), (300.7, 200.6, 0.2, 0, true)] as [(Double, Double, Double, Double, Bool)], f = ThingFinder()
    let first = arrows(all.map { (x: $0.0, y: $0.1, light: $0.2, angle: $0.3, head: $0.4) })
    try #require(f.learn(first, CGRect(x: 58, y: 64, width: 45, height: 33)))
    f.waitForText()
    #expect(f.find(first, at: 1).count == 3)
}

@Test func aThingThatSlowlyChangesIsFoundElsewhereAfterAGap() throws {
    let f = ThingFinder()
    try #require(f.learn(arrows([(80, 80, 0.2, 0, true)]), CGRect(x: 58, y: 64, width: 45, height: 33)))
    f.waitForText()
    for i in 1...12 {
        let x = Double(i * 97 % 300 + 50), y = Double(i * 61 % 200 + 50)
        #expect(f.find(arrows([]), at: Double(i)).isEmpty)
        #expect(f.find(arrows([(x, y, 0.2 + Double(i) * 0.06, 0, true)]), at: Double(i) + 0.5).count == 1, "\(i)")
    }
}

/// A purple disc with a white middle, as a JPEG picture has it or clean.
private func disc(_ x: Double, _ y: Double, jpeg: Bool) throws -> ThingFinder.Pixels {
    var px = [UInt8](repeating: 0, count: 400 * 300 * 4)
    try px.withUnsafeMutableBytes { b in
        let c = CGContext(data: b.baseAddress, width: 400, height: 300, bitsPerComponent: 8, bytesPerRow: 1600, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!, all = CGRect(x: 0, y: 0, width: 400, height: 300)
        for (r, color) in [(500, [0.875, 0.898, 0.918, 1]), (40, [0.64, 0.31, 0.57, 1]), (12, [0.99, 0.99, 0.99, 1])] as [(Double, [CGFloat])] {
            c.setFillColor(CGColor(colorSpace: c.colorSpace!, components: color)!)
            c.fillEllipse(in: CGRect(x: x - r, y: 300 - y - r, width: 2 * r, height: 2 * r))
        }
        guard jpeg else { return }
        let data = try #require(NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .jpeg, properties: [.compressionFactor: 0.8]))
        c.draw(try #require(NSBitmapImageRep(data: data)?.cgImage), in: all)
    }
    return ThingFinder.Pixels(w: 400, h: 300, rgba: px)
}

@Test func aThingWithAPalePartIsFoundFromAJPEGPicture() throws {
    for x in [80.0, 83, 86, 89] {
        let f = ThingFinder()
        try #require(f.learn(disc(x, 90, jpeg: true), CGRect(x: x - 41, y: 49, width: 82, height: 82)))
        f.waitForText()
        #expect(f.find(try disc(280, 200, jpeg: false), at: 1).count == 1, "\(x)")
    }
}

@Test func aThingIsFoundAtAnotherAngleOnlyWhenItMayTurn() throws {
    let first = arrows([(80, 80, 0.2, 0, true)]), later = arrows([(250, 180, 0.2, 2, true)])
    for turns in [true, false] {
        let f = ThingFinder()
        try #require(f.learn(first, CGRect(x: 58, y: 64, width: 45, height: 33), turns: turns))
        f.waitForText()
        #expect(f.find(later, at: 1).count == (turns ? 1 : 0))
    }
}

@Test func nothingIsLearntFromAnEvenPlace() {
    #expect(!ThingFinder().learn(arrows([(80, 80, 0.2, 0, true)]), CGRect(x: 200, y: 200, width: 40, height: 40)))
}
