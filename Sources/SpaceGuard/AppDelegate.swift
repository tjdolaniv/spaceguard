import AppKit
import Combine
import SwiftUI
@preconcurrency import UserNotifications
import os

let log = Logger(subsystem: "io.github.mkrn.spaceguard", category: "app")

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private var timer: Timer?
    private var bag = Set<AnyCancellable>()
    private let store = Store.shared
    private var lastNotified: Date?
    private var lastLevel: DiskLevel = .ok
    private var lastAutoClean: Date?
    /// Items the last-moment check turned down, and when. Passed over for a day.
    private var autoCleanRefused: [String: Date] = [:]

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let id = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: id).count > 1 {
            NSApp.terminate(nil)
            return
        }

        NSApp.mainMenu = EditMenu.mainMenu()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(togglePopover(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.menuBarFont(ofSize: 0).pointSize, weight: .regular)
        }

        popover.behavior = .transient
        popover.animates = false
        popover.contentSize = NSSize(width: PanelView.width, height: PanelView.height)
        popover.contentViewController = NSHostingController(rootView: PanelView(store: store, settings: store.settings))

        store.$available
            .combineLatest(store.settings.$lowSpaceGB)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateButton() }
            .store(in: &bag)

        UNUserNotificationCenter.current().delegate = self
        store.refreshDisk()
        updateButton()
        Cleaner.shared.resumePurge()

        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer?.tolerance = 15

        // Scan quietly in the background right away so the list is ready when the menu opens.
        store.scan(background: true) { [weak self] in
            MainActor.assumeIsolated { self?.checkLowSpace(afterScan: true) }
        }

        // Menu-bar apps have no window, so on the very first launch show where SpaceGuard lives.
        if !UserDefaults.standard.bool(forKey: "welcomed") {
            UserDefaults.standard.set(true, forKey: "welcomed")
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(600))
                self?.showPopover()
            }
        }
    }

    private func tick() {
        store.refreshDisk()
        checkLowSpace(afterScan: false)
    }

    private func checkLowSpace(afterScan: Bool) {
        let level = store.level
        defer { lastLevel = level }
        guard level != .ok else { return }
        // Auto-clean acts on fresh data only: a scan from the last 15 minutes.
        let cleanDue = autoCleanDue()
        let maxAge: TimeInterval = cleanDue ? 900 : 3600
        let stale = store.lastScan.map { Date().timeIntervalSince($0) > maxAge } ?? true
        if !afterScan && stale && (store.settings.autoScanWhenLow || cleanDue) && !store.scanning {
            store.scan(background: true) { [weak self] in
                MainActor.assumeIsolated { self?.checkLowSpace(afterScan: true) }
            }
            return
        }
        let worsened = lastLevel == .ok || (level == .critical && lastLevel != .critical)
        let due = lastNotified.map { Date().timeIntervalSince($0) > 6 * 3600 } ?? true
        if (store.settings.notify || store.settings.ntfyConfig != nil) && (worsened || due) { notify(level) }
        if cleanDue && !stale { runAutoClean() }
    }

    // MARK: Auto-clean

    /// Preview speaks at most every 6 hours (like the low-space alert); automatic mode may act hourly.
    private func autoCleanDue() -> Bool {
        let mode = store.settings.autoCleanMode
        guard mode != .off, !store.cleaning else { return false }
        let gap: TimeInterval = mode == .preview ? 6 * 3600 : 3600
        return lastAutoClean.map { Date().timeIntervalSince($0) > gap } ?? true
    }

    private func runAutoClean() {
        guard autoCleanDue(), store.level != .ok, !store.scanning else { return }
        lastAutoClean = Date()
        Task { [weak self] in
            let running = await Task.detached(priority: .utility) { DevTool.running() }.value
            guard let running else {
                AuditLog.append(["auto-clean: skipped, couldn't tell which tools are running"])
                return
            }
            await self?.autoClean(running: running)
        }
    }

    private func autoClean(running: Set<DevTool>) async {
        // Things may have changed while the process list was being read.
        let settings = store.settings
        let mode = settings.autoCleanMode
        guard mode != .off, store.level != .ok, !store.scanning, !store.cleaning else { return }
        autoCleanRefused = autoCleanRefused.filter { Date().timeIntervalSince($0.value) < 86_400 }
        let policy = AutoCleanPolicy(includeRebuildable: settings.autoCleanRebuildable, ignored: settings.ignored,
                                     refused: Set(autoCleanRefused.keys), runningTools: running)
        let available = store.available
        let need = AutoClean.targetBytes(available: available, lowSpaceGB: settings.lowSpaceGB)
        let picks = AutoClean.select(Array(store.itemsByID.values), containers: store.containers, policy: policy, need: need)
        guard !picks.isEmpty else {
            AuditLog.append(["auto-clean (\(mode.rawValue)): nothing eligible, \(Fmt.bytes(available)) free"])
            return
        }
        // Runs off the main thread, on the disk as it is right now.
        let check: @Sendable (CleanItem) -> String? = {
            AutoCleanGuard.refusal($0, requiredAgeDays: AutoClean.requiredAgeDays($0, policy: policy), running: DevTool.running())
        }
        if mode == .preview {
            let refusals = await Task.detached(priority: .utility) { picks.map(check) }.value
            var ok: [CleanItem] = []
            for (item, why) in zip(picks, refusals) {
                if let why { refused(item, why) } else { ok.append(item) }
            }
            guard !ok.isEmpty else { return }
            let freed = ok.reduce(0) { $0 + $1.sureBytes }
            AuditLog.append(["preview: would free \(Fmt.bytes(freed)):"] + ok.flatMap(\.paths).map { "  would clean \(Fmt.path($0))" })
            deliver(Alerts.preview(items: ok, freed: freed, available: available), id: "auto-clean")
            return
        }
        AuditLog.append(["auto-clean: cleaning:"] + picks.flatMap(\.paths).map { "  clean \(Fmt.path($0))" })
        store.clean(ids: Set(picks.map(\.id)), precheck: check) { [weak self] outcomes, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let byID = Dictionary(picks.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                for o in outcomes where o.skipped { if let item = byID[o.id] { self.refused(item, o.error ?? "unknown") } }
                let failed = outcomes.filter { !$0.ok && !$0.skipped }
                for f in failed { AuditLog.append(["  failed: \(f.error ?? "unknown")"]) }
                let cleaned = outcomes.filter(\.ok).compactMap { byID[$0.id] }
                AuditLog.append(["auto-clean: done, \(cleaned.count) cleaned, \(failed.count) failed"])
                guard !cleaned.isEmpty else { return }
                self.deliver(Alerts.cleaned(items: cleaned, freed: cleaned.reduce(0) { $0 + $1.sureBytes }, failures: failed.count), id: "auto-clean")
            }
        }
    }

    private func refused(_ item: CleanItem, _ why: String) {
        autoCleanRefused[item.id] = Date()
        AuditLog.append(["  left alone (\(why)): \(item.primaryPath.map(Fmt.path) ?? item.title)"])
    }

    // MARK: Delivery

    private func notify(_ level: DiskLevel) {
        lastNotified = Date()
        deliver(Alerts.lowSpace(level: level, available: store.available, recommended: store.bytes(of: store.recommendedIDs)), id: "low-space")
    }

    /// Sends to the macOS notification center and, when configured, to ntfy.
    private func deliver(_ alert: Alert, id: String) {
        if store.settings.notify { postLocal(alert, id: id) }
        if let config = store.settings.ntfyConfig {
            Task.detached {
                let result = await NtfyClient().send(alert, to: config)
                if case .failure(let error) = result { log.error("ntfy delivery failed: \(error.message, privacy: .public)") }
            }
        }
    }

    private func postLocal(_ alert: Alert, id: String) {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, error in
            log.notice("notification permission granted=\(granted, privacy: .public) error=\(String(describing: error), privacy: .public)")
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = alert.title
            content.body = alert.body
            content.sound = .default
            center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil)) { error in
                log.notice("\(id, privacy: .public) notification posted, error=\(String(describing: error), privacy: .public)")
            }
        }
    }

    /// The menu bar shows only the free space ("117GB"): orange when it's low, red when it's critical.
    private func updateButton() {
        guard let button = statusItem?.button else { return }
        let text = store.total > 0 ? Fmt.compact(store.available) : "SpaceGuard"
        switch store.level {
        case .ok:
            button.title = text   // the menu bar's own text color, which follows light and dark menu bars
        case .low, .critical:
            // contentTintColor tints a status button's image but not its title, so color the text itself.
            let color: NSColor = store.level == .critical ? .systemRed : .systemOrange
            button.attributedTitle = NSAttributedString(string: text, attributes: [
                .font: button.font ?? NSFont.menuBarFont(ofSize: 0), .foregroundColor: color,
            ])
        }
        button.toolTip = "SpaceGuard: \(Fmt.bytes(store.available)) available"
        button.setAccessibilityLabel("SpaceGuard, \(Fmt.bytes(store.available)) available")
    }

    @objc private func togglePopover(_ sender: Any?) {
        if popover.isShown {
            popover.performClose(sender)
        } else {
            showPopover()
        }
    }

    func showPopover() {
        guard let button = statusItem.button else { return }
        store.refreshDisk()
        store.refreshSurroundings()
        NSApp.activate()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
        let stale = store.lastScan.map { Date().timeIntervalSince($0) > 1800 } ?? true
        if stale && !store.scanning { store.scan(background: store.lastScan != nil) }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        Task { @MainActor in self.showPopover() }
        completionHandler()
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}
