import XCTest
@testable import SpaceGuard

/// Measures real files, including APFS clones.
final class SizerTests: XCTestCase {
    private var root = ""
    private let MB: Int64 = 1_048_576

    override func setUpWithError() throws {
        root = (NSTemporaryDirectory() as NSString).appendingPathComponent("sg-sizer-\(UUID().uuidString)")
        try sh("mkdir -p '\(root)/a/sub' '\(root)/b' && dd if=/dev/urandom of='\(root)/a/sub/plain' bs=1048576 count=8 2>/dev/null")
    }

    override func tearDown() {
        Shell.run("/bin/sh", ["-c", "chmod -R u+rwx '\(root)'; rm -rf '\(root)'"])
    }

    private func sh(_ command: String) throws {
        let r = Shell.run("/bin/sh", ["-c", command])
        guard r.ok else { throw NSError(domain: "sh: \(r.err)", code: Int(r.code)) }
    }

    private func measure(_ folder: String) -> SizeResult {
        Sizer(roots: [root + "/" + folder]).run(threads: 2, qos: .userInitiated)[0]
    }

    func testOrdinaryFilesAreFullyFreed() {
        let r = measure("a")
        XCTAssertGreaterThanOrEqual(r.bytes, 8 * MB)
        XCTAssertEqual(r.files, 1)
        XCTAssertEqual(r.shared, 0)
        XCTAssertEqual(r.unreadable, 0)
    }

    func testClonedFilesAreReportedAsShared() throws {
        try sh("cp -c '\(root)/a/sub/plain' '\(root)/b/clone' && sync")
        for folder in ["a", "b"] {
            let r = measure(folder)
            XCTAssertGreaterThanOrEqual(r.bytes, 8 * MB, folder)
            XCTAssertGreaterThanOrEqual(r.shared, 7 * MB, folder)
            XCTAssertLessThanOrEqual(r.shared, r.bytes, folder)
        }
    }

    func testUnreadableFoldersAreCounted() throws {
        try XCTSkipIf(getuid() == 0, "root can read everything")
        try sh("chmod 000 '\(root)/a/sub'")
        XCTAssertEqual(measure("a").unreadable, 1)
    }
}
