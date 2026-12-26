import AppKit
import ScreenCaptureKit
import Synchronization

/// Takes a screenshot, puts it on the clipboard and, with `save`, writes it to the Desktop. `front` is the frontmost
/// app, used for `.window`. `onlyApps` (`--allow-apps`) leaves every other app out of the picture. `display` is the
/// one `.screen` captures.
func screenshot(_ scope: ScreenshotScope, save: Bool, front: FocusedApp?, onlyApps: Set<String>?,
                display: CGDirectDisplayID = CGMainDisplayID()) -> Ended {
    let result = Mutex<Result<(Data, Int, Int), any Error>?>(nil)
    let done = DispatchSemaphore(value: 0)
    // execQ is a plain thread, so waiting here blocks no actor.
    Task {
        let r: Result<(Data, Int, Int), any Error>
        do {
            let image = try await capture(scope, front: front, onlyApps: onlyApps, display: display)
            guard let png = pngData(image) else { throw CaptureError("PNG encoding failed") }
            r = .success((png, image.width, image.height))
        } catch { r = .failure(error) }
        result.withLock { $0 = r }
        done.signal()
    }
    guard done.wait(timeout: .now() + 10) == .success, let r = result.withLock({ $0 }) else { return .failed("screen capture timed out") }
    let png: Data, w: Int, h: Int
    do { (png, w, h) = try r.get() } catch { return .failed("screen capture failed: \(error.localizedDescription)") }
    guard copyImage(png) else { return .failed("could not put the screenshot on the clipboard") }
    let copied = "copied screenshot to clipboard (\(w)x\(h))"
    guard save else { return .ok(copied) }
    let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
    guard let url = savePNG(png, to: screenshotFiles(Date(), desktop: desktop)) else { return .ok("\(copied); saving it failed") }
    return .ok("\(copied); saved \(url.path)")
}

struct CaptureError: LocalizedError {
    var errorDescription: String?
    init(_ why: String) { errorDescription = why }
}

/// Display `id` (else the main one), or for `.window` the front app's top window, without this process's windows.
/// Whether this app's window on `layer` (a CGWindowLevel), `height` points tall, shows in pictures as any app's does:
/// ordinary windows (0), alerts (8), menus (24, 101) and the menu bar item (25, as high as the menu bar). Its floating
/// parts, the mic button, bubbles, drawings, launcher and drop tile, stay out.
func ownWindowShown(layer: Int, height: CGFloat) -> Bool {
    [0, 8, 24, 101].contains(layer) || layer == 25 && height <= 40
}

/// Ids of this app's windows in `list`, a CGWindowList, that pictures show.
func ownShownWindows(_ list: [[String: Any]]) -> Set<CGWindowID> {
    Set(list.compactMap { w in
        guard w[kCGWindowOwnerPID as String] as? Int == Int(getpid()), let n = w[kCGWindowNumber as String] as? Int,
              let b = w[kCGWindowBounds as String] as? [String: Any], let r = CGRect(dictionaryRepresentation: b as CFDictionary),
              ownWindowShown(layer: w[kCGWindowLayer as String] as? Int ?? 0, height: r.height) else { return nil }
        return CGWindowID(n)
    })
}

/// `display` without this app's floating parts, as it shows now.
func captureFilter(_ content: SCShareableContent, display: SCDisplay) -> SCContentFilter {
    let shown = ownShownWindows(onScreenWindowList())
    return SCContentFilter(display: display, excludingApplications: content.applications.filter { $0.processID == getpid() },
                           exceptingWindows: content.windows.filter { shown.contains($0.windowID) })
}

func capture(_ scope: ScreenshotScope, front: FocusedApp?, onlyApps: Set<String>?,
             display id: CGDirectDisplayID = CGMainDisplayID()) async throws -> CGImage {
    let content = try await screenContent()
    guard let display = content.displays.first(where: { $0.displayID == id }) ?? content.displays.first(where: { $0.displayID == CGMainDisplayID() })
    else { throw CaptureError("main display not found") }
    // The window list is front to back; SCShareableContent's is not ordered.
    let topID = front.flatMap { app in
        (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []).first {
            $0[kCGWindowOwnerPID as String] as? Int == Int(app.pid) && $0[kCGWindowLayer as String] as? Int == 0
        }?[kCGWindowNumber as String] as? Int
    }
    let filter: SCContentFilter
    if scope == .window, let w = content.windows.first(where: { Int($0.windowID) == topID }) {
        filter = SCContentFilter(desktopIndependentWindow: w)
    } else if let onlyApps {
        filter = SCContentFilter(display: display, including: content.applications.filter { onlyApps.contains($0.applicationName) },
                                 exceptingWindows: [])
    } else {
        filter = captureFilter(content, display: display)
    }
    let cfg = SCStreamConfiguration()
    cfg.showsCursor = false
    cfg.width = Int(filter.contentRect.width * CGFloat(filter.pointPixelScale))
    cfg.height = Int(filter.contentRect.height * CGFloat(filter.pointPixelScale))
    return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
}

func pngData(_ image: CGImage) -> Data? {
    NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
}

/// Puts `png` on `board` as PNG and TIFF: web and Electron apps take the PNG, native apps such as Notes the TIFF.
func copyImage(_ png: Data, to board: NSPasteboard = .general) -> Bool {
    guard let tiff = NSImage(data: png)?.tiffRepresentation else { return false }
    board.clearContents()
    return board.setData(png, forType: .png) && board.setData(tiff, forType: .tiff)
}

/// Where a screenshot taken at `date` is saved, in order: the Desktop, then /tmp.
func screenshotFiles(_ date: Date, desktop: URL?, tmp: URL = URL(filePath: "/tmp")) -> [URL] {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
    let first = desktop.map { [$0.appending(path: "Moonwalk Screenshot \(f.string(from: date)).png")] } ?? []
    return first + [tmp.appending(path: "moonwalk-screenshot-\(Int(date.timeIntervalSince1970)).png")]
}

/// Writes `png` to the first of `files` that takes it, nil when none does.
func savePNG(_ png: Data, to files: [URL]) -> URL? {
    files.first { (try? png.write(to: $0, options: .atomic)) != nil }
}
