import AppKit
import XCTest
@testable import MediaGrabber

final class NativeAppearanceTests: XCTestCase {
    func testSavedAppearanceRestoresTheRequestedAppKitStyle() {
        XCTAssertEqual(NativeAppearance(savedValue: "light").appearanceName, .aqua)
        XCTAssertEqual(NativeAppearance(savedValue: "dark").appearanceName, .darkAqua)
    }

    func testSystemAndUnknownPreferenceDoNotPinAnAppearance() {
        for saved in ["system", "", "unsupported"] {
            XCTAssertEqual(NativeAppearance(savedValue: saved), .system)
            XCTAssertNil(NativeAppearance(savedValue: saved).appearanceName)
        }
    }

    @MainActor
    func testSystemRemovesTheAppOverrideAfterSwitchingAppearance() async {
        let app = NSApplication.shared
        let previous = app.appearance
        defer { app.appearance = previous }

        NativeAppearance.dark.apply()
        XCTAssertEqual(app.appearance?.name, .darkAqua)
        NativeAppearance.light.apply()
        XCTAssertEqual(app.appearance?.name, .aqua)
        NativeAppearance.system.apply()
        XCTAssertNil(app.appearance)
    }
}
