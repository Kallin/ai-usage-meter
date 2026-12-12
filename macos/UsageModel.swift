import AppKit
import SwiftUI

let providers = ["Claude", "ChatGPT", "Antigravity"]

enum ChartRange: String, CaseIterable, Identifiable {
    case period = "Current period"
    case day = "24 hours"
    case week = "7 days"
    var id: String { rawValue }
}

struct ForecastSummary {
    let value: String
    let detail: String?
    let urgent: Bool
}

struct Pool: Decodable {
    let provider, pool, window, state, burnStatus: String
    let usedPercent, burnRatePph, runsOutInSeconds: Double?
    let runsOutBeforeReset: Bool?
    let atRisk: Bool?
    let atRiskReason: String?
    let menuSlot, projectionWindowHours: Int?
    let projectionRatePph: Double?
    let resetsAt, asOf: Date?
    let note: String?

    var name: String {
        let label = window == "five hour" ? "5-hour" : window.capitalized
        if provider == pool && (provider != "Claude" || window == "unknown") { return label }
        return "\(pool) · \(label)"
    }

    var windowDuration: TimeInterval? {
        switch window {
        case "five hour": return 5 * 3600
        case "weekly": return 7 * 86400
        default: return nil
        }
    }

    var percentText: String {
        usedPercent.map { $0.formatted(.number.precision(.fractionLength(0...1))) + "%" } ?? "?"
    }

    func resetText(_ now: Date) -> String {
        guard let date = resetsAt else { return "Reset unknown" }
        return date > now ? "Resets in " + duration(date.timeIntervalSince(now)) : "Reset time passed"
    }

    func shortReset(_ now: Date) -> String {
        guard let date = resetsAt else { return "Unknown" }
        if isResetPassed(at: now) { return "Reset passed" }
        return date > now ? "in " + duration(date.timeIntervalSince(now)) : "Passed"
    }

    func compactResetText(_ now: Date) -> String? {
        guard let date = resetsAt, date > now else { return nil }
        return compactReset(date.timeIntervalSince(now))
    }

