import XCTest
@testable import SpaceGuard

final class RunningTests: XCTestCase {
    private func item(_ path: String, rule: AutoCleanRule? = nil) -> CleanItem {
        var it = CleanItem(id: path, category: .appCache, title: path, safety: .safe, action: .remove([path]))
        it.paths = [path]
        it.autoClean = rule
        return it
    }

    private func isOpen(_ path: String, _ bundleID: String, _ names: String...) -> Bool {
        !Running.owners([item(path)], apps: [.init(bundleID: bundleID, names: names)], tools: []).isEmpty
    }

    func testMatchesCachesToOpenApps() {
        XCTAssertTrue(isOpen("/Users/x/Library/Caches/com.spotify.client", "com.spotify.client", "Spotify"))
        XCTAssertTrue(isOpen("/Users/x/Library/Caches/com.microsoft.VSCode.ShipIt", "com.microsoft.VSCode", "Code"))
        XCTAssertTrue(isOpen("/Users/x/Library/Application Support/Code/Cache", "com.microsoft.VSCode", "Code", "Visual Studio Code"))
        XCTAssertTrue(isOpen("/Users/x/Library/Caches/Google", "com.google.Chrome", "Google Chrome"))
        XCTAssertTrue(isOpen("/Users/x/Library/Caches/JetBrains/IntelliJIdea2024.3", "com.jetbrains.intellij", "IntelliJ IDEA"))
        XCTAssertTrue(isOpen("/Users/x/Library/Caches/Google/AndroidStudio2024.1", "com.google.android.studio", "Android Studio"))
    }

    func testLeavesOtherCachesAlone() {
        XCTAssertFalse(isOpen("/Users/x/Library/Caches/com.spotify.client", "com.spotify.clientele", "Other"))
        XCTAssertFalse(isOpen("/Users/x/Library/Caches/Google/AndroidStudio2024.1", "com.google.Chrome", "Google Chrome"))
        XCTAssertFalse(isOpen("/Users/x/code/spotify/node_modules", "com.spotify.client", "Spotify"))
    }

    func testRunningToolsOwnTheirCachesButNotBuildOutput() {
        let go = item("/Users/x/go/pkg/mod", rule: .init(tools: [.go]))
        let modules = item("/Users/x/code/a/node_modules", rule: .buildOutput([.node]))
        XCTAssertEqual(Array(Running.owners([go, modules], apps: [], tools: [.go, .node]).keys), [go.id])
    }

    func testCountsOnlyTimeMachineSnapshots() {
        let out = """
        Snapshots for disk /:
        com.apple.TimeMachine.2026-12-21-101010.local
        com.apple.TimeMachine.2026-12-21-111010.local
        com.apple.os.update-ABCDEF
        """
        XCTAssertEqual(Snapshots.count(in: out), 2)
    }
}
