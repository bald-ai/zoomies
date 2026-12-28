import AppKit
import Carbon
import XCTest
@testable import Zoomies

@MainActor
final class ShortcutRecorderContractTests: XCTestCase {
    func testDetachedRecorderCanEnterAndCancelRecordingWithoutWindowActivation() throws {
        let view = ShortcutRecorderView()
        XCTAssertNil(view.window)
        try click(view)
        XCTAssertTrue(view.isRecordingShortcut)
        view.keyDown(with: try key(UInt16(kVK_Escape)))
        XCTAssertFalse(view.isRecordingShortcut)
        XCTAssertNil(view.recordedShortcut)
    }

    func testSpaceOrReturnStartsRecordingSoTheRecorderNeedsNoMouse() throws {
        for code in [kVK_Space, kVK_Return, kVK_ANSI_KeypadEnter] {
            let view = TestSupport.swallowingUnhandledKeys(ShortcutRecorderView())
            view.keyDown(with: try key(UInt16(code), flags: .command))
            XCTAssertFalse(view.isRecordingShortcut, "Modified keys do not start recording")
            view.keyDown(with: try key(UInt16(code)))
            XCTAssertTrue(view.isRecordingShortcut)
            view.keyDown(with: try key(UInt16(kVK_Escape)))
            XCTAssertFalse(view.isRecordingShortcut)
            XCTAssertNil(view.recordedShortcut)
        }
    }

    private func key(_ code: UInt16, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                      windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                                      isARepeat: false, keyCode: code))
    }
    private func click(_ view: ShortcutRecorderView) throws {
        view.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero,
            modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 0)))
    }
    private func bitmap(_ view: NSView) throws -> Data {
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 200, pixelsHigh: 30,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep))
        view.draw(view.bounds)
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    func testShortcutRecordingRejectsInvalidKeysAcceptsModifiedKeyAndCancelsWithoutChange() throws {
        _ = NSApplication.shared
        let view = ShortcutRecorderView(frame: NSRect(x: 0, y: 0, width: 200, height: 30))
        var focused = 0
        var rejected = 0
        var changes: [ShortcutRecorderView.RecordedShortcut] = []
        view.requestFocus = { control in XCTAssertTrue(control === view); focused += 1 }
        view.rejectKey = { rejected += 1 }
        view.onChange = { changes.append($0) }
        let empty = try bitmap(view)
        try click(view)
        XCTAssertEqual(focused, 1)
        XCTAssertTrue(view.isRecordingShortcut)
        XCTAssertNotEqual(try bitmap(view), empty)
        view.keyDown(with: try key(UInt16(kVK_ANSI_A)))
        view.keyDown(with: try key(255, flags: .command))
        XCTAssertEqual(rejected, 2)
        XCTAssertTrue(changes.isEmpty)
        XCTAssertTrue(view.isRecordingShortcut)
        view.keyDown(with: try key(UInt16(kVK_ANSI_4), flags: [.option, .shift]))
        XCTAssertFalse(view.isRecordingShortcut)
        XCTAssertEqual(changes.count, 1)
        XCTAssertEqual(changes.first?.keyCode, UInt32(kVK_ANSI_4))
        XCTAssertEqual(changes.first?.carbonFlags, UInt32(optionKey | shiftKey))
        XCTAssertEqual(view.recordedShortcut?.keyCode, UInt32(kVK_ANSI_4))
        let saved = try bitmap(view)
        XCTAssertNotEqual(saved, empty)
        try click(view)
        view.keyDown(with: try key(UInt16(kVK_Escape)))
        XCTAssertFalse(view.isRecordingShortcut)
        XCTAssertEqual(changes.count, 1)
        XCTAssertEqual(try bitmap(view), saved)
        try click(view)
        _ = view.resignFirstResponder()
        XCTAssertFalse(view.isRecordingShortcut)
        XCTAssertEqual(changes.count, 1)
    }

    func testClosingOrLeavingTheWindowEndsRecordingSoGlobalShortcutsWorkAgain() throws {
        _ = NSApplication.shared
        for name in [NSWindow.willCloseNotification, NSWindow.didResignKeyNotification] {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100), styleMask: [.titled, .closable],
                                  backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            let view = ShortcutRecorderView(frame: NSRect(x: 0, y: 0, width: 200, height: 30))
            view.requestFocus = { _ in }
            window.contentView?.addSubview(view)
            var changes = 0
            view.onChange = { _ in changes += 1 }
            try click(view)
            XCTAssertTrue(view.isRecordingShortcut)
            if name == NSWindow.willCloseNotification { window.close() } else { NotificationCenter.default.post(name: name, object: window) }
            XCTAssertFalse(view.isRecordingShortcut, name.rawValue)
            XCTAssertEqual(changes, 0)
            // Another window closing has nothing to do with this recorder.
            try click(view)
            NotificationCenter.default.post(name: name, object: NSWindow())
            XCTAssertTrue(view.isRecordingShortcut)
        }
    }

    func testCapsLockIsStrippedFromRecordedModifiersAndBareKeyWithCapsLockIsRejected() throws {
        let view = ShortcutRecorderView(frame: NSRect(x: 0, y: 0, width: 200, height: 30))
        var rejected = 0
        var changes: [ShortcutRecorderView.RecordedShortcut] = []
        view.rejectKey = { rejected += 1 }
        view.onChange = { changes.append($0) }

        try click(view)
        XCTAssertTrue(view.isRecordingShortcut)

        // Bare letter with Caps Lock active must be rejected.
        view.keyDown(with: try key(UInt16(kVK_ANSI_A), flags: [.capsLock]))
        XCTAssertEqual(rejected, 1)
        XCTAssertTrue(changes.isEmpty)
        XCTAssertTrue(view.isRecordingShortcut)
        XCTAssertNil(view.recordedShortcut)

        // Real modifier + Caps Lock must record cleanly without alphaLock.
        view.keyDown(with: try key(UInt16(kVK_ANSI_4), flags: [.option, .shift, .capsLock]))
        XCTAssertEqual(rejected, 1)
        XCTAssertFalse(view.isRecordingShortcut)
        XCTAssertEqual(changes.count, 1)
        XCTAssertEqual(changes.first?.keyCode, UInt32(kVK_ANSI_4))
        XCTAssertEqual(changes.first?.carbonFlags, UInt32(optionKey | shiftKey))
        XCTAssertEqual((changes.first?.carbonFlags ?? 0) & UInt32(alphaLock), 0)
    }
}
