import XCTest
@testable import SpaceGuard

final class AutoCleanTests: XCTestCase {
    private let GB: Int64 = 1_000_000_000
    private let base = NSHomeDirectory() + "/sg-fixtures/proj"

    private func item(_ id: String, _ category: SpaceGuard.Category = .node, gb: Double = 1, age: Double? = 30,
                      safety: Safety = .safe, ageMatters: Bool = true, neverUsed: Bool = false, warning: String? = nil,
                      inUse: Bool = false, sized: Bool = true, action: CleanAction? = nil, paths: [String]? = nil) -> CleanItem {
        var it = CleanItem(id: id, category: category, title: id, safety: safety, action: action ?? .remove(paths ?? [base + "/\(id)"]))
        it.paths = paths ?? [base + "/\(id)"]
        it.bytes = Int64(gb * 1e9)
        it.lastUsed = age.map { Date().addingTimeInterval(-$0 * 86_400) }
        it.ageMatters = ageMatters
        it.neverUsed = neverUsed
        it.warning = warning
        it.inUse = inUse
        it.sized = sized
        return it
    }

    private func pick(_ items: [CleanItem], policy: AutoCleanPolicy = AutoCleanPolicy(), need: Int64 = 100_000_000_000) -> [String] {
        AutoClean.select(items, containers: Nesting.containers(items), policy: policy, need: need).map(\.id)
    }

    // MARK: eligibility

    func testOldSafeItemsAreSelected() {
        XCTAssertEqual(pick([item("a")]), ["a"])
    }

    func testSafeItemsNeedTwoDaysOfAgeUnlessAgeDoesNotMatter() {
        XCTAssertEqual(pick([item("fresh", age: 1)]), [])
        XCTAssertEqual(pick([item("global", age: 0, ageMatters: false)]), ["global"])
    }

    func testRebuildableIsExcludedByDefault() {
        XCTAssertEqual(pick([item("nm", safety: .rebuildable, neverUsed: true)]), [])
    }

    func testRebuildableNeedsTheOptInAnd21Days() {
        let on = AutoCleanPolicy(includeRebuildable: true)
        XCTAssertEqual(pick([item("old", age: 22, safety: .rebuildable)], policy: on), ["old"])
        XCTAssertEqual(pick([item("young", age: 20, safety: .rebuildable)], policy: on), [])
        XCTAssertEqual(pick([item("never", age: nil, safety: .rebuildable, neverUsed: true)], policy: on), ["never"])
    }

    func testCautionIsNeverSelected() {
        XCTAssertEqual(pick([item("c", age: 500, safety: .caution)], policy: AutoCleanPolicy(includeRebuildable: true)), [])
    }

    func testWarningsInUseUnsizedSmallAndIgnoredAreSkipped() {
        let items = [
            item("warn", warning: "uncommitted"), item("inuse", inUse: true), item("unsized", sized: false),
            item("tiny", gb: 0.01), item("ignored"), item("ok"),
        ]
        XCTAssertEqual(pick(items, policy: AutoCleanPolicy(ignored: ["ignored"])), ["ok"])
    }

    func testBusyCategoriesAreSkipped() {
        let items = [item("dd", .xcode), item("nm", .node)]
        XCTAssertEqual(pick(items, policy: AutoCleanPolicy(busyCategories: [.xcode])), ["nm"])
    }

    func testToolCommandsAndWorktreesAreNeverAutoCleaned() {
        let items = [
            item("brew", .homebrew, action: .command(["brew", "cleanup"])),
            item("wt", .worktree, action: .worktree(path: base + "/wt", commonDir: base + "/r/.git")),
            item("ok"),
        ]
        XCTAssertEqual(pick(items, policy: AutoCleanPolicy(includeRebuildable: true)), ["ok"])
    }

    func testPathsTheCleanerRefusesAreNeverSelected() {
        let home = NSHomeDirectory()
        let items = [item("lib", paths: [home + "/Library/Caches"]), item("ok", paths: [home + "/proj/.cache-x/deep"])]
        XCTAssertEqual(pick(items), ["ok"])
    }

    // MARK: how much

    func testNothingIsSelectedWhenNothingIsNeeded() {
        XCTAssertEqual(pick([item("a")], need: 0), [])
    }