    func resetClock(timeZone: TimeZone) -> String? {
        guard let date = resetsAt else { return nil }
        if window == "five hour" {
            let format = Date.FormatStyle(date: .omitted, time: .shortened, timeZone: timeZone)
            return date.formatted(format)
        }
        let day = date.formatted(Date.FormatStyle(timeZone: timeZone).weekday(.abbreviated))
        let time = date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, timeZone: timeZone))
        return "\(day) \(time)"
    }

    func elapsedFraction(at now: Date) -> Double? {
        guard let date = resetsAt, date > now, let span = windowDuration, span > 0 else { return nil }
        let start = date.addingTimeInterval(-span)
        let frac = now.timeIntervalSince(start) / span
        return min(1, max(0, frac))
    }

    func ageText(_ now: Date) -> String {
        guard let date = asOf else { return "Reading age unknown" }
        let seconds = now.timeIntervalSince(date)
        return seconds < 60 ? "Read just now" : "Read " + duration(seconds) + " ago"
    }

    func shortAge(_ now: Date) -> String {
        guard let date = asOf else { return "Age unknown" }
        let seconds = now.timeIntervalSince(date)
        return seconds < 60 ? "just now" : duration(seconds) + " ago"
    }

    func isStale(at now: Date) -> Bool {
        if burnStatus == "stale" { return true }
        guard let date = asOf else { return false }
        return now.timeIntervalSince(date) > 900
    }

    func isResetPassed(at now: Date) -> Bool {
        guard let reset = resetsAt, let observed = asOf else { return false }
        return observed < reset && reset <= now
    }

    func effectiveAlertLabel(at now: Date) -> String? {
        if isResetPassed(at: now) { return nil }
        return alertLabel
    }

    func displayColor(theme: Theme, at now: Date) -> Color {
        if isResetPassed(at: now) { return theme.usage(nil) }
        return theme.usage(usedPercent)
    }

    func bannerMessage(_ now: Date, since refresh: Date, timeZone: TimeZone) -> String {
        let clock = resetClock(timeZone: timeZone)
        if isResetPassed(at: now) {
            let resetPart = clock.map { "reset was \($0)" } ?? "reset passed"
            return "\(name) — reset since last reading (\(resetPart))"
        }
        if state == "out" {
            let resetPart = clock.map { "resets \($0)" } ?? "reset unknown"
            return "\(name) — allowance exhausted (\(resetPart))"
        }
        if runsOutBeforeReset == true, let eta = runsOutInSeconds {
            let remaining = max(0, eta - now.timeIntervalSince(refresh))
            let when = remaining <= 0 ? "out now" : "out in " + compactEstimate(remaining)
            let resetPart = clock.map { "before \($0) reset" } ?? "before reset"
            return "\(name) — \(when) (\(resetPart))"
        }
        let summary = forecastSummary(now, since: refresh)
        var parts = ["\(percentText) used", summary.value.lowercased()]
        if let clock {
            parts.append("resets \(clock)")
        }
        return "\(name) — " + parts.joined(separator: ", ")
    }

    func formattedNote(timeZone: TimeZone) -> String? {
        guard let note else { return nil }
        let pattern = #"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return note }
        let iso = ISO8601DateFormatter()
        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let ns = note as NSString
        let matches = regex.matches(in: note, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return note }
        var result = note
        let cal = Calendar.current
        for match in matches.reversed() {
            let token = ns.substring(with: match.range)
            guard let date = iso.date(from: token) ?? isoFrac.date(from: token),
                  let swiftRange = Range(match.range, in: result) else { continue }
            let sameDay = asOf.map { cal.isDate(date, inSameDayAs: $0) } ?? false
            let replacement: String
            if sameDay {
                replacement = date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, timeZone: timeZone))
            } else {
                let day = date.formatted(Date.FormatStyle(timeZone: timeZone).month(.abbreviated).day())
                let time = date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, timeZone: timeZone))
                replacement = "\(day) \(time)"
            }
            result.replaceSubrange(swiftRange, with: replacement)
        }
        return result
    }

    static func formatRate(_ rate: Double) -> String {
        if rate == 0 { return "0%/h" }
        let value = rate.formatted(.number.precision(.significantDigits(1...2)))
        return "\(value)%/h"
    }

    var shortHourlyBurn: (value: String, muted: Bool) {
        if let rate = burnRatePph {
            return (rate == 0 ? "0%/h" : Self.formatRate(rate), rate == 0)
        }
        switch burnStatus {
        case "stale": return ("Stale", true)
        case "unknown": return ("—", true)
        default: return ("Need data", true)
        }
    }

    var shortWeeklyPace: (value: String, muted: Bool)? {
        guard window == "weekly" else { return nil }
        if state == "out" { return ("—", true) }
        if let rate = projectionRatePph {
            return (rate == 0 ? "0%/h" : Self.formatRate(rate), rate == 0)
        }
        return ("Need 6h", true)
    }

    var rateText: String {
        if let rate = burnRatePph {
            let value = rate == 0 ? "0" : rate.formatted(.number.precision(.significantDigits(1...2)))
            return "Last hour · \(value)%/h"
        }
        switch burnStatus {
        case "stale": return "Rate unavailable · stale reading"
        case "unknown": return "Rate unavailable"
        default: return "Last hour · too little history"
        }
    }

    func projection(_ now: Date, since refresh: Date) -> String? {
        if let atRiskReason { return atRiskReason }
        if state == "out" { return "Allowance exhausted" }
        guard let eta = runsOutInSeconds else {
            return burnRatePph == 0 ? "No depletion at this rate" : nil
        }
        let remaining = eta - now.timeIntervalSince(refresh)
        if remaining <= 0 { return "Projected out now" }
        let estimate = "At this rate, out in " + duration(remaining)
        return runsOutBeforeReset == true ? estimate + " (before reset)" : estimate
    }

    func forecastSummary(_ now: Date, since refresh: Date) -> ForecastSummary {
        if isResetPassed(at: now) {
            let tool = provider == "ChatGPT" ? "Codex" : provider
            return ForecastSummary(value: "Reset passed", detail: "Run \(tool) to refresh", urgent: false)
        }
        if state == "out" {
            return ForecastSummary(value: "Exhausted", detail: nil, urgent: true)
        }
        let high = (usedPercent ?? 0) >= 90
        if runsOutBeforeReset == true, let eta = runsOutInSeconds {
            let remaining = max(0, eta - now.timeIntervalSince(refresh))
            let val = remaining <= 0 ? "Out now" : "Out in " + compactEstimate(remaining)
            return ForecastSummary(value: val, detail: "Before reset", urgent: true)
        }
        if let eta = runsOutInSeconds {
            let remaining = max(0, eta - now.timeIntervalSince(refresh))
            let val = "Out in " + compactEstimate(remaining)
            return ForecastSummary(value: val, detail: high ? "≥90% used" : "After reset", urgent: atRisk == true)
        }
        if projectionRatePph == 0 {
            return ForecastSummary(value: "Holding steady", detail: high ? "≥90% used" : nil, urgent: atRisk == true)
        }
        switch burnStatus {
        case "stale":
            return ForecastSummary(value: "Stale reading", detail: high ? "≥90% used" : nil, urgent: atRisk == true)
        case "unknown":
            return ForecastSummary(value: "Unavailable", detail: nil, urgent: false)
        default:
            return ForecastSummary(value: "Need history", detail: high ? "≥90% used" : nil, urgent: atRisk == true)
        }
    }

    var alertLabel: String? {
        if state == "out" { return "Out" }
        return atRisk == true ? "At risk" : nil
    }

    var riskETA: Double {
        runsOutBeforeReset == true ? runsOutInSeconds ?? .infinity : .infinity
    }
}

