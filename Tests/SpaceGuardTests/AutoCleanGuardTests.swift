import XCTest
@testable import SpaceGuard

/// Real folders and real git repositories in a throwaway directory.
final class AutoCleanGuardTests: XCTestCase {
    private var root = ""

    override func setUpWithError() throws {
        root = (NSTemporaryDirectory() as NSString).appendingPathComponent("sg-guard-\(UUID().uuidString)")
        try sh("mkdir -p '\(root)/cache/a/b' && echo x > '\(root)/cache/a/b/f' && mkdir '\(root)/repo' && cd '\(root)/repo' && git init -q && \(commit) --allow-empty -m init")
    }

    override func tearDown() {
        Shell.run("/bin/sh", ["-c", "chmod -R u+rwx '\(root)'; rm -rf '\(root)'"])
    }

    private let commit = "git -c user.email=t@t -c user.name=t commit -q"

    private func sh(_ command: String) throws {
        let r = Shell.run("/bin/sh", ["-c", command])
        guard r.ok else { throw NSError(domain: "sh: \(r.err)", code: Int(r.code)) }
    }

    private func check(_ path: String = "cache", rule: AutoCleanRule = AutoCleanRule(tools: []), age: Double? = nil) -> String? {
        AutoCleanGuard.contentRefusal([root + "/" + path], rule: rule, requiredAgeDays: age)
    }

    func testPlainCacheMayGo() {
        XCTAssertNil(check())
    }

    func testWorktreeInsideIsFound() throws {
        try sh("cd '\(root)/repo' && git worktree add -q -b w '\(root)/cache/a/wt'")
        XCTAssertNotNil(check())
        XCTAssertNotNil(check(rule: AutoCleanRule(tools: [], toolClones: ["a"])), "a worktree isn't one of the tool's own clones")
    }

    func testCloneInsideIsFoundUnlessTheToolMadeIt() throws {
        try sh("mkdir -p '\(root)/cache/SourcePackages/checkouts' && git clone -q '\(root)/repo' '\(root)/cache/SourcePackages/checkouts/dep'")
        XCTAssertNotNil(check())
        XCTAssertNil(check(rule: AutoCleanRule(tools: [], toolClones: ["SourcePackages"])))
        try sh("git clone -q '\(root)/repo' '\(root)/cache/mine'")
        XCTAssertNotNil(check(rule: AutoCleanRule(tools: [], toolClones: ["SourcePackages"])))
    }

    func testSubmoduleOfAToolCloneMayGo() throws {
        try sh("cd '\(root)/repo' && git -c protocol.file.allow=always submodule --quiet add '\(root)/repo' sub && \(commit) -m sub")
        try sh("git -c protocol.file.allow=always clone -q --recurse-submodules '\(root)/repo' '\(root)/cache/SourcePackages/dep'")
        XCTAssertTrue(FS.exists(root + "/cache/SourcePackages/dep/sub/.git"))
        XCTAssertNil(check(rule: AutoCleanRule(tools: [], toolClones: ["SourcePackages"])))
    }

    func testRecentUseIsNoticed() throws {
        XCTAssertNotNil(check(age: 2))
        try sh("touch -t 202001010000 '\(root)/cache/a/b/f'")
        XCTAssertNil(check(age: 2))
    }

    func testUnreadableFoldersAreLeftAlone() throws {
        try XCTSkipIf(getuid() == 0, "root can read everything")
        try sh("chmod 000 '\(root)/cache/a/b'")
        XCTAssertNotNil(check())
    }

    func testBuildOutputMustBeIgnoredAndUntracked() throws {
        let rule = AutoCleanRule.buildOutput([])
        try sh("cd '\(root)/repo' && mkdir build && echo x > build/f && touch -t 202001010000 build/f")
        XCTAssertNotNil(check("repo/build", rule: rule), "not ignored")
        try sh("cd '\(root)/repo' && echo 'build/' > .gitignore")
        XCTAssertNil(check("repo/build", rule: rule, age: 21))
        try sh("cd '\(root)/repo' && git add -f build/f")
        XCTAssertNotNil(check("repo/build", rule: rule), "tracked")
        XCTAssertNotNil(check("cache/a", rule: rule), "outside any repository")
    }