    func testStopsOnceEnoughIsFreedBiggestPriorityFirst() {
        let items = [item("small", gb: 1), item("big", gb: 10), item("mid", gb: 5)]
        XCTAssertEqual(pick(items, need: 1 * GB), ["big"])
        XCTAssertEqual(pick(items, need: 10 * GB), ["big"])
        XCTAssertEqual(pick(items, need: 11 * GB), ["big", "mid"])
        XCTAssertEqual(pick(items, need: 16 * GB), ["big", "mid", "small"])
    }

    func testPerRunCapSkipsItemsThatWouldExceedIt() {
        let items = [item("huge", gb: 40), item("mid", gb: 8), item("small", gb: 3)]
        let policy = AutoCleanPolicy(maxBytesPerRun: 12 * GB)
        XCTAssertEqual(pick(items, policy: policy), ["mid", "small"])
    }

    func testNestedItemsAreNotDoubleCounted() {
        let outer = item("outer", gb: 10, paths: [base + "/.cache"])
        let inner = item("inner", gb: 4, paths: [base + "/.cache/sub"])
        let other = item("other", gb: 3, paths: [base + "/other"])
        XCTAssertEqual(pick([outer, inner, other], need: 12 * GB), ["outer", "other"])
    }

    // MARK: target

    func testTargetAimsAtQuarterAboveTheThreshold() {
        // threshold 20 GB -> aim for 25 GB free
        XCTAssertEqual(AutoClean.targetBytes(available: 15 * GB, lowSpaceGB: 20), 10 * GB)
        XCTAssertEqual(AutoClean.targetBytes(available: 30 * GB, lowSpaceGB: 20), 0)
    }

    // MARK: modes

    func testPreviewIsTheDefaultPolicyMode() {
        XCTAssertEqual(AutoCleanMode.allCases, [.off, .preview, .automatic])
    }
}

final class AlertsTests: XCTestCase {
    private func item(_ title: String, _ category: SpaceGuard.Category, _ gb: Double) -> CleanItem {
        var it = CleanItem(id: title, category: category, title: title, safety: .safe, action: .remove(["/Users/secret/proj/\(title)"]))
        it.paths = ["/Users/secret/proj/\(title)"]
        it.bytes = Int64(gb * 1e9)
        return it
    }

    func testLowSpaceAlertMatchesTheExistingWording() {
        let a = Alerts.lowSpace(level: .low, available: 18_000_000_000, recommended: 12_000_000_000)
        XCTAssertEqual(a.title, "Disk space low: 18.0 GB left")
        XCTAssertTrue(a.body.contains("12.0 GB"))
        let c = Alerts.lowSpace(level: .critical, available: 1_500_000_000, recommended: 0)
        XCTAssertEqual(c.title, "Disk almost full: 1.5 GB left")
        XCTAssertGreaterThan(c.priority, a.priority)
    }

    func testPreviewSaysItWouldFreeAndNamesCategoriesButNoPaths() {
        let a = Alerts.preview(items: [item("DerivedData", .xcode, 8), item("npm", .node, 4)], freed: 12_000_000_000, available: 15_000_000_000)
        XCTAssertTrue(a.title.contains("Would free"))
        XCTAssertTrue(a.body.contains("Xcode"))
        XCTAssertTrue(a.body.contains("Node"))
        XCTAssertFalse(a.body.contains("/Users"))
        XCTAssertFalse(a.body.contains("secret"))
    }

    func testCleanedAlertReportsFreedSpaceAndFailures() {
        let ok = Alerts.cleaned(items: [item("a", .node, 3)], freed: 3_000_000_000, failures: 0)
        XCTAssertTrue(ok.title.contains("Freed"))
        XCTAssertFalse(ok.body.contains("/Users"))
        let bad = Alerts.cleaned(items: [item("a", .node, 3)], freed: 3_000_000_000, failures: 2)
        XCTAssertTrue(bad.body.contains("2 failed"))
    }
}

final class AuditLogTests: XCTestCase {
    func testAppendsTimestampedLinesAndCreatesTheFolder() throws {
        let dir = NSTemporaryDirectory() + "sg-audit-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let url = URL(fileURLWithPath: dir + "/logs/auto-clean.log")
        AuditLog.append(["would clean /a/b", "would clean /c"], to: url, now: Date(timeIntervalSince1970: 0))
        AuditLog.append(["cleaned /d"], to: url, now: Date(timeIntervalSince1970: 60))
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 3)
        XCTAssertTrue(lines[0].hasPrefix("1970-01-01T00:00:00Z"))
        XCTAssertTrue(lines[0].hasSuffix("would clean /a/b"))
        XCTAssertTrue(lines[2].hasPrefix("1970-01-01T00:01:00Z"))
    }
}
