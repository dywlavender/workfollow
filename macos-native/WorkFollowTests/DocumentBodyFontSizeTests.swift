import XCTest
@testable import WorkFollow

@MainActor
final class DocumentBodyFontSizeTests: XCTestCase {
    func testStoredValueIsClampedToTheSettingRange() {
        let key = EditorPreferences.bodyFontSizeKey
        let previous = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(previous, forKey: key) }
        UserDefaults.standard.set(40.0, forKey: key)
        XCTAssertEqual(EditorPreferences.bodyFontSize, EditorPreferences.bodyFontSizeRange.upperBound)
        UserDefaults.standard.set(8.0, forKey: EditorPreferences.bodyFontSizeKey)
        XCTAssertEqual(EditorPreferences.bodyFontSize, EditorPreferences.bodyFontSizeRange.lowerBound)
    }
}
