import AppKit
import Carbon
import Combine
import SwiftUI
import UserNotifications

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
    @Published var panelWidth: CGFloat = 1080
    @Published var columns = 2
    @Published var fullHeight = true
    @Published var range: ChartRange = {
        let saved = UserDefaults.standard.string(forKey: "chartRange") ?? ""
        return ChartRange(rawValue: saved) ?? .period
    }() {
        didSet { UserDefaults.standard.set(range.rawValue, forKey: "chartRange") }
    }
    @Published var compact = UserDefaults.standard.bool(forKey: "compactMenuBar") {
        didSet { UserDefaults.standard.set(compact, forKey: "compactMenuBar") }
    }
    @Published var alertsEnabled = UserDefaults.standard.bool(forKey: "alertsEnabled") {
        didSet { UserDefaults.standard.set(alertsEnabled, forKey: "alertsEnabled") }
    }
    let icons = installedIcons()

    func copyText() {
        guard let snapshot else { return }
        let now = Date()
        let lines = snapshot.pools.map { row in
            [row.provider, row.pool, row.window, row.percentText + " used", row.resetText(now),
             row.ageText(now), row.rateText, row.projection(now, since: snapshot.refreshedAt),
             row.effectiveAlertLabel(at: now) ?? row.state, row.note].compactMap { $0 }.joined(separator: " · ")
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
    }
}

private let windowTitlebarInset: CGFloat = 12

private struct LivePanel: View {
    @ObservedObject var state: MeterState
    let refresh: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { clock in
            MeterPanel(snapshot: state.snapshot, now: clock.date, icons: state.icons,
                       reading: state.reading, error: state.error, fullHeight: state.fullHeight,
                       panelWidth: state.panelWidth, columns: state.columns,
                       topInset: windowTitlebarInset,
                       compact: $state.compact, range: $state.range,
                       alertsEnabled: $state.alertsEnabled, refresh: refresh,
                       copy: { state.copyText() }, quit: { NSApp.terminate(nil) })
        }
    }
}

// Let the status button receive the click anywhere inside the capsule.
private final class CapsuleHost: NSHostingView<MeterCapsule> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class MeterWindow: NSWindow {
    var onRefresh: (() -> Void)?

