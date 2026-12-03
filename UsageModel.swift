import AppKit
import SwiftUI

let providers = ["Claude", "ChatGPT", "Antigravity"]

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

    var percentText: String {
        usedPercent.map { $0.formatted(.number.precision(.fractionLength(0...1))) + "%" } ?? "?"
    }

    func resetText(_ now: Date) -> String {
        guard let date = resetsAt else { return "Reset unknown" }
        return date > now ? "Resets in " + duration(date.timeIntervalSince(now)) : "Reset time passed"
    }

    func ageText(_ now: Date) -> String {
        guard let date = asOf else { return "Reading age unknown" }
        let seconds = now.timeIntervalSince(date)
        return seconds < 60 ? "Read just now" : "Read " + duration(seconds) + " ago"
    }

    var rateText: String {
        if let rate = burnRatePph {
            let value = rate == 0 ? "0" : rate.formatted(.number.precision(.significantDigits(1...2)))
            return "Last hour · \(value) points/h"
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

    var alertLabel: String? {
        if state == "out" { return "Out" }
        return atRisk == true ? "At risk" : nil
    }

    var riskETA: Double {
        runsOutBeforeReset == true ? runsOutInSeconds ?? .infinity : .infinity
    }

    var forecastPace: String? {
        guard let hours = projectionWindowHours, let rate = projectionRatePph, state != "out" else { return nil }
        let value = rate.formatted(.number.precision(.significantDigits(1...2)))
        return "\(hours) h pace · \(value) points/h"
    }
}

func duration(_ seconds: Double) -> String {
    if seconds >= 86400 * 365 { return "> 1 year" }
    let minutes = Int(max(0, seconds) / 60)
    if minutes >= 1440 { return "\(minutes / 1440) d \(minutes % 1440 / 60) h" }
    if minutes >= 60 { return "\(minutes / 60) h \(minutes % 60) min" }
    return minutes == 0 ? "<1 min" : "\(minutes) min"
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
    var ink: Color { color(0x202824, 0xF1F4F1) }
    var secondary: Color { color(0x515C56, 0xBDC6C1) }
    var line: Color { color(0xD2D8D3, 0x424B47) }
    var track: Color { color(0xDEE4DF, 0x414A45) }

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

struct ProviderIcon: View {
    let provider: String
    let image: NSImage?
    let size: CGFloat
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if let image {
            Image(nsImage: image).resizable().interpolation(.high).frame(width: size, height: size)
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
