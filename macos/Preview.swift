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

private func expect(_ condition: Bool, _ message: String) throws {
    guard condition else {
        throw NSError(domain: "SelfTest", code: 1, userInfo: [NSLocalizedDescriptionKey: "FAIL: \(message)"])
    }
}

@MainActor
func runSelfTests() throws {
    // 1. Duration & estimate formatting
    try expect(duration(0) == "<1m", "duration(0)")
    try expect(duration(240) == "4m", "duration(240)")
    try expect(duration(3 * 3600 + 48 * 60) == "3h 48m", "duration(3h48m)")
    try expect(duration(5 * 86400 + 6 * 3600) == "5d 6h", "duration(5d6h)")
    try expect(compactEstimate(9 * 3600) == "~9h", "compactEstimate(9h)")
    try expect(compactEstimate(3 * 86400) == "~3d", "compactEstimate(3d)")
    try expect(compactReset(30) == "<1m", "compactReset(30s)")
    try expect(compactReset(45 * 60) == "45m", "compactReset(45m)")
    try expect(compactReset(3 * 3600 + 48 * 60) == "3.8h", "compactReset(3.8h)")
    try expect(compactReset(13 * 3600 + 20 * 60) == "13h", "compactReset(13h)")
    try expect(compactReset(2 * 86400) == "2d", "compactReset(2d)")
    try expect(compactReset(3.2 * 86400) == "3.2d", "compactReset(3.2d)")

    // 2. Post-reset stale detection & forecast clearing
    let sampleJSON = """
    {
      "refreshed_at": "2026-12-10T16:15:00Z",
      "pools": [
        {
          "provider": "ChatGPT", "pool": "Codex", "window": "weekly",
          "used_percent": 96, "resets_at": "2026-12-10T16:09:00Z",
          "as_of": "2026-12-08T22:00:00Z", "state": "low",
          "burn_status": "stale", "at_risk": false
        },
        {
          "provider": "Claude", "pool": "All models", "window": "weekly",
          "used_percent": 37, "resets_at": "2026-12-14T17:00:00Z",
          "as_of": "2026-12-10T16:15:00Z", "state": "ok",
          "burn_status": "measured", "burn_rate_pph": 2.1,
          "projection_rate_pph": 0.38, "projection_window_hours": 24,
          "at_risk": false,
          "note": "Hook reported 36% at 2026-12-10T16:04:00Z"
        },
        {
          "provider": "Antigravity", "pool": "Antigravity", "window": "unknown",
          "state": "unknown", "burn_status": "unknown",
          "note": "Executable not found: agy"
        }
      ],
      "history": []
    }
    """
    let snap = try Snapshot.read(Data(sampleJSON.utf8))
    let now = snap.refreshedAt
    let codex = snap.pools[0]
    let claude = snap.pools[1]

    try expect(codex.isResetPassed(at: now), "codex should detect reset passed")
    try expect(codex.effectiveAlertLabel(at: now) == nil, "post-reset codex should clear alert label")
    try expect(codex.shortReset(now) == "Reset passed", "post-reset shortReset")
    try expect(codex.forecastSummary(now, since: now).value == "Reset passed", "post-reset forecast")
    try expect(!claude.isResetPassed(at: now), "claude future reset should not be passed")

    // 3. Auto-hide uninstalled providers
    let vis = visibleProviders(in: snap.pools)
    try expect(vis.shown == ["Claude", "ChatGPT"], "shown providers should hide uninstalled Antigravity")
    try expect(vis.hidden == ["Antigravity"], "hidden providers should contain Antigravity")

    // A command that ran and failed is an error to show, unlike a missing source.
    let failedJSON = """
    {
      "refreshed_at": "2026-12-10T16:15:00Z",
      "pools": [
        {
          "provider": "Claude", "pool": "Claude", "window": "unknown",
          "state": "unknown", "burn_status": "unknown",
          "note": "Command exited with status 1"
        },
        {
          "provider": "ChatGPT", "pool": "ChatGPT", "window": "unknown",
          "state": "unknown", "burn_status": "unknown",
          "note": "[Errno 2] No such file or directory: '/Users/example/.codex/sessions'"
        }
      ],
      "history": []
    }
    """
    let failedVis = visibleProviders(in: try Snapshot.read(Data(failedJSON.utf8)).pools)
    try expect(failedVis.shown == ["Claude"], "a failed provider command should stay visible")
    try expect(failedVis.hidden == ["ChatGPT"], "a missing sessions directory should hide ChatGPT")

    // 4. Local note timestamp formatting
    let toronto = TimeZone(identifier: "America/Toronto")!
    let formatted = claude.formattedNote(timeZone: toronto) ?? ""
    try expect(!formatted.contains("2026-12-10T"), "formattedNote should replace raw ISO UTC timestamp")
    try expect(formatted.contains("11:04"), "formattedNote should convert UTC to Toronto local time")

    print("Swift self-tests passed.")
}