    override func cancelOperation(_ sender: Any?) {
        orderOut(nil)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "w":
                orderOut(nil)
                return true
            case "r":
                onRefresh?()
                return true
            default:
                break
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

private struct PoolStatus {
    let state: String
    let atRisk: Bool
}

@MainActor
private final class MenuBar: NSObject, NSApplicationDelegate, NSWindowDelegate, UNUserNotificationCenterDelegate {
    private let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let state = MeterState()
    private var window: MeterWindow?
    private var hasPositionedWindow = false
    private var host: CapsuleHost?
    private var refreshTimer: Timer?
    private var clockTimer: Timer?
    private var compactSubscription: AnyCancellable?
    private var alertsSubscription: AnyCancellable?
    private var hotKeyRef: EventHotKeyRef?
    private var hotKeyHandler: EventHandlerRef?
    private var previousStatuses: [String: PoolStatus] = [:]
    private var hasBaselineSnapshot = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let button = status.button else { return }
        button.target = self
        button.action = #selector(toggleWindow)
        button.sendAction(on: [.leftMouseDown])

        UNUserNotificationCenter.current().delegate = self
        if state.alertsEnabled {
            requestNotificationPermission()
        }

        compactSubscription = state.$compact.sink { [weak self] compact in
            self?.updateCapsule(compact: compact)
        }
        alertsSubscription = state.$alertsEnabled.dropFirst().sink { [weak self] enabled in
            if enabled { self?.requestNotificationPermission() }
        }
        registerGlobalHotKey()
        let tick = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.updateCapsule(compact: self.state.compact)
            }
        }
        clockTimer = tick
        RunLoop.main.add(tick, forMode: .common)
        refresh(force: false)
    }

    func applicationWillTerminate(_ notification: Notification) {
        clockTimer?.invalidate()
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let hotKeyHandler { RemoveEventHandler(hotKeyHandler) }
    }

    private func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        Task { @MainActor in
            self.showWindow()
        }
        completionHandler()
    }

    private func registerGlobalHotKey() {
        // Control + Option + Shift + U toggles the window without Accessibility permission
        // and avoids conflicts with Rectangle/Magnet's Control+Option+U shortcut.
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                      eventKind: UInt32(kEventHotKeyPressed))
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, userData -> OSStatus in
                guard let userData else { return noErr }
                let delegate = Unmanaged<MenuBar>.fromOpaque(userData).takeUnretainedValue()
                Task { @MainActor in delegate.toggleWindow() }
                return noErr
            },
            1,
            &eventType,
            selfPtr,
            &hotKeyHandler
        )
        guard status == noErr else { return }
        let hotKeyID = EventHotKeyID(signature: 0x4149554D, id: 1) // 'AIUM'
        RegisterEventHotKey(
            UInt32(kVK_ANSI_U),
            UInt32(controlKey | optionKey | shiftKey),
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
    }

    private func notifyTransitions(for snapshot: Snapshot) {
        let now = Date()
        var current: [String: PoolStatus] = [:]
        for row in snapshot.pools {
            let key = "\(row.provider)|\(row.pool)|\(row.window)"
            let resetPassed = row.isResetPassed(at: now)
            let effectiveState = resetPassed ? "ok" : row.state
            let effectiveRisk = !resetPassed && (row.atRisk == true)
            current[key] = PoolStatus(state: effectiveState, atRisk: effectiveRisk)

            guard hasBaselineSnapshot, state.alertsEnabled, !resetPassed, let prev = previousStatuses[key] else {
                continue
            }
            if prev.state != "out" && effectiveState == "out" {
                let clock = row.resetClock(timeZone: .current)
                let body = clock.map { "Allowance exhausted — resets \($0)." } ?? "Allowance exhausted."
                postNotification(id: "out-\(key)", title: "\(row.provider) · \(row.name) is out", body: body)
            } else if !prev.atRisk && effectiveRisk {
                let body = row.bannerMessage(now, since: snapshot.refreshedAt, timeZone: .current)
                postNotification(id: "risk-\(key)", title: "\(row.provider) · \(row.name) is at risk", body: body)
            } else if prev.state == "out" && (effectiveState == "ok" || effectiveState == "low") {
                postNotification(id: "reset-\(key)", title: "\(row.provider) · \(row.name) reset",
                                 body: "Available again (\(row.percentText) used).")
            }
        }
        previousStatuses = current
        hasBaselineSnapshot = true
    }

    private func postNotification(id: String, title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { _ in }
    }

    private func ensureWindow() -> MeterWindow {
        if let window { return window }
        let win = MeterWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1080, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "AI Usage Meter"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.isMovableByWindowBackground = true
        win.isReleasedWhenClosed = false
        win.collectionBehavior = [.moveToActiveSpace]
        win.delegate = self
        win.onRefresh = { [weak self] in self?.refresh(force: true) }

        let controller = NSHostingController(rootView: LivePanel(state: state) {
            [weak self] in self?.refresh(force: true)
        })
        controller.sizingOptions = []
        win.contentViewController = controller
        window = win
        return win
    }

    private func targetScreen() -> NSScreen? {
        if let screen = status.button?.window?.screen { return screen }
        let mouse = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) { return screen }
        return NSScreen.main ?? NSScreen.screens.first
    }

    private func updateWindowSize(recenter: Bool) {
        let win = ensureWindow()
        let visible = (win.isVisible ? win.screen?.visibleFrame : nil)
            ?? targetScreen()?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let columns = visible.width >= 1020 ? 2 : 1
        let width: CGFloat = columns == 2
            ? min(1080, visible.width - 48)
            : min(560, visible.width - 32)
        let maxHeight = max(420, visible.height - 60)

        let measureView = MeterPanel(
            snapshot: state.snapshot,
            now: Date(),
            icons: state.icons,
            reading: state.reading,
            error: state.error,
            fullHeight: true,
            panelWidth: width,
            columns: columns,
            topInset: windowTitlebarInset,
            compact: .constant(state.compact),
            range: .constant(state.range),
            alertsEnabled: .constant(state.alertsEnabled),
            refresh: {},
            copy: {},
            quit: {}
        )
        let sizer = NSHostingView(rootView: measureView)
        let fittingHeight = ceil(sizer.fittingSize.height)
        let neededHeight = max(240, fittingHeight)
        let fitsWithoutScroll = neededHeight <= maxHeight
        let targetSize = NSSize(width: width, height: min(neededHeight, maxHeight))

        state.columns = columns
        state.panelWidth = width
        state.fullHeight = fitsWithoutScroll

        if recenter || !hasPositionedWindow {
            let x = visible.midX - targetSize.width / 2
            let y = visible.midY - targetSize.height / 2 + min(24, (visible.height - targetSize.height) * 0.1)
            let frame = NSRect(origin: NSPoint(x: round(x), y: round(y)), size: targetSize)
            win.setFrame(frame, display: true)
            hasPositionedWindow = true
        } else {
            var frame = win.frame
            let top = frame.maxY
            frame.size = targetSize
            frame.origin.y = max(visible.minY + 12, top - targetSize.height)
            frame.origin.x = min(max(visible.minX + 12, frame.origin.x), visible.maxX - targetSize.width - 12)
            win.setFrame(frame, display: true)
        }
    }

    private func showWindow() {
        let win = ensureWindow()
        let recenter = !hasPositionedWindow || (win.screen != nil && !win.screen!.visibleFrame.intersects(win.frame))
        updateWindowSize(recenter: recenter)
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    @objc private func toggleWindow() {
        let win = ensureWindow()
        if win.isVisible && NSApp.isActive && win.isKeyWindow {
            win.orderOut(nil)
            return
        }
        showWindow()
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
                    self.notifyTransitions(for: snapshot)
                    self.updateCapsule(compact: self.state.compact)
                case .failure(let error):
                    self.state.error = error.localizedDescription
                }
                if self.window?.isVisible == true {
                    self.updateWindowSize(recenter: false)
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
        let now = Date()
        let rows = state.snapshot?.pools ?? []
        let capsule = MeterCapsule(pools: rows, icons: state.icons, compact: compact, now: now)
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
            ["\(row.provider) \(row.name)", row.percentText, row.effectiveAlertLabel(at: now), row.rateText, row.atRiskReason]
                .compactMap { $0 }.joined(separator: " · ")
        }.joined(separator: "\n")
        button.toolTip = nil
        button.setAccessibilityLabel(summary.isEmpty ? "AI Usage Meter" : summary)
    }
}

@main
struct MeterApp {
    @MainActor static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.contains("--self-test") {
            do { try runSelfTests() }
            catch {
                FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
                exit(1)
            }
            return
        }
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
