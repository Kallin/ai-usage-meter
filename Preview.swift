import SwiftUI
import ImageIO
import UniformTypeIdentifiers

@MainActor
private func savePNG<V: View>(_ view: V, scheme: ColorScheme, to url: URL) throws {
    let content = view.environment(\.colorScheme, scheme)
        .environment(\.locale, Locale(identifier: "en_US"))
        .environment(\.timeZone, TimeZone(identifier: "America/Toronto")!)
    let renderer = ImageRenderer(content: content)
    renderer.scale = 2
    guard let cgImage = renderer.cgImage,
          let writer = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
    else { throw CocoaError(.fileWriteUnknown) }
    CGImageDestinationAddImage(writer, cgImage, nil)
    guard CGImageDestinationFinalize(writer) else { throw CocoaError(.fileWriteUnknown) }
}

@MainActor
func renderPreviews(_ args: [String]) throws {
    guard args.count == 4, Set([args[0], args[2]]) == Set(["--render-preview", "--fixture"]) else {
        throw NSError(domain: "Preview", code: 1, userInfo: [NSLocalizedDescriptionKey:
            "Usage: AIUsageMeter --render-preview DIR --fixture FILE"])
    }
    let dir = URL(fileURLWithPath: args[0] == "--render-preview" ? args[1] : args[3], isDirectory: true)
    let fixture = URL(fileURLWithPath: args[0] == "--fixture" ? args[1] : args[3])
    let snapshot = try Snapshot.read(Data(contentsOf: fixture))
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    for scheme in [ColorScheme.light, .dark] {
        let name = scheme == .dark ? "dark" : "light"
        // Monograms keep exported previews independent of installed apps and brand artwork.
        let capsule = MeterCapsule(pools: snapshot.pools, icons: [:], compact: false, now: snapshot.refreshedAt)
        try savePNG(capsule, scheme: scheme, to: dir.appendingPathComponent("menubar-\(name).png"))
        let compact = MeterCapsule(pools: snapshot.pools, icons: [:], compact: true, now: snapshot.refreshedAt)
        try savePNG(compact, scheme: scheme, to: dir.appendingPathComponent("menubar-compact-\(name).png"))
        let panel = MeterPanel(snapshot: snapshot, now: snapshot.refreshedAt, icons: [:],
                               reading: false, error: nil, fullHeight: true,
                               panelWidth: 1080, columns: 2, compact: .constant(false),
                               range: .constant(.period), alertsEnabled: .constant(false),
                               refresh: {}, copy: {}, quit: {})
        try savePNG(panel.fixedSize(), scheme: scheme, to: dir.appendingPathComponent("popover-\(name).png"))
    }
}