func duration(_ seconds: Double) -> String {
    if seconds >= 86400 * 365 { return ">1y" }
    let minutes = Int(max(0, seconds) / 60)
    if minutes >= 1440 {
        let d = minutes / 1440
        let h = (minutes % 1440) / 60
        return h > 0 ? "\(d)d \(h)h" : "\(d)d"
    }
    if minutes >= 60 {
        let h = minutes / 60
        let m = minutes % 60
        return m > 0 ? "\(h)h \(m)m" : "\(h)h"
    }
    return minutes == 0 ? "<1m" : "\(minutes)m"
}

func compactEstimate(_ seconds: Double) -> String {
    if seconds <= 0 { return "now" }
    if seconds < 60 { return "<1m" }
    if seconds < 3600 { return "~\(Int((seconds / 60).rounded()))m" }
    if seconds < 48 * 3600 { return "~\(Int((seconds / 3600).rounded()))h" }
    return "~\(Int((seconds / 86400).rounded()))d"
}

func compactReset(_ seconds: Double) -> String {
    if seconds < 60 { return "<1m" }
    if seconds < 3600 {
        let mins = max(1, Int((seconds / 60).rounded()))
        return mins >= 60 ? "1h" : "\(mins)m"
    }
    if seconds < 86400 {
        let hours = seconds / 3600
        if hours >= 9.95 {
            let whole = Int(hours.rounded())
            return whole >= 24 ? "1d" : "\(whole)h"
        }
        let rounded = (hours * 10).rounded() / 10
        if rounded.truncatingRemainder(dividingBy: 1) == 0 {
            return "\(Int(rounded))h"
        }
        return String(format: "%.1fh", rounded)
    }
    let days = seconds / 86400
    let rounded = (days * 10).rounded() / 10
    if rounded.truncatingRemainder(dividingBy: 1) == 0 {
        return "\(Int(rounded))d"
    }
    return String(format: "%.1fd", rounded)
}

struct Sample: Decodable {
    let asOf: Date
    let usedPercent: Double?
    let segment: Int
}

struct Series: Decodable {
    let provider, pool, window: String
    let samples: [Sample]
}

struct Snapshot: Decodable {
    let refreshedAt: Date
    let pools: [Pool]
    let history: [Series]

    static func read(_ data: Data) throws -> Self {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Self.self, from: data)
    }

    func samples(for row: Pool) -> [Sample] {
        history.first { $0.provider == row.provider && $0.pool == row.pool && $0.window == row.window }?.samples ?? []
    }

    var risks: [Pool] {
        pools.filter { $0.atRisk == true }.sorted {
            if $0.riskETA != $1.riskETA { return $0.riskETA < $1.riskETA }
            return ($0.usedPercent ?? 0) > ($1.usedPercent ?? 0)
        }
    }
}

