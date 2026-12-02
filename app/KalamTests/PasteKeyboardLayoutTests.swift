import Carbon.HIToolbox
import XCTest
@testable import Kalam_test

@MainActor
final class PasteKeyboardLayoutTests: XCTestCase {
    func testUSUsesANSIKey() throws {
        let source = try keyboardLayout(id: "com.apple.keylayout.US")
        XCTAssertEqual(PasteKeyboardLayout.resolve(in: source), 9)
    }

    func testDvorakUsesItsVKey() throws {
        let source = try keyboardLayout(id: "com.apple.keylayout.Dvorak")
        XCTAssertEqual(PasteKeyboardLayout.resolve(in: source), 47)
    }

    func testDvorakQwertyCommandUsesCommandMapping() throws {
        let source = try keyboardLayout(id: "com.apple.keylayout.DVORAK-QWERTYCMD")
        XCTAssertEqual(PasteKeyboardLayout.resolve(in: source), 9)
    }

    func testUnavailableLayoutUsesANSIKey() {
        XCTAssertEqual(PasteKeyboardLayout.resolve(in: nil), 9)
    }

    func testCmdVChordUsesResolvedCodeForBothVEvents() throws {
        let source = try keyboardLayout(id: "com.apple.keylayout.Dvorak")
        let events = try XCTUnwrap(PasteService.cmdVEvents(keyCode: PasteKeyboardLayout.resolve(in: source)))
        let vEvents = events.dropFirst().dropLast()
        XCTAssertEqual(vEvents.map(\.type), [.keyDown, .keyUp])
        XCTAssertEqual(events.map { $0.getIntegerValueField(.keyboardEventKeycode) }, [55, 47, 47, 55])
        XCTAssertEqual(vEvents.map(\.flags), [.maskCommand, .maskCommand])
    }

    private func keyboardLayout(id: String) throws -> TISInputSource {
        // Include disabled layouts so the tests never need to enable or select one.
        let filter = [kTISPropertyInputSourceID as String: id] as CFDictionary
        let sources = TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource]
        let source = try XCTUnwrap(sources?.first, "Missing built-in keyboard layout \(id)")
        XCTAssertNotNil(TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData))
        return source
    }
}
