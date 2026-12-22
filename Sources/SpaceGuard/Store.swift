import Combine
import Foundation

enum DiskLevel {
    case ok, low, critical
}

enum Disk {
    /// Total and available bytes on the home volume. "Available" matches Finder (includes purgeable space).
    static func status() -> (total: Int64, available: Int64) {
        let url = URL(fileURLWithPath: NSHomeDirectory())
        if let v = try? url.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey]),
           let total = v.volumeTotalCapacity, let available = v.volumeAvailableCapacityForImportantUsage, total > 0 {
            return (Int64(total), available)
        }
        var s = statfs()
        statfs(NSHomeDirectory(), &s)
        return (Int64(s.f_blocks) * Int64(s.f_bsize), Int64(s.f_bavail) * Int64(s.f_bsize))
    }

    /// Plain free space as `df` reports it (no purgeable space).
    static func statfsFree() -> Int64 {
        var s = statfs()
        statfs(NSHomeDirectory(), &s)
        return Int64(s.f_bavail) * Int64(s.f_bsize)
    }
}

/// Items can sit inside other items (node_modules inside a worktree). Totals count the outermost only.
enum Nesting {
    /// id → ids of the items containing it, nearest first.
    static func containers(_ items: [CleanItem]) -> [String: [String]] {
        let list = items.filter { $0.paths.first != nil }
        let parents = Sizer.nestingParents(list.map { $0.paths[0] })
        var out: [String: [String]] = [:]
        for (i, it) in list.enumerated() {
            var chain: [String] = []
            var p = parents[i]
            while let pi = p {
                chain.append(list[pi].id)
                p = parents[pi]
            }
            if !chain.isEmpty { out[it.id] = chain }
        }
        return out
    }

    static func bytes(_ ids: Set<String>, items: [String: CleanItem], containers: [String: [String]],
                      counting size: KeyPath<CleanItem, Int64> = \.bytes) -> Int64 {
        ids.reduce(0) { sum, id in
            guard let it = items[id] else { return sum }
            if let chain = containers[id], chain.contains(where: ids.contains) { return sum }
            return sum + it[keyPath: size]
        }
    }

    /// Items that must survive, so a folder holding one can't be deleted without asking.
    /// Deliberately ignores size and age: a tiny, old worktree still counts.
    static func mustKeep(_ item: CleanItem, hidden: Set<String>) -> Bool {
        if case .worktree = item.action { return true }
        return item.safety == .caution || item.warning != nil || item.inUse || hidden.contains(item.id)
    }

    /// Preselected ids: recommended items, minus folders holding something that isn't itself fine to delete.
    /// `busy`: items whose app or tool is open.
    static func recommended(_ items: [CleanItem], containers: [String: [String]], hidden: Set<String> = [],
                            busy: Set<String> = []) -> Set<String> {
        let kept = items.filter { busy.contains($0.id) || (mustKeep($0, hidden: hidden) && (!$0.isRecommended || hidden.contains($0.id))) }
        let holdsKept = Set(kept.flatMap { containers[$0.id] ?? [] })
        return Set(items.filter(\.isRecommended).map(\.id)).subtracting(holdsKept).subtracting(hidden).subtracting(busy)
    }
}

final class Settings: ObservableObject {
    static let shared = Settings()
    private let defaults: UserDefaults
    private let secrets: SecretStore

    @Published var lowSpaceGB: Double { didSet { defaults.set(lowSpaceGB, forKey: "lowSpaceGB") } }
    @Published var minItemMB: Int { didSet { defaults.set(minItemMB, forKey: "minItemMB") } }
    @Published var autoScanWhenLow: Bool { didSet { defaults.set(autoScanWhenLow, forKey: "autoScanWhenLow") } }
    @Published var notify: Bool { didSet { defaults.set(notify, forKey: "notify") } }
    @Published var extraRoots: [String] { didSet { defaults.set(extraRoots, forKey: "extraRoots") } }
    @Published var ignored: Set<String> { didSet { defaults.set(Array(ignored), forKey: "ignored") } }

    /// Auto-clean runs only when space is low. Preview (the default) reports what it would delete and deletes nothing.
    @Published var autoCleanMode: AutoCleanMode { didSet { defaults.set(autoCleanMode.rawValue, forKey: "autoCleanMode") } }
    /// Also auto-clean `rebuildable` items idle for 21+ days. The safe tier is always included.
    @Published var autoCleanRebuildable: Bool { didSet { defaults.set(autoCleanRebuildable, forKey: "autoCleanRebuildable") } }

    @Published var ntfyEnabled: Bool { didSet { defaults.set(ntfyEnabled, forKey: "ntfyEnabled") } }
    @Published var ntfyServer: String { didSet { defaults.set(ntfyServer, forKey: "ntfyServer") } }
    @Published var ntfyTopic: String { didSet { defaults.set(ntfyTopic, forKey: "ntfyTopic") } }
    @Published var ntfyToken: String { didSet { secrets.set(ntfyToken, for: "ntfyToken") } }

