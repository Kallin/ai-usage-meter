import AppKit

private enum UsageState: String, Decodable {
    case ok, low, out, unknown

    var color: NSColor {
        switch self {
        case .ok: return .systemGreen
        case .low: return .systemOrange
        case .out: return .systemRed
        case .unknown: return .secondaryLabelColor
        }
    }

    var rank: Int {
        switch self {
        case .unknown: return 0
        case .ok: return 1
        case .low: return 2
        case .out: return 3
        }
    }
}

private struct Pool: Decodable {
    let provider: String
    let pool: String
    let window: String
    let usedPercent: Double?
    let resetsAt: Date?
    let asOf: Date?
    let state: UsageState
    let note: String?

    var percentText: String {
        guard let usedPercent else { return "?" }
        return String(format: "%g%%", usedPercent)
    }

    var bar: String {
        let filled = Int(((usedPercent ?? 0) / 10).rounded())
        return String(repeating: "▰", count: filled) + String(repeating: "▱", count: 10 - filled)
    }

    var titleLabel: String {
        switch pool {
        case "Gemini Models": return "Gemini"
        case "Claude and GPT models": return "Claude/GPT"
        default: return provider
        }
    }
}

private func duration(_ seconds: Int) -> String {
    let minutes = max(0, seconds) / 60
    if minutes >= 60 { return String(format: "%d h %02d min", minutes / 60, minutes % 60) }
    return minutes == 0 ? "<1 min" : "\(minutes) min"
}

private enum ReadingError: LocalizedError {
    case missingCore
    case pythonFailed(Int32)

    var errorDescription: String? {
        switch self {
        case .missingCore: return "usage.py is missing from the app bundle"
        case .pythonFailed(let status): return "usage.py exited with status \(status)"
        }
    }
}

private final class MenuBar: NSObject, NSApplicationDelegate {
    private let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private let providers = ["Claude", "ChatGPT", "Antigravity"]
    private var pools: [Pool] = []
    private var reading = false
    private var refreshTimer: Timer?
    private var errorMessage: String?

    func applicationDidFinishLaunching(_ notification: Notification) {
        menu.autoenablesItems = false
        menu.delegate = self
        status.menu = menu
        status.button?.setAccessibilityLabel("AI usage")
        updateTitle()
        refresh(force: false)
    }

    @objc private func refreshNow() {
        refresh(force: true)
    }

    private func refresh(force: Bool) {
        guard !reading else { return }
        refreshTimer?.invalidate()
        reading = true
        errorMessage = nil
        rebuildMenu()
        DispatchQueue.global(qos: .utility).async {
            let result = Result { try Self.readPools(force: force) }
            DispatchQueue.main.async {
                self.reading = false
                switch result {
                case .success(let pools):
                    self.pools = pools
                    self.updateTitle()
                case .failure(let error):
                    self.errorMessage = error.localizedDescription
                }
                self.rebuildMenu()
                let timer = Timer(timeInterval: 300, repeats: false) { [weak meter = self] _ in
                    meter?.refresh(force: false)
                }
                self.refreshTimer = timer
                RunLoop.main.add(timer, forMode: .common)
            }
        }
    }

    private static func readPools(force: Bool) throws -> [Pool] {
        guard let core = Bundle.main.url(forResource: "usage", withExtension: "py") else {
            throw ReadingError.missingCore
        }
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-B", core.path, "--json"] + (force ? ["--refresh"] : [])
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw ReadingError.pythonFailed(process.terminationStatus)
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode([Pool].self, from: data)
    }

    private func updateTitle() {
        let title = NSMutableAttributedString(string: "")
        for provider in providers {
            let worst = pools.filter { $0.provider == provider }.max {
                ($0.state.rank, $0.usedPercent ?? 0) < ($1.state.rank, $1.usedPercent ?? 0)
            }
            if title.length > 0 {
                title.append(NSAttributedString(string: " · ", attributes: [.foregroundColor: NSColor.labelColor]))
            }
            title.append(NSAttributedString(
                string: "\(worst?.titleLabel ?? provider) \(worst?.percentText ?? "?")",
                attributes: [.foregroundColor: (worst?.state ?? .unknown).color]
            ))
        }
        status.button?.attributedTitle = title
        status.button?.setAccessibilityLabel(title.string)
    }

    private func poolText(_ pool: Pool, at now: Date) -> String {
        var reset = "reset time unknown"
        if let resetAt = pool.resetsAt {
            let remaining = Int(ceil(resetAt.timeIntervalSince(now)))
            reset = remaining > 0 ? "resets in \(duration(remaining))" : "reported reset time passed"
        }
        let age = pool.asOf.map { "\(duration(Int(now.timeIntervalSince($0)))) ago" } ?? "age unknown"
        let window = pool.window == "unknown" ? "" : " \(pool.window)"
        return "\(pool.pool)\(window)  \(pool.percentText)  \(pool.bar)  \(reset)  ·  \(age)"
    }

    private func displayItem(_ text: String) -> NSMenuItem {
        let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func actionItem(_ title: String, action: Selector, key: String = "",
                            target: AnyObject? = nil, enabled: Bool = true) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = target ?? self
        item.isEnabled = enabled
        return item
    }

    private func rebuildMenu() {
        menu.removeAllItems()
        if let errorMessage { menu.addItem(displayItem(errorMessage)) }
        let now = Date()
        for provider in providers {
            let rows = pools.filter { $0.provider == provider }
            guard !rows.isEmpty else { continue }
            if menu.numberOfItems > 0 { menu.addItem(.separator()) }
            menu.addItem(displayItem(provider))
            for row in rows {
                let item = displayItem(poolText(row, at: now))
                item.indentationLevel = 1
                menu.addItem(item)
                if let note = row.note {
                    let detail = displayItem(note)
                    detail.indentationLevel = 2
                    menu.addItem(detail)
                }
            }
        }
        if menu.numberOfItems > 0 { menu.addItem(.separator()) }
        menu.addItem(actionItem(reading ? "Refreshing…" : "Refresh now",
                                action: #selector(refreshNow), key: "r", enabled: !reading))
        menu.addItem(actionItem("Copy as text", action: #selector(copyText), key: "c", enabled: !pools.isEmpty))
        menu.addItem(actionItem("Quit", action: #selector(NSApplication.terminate(_:)), key: "q", target: NSApp))
    }

    @objc private func copyText() {
        let now = Date()
        let lines = pools.map { row in
            let line = "\(row.provider) · \(poolText(row, at: now)) · \(row.state.rawValue)"
            return row.note.map { "\(line) · \($0)" } ?? line
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
    }
}

extension MenuBar: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        rebuildMenu()
    }
}

let app = NSApplication.shared
private let delegate = MenuBar()
app.setActivationPolicy(.accessory)
app.delegate = delegate
app.run()