    func testItemsNeedARuleAndAnIdleKnownTool() {
        var it = CleanItem(id: "c", category: .node, title: "c", safety: .safe, action: .remove([root + "/cache"]))
        XCTAssertNotNil(AutoCleanGuard.refusal(it, requiredAgeDays: nil, running: []))
        it.autoClean = AutoCleanRule(tools: [.jsPackages])
        XCTAssertNil(AutoCleanGuard.refusal(it, requiredAgeDays: nil, running: [.go]))
        XCTAssertNotNil(AutoCleanGuard.refusal(it, requiredAgeDays: nil, running: [.jsPackages]))
        XCTAssertNotNil(AutoCleanGuard.refusal(it, requiredAgeDays: nil, running: nil))
    }

    func testCleanerSkipsWhatThePrecheckTurnsDown() {
        let it = CleanItem(id: "c", category: .node, title: "c", safety: .safe, action: .remove([root + "/cache"]))
        let out = Cleaner.shared.clean([it], precheck: { _ in "no" }) { _, _, _ in }
        XCTAssertEqual(out.map(\.skipped), [true])
        XCTAssertTrue(FS.exists(root + "/cache/a/b/f"))
    }
}

final class DevToolTests: XCTestCase {
    private func running(_ command: String) -> Set<DevTool> {
        DevTool.running(executables: [], commands: [command])
    }

    func testRecognisesToolsHoweverTheyAreStarted() {
        XCTAssertTrue(running("npm install left-pad").contains(.jsPackages))
        XCTAssertTrue(running("node --no-warnings /opt/homebrew/bin/npm-cli.js ci").contains(.jsPackages))
        XCTAssertTrue(running("/usr/bin/python3 -m pip install x").contains(.pip))
        XCTAssertTrue(running("/usr/local/bin/pip3.12 install x").contains(.pip))
        XCTAssertTrue(running("/bin/bash -p /opt/homebrew/Library/Homebrew/brew.sh upgrade").contains(.homebrew))
        XCTAssertTrue(running("/usr/bin/java -Xmx2g -cp /x/gradle-launcher-8.jar org.gradle.launcher.daemon.bootstrap.GradleDaemon 8.5").contains(.gradle))
        XCTAssertTrue(DevTool.running(executables: ["/Applications/Xcode 16.app/Contents/MacOS/Xcode"], commands: []).contains(.xcode))
        XCTAssertTrue(DevTool.running(executables: ["/Applications/Android Studio.app/Contents/MacOS/studio"], commands: []).contains(.gradle))
    }

    func testUnrelatedProcessesDoNotCount() {
        XCTAssertEqual(running("/usr/sbin/cfprefsd agent"), [])
        XCTAssertFalse(running("node server.js").contains(.jsPackages))
    }

    func testReadsTheRealProcessList() {
        XCTAssertNotNil(DevTool.running())
    }
}

final class AllowlistTests: XCTestCase {
    private func location(_ path: String) -> Providers.Loc? { Providers.locations.first { $0.path == path } }

    /// Caches that can hold something only this Mac has, or that running programs live in.
    func testRiskyCachesStayOffTheList() {
        for path in [".m2/repository", "Library/Caches/pypoetry", ".npm/_npx", ".cache/huggingface", ".pub-cache",
                     "Library/Developer/XCTestDevices", "miniconda3/pkgs"] {
            XCTAssertNotNil(location(path), path)
            XCTAssertNil(location(path)?.autoClean, path)
        }
    }

    func testEveryAllowedLocationIsSafeAndNamesItsTools() {
        let allowed = Providers.locations.filter { $0.autoClean != nil }
        XCTAssertFalse(allowed.isEmpty)
        for loc in allowed {
            XCTAssertEqual(loc.safety, .safe, loc.path)
            XCTAssertFalse(loc.autoClean!.tools.isEmpty, loc.path)
            XCTAssertFalse(loc.autoClean!.optIn, loc.path)
        }
    }

    func testBuildOutputIsAlwaysOptIn() {
        let nm = ArtifactRules.match(name: "node_modules", markers: [], path: "/x/node_modules")
        let target = ArtifactRules.match(name: "target", markers: ["Cargo.toml"], path: "/x/target")
        XCTAssertEqual(nm?.autoClean?.optIn, true)
        XCTAssertEqual(target?.autoClean?.optIn, true)
        XCTAssertNil(ArtifactRules.match(name: "vendor", markers: ["composer.json"], path: "/x/vendor")?.autoClean)
    }

    /// Scans saved by older versions have no rule and must still load.
    func testItemsSavedWithoutARuleStillDecode() throws {
        let item = CleanItem(id: "a", category: .node, title: "a", safety: .safe, action: .remove(["/a"]))
        let data = try JSONEncoder().encode(item)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("autoClean"))
        XCTAssertNil(try JSONDecoder().decode(CleanItem.self, from: data).autoClean)
    }
}