    /// Where to publish, or nil when ntfy is off or misconfigured.
    var ntfyConfig: NtfyConfig? {
        guard ntfyEnabled, NtfyClient.isValidTopic(ntfyTopic) else { return nil }
        return NtfyConfig(server: ntfyServer, topic: ntfyTopic, token: ntfyToken.isEmpty ? nil : ntfyToken)
    }

    /// On public ntfy.sh anyone who knows the topic can read it, so the default is unguessable.
    static func randomTopic() -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        return "spaceguard-" + String((0..<12).map { _ in alphabet.randomElement()! })
    }

    init(defaults: UserDefaults = .standard, secrets: SecretStore = KeychainSecrets()) {
        self.defaults = defaults
        self.secrets = secrets
        defaults.register(defaults: [
            "lowSpaceGB": 20.0, "minItemMB": 50, "autoScanWhenLow": true, "notify": true,
            "autoCleanMode": AutoCleanMode.preview.rawValue, "autoCleanRebuildable": false,
            "ntfyEnabled": false, "ntfyServer": "https://ntfy.sh",
        ])
        lowSpaceGB = defaults.double(forKey: "lowSpaceGB")
        minItemMB = defaults.integer(forKey: "minItemMB")
        autoScanWhenLow = defaults.bool(forKey: "autoScanWhenLow")
        notify = defaults.bool(forKey: "notify")
        extraRoots = defaults.stringArray(forKey: "extraRoots") ?? []
        ignored = Set(defaults.stringArray(forKey: "ignored") ?? [])
        autoCleanMode = AutoCleanMode(rawValue: defaults.string(forKey: "autoCleanMode") ?? "") ?? .preview
        autoCleanRebuildable = defaults.bool(forKey: "autoCleanRebuildable")
        ntfyEnabled = defaults.bool(forKey: "ntfyEnabled")
        ntfyServer = defaults.string(forKey: "ntfyServer") ?? "https://ntfy.sh"
        let topic = defaults.string(forKey: "ntfyTopic") ?? Settings.randomTopic()
        defaults.set(topic, forKey: "ntfyTopic")
        ntfyTopic = topic
        ntfyToken = secrets.get("ntfyToken") ?? ""
    }
}

/// App state. Mutated on the main thread only.
final class Store: ObservableObject {
    static let shared = Store()
    let settings = Settings.shared

    @Published private(set) var total: Int64 = 0
    @Published private(set) var available: Int64 = 0
    /// Part of `available` that macOS only frees when something needs it.
    @Published private(set) var purgeable: Int64 = 0
    /// Local Time Machine snapshots, which can hold on to deleted files.
    @Published private(set) var snapshots = 0
    /// Item id → the open app or tool using it.
    @Published private(set) var busy: [String: String] = [:]
    @Published private(set) var itemsByID: [String: CleanItem] = [:]
    @Published private(set) var containers: [String: [String]] = [:]
    @Published var selected: Set<String> = []
    @Published private(set) var scanning = false
    @Published private(set) var scanPhase = ""
    @Published private(set) var scanFiles = 0
    @Published private(set) var scanBytes: Int64 = 0
    @Published private(set) var lastScan: Date?
    @Published private(set) var lastTiming: Scanner.Timing?
    @Published private(set) var cleaning = false
    @Published var banner: String?

    private var scanner: Scanner?
    /// As of the last look at the process list.
    private var runningTools = Set<DevTool>()
    private var progressTimer: Timer?
    private var userTouchedSelection = false
    private let pendingLock = NSLock()
    private var pending: [CleanItem] = []
    private var flushScheduled = false
    /// Cleaned while a scan was running; keeps them from reappearing when that scan reports back.
    private var cleanedIDs = Set<String>()
    private var cleanedPaths: [String] = []

    static let savedScanURL = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Caches/SpaceGuard/last-scan.json")

    init() {
        restore()
    }

    private func wasCleaned(_ item: CleanItem) -> Bool {
        if cleanedIDs.contains(item.id) { return true }
        guard let p = item.paths.first else { return false }
        return cleanedPaths.contains { p == $0 || p.hasPrefix($0 + "/") }
    }

    /// Shows the previous session's results instantly; a fresh scan replaces them.
    private func restore() {
        let url = Store.savedScanURL
        guard let data = try? Data(contentsOf: url),
              let items = try? JSONDecoder().decode([CleanItem].self, from: data) else { return }
        let when = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        var dict: [String: CleanItem] = [:]
        for it in items where it.primaryPath.map(FS.exists) ?? true { dict[it.id] = it }
        itemsByID = dict
        containers = Nesting.containers(Array(dict.values))
        lastScan = when
        selected = recommendedIDs
    }

