import CoreGraphics
let names = Set(CommandLine.arguments.dropFirst())
for w in CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? [] {
    let owner = w[kCGWindowOwnerName as String] as? String ?? ""
    guard names.isEmpty || names.contains(owner) else { continue }
    let b = w[kCGWindowBounds as String] as? [String: Any] ?? [:]
    print(w[kCGWindowNumber as String]!, owner, "layer", w[kCGWindowLayer as String]!, "alpha", w[kCGWindowAlpha as String]!,
          "\"\(w[kCGWindowName as String] as? String ?? "")\"", b["X"]!, b["Y"]!, b["Width"]!, b["Height"]!)
}
