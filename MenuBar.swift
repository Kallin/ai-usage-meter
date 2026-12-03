import AppKit
import Combine
import SwiftUI

private enum ReadingError: LocalizedError {
    case missingCore, pythonFailed(Int32)
    var errorDescription: String? {
        switch self {
        case .missingCore: return "usage.py is missing from the app bundle"
        case .pythonFailed(let status): return "usage.py exited with status \(status)"
        }
    }
}

private func readSnapshot(force: Bool) throws -> Snapshot {
    guard let core = Bundle.main.url(forResource: "usage", withExtension: "py") else {
        throw ReadingError.missingCore
    }
    let process = Process()
    let output = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    process.arguments = ["-B", core.path, "--snapshot"] + (force ? ["--refresh"] : [])
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw ReadingError.pythonFailed(process.terminationStatus) }
    return try Snapshot.read(data)
}

@MainActor
private final class MeterState: ObservableObject {
    @Published var snapshot: Snapshot?
    @Published var reading = false
    @Published var error: String?
    @Published var days = 1
    @Published var compact = UserDefaults.standard.bool(forKey: "compactMenuBar") {
        didSet { UserDefaults.standard.set(compact, forKey: "compactMenuBar") }
    }
    let icons = installedIcons()

    func copyText() {
        guard let snapshot else { return }
        let now = Date()
        let lines = snapshot.pools.map { row in
            [row.provider, row.pool, row.window, row.percentText + " used", row.resetText(now),
             row.ageText(now), row.rateText, row.projection(now, since: snapshot.refreshedAt),
             row.alertLabel ?? row.state, row.note].compactMap { $0 }.joined(separator: " · ")
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
    }
}

private struct LivePanel: View {
    @ObservedObject var state: MeterState
    let refresh: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { clock in
            MeterPanel(snapshot: state.snapshot, now: clock.date, icons: state.icons,
                       reading: state.reading, error: state.error, fullHeight: false,
                       compact: $state.compact, days: $state.days, refresh: refresh,
                       copy: { state.copyText() }, quit: { NSApp.terminate(nil) })
        }
    }
}

// Let the status button receive the click anywhere inside the capsule.
private final class CapsuleHost: NSHostingView<MeterCapsule> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@MainActor
private final class MenuBar: NSObject, NSApplicationDelegate {
    private let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let popover = NSPopover()
    private let state = MeterState()
    private var host: CapsuleHost?
    private var refreshTimer: Timer?
    private var compactSubscription: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let button = status.button else { return }
        button.target = self
        button.action = #selector(togglePopover)
        popover.behavior = .transient
        let controller = NSHostingController(rootView: LivePanel(state: state) {
            [weak self] in self?.refresh(force: true)
        })
        controller.sizingOptions = []
        popover.contentViewController = controller
        compactSubscription = state.$compact.sink { [weak self] compact in
            self?.updateCapsule(compact: compact)
        }
        refresh(force: false)
    }

    @objc private func togglePopover() {
        if popover.isShown { popover.performClose(nil); return }
        guard let button = status.button else { return }
        let height = min(650, (button.window?.screen?.visibleFrame.height ?? 740) - 60)
        popover.contentSize = NSSize(width: 510, height: height)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    private func refresh(force: Bool) {
        guard !state.reading else { return }
        refreshTimer?.invalidate()
        state.reading = true
        state.error = nil
        DispatchQueue.global(qos: .utility).async { [self] in
            let result = Result { try readSnapshot(force: force) }
            DispatchQueue.main.async { [self] in
                self.state.reading = false
                switch result {
                case .success(let snapshot):
                    self.state.snapshot = snapshot
                    self.updateCapsule(compact: self.state.compact)
                case .failure(let error):
                    self.state.error = error.localizedDescription
                }
                let timer = Timer(timeInterval: 300, repeats: false) { [weak self] _ in
                    Task { @MainActor in self?.refresh(force: false) }
                }
                self.refreshTimer = timer
                RunLoop.main.add(timer, forMode: .common)
            }
        }
    }

    private func updateCapsule(compact: Bool) {
        guard let button = status.button else { return }
        let rows = state.snapshot?.pools ?? []
        let capsule = MeterCapsule(pools: rows, icons: state.icons, compact: compact)
        let view: CapsuleHost
        if let host {
            view = host
            view.rootView = capsule
        } else {
            view = CapsuleHost(rootView: capsule)
            button.addSubview(view)
            view.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([view.centerXAnchor.constraint(equalTo: button.centerXAnchor),
                                         view.centerYAnchor.constraint(equalTo: button.centerYAnchor)])
            host = view
        }
        status.length = ceil(view.fittingSize.width) + 4
        let summary = rows.map { row in
            ["\(row.provider) \(row.name)", row.percentText, row.alertLabel, row.rateText, row.atRiskReason]
                .compactMap { $0 }.joined(separator: " · ")
        }.joined(separator: "\n")
        button.toolTip = summary
        button.setAccessibilityLabel(summary.isEmpty ? "AI Usage Meter" : summary)
    }
}

@main
struct MeterApp {
    @MainActor static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.contains("--render-preview") || args.contains("--fixture") {
            do { try renderPreviews(args) }
            catch {
                FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
                exit(1)
            }
            return
        }
        let app = NSApplication.shared
        let delegate = MenuBar()
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
