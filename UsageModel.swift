import AppKit
import SwiftUI

let providers = ["Claude", "ChatGPT", "Antigravity"]

struct Pool: Decodable {
    let provider, pool, window, state, burnStatus: String
    let usedPercent, burnRatePph, runsOutInSeconds: Double?
    let runsOutBeforeReset: Bool?
    let resetsAt, asOf: Date?
    let note: String?

    var name: String {
        let label = window == "five hour" ? "5-hour" : window.capitalized
        if provider == pool { return label }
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
            return "\(value) pp/h"
        }
        switch burnStatus {
        case "stale": return "Rate unavailable · stale reading"
        case "unknown": return "Rate unavailable"
        default: return "Too little rate data"
        }
    }

    func projection(_ now: Date, since refresh: Date) -> String? {
        if state == "out" { return "Allowance exhausted" }
        guard let eta = runsOutInSeconds else {
            return burnRatePph == 0 ? "No depletion at this rate" : nil
        }
        let remaining = eta - now.timeIntervalSince(refresh)
        if remaining <= 0 { return "Projected out now" }
        let estimate = "At this rate, out in " + duration(remaining)
        return runsOutBeforeReset == true ? estimate + " (before reset)" : estimate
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

func installedIcons() -> [String: NSImage] {
    let apps = ["Claude": ["Claude", "Claude Desktop"], "ChatGPT": ["ChatGPT", "Codex"],
                "Antigravity": ["Antigravity", "Antigravity IDE", "Google Antigravity"]]
    var icons: [String: NSImage] = [:]
    for (provider, names) in apps {
        for name in names {
            let paths = ["/Applications", NSHomeDirectory() + "/Applications"].map { "\($0)/\(name).app" }
            if let path = paths.first(where: { FileManager.default.fileExists(atPath: $0) }) {
                icons[provider] = NSWorkspace.shared.icon(forFile: path)
                break
            }
        }
    }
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