    private func save() {
        let items = Array(itemsByID.values)
        DispatchQueue.global(qos: .utility).async {
            guard let data = try? JSONEncoder().encode(items) else { return }
            try? FileManager.default.createDirectory(at: Store.savedScanURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: Store.savedScanURL, options: .atomic)
        }
    }

    var level: DiskLevel {
        let gb = Double(available) / 1e9
        if gb < max(2, settings.lowSpaceGB / 4) { return .critical }
        if gb < settings.lowSpaceGB { return .low }
        return .ok
    }

    var visibleItems: [CleanItem] {
        let minBytes = Int64(settings.minItemMB) * 1_000_000
        return itemsByID.values.filter { ($0.bytes >= minBytes || $0.isIncomplete) && !settings.ignored.contains($0.id) }
    }

    /// Looks inside every item, including ones too small to be listed.
    var recommendedIDs: Set<String> {
        Nesting.recommended(Array(itemsByID.values), containers: containers, hidden: settings.ignored, busy: Set(busy.keys))
            .intersection(visibleItems.map(\.id))
    }

    func bytes(of ids: Set<String>) -> Int64 {
        Nesting.bytes(ids, items: itemsByID, containers: containers)
    }

    /// The part of `bytes(of:)` that no other file shares.
    func sureBytes(of ids: Set<String>) -> Int64 {
        Nesting.bytes(ids, items: itemsByID, containers: containers, counting: \.sureBytes)
    }

    /// Selected ids that are still listed.
    var activeSelection: Set<String> {
        let visible = Set(visibleItems.map(\.id))
        return selected.intersection(visible)
    }

    func isCovered(_ id: String) -> Bool {
        containers[id]?.contains(where: selected.contains) ?? false
    }

    /// Fixed disk numbers for README screenshots (`--snapshot --demo`).
    func overrideDisk(total: Int64, available: Int64) {
        self.total = total
        self.available = available
    }

    func refreshDisk() {
        let s = Disk.status()
        if s.total != total { total = s.total }
        if s.available != available { available = s.available }
        let p = max(0, s.available - Disk.statfsFree())
        if p != purgeable { purgeable = p }
    }

