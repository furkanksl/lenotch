import XCTest
@testable import Lenotch

@MainActor
final class AssistantVoicePreferencesTests: XCTestCase {
    func testVoicePreferencesDefaultToManualSendAndTwoSeconds() throws {
        try withDefaults { defaults in
            let preferences = AssistantPreferences(defaults: defaults)

            XCTAssertFalse(preferences.sendAfterPause)
            XCTAssertEqual(preferences.silenceDuration, 2)
        }
    }

    func testVoicePreferencesPersistWithoutLosingDurationWhenDisabled() throws {
        try withDefaults { defaults in
            let preferences = AssistantPreferences(defaults: defaults)
            preferences.sendAfterPause = true
            preferences.silenceDuration = 3.5

            let enabled = AssistantPreferences(defaults: defaults)
            XCTAssertTrue(enabled.sendAfterPause)
            XCTAssertEqual(enabled.silenceDuration, 3.5)

            enabled.sendAfterPause = false
            let disabled = AssistantPreferences(defaults: defaults)
            XCTAssertFalse(disabled.sendAfterPause)
            XCTAssertEqual(disabled.silenceDuration, 3.5)

            disabled.sendAfterPause = true
            XCTAssertEqual(disabled.silenceDuration, 3.5)
        }
    }

    func testSettingDurationClampsAndRoundsToHalfSeconds() throws {
        try withDefaults { defaults in
            let preferences = AssistantPreferences(defaults: defaults)
            let cases: [(Double, Double)] = [(-1, 1), (2.74, 2.5), (2.76, 3), (10, 5), (.nan, 2), (.infinity, 2)]

            for (input, expected) in cases {
                preferences.silenceDuration = input
                XCTAssertEqual(preferences.silenceDuration, expected, "Input: \(input)")
                XCTAssertEqual(defaults.double(forKey: AssistantPreferences.Key.silenceDuration), expected)
            }
        }
    }

    func testLoadingDurationNormalizesValuesAlreadyInDefaults() throws {
        try withDefaults { defaults in
            let key = AssistantPreferences.Key.silenceDuration
            let cases: [(Any, Double)] = [(0.5, 1), (3.7, 3.5), (7, 5), (Double.nan, 2), ("invalid", 2)]

            for (input, expected) in cases {
                defaults.set(input, forKey: key)
                XCTAssertEqual(AssistantPreferences(defaults: defaults).silenceDuration, expected, "Stored: \(input)")
            }
        }
    }

    private func withDefaults(_ body: (UserDefaults) -> Void) throws {
        let suite = "lenotch.test.assistant.voice.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        body(defaults)
    }
}