struct Theme {
    let dark: Bool
    init(_ scheme: ColorScheme) { dark = scheme == .dark }
    private func color(_ light: Int, _ darkValue: Int) -> Color {
        let rgb = dark ? darkValue : light
        return Color(.sRGB, red: Double(rgb >> 16) / 255,
                     green: Double(rgb >> 8 & 255) / 255, blue: Double(rgb & 255) / 255)
    }
    var base: Color { color(0xF2F3F1, 0x171A1A) }
    var card: Color { color(0xFDFEFC, 0x242828) }
    var subtle: Color { color(0xF4F6F4, 0x1D2121) }
    var ink: Color { color(0x202824, 0xF1F4F1) }
    var secondary: Color { color(0x515C56, 0xBDC6C1) }
    var muted: Color { color(0x6E7973, 0x8F9A94) }
    var line: Color { color(0xD2D8D3, 0x424B47) }
    var track: Color { color(0xDEE4DF, 0x414A45) }
    var alertBg: Color { color(0xFCECEB, 0x3D2323) }
    var alertBorder: Color { color(0xEBB9B6, 0x6E3838) }
    var alertFg: Color { color(0xA62D2D, 0xFF918E) }
    var warnBg: Color { color(0xFDF3E7, 0x3B2D1E) }
    var warnFg: Color { color(0x9A4B10, 0xF9B070) }

    static let thresholds: [Double] = [50, 75, 90]

    func usage(_ percent: Double?) -> Color {
        guard let p = percent else { return color(0x606A65, 0xACB4AF) }
        let colors = [color(0x167048, 0x63D39D), color(0x826500, 0xE6C55B),
                      color(0xAD5314, 0xF9A35F), color(0xB03636, 0xFF8784)]
        return colors[Self.thresholds.filter { p >= $0 }.count]
    }

    var chartGradient: LinearGradient {
        var stops = [Gradient.Stop(color: usage(0), location: 0)]
        for threshold in Self.thresholds {
            stops.append(.init(color: usage(threshold - 1), location: threshold / 100))
            stops.append(.init(color: usage(threshold), location: threshold / 100))
        }
        stops.append(.init(color: usage(100), location: 1))
        return LinearGradient(stops: stops, startPoint: .bottom, endPoint: .top)
    }

    var areaGradient: LinearGradient {
        LinearGradient(
            colors: [usage(0).opacity(dark ? 0.16 : 0.12), usage(0).opacity(0.01)],
            startPoint: .top,
            endPoint: .bottom
        )
    }
}

private func antigravityIcon(in applications: [URL]) -> NSImage? {
    let workspace = NSWorkspace.shared
    let files = FileManager.default
    for id in ["com.google.antigravity", "com.google.antigravity-ide", "com.google.antigravity.desktop",
               "com.google.antigravity.insiders", "com.google.antigravity-insiders"] {
        if let app = workspace.urlForApplication(withBundleIdentifier: id) {
            return workspace.icon(forFile: app.path)
        }
    }

    func search(_ directories: [URL], cask: Bool) -> NSImage? {
        var iconFile: URL?
        for directory in directories {
            guard let contents = files.enumerator(at: directory, includingPropertiesForKeys: nil,
                                                  options: [.skipsHiddenFiles, .skipsPackageDescendants])
            else { continue }
            for case let item as URL in contents {
                let name = item.lastPathComponent.lowercased()
                if item.pathExtension.lowercased() == "app" {
                    contents.skipDescendants()
                    if (name.contains("antigravity") || (cask && name == "agy.app"))
                        && files.fileExists(atPath: item.path) {
                        return workspace.icon(forFile: item.path)
                    }
                } else if cask && name.hasSuffix(".icns") {
                    if name.contains("antigravity") || ["appicon.icns", "agy.icns", "icon.icns"].contains(name) {
                        iconFile = iconFile ?? item
                    }
                }
            }
        }
        return iconFile.flatMap { NSImage(contentsOf: $0) }
    }
    if let icon = search(applications, cask: false) { return icon }

    let env = ProcessInfo.processInfo.environment
    var caskrooms = ["/opt/homebrew/Caskroom", "/usr/local/Caskroom"]
    if let prefix = env["HOMEBREW_PREFIX"] { caskrooms.append(prefix + "/Caskroom") }
    if let room = env["HOMEBREW_CASKROOM"] { caskrooms.append(room) }
    var casks = Set<URL>()
    let bins = (env["PATH"] ?? "").split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/bin"]
    for bin in bins {
        let agy = URL(fileURLWithPath: bin).appendingPathComponent("agy")
        guard files.isExecutableFile(atPath: agy.path) else { continue }
        let parts = agy.resolvingSymlinksInPath().pathComponents
        if let i = parts.lastIndex(of: "Caskroom"), i + 1 < parts.count {
            casks.insert(URL(fileURLWithPath: NSString.path(withComponents: Array(parts.prefix(i + 2)))))
        }
        let prefix = URL(fileURLWithPath: bin).deletingLastPathComponent()
        caskrooms.append(prefix.appendingPathComponent("Caskroom").path)
    }
    for path in Set(caskrooms) {
        let room = URL(fileURLWithPath: path, isDirectory: true)
        for cask in (try? files.contentsOfDirectory(at: room, includingPropertiesForKeys: nil)) ?? [] {
            let name = cask.lastPathComponent.lowercased()
            if name.contains("antigravity") || name == "agy" { casks.insert(cask) }
        }
    }
    return search(casks.sorted { $0.path < $1.path }, cask: true)
}