    /// Notes which apps and tools are open, and counts snapshots. Cheap; runs when the panel opens and after a scan.
    func refreshSurroundings() {
        let apps = Running.apps()
        updateBusy(apps: apps, tools: runningTools)   // apps are known at once, tools take a moment
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let tools = DevTool.running()
            let count = Snapshots.count()
            DispatchQueue.main.async {
                guard let self else { return }
                if let tools { self.runningTools = tools }
                self.updateBusy(apps: apps, tools: self.runningTools)
                self.snapshots = count
            }
        }
    }

    private func updateBusy(apps: [Running.App], tools: Set<DevTool>) {
        busy = Running.owners(Array(itemsByID.values), apps: apps, tools: tools)
        if !userTouchedSelection { selected = recommendedIDs }
    }

    // MARK: Scanning

    func scan(background: Bool = false, completion: (() -> Void)? = nil) {
        guard !scanning, !cleaning else { return }
        scanning = true
        scanPhase = "Starting"
        scanFiles = 0
        scanBytes = 0
        userTouchedSelection = false
        cleanedIDs = []
        cleanedPaths = []
        let scanner = Scanner()
        self.scanner = scanner
        progressTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self, let s = self.scanner else { return }
            self.scanPhase = s.phase
            let p = s.progress
            self.scanFiles = p.files
            self.scanBytes = p.bytes
        }
        let roots = settings.extraRoots
        let qos: QualityOfService = background ? .utility : .userInitiated
        DispatchQueue.global(qos: background ? .utility : .userInitiated).async { [weak self] in
            let items = scanner.run(extraRoots: roots, qos: qos, incremental: background) { batch in self?.enqueue(batch) }
            DispatchQueue.main.async {
                self?.finishScan(items, scanner: scanner)
                completion?()
            }
        }
    }

    func cancelScan() {
        scanner?.cancelled = true
    }

    private func enqueue(_ batch: [CleanItem]) {
        guard !batch.isEmpty else { return }
        pendingLock.lock()
        pending += batch
        let schedule = !flushScheduled
        flushScheduled = true
        pendingLock.unlock()
        if schedule {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in self?.flush() }
        }
    }

    private func flush() {
        pendingLock.lock()
        let batch = pending
        pending.removeAll()
        flushScheduled = false
        pendingLock.unlock()
        guard scanning, !batch.isEmpty else { return }
        var dict = itemsByID
        for it in batch where it.sized && !wasCleaned(it) { dict[it.id] = it }
        itemsByID = dict
        containers = Nesting.containers(Array(dict.values))
    }

    private func finishScan(_ items: [CleanItem], scanner: Scanner) {
        progressTimer?.invalidate()
        progressTimer = nil
        flush()
        if !scanner.cancelled { load(items, timing: scanner.timing) }
        scanning = false
        self.scanner = nil
        let t = scanner.timing
        let summary = "scan \(scanner.cancelled ? "cancelled" : "done") in \(Fmt.duration(t.total)) (discovery \(Fmt.duration(t.discovery)), sizing \(Fmt.duration(t.sizing)), \(scanner.reused) trees from cache): \(items.count) items, \(scanner.progress.files) files, recommended \(Fmt.bytes(bytes(of: recommendedIDs)))"
        log.notice("\(summary, privacy: .public)")
    }

    /// Replaces the list with a finished scan.
    func load(_ items: [CleanItem], timing: Scanner.Timing?, persist: Bool = true) {
        var dict: [String: CleanItem] = [:]
        for it in items where !wasCleaned(it) { dict[it.id] = it }
        itemsByID = dict
        containers = Nesting.containers(Array(dict.values))
        lastScan = Date()
        lastTiming = timing
        if userTouchedSelection {
            selected = selected.filter { dict[$0] != nil }
        } else {
            selected = recommendedIDs
        }
        if persist {
            save()
            refreshSurroundings()
        }
    }

    // MARK: Selection

    func toggle(_ id: String) {
        userTouchedSelection = true
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
    }

    func selectRecommended() {
        userTouchedSelection = true
        selected = recommendedIDs
    }

    func selectNone() {
        userTouchedSelection = true
        selected = []
    }

    func ignore(_ id: String) {
        settings.ignored.insert(id)
        selected.remove(id)
    }

    // MARK: Cleaning

    /// Cleans the selection, or `explicit` ids (auto-clean) without touching what the user has selected.
    /// `precheck` runs right before each item is deleted; a non-nil reason skips it.
    /// `completion` gets the outcomes and the estimated bytes freed.
    func clean(ids explicit: Set<String>? = nil, precheck: (@Sendable (CleanItem) -> String?)? = nil,
               completion: (([Cleaner.Outcome], Int64) -> Void)? = nil) {
        let ids = explicit ?? activeSelection
        // Anything inside another selected item goes away with it.
        let targets = ids.compactMap { itemsByID[$0] }
            .filter { !(containers[$0.id]?.contains(where: ids.contains) ?? false) }
            .sorted { $0.bytes > $1.bytes }
        guard !targets.isEmpty else { return }
        let estimate = sureBytes(of: ids)
        // Worktrees living inside a deleted folder (e.g. Claude session temp) need `git worktree prune`.
        let deleted = targets.flatMap(\.paths)
        let worktreeRepos = Set(itemsByID.values.compactMap { item -> String? in
            guard case .worktree(let path, let common) = item.action,
                  deleted.contains(where: { path.hasPrefix($0 + "/") }) else { return nil }
            return common
        })
        cleaning = true
        banner = "Cleaning…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outcomes = Cleaner.shared.clean(targets, precheck: precheck) { done, count, title in
                DispatchQueue.main.async { self?.banner = "Cleaning \(done) of \(count): \(title)" }
            }
            // Worktrees that lived inside deleted folders (e.g. Claude session temp) leave stale git metadata.
            for common in worktreeRepos { Git.prune(commonDir: common) }
            DispatchQueue.main.async {
                self?.finishClean(outcomes, ids: ids, estimate: estimate)
                completion?(outcomes, estimate)
            }
        }
    }

    private func finishClean(_ outcomes: [Cleaner.Outcome], ids: Set<String>, estimate: Int64) {
        cleaning = false
        let done = Set(outcomes.filter(\.ok).map(\.id))
        cleanedIDs.formUnion(done)
        cleanedPaths += done.compactMap { itemsByID[$0]?.paths }.flatMap { $0 }
        var dict = itemsByID
        for id in dict.keys where done.contains(id) || (containers[id]?.contains(where: done.contains) ?? false) {
            dict.removeValue(forKey: id)
        }
        itemsByID = dict
        containers = Nesting.containers(Array(dict.values))
        selected.subtract(ids)
        let failures = outcomes.filter { !$0.ok }
        if failures.isEmpty {
            banner = "Freed about \(Fmt.bytes(estimate)). Big folders keep erasing in the background."
                + (snapshots > 0 ? " Time Machine snapshots may hold on to some of it for now." : "")
        } else {
            banner = "Cleaned \(done.count), \(failures.count) \(failures.allSatisfy(\.skipped) ? "skipped" : "failed"): \(failures[0].error ?? "unknown error")"
        }
        save()
        refreshDisk()
        for delay in [3.0, 10, 30, 90] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.refreshDisk() }
        }
    }
}
