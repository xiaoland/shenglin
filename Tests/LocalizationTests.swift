import Foundation
import Observation
@testable import ShenglinCore
import XCTest

final class LocalizationTests: XCTestCase {
    func testSelectedLanguageUpdatesReadersAndSurvivesRelaunch() throws {
        let suite = "LanguageTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = LanguageSettings(defaults: defaults)
        XCTAssertEqual(settings.selection, .system)
        for (language, title) in [(AppLanguage.traditional, "語言"), (.english, "Language"), (.simplified, "语言")] {
            let changed = expectation(description: "Language change")
            withObservationTracking {
                _ = settings.selection.string("Language")
            } onChange: {
                changed.fulfill()
            }
            settings.selection = language
            wait(for: [changed], timeout: 1)
            XCTAssertEqual(settings.selection.string("Language"), title)
            let reopened = LanguageSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
            XCTAssertEqual(reopened.selection, language)
        }
        settings.selection = .system
        XCTAssertEqual(LanguageSettings(defaults: defaults).selection, .system)
    }
}