func installedIcons() -> [String: NSImage] {
    let apps = ["Claude": ["Claude", "Claude Desktop"], "ChatGPT": ["ChatGPT", "Codex"],
                "Antigravity": ["Antigravity", "Antigravity IDE", "Google Antigravity",
                                "Antigravity 2", "Google Antigravity IDE", "Antigravity Insiders"]]
    let directories = [URL(fileURLWithPath: "/Applications"),
                       FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")]
    var icons: [String: NSImage] = [:]
    for (provider, names) in apps {
        for name in names {
            let urls = directories.map { $0.appendingPathComponent(name + ".app") }
            if let app = urls.first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
                icons[provider] = NSWorkspace.shared.icon(forFile: app.path)
                break
            }
        }
    }
    if icons["Antigravity"] == nil { icons["Antigravity"] = antigravityIcon(in: directories) }
    return icons
}

func isUninstalledProvider(_ rows: [Pool]) -> Bool {
    guard !rows.isEmpty else { return true }
    return rows.allSatisfy { row in
        guard row.state == "unknown", row.asOf == nil, let note = row.note?.lowercased() else {
            return false
        }
        return note.contains("executable not found")
            || note.contains("no such file")
            || note.contains("no rate_limits object")
    }
}

func visibleProviders(in pools: [Pool]) -> (shown: [String], hidden: [String]) {
    let present = providers.filter { name in pools.contains { $0.provider == name } }
    guard !present.isEmpty else { return (providers, []) }
    var shown: [String] = []
    var hidden: [String] = []
    for name in present {
        let rows = pools.filter { $0.provider == name }
        if isUninstalledProvider(rows) {
            hidden.append(name)
        } else {
            shown.append(name)
        }
    }
    return shown.isEmpty ? (present, []) : (shown, hidden)
}

private struct AntigravityGlyph: View {
    let size: CGFloat

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(.sRGB, red: 0.22, green: 0.34, blue: 0.92),
                            Color(.sRGB, red: 0.45, green: 0.25, blue: 0.88)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
            // Stylized floating chevron/A mark
            Canvas { ctx, sz in
                let w = sz.width
                let h = sz.height
                var apex = Path()
                apex.move(to: CGPoint(x: w * 0.23, y: h * 0.76))
                apex.addLine(to: CGPoint(x: w * 0.50, y: h * 0.22))
                apex.addLine(to: CGPoint(x: w * 0.77, y: h * 0.76))
                ctx.stroke(apex, with: .color(.white), style: StrokeStyle(
                    lineWidth: max(1.4, w * 0.125),
                    lineCap: .round,
                    lineJoin: .round
                ))
                var arc = Path()
                arc.move(to: CGPoint(x: w * 0.33, y: h * 0.62))
                arc.addQuadCurve(to: CGPoint(x: w * 0.67, y: h * 0.62),
                                 control: CGPoint(x: w * 0.50, y: h * 0.50))
                ctx.stroke(arc, with: .color(.white.opacity(0.92)), style: StrokeStyle(
                    lineWidth: max(1.1, w * 0.095),
                    lineCap: .round
                ))
            }
        }
        .frame(width: size, height: size)
    }
}

struct ProviderIcon: View {
    let provider: String
    let image: NSImage?
    let size: CGFloat
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if let image {
            Image(nsImage: image).resizable().interpolation(.high).frame(width: size, height: size)
        } else if provider == "Antigravity" {
            AntigravityGlyph(size: size)
        } else {
            let theme = Theme(scheme)
            Text(provider == "ChatGPT" ? "G" : String(provider.prefix(1)))
                .font(.system(size: size * 0.67, weight: .bold, design: .rounded))
                .foregroundStyle(theme.ink)
                .frame(width: size, height: size)
                .background(theme.track, in: RoundedRectangle(cornerRadius: size * 0.28))
        }
    }
}
