import XCTest
@testable import SpaceGuard

final class MemorySecrets: SecretStore {
    var values: [String: String] = [:]
    func get(_ key: String) -> String? { values[key] }
    func set(_ value: String?, for key: String) { values[key] = value }
}

final class SettingsTests: XCTestCase {
    private func fresh() -> (UserDefaults, MemorySecrets) {
        let name = "spaceguard-tests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return (d, MemorySecrets())
    }

    func testAutoCleanDefaultsToPreviewAndSafeTierOnly() {
        let (d, s) = fresh()
        let settings = Settings(defaults: d, secrets: s)
        XCTAssertEqual(settings.autoCleanMode, .preview)
        XCTAssertFalse(settings.autoCleanRebuildable)
    }

    func testNtfyIsOffByDefaultWithARandomTopic() {
        let (d, s) = fresh()
        let settings = Settings(defaults: d, secrets: s)
        XCTAssertFalse(settings.ntfyEnabled)
        XCTAssertEqual(settings.ntfyServer, "https://ntfy.sh")
        XCTAssertTrue(settings.ntfyTopic.hasPrefix("spaceguard-"))
        XCTAssertGreaterThanOrEqual(settings.ntfyTopic.count, "spaceguard-".count + 12)
        XCTAssertNil(settings.ntfyConfig, "disabled means no config")
    }

    func testTopicIsPersistedAndUniquePerInstall() {
        let (d, s) = fresh()
        let first = Settings(defaults: d, secrets: s).ntfyTopic
        XCTAssertEqual(Settings(defaults: d, secrets: s).ntfyTopic, first)
        let (d2, s2) = fresh()
        XCTAssertNotEqual(Settings(defaults: d2, secrets: s2).ntfyTopic, first)
    }

    func testConfigWhenEnabledCarriesTheKeychainToken() {
        let (d, s) = fresh()
        let settings = Settings(defaults: d, secrets: s)
        settings.ntfyEnabled = true
        settings.ntfyToken = "tk_abc"
        XCTAssertEqual(settings.ntfyConfig?.token, "tk_abc")
        XCTAssertEqual(s.values["ntfyToken"], "tk_abc")
        XCTAssertNil(d.string(forKey: "ntfyToken"), "the token must not land in UserDefaults")
        XCTAssertEqual(Settings(defaults: d, secrets: s).ntfyToken, "tk_abc")
    }

    func testConfigIsNilWhenTheTopicIsInvalid() {
        let (d, s) = fresh()
        let settings = Settings(defaults: d, secrets: s)
        settings.ntfyEnabled = true
        settings.ntfyTopic = "bad topic"
        XCTAssertNil(settings.ntfyConfig)
    }

    func testChoicesPersist() {
        let (d, s) = fresh()
        let a = Settings(defaults: d, secrets: s)
        a.autoCleanMode = .automatic
        a.autoCleanRebuildable = true
        let b = Settings(defaults: d, secrets: s)
        XCTAssertEqual(b.autoCleanMode, .automatic)
        XCTAssertTrue(b.autoCleanRebuildable)
    }
}
