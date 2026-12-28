import XCTest
import AppKit
import Carbon
@testable import Zoomies

final class EditorCanvasViewTests: XCTestCase {
    func testCompositeChoosesLargestBitmapRepresentationWithoutChangingPointSize() throws {
        let image = NSImage(size: NSSize(width: 20, height: 10))
        for size in [NSSize(width: 10, height: 5), NSSize(width: 40, height: 20)] {
            let rep = try XCTUnwrap(ImageSafety.makeBitmapRep(pixelsWide: Int(size.width), pixelsHigh: Int(size.height)))
            rep.size = image.size
            image.addRepresentation(rep)
        }
        let drawing = EditorDrawing(baseImage: image, baseImageOrigin: .zero, items: [])
        let output = EditorImageRenderer.compositeImage(of: drawing, croppingTo: CGRect(origin: .zero, size: image.size))
        let rep = try XCTUnwrap(output.representations.compactMap { $0 as? NSBitmapImageRep }.first)
        XCTAssertEqual(rep.pixelsWide, 40)
        XCTAssertEqual(rep.pixelsHigh, 20)
        XCTAssertEqual(output.size, image.size)
    }

    private final class MagnificationEvent: NSEvent {
        var amount: CGFloat = 0
        override var magnification: CGFloat { amount }
        override var type: NSEvent.EventType { .magnify }
    }

    func testSyntheticMagnificationRequestsOnlyDirectionalZoom() {
        let canvas = EditorCanvasView(image: TestSupport.solidImage())
        let event = MagnificationEvent()
        var commands: [String] = []
        canvas.onKeyCommand = {
            switch $0 {
            case .zoomIn: commands.append("in")
            case .zoomOut: commands.append("out")
            default: XCTFail("Unexpected gesture command")
            }
        }
        for amount: CGFloat in [0, 0.1, -0.1] { event.amount = amount; canvas.magnify(with: event) }
        XCTAssertEqual(commands, ["in", "out"])
    }

    func testEmptyEditOfExistingTextRestoresOriginalAndMarkerDeletionCanBeUndone() throws {
        let png = try TestSupport.solidImagePNGData(width: 100, height: 80)
        let item = EditorCanvasState.Item.text(.init(text: "Keep", origin: .init(NSPoint(x: 30, y: 30)), color: .init(.red), fontSize: 20))
        let canvas = EditorCanvasView(image: TestSupport.solidImage(width: 100, height: 80),
                                      initialState: EditorCanvasState(baseImagePNG: png, items: [item]))
        canvas.setTool(.text)
        canvas.mouseDown(with: try mouseEvent(type: .leftMouseDown, canvas: canvas, location: NSPoint(x: 40, y: 40), clickCount: 2))
        let editor = try XCTUnwrap(canvas.subviews.compactMap { $0 as? NSTextView }.first)
        editor.string = "  \n"
        canvas.textDidEndEditing(Notification(name: NSText.didEndEditingNotification))
        XCTAssertEqual(canvas.editableState()?.items, [item])
        canvas.setTool(.marker)
        canvas.mouseDown(with: try mouseEvent(type: .leftMouseDown, canvas: canvas, location: NSPoint(x: 150, y: 100)))
        let placed = try XCTUnwrap(canvas.editableState()).items
        XCTAssertEqual(placed.count, 2)
        canvas.keyDown(with: try keyEvent(keyCode: 51))
        XCTAssertEqual(canvas.editableState()?.items, [item])
        canvas.undo()
        XCTAssertEqual(canvas.editableState()?.items, placed)
    }

    private struct Probe { let name: String; let x: Int; let y: Int; let color: NSColor }

    /// Builds an image with four distinct quadrant colors using top-left pixel
    /// indexing (matching NSBitmapImageRep's setColor/colorAt convention).
    private func quadrantImage(width: Int, height: Int) -> (NSImage, [Probe]) {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                   pixelsWide: width, pixelsHigh: height,
                                   bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        let red = NSColor(deviceRed: 1, green: 0, blue: 0, alpha: 1)
        let green = NSColor(deviceRed: 0, green: 1, blue: 0, alpha: 1)
        let blue = NSColor(deviceRed: 0, green: 0, blue: 1, alpha: 1)
        let yellow = NSColor(deviceRed: 1, green: 1, blue: 0, alpha: 1)
        for y in 0..<height {
            for x in 0..<width {
                let c: NSColor
                if x < width / 2 && y < height / 2 { c = red }
                else if x >= width / 2 && y < height / 2 { c = green }
                else if x < width / 2 && y >= height / 2 { c = blue }
                else { c = yellow }
                rep.setColor(c, atX: x, y: y)
            }
        }
        let img = NSImage(size: NSSize(width: width, height: height))
        img.addRepresentation(rep)
        let probes = [
            Probe(name: "top-left", x: width / 4, y: height / 4, color: red),
            Probe(name: "top-right", x: 3 * width / 4, y: height / 4, color: green),
            Probe(name: "bottom-left", x: width / 4, y: 3 * height / 4, color: blue),
            Probe(name: "bottom-right", x: 3 * width / 4, y: 3 * height / 4, color: yellow)
        ]
        return (img, probes)
    }

    private func outputRep(_ image: NSImage) throws -> NSBitmapImageRep {
        try XCTUnwrap(image.representations.compactMap { $0 as? NSBitmapImageRep }.first)
    }

    private func keyEvent(keyCode: UInt16,
                          modifierFlags: NSEvent.ModifierFlags = [],
                          characters: String = "") throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown,
                                       location: .zero,
                                       modifierFlags: modifierFlags,
                                       timestamp: 0,
                                       windowNumber: 0,
                                       context: nil,
                                       characters: characters,
                                       charactersIgnoringModifiers: characters.lowercased(),
                                       isARepeat: false,
                                       keyCode: keyCode))
    }

    private func mouseEvent(type: NSEvent.EventType,
                            canvas: EditorCanvasView,
                            location: NSPoint,
                            clickCount: Int = 1) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type,
                                        location: canvas.convert(location, to: nil),
                                        modifierFlags: [],
                                        timestamp: 0,
                                        windowNumber: 0,
                                        context: nil,
                                        eventNumber: 0,
                                        clickCount: clickCount,
                                        pressure: 0))
    }

    func testClickOutsideTextReturnsToPenAndKeepsTypedContent() throws {
        for typed in ["", "Keep this"] {
            let canvas = EditorCanvasView(image: TestSupport.solidImage(width: 600, height: 400))
            canvas.setTool(.text)
            canvas.mouseDown(with: try mouseEvent(type: .leftMouseDown, canvas: canvas, location: NSPoint(x: 40, y: 40)))
            let editor = try XCTUnwrap(canvas.subviews.compactMap { $0 as? NSTextView }.first)
            editor.string = typed
            var selectedPen = false
            canvas.onKeyCommand = { if case .selectTool(.pen) = $0 { selectedPen = true } }
            let outside = NSPoint(x: 400, y: 300)
            canvas.mouseDown(with: try mouseEvent(type: .leftMouseDown, canvas: canvas, location: outside))
            canvas.mouseUp(with: try mouseEvent(type: .leftMouseUp, canvas: canvas, location: outside))
            XCTAssertTrue(selectedPen, "Toolbar should return to pen")
            XCTAssertFalse(canvas.subviews.contains { $0 is NSTextView })
            let items = try XCTUnwrap(canvas.editableState()).items
            XCTAssertEqual(items.count, typed.isEmpty ? 0 : 1, "Dismissal must not place another text box or pen stroke")
            if !typed.isEmpty, case .text(let saved) = items.first { XCTAssertEqual(saved.text, typed) }
        }
    }

    func testClickOutsideEmptyTextAfterFocusCommitStillReturnsToPen() throws {
        let canvas = EditorCanvasView(image: TestSupport.solidImage(width: 600, height: 400))
        canvas.setTool(.text)
        canvas.mouseDown(with: try mouseEvent(type: .leftMouseDown, canvas: canvas, location: NSPoint(x: 40, y: 40)))
        // AppKit can end editing before delivering the canvas mouse event.
        canvas.textDidEndEditing(Notification(name: NSText.didEndEditingNotification))
        var selectedPen = false
        canvas.onKeyCommand = { if case .selectTool(.pen) = $0 { selectedPen = true } }
        canvas.mouseDown(with: try mouseEvent(type: .leftMouseDown, canvas: canvas, location: NSPoint(x: 400, y: 300)))
        XCTAssertTrue(selectedPen)
        XCTAssertEqual(canvas.editableState()?.items.count, 0)
        XCTAssertFalse(canvas.subviews.contains { $0 is NSTextView })
    }

    // Core of the fix: passing through the editor must not change pixel dimensions
    // (it used to double them on Retina via NSImage.lockFocus).
    func testCompositeImagePreservesNativeResolution() throws {
        let (image, _) = quadrantImage(width: 100, height: 80)
        let canvas = EditorCanvasView(image: image)

        let rep = try outputRep(canvas.compositeImage())
        XCTAssertEqual(rep.pixelsWide, 100)
        XCTAssertEqual(rep.pixelsHigh, 80)
    }

    // Guards the flipped-coordinate handling in the offscreen render: corners must
    // keep their original colors (an upside-down render would swap them).
    func testCompositeImagePreservesOrientation() throws {
        let (image, probes) = quadrantImage(width: 100, height: 80)
        let canvas = EditorCanvasView(image: image)

        let rep = try outputRep(canvas.compositeImage())
        for probe in probes {
            let actual = try XCTUnwrap(rep.colorAt(x: probe.x, y: probe.y)?.usingColorSpace(.deviceRGB))
            let expected = try XCTUnwrap(probe.color.usingColorSpace(.deviceRGB))
            XCTAssertEqual(actual.redComponent, expected.redComponent, accuracy: 0.1, "\(probe.name) red")
            XCTAssertEqual(actual.greenComponent, expected.greenComponent, accuracy: 0.1, "\(probe.name) green")
            XCTAssertEqual(actual.blueComponent, expected.blueComponent, accuracy: 0.1, "\(probe.name) blue")
        }
    }

    func testSelectionToolDeletesExistingArrowObject() throws {
        let basePNG = try TestSupport.solidImagePNGData(width: 100, height: 80)
        let state = EditorCanvasState(baseImagePNG: basePNG, items: [
            .arrow(start: .init(NSPoint(x: 30, y: 30)), end: .init(NSPoint(x: 70, y: 30)),
                   color: .init(.systemRed), lineWidth: 4)
        ])
        let canvas = EditorCanvasView(image: TestSupport.solidImage(width: 100, height: 80),
                                      initialState: state)
        canvas.setTool(.selection)
        canvas.mouseDown(with: try mouseEvent(type: .leftMouseDown, canvas: canvas,
                                              location: NSPoint(x: 50, y: 30)))
        canvas.keyDown(with: try keyEvent(keyCode: 51))

        XCTAssertEqual(canvas.editableState()?.items.count, 0)
    }

    func testDeletingAPastedImageKeepsTheLaterTextSelectionOnItsText() throws {
        let canvas = EditorCanvasView(image: TestSupport.solidImage(width: 600, height: 400))
        canvas.setTool(.selection)
        let origin = canvas.baseImageBounds.origin
        let corner = NSPoint(x: origin.x + 20, y: origin.y + 20), end = NSPoint(x: origin.x + 80, y: origin.y + 80)
        canvas.mouseDown(with: try mouseEvent(type: .leftMouseDown, canvas: canvas, location: corner))
        canvas.mouseDragged(with: try mouseEvent(type: .leftMouseDragged, canvas: canvas, location: end))
        canvas.mouseUp(with: try mouseEvent(type: .leftMouseUp, canvas: canvas, location: end))
        XCTAssertNotNil(canvas.selectedRegionPayload())

        // Paste with the text tool, then type a text: the image and the text are both selected.
        canvas.setTool(.text)
        XCTAssertTrue(canvas.pasteCopiedSelection())
        canvas.mouseDown(with: try mouseEvent(type: .leftMouseDown, canvas: canvas,
                                              location: NSPoint(x: origin.x + 400, y: origin.y + 300)))
        try XCTUnwrap(canvas.subviews.compactMap { $0 as? NSTextView }.first).string = "Later"
        canvas.textDidEndEditing(Notification(name: NSText.didEndEditingNotification))
        XCTAssertEqual(canvas.editableState()?.items.count, 2)

        // Deleting the image moves the text one place down the list; drawing used to crash here.
        canvas.keyDown(with: try keyEvent(keyCode: 51))
        let rep = try XCTUnwrap(canvas.bitmapImageRepForCachingDisplay(in: canvas.bounds))
        canvas.cacheDisplay(in: canvas.bounds, to: rep)
        let left = try XCTUnwrap(canvas.editableState()).items
        guard left.count == 1, case .text(let text) = left[0] else { return XCTFail("Expected only the text, got \(left.count) items") }
        XCTAssertEqual(text.text, "Later")
        canvas.keyDown(with: try keyEvent(keyCode: 51))
        XCTAssertEqual(canvas.editableState()?.items.count, 0, "The text stays selected, so Delete removes it next")
    }

    func testTextToolDoubleClickOpensExistingTextForEditing() throws {
        let basePNG = try TestSupport.solidImagePNGData(width: 100, height: 80)
        let state = EditorCanvasState(baseImagePNG: basePNG, items: [
            .text(.init(text: "Editable text",
                        origin: .init(NSPoint(x: 30, y: 30)),
                        color: .init(.systemRed),
                        fontSize: 20))
        ])
        let canvas = EditorCanvasView(image: TestSupport.solidImage(width: 100, height: 80),
                                      initialState: state)
        canvas.setTool(.text)
        canvas.mouseDown(with: try mouseEvent(type: .leftMouseDown,
                                              canvas: canvas,
                                              location: NSPoint(x: 40, y: 40),
                                              clickCount: 2))

        XCTAssertTrue(canvas.subviews.contains { $0 is NSTextView })
    }

    func testEditingExistingTextPreservesItsOriginalColor() throws {
        let basePNG = try TestSupport.solidImagePNGData(width: 100, height: 80)
        let state = EditorCanvasState(baseImagePNG: basePNG, items: [
            .text(.init(text: "Blue text",
                        origin: .init(NSPoint(x: 30, y: 30)),
                        color: .init(.systemBlue),
                        fontSize: 20))
        ])
        let canvas = EditorCanvasView(
            image: TestSupport.solidImage(width: 100, height: 80),
            initialState: state
        )
        canvas.setColor(.systemRed)
        canvas.setTool(.text)
        canvas.mouseDown(with: try mouseEvent(type: .leftMouseDown,
                                              canvas: canvas,
                                              location: NSPoint(x: 40, y: 40),
                                              clickCount: 2))

        let editor = try XCTUnwrap(canvas.subviews.compactMap { $0 as? NSTextView }.first)
        editor.string = "Still blue"
        editor.keyDown(with: try keyEvent(keyCode: 36, characters: "\r"))

        let savedState = try XCTUnwrap(canvas.editableState())
        guard case .text(let text) = try XCTUnwrap(savedState.items.first) else {
            return XCTFail("Expected a text item")
        }
        XCTAssertEqual(text.text, "Still blue")
        XCTAssertEqual(text.color, EditorCanvasState.Color(.systemBlue))
    }

    func testCapsLockToolShortcutUsesPhysicalKeyCode() throws {
        let canvas = EditorCanvasView(
            image: TestSupport.solidImage(width: 100, height: 80)
        )
        var selectedTool: EditorTool?
        canvas.onKeyCommand = { command in
            if case .selectTool(let tool) = command {
                selectedTool = tool
            }
        }

        canvas.keyDown(
            with: try keyEvent(
                keyCode: UInt16(kVK_ANSI_S),
                modifierFlags: [.capsLock],
                characters: "S"
            )
        )

        XCTAssertEqual(selectedTool, .selection)
    }

    func testClickingExistingTextWithoutDraggingDoesNotConsumeUndo() throws {
        let basePNG = try TestSupport.solidImagePNGData(width: 100, height: 80)
        let state = EditorCanvasState(baseImagePNG: basePNG, items: [
            .text(.init(text: "Keep",
                        origin: .init(NSPoint(x: 30, y: 30)),
                        color: .init(.systemBlue),
                        fontSize: 20)),
            .arrow(start: .init(NSPoint(x: 30, y: 70)),
                   end: .init(NSPoint(x: 70, y: 70)),
                   color: .init(.systemRed),
                   lineWidth: 4)
        ])
        let canvas = EditorCanvasView(
            image: TestSupport.solidImage(width: 100, height: 80),
            initialState: state
        )

        canvas.setTool(.selection)
        canvas.mouseDown(with: try mouseEvent(type: .leftMouseDown,
                                              canvas: canvas,
                                              location: NSPoint(x: 50, y: 70)))
        canvas.keyDown(with: try keyEvent(keyCode: 51))
        XCTAssertEqual(canvas.editableState()?.items.count, 1)

        canvas.setTool(.text)
        let clickPoint = NSPoint(x: 40, y: 40)
        canvas.mouseDown(with: try mouseEvent(type: .leftMouseDown,
                                              canvas: canvas,
                                              location: clickPoint))
        canvas.mouseUp(with: try mouseEvent(type: .leftMouseUp,
                                            canvas: canvas,
                                            location: clickPoint))
        canvas.undo()

        XCTAssertEqual(canvas.editableState()?.items.count, 2)
    }

    func testEditableStateKeepsAnnotationsAnchoredToBaseImageAfterRecentering() throws {
        let basePNG = try TestSupport.solidImagePNGData(width: 100, height: 80)
        let state = EditorCanvasState(baseImagePNG: basePNG, items: [
            .arrow(start: .init(NSPoint(x: 30, y: 30)), end: .init(NSPoint(x: 70, y: 30)),
                   color: .init(.systemRed), lineWidth: 4)
        ])
        let canvas = EditorCanvasView(image: try XCTUnwrap(NSImage(data: basePNG)), initialState: state)

        canvas.ensureDrawableAreaCoversVisibleSize(NSSize(width: 200, height: 160))
        let restoredState = try XCTUnwrap(canvas.editableState())
        let restoredCanvas = EditorCanvasView(image: try XCTUnwrap(NSImage(data: restoredState.baseImagePNG)),
                                              initialState: restoredState)

        XCTAssertTrue(restoredCanvas.selectEditableItem(at: NSPoint(x: 50, y: 30)))
    }

    func testSwitchingAwayFromSelectionClearsSelectedArea() throws {
        let canvas = EditorCanvasView(image: TestSupport.solidImage(width: 100, height: 80))
        canvas.setTool(.selection)
        canvas.mouseDown(with: try mouseEvent(type: .leftMouseDown, canvas: canvas,
                                              location: NSPoint(x: 30, y: 30)))
        canvas.mouseUp(with: try mouseEvent(type: .leftMouseUp, canvas: canvas,
                                            location: NSPoint(x: 60, y: 50)))

        XCTAssertNotNil(canvas.selectedRegionPayload())

        canvas.setTool(.pen)

        XCTAssertNil(canvas.selectedRegionPayload())
    }

    func testEscapeDeselectsSelectedItemBeforeCancelling() throws {
        let basePNG = try TestSupport.solidImagePNGData(width: 100, height: 80)
        let arrow = EditorCanvasState.Item.arrow(start: .init(NSPoint(x: 30, y: 30)), end: .init(NSPoint(x: 70, y: 30)),
                                                 color: .init(.systemRed), lineWidth: 4)
        let canvas = EditorCanvasView(image: TestSupport.solidImage(width: 100, height: 80),
                                      initialState: EditorCanvasState(baseImagePNG: basePNG, items: [arrow]))
        _ = TestSupport.swallowingUnhandledKeys(canvas)
        var finalActions: [ScreenshotFinalAction] = []
        canvas.onKeyCommand = { command in
            if case .finalAction(let action) = command { finalActions.append(action) }
        }
        canvas.setTool(.selection)
        canvas.mouseDown(with: try mouseEvent(type: .leftMouseDown, canvas: canvas,
                                              location: NSPoint(x: 50, y: 30)))

        canvas.keyDown(with: try keyEvent(keyCode: 53))
        XCTAssertTrue(finalActions.isEmpty, "Escape with a selected item must only deselect it")

        canvas.keyDown(with: try keyEvent(keyCode: 51))
        XCTAssertEqual(canvas.editableState()?.items, [arrow], "Delete after Escape must not remove the deselected item")

        canvas.keyDown(with: try keyEvent(keyCode: 53))
        XCTAssertEqual(finalActions.count, 1, "Escape with nothing selected follows the normal exit behavior")
    }

    func testUndoRedoRoundTripRestoresDeletedArrow() throws {
        let basePNG = try TestSupport.solidImagePNGData(width: 100, height: 80)
        let state = EditorCanvasState(baseImagePNG: basePNG, items: [
            .arrow(start: .init(NSPoint(x: 30, y: 30)), end: .init(NSPoint(x: 70, y: 30)),
                   color: .init(.systemRed), lineWidth: 4)
        ])
        let canvas = EditorCanvasView(image: TestSupport.solidImage(width: 100, height: 80),
                                      initialState: state)
        canvas.setTool(.selection)
        canvas.mouseDown(with: try mouseEvent(type: .leftMouseDown, canvas: canvas,
                                              location: NSPoint(x: 50, y: 30)))
        canvas.keyDown(with: try keyEvent(keyCode: 51))
        XCTAssertEqual(canvas.editableState()?.items.count, 0)

        canvas.undo()
        XCTAssertEqual(canvas.editableState()?.items.count, 1)

        canvas.redo()
        XCTAssertEqual(canvas.editableState()?.items.count, 0)

        canvas.undo()
        XCTAssertEqual(canvas.editableState()?.items.count, 1)
    }

    func testNewStrokeClearsRedoStack() throws {
        let basePNG = try TestSupport.solidImagePNGData(width: 100, height: 80)
        let state = EditorCanvasState(baseImagePNG: basePNG, items: [
            .arrow(start: .init(NSPoint(x: 30, y: 30)), end: .init(NSPoint(x: 70, y: 30)),
                   color: .init(.systemRed), lineWidth: 4)
        ])
        let canvas = EditorCanvasView(image: TestSupport.solidImage(width: 100, height: 80),
                                      initialState: state)
        canvas.setTool(.selection)
        canvas.mouseDown(with: try mouseEvent(type: .leftMouseDown, canvas: canvas,
                                              location: NSPoint(x: 50, y: 30)))
        canvas.keyDown(with: try keyEvent(keyCode: 51))
        canvas.undo()
        XCTAssertEqual(canvas.editableState()?.items.count, 1)

        // A new pen stroke must discard the pending redo; redo becomes a no-op.
        canvas.setTool(.pen)
        canvas.mouseDown(with: try mouseEvent(type: .leftMouseDown, canvas: canvas,
                                              location: NSPoint(x: 30, y: 60)))
        canvas.mouseDragged(with: try mouseEvent(type: .leftMouseDragged, canvas: canvas,
                                                 location: NSPoint(x: 70, y: 60)))
        canvas.mouseUp(with: try mouseEvent(type: .leftMouseUp, canvas: canvas,
                                            location: NSPoint(x: 70, y: 60)))
        XCTAssertEqual(canvas.editableState()?.items.count, 2)

        canvas.redo()
        XCTAssertEqual(canvas.editableState()?.items.count, 2)
    }

    func testCommandShiftZRedoesWhileCommandZUndoes() throws {
        let canvas = EditorCanvasView(image: TestSupport.solidImage(width: 100, height: 80))
        var received: [EditorCanvasView.KeyCommand] = []
        canvas.onKeyCommand = { received.append($0) }

        canvas.keyDown(with: try keyEvent(keyCode: UInt16(kVK_ANSI_Z),
                                          modifierFlags: [.command],
                                          characters: "z"))
        canvas.keyDown(with: try keyEvent(keyCode: UInt16(kVK_ANSI_Z),
                                          modifierFlags: [.command, .shift],
                                          characters: "Z"))

        XCTAssertEqual(received.count, 2)
        guard received.count == 2 else { return }
        guard case .undo = received[0] else {
            return XCTFail("Cmd+Z must send .undo")
        }
        guard case .redo = received[1] else {
            return XCTFail("Cmd+Shift+Z must send .redo")
        }
    }

    func testPerformKeyEquivalentRoutesCommandZAndCommandShiftZ() throws {
        let canvas = EditorCanvasView(image: TestSupport.solidImage(width: 100, height: 80))
        var received: [EditorCanvasView.KeyCommand] = []
        canvas.onKeyCommand = { received.append($0) }

        XCTAssertTrue(canvas.performKeyEquivalent(
            with: try keyEvent(keyCode: UInt16(kVK_ANSI_Z),
                               modifierFlags: [.command],
                               characters: "z")
        ))
        XCTAssertTrue(canvas.performKeyEquivalent(
            with: try keyEvent(keyCode: UInt16(kVK_ANSI_Z),
                               modifierFlags: [.command, .shift],
                               characters: "Z")
        ))

        XCTAssertEqual(received.count, 2)
        guard received.count == 2 else { return }
        guard case .undo = received[0] else {
            return XCTFail("Window-level Cmd+Z must send .undo")
        }
        guard case .redo = received[1] else {
            return XCTFail("Window-level Cmd+Shift+Z must send .redo")
        }
    }

    func testEditableStateReusesRestoredBaseImageBytes() throws {
        let basePNG = try TestSupport.noiseImagePNGData(width: 90, height: 60)
        let state = EditorCanvasState(baseImagePNG: basePNG, items: [])
        let canvas = EditorCanvasView(image: TestSupport.solidImage(width: 90, height: 60), initialState: state)

        XCTAssertEqual(canvas.editableState()?.baseImagePNG, basePNG,
                       "A restored base keeps its original bytes instead of being re-encoded")
        XCTAssertEqual(canvas.editableState()?.baseImagePNG, basePNG)
    }

    func testEditableStateEncodesFreshBaseImageOnceAndStaysStable() throws {
        let image = TestSupport.solidImage(width: 90, height: 60)
        let canvas = EditorCanvasView(image: image)
        let first = try XCTUnwrap(canvas.editableState()?.baseImagePNG)
        XCTAssertEqual(first, ImageEncoding.pngData(from: image))
        XCTAssertEqual(canvas.editableState()?.baseImagePNG, first)
    }

    func testPenDragDecimatesDenseSubThresholdPointsWhileKeepingEndpointsCrisp() throws {
        let canvas = EditorCanvasView(image: TestSupport.solidImage(width: 200, height: 100))
        canvas.setTool(.pen)

        let start = NSPoint(x: 30, y: 40)
        let end = NSPoint(x: 60.4, y: 40)
        canvas.mouseDown(with: try mouseEvent(type: .leftMouseDown, canvas: canvas, location: start))
        // Simulate 120 Hz micro-steps (0.3pt apart = 100 drag events over 30pt).
        for step in 1...100 {
            let x = start.x + CGFloat(step) * 0.3
            canvas.mouseDragged(with: try mouseEvent(type: .leftMouseDragged, canvas: canvas, location: NSPoint(x: x, y: start.y)))
        }
        canvas.mouseUp(with: try mouseEvent(type: .leftMouseUp, canvas: canvas, location: end))

        let state = try XCTUnwrap(canvas.editableState())
        guard case .pen(let points, _, _)? = state.items.first else {
            return XCTFail("Expected a committed pen stroke")
        }
        XCTAssertLessThan(points.count, 30, "Dense sub-threshold drag events should be decimated")
        XCTAssertGreaterThan(points.count, 5)
        XCTAssertEqual(points.first?.nsPoint.x ?? 0, start.x, accuracy: 0.01)
        XCTAssertEqual(points.last?.nsPoint.x ?? 0, end.x, accuracy: 0.01, "Final endpoint must stay crisp")
    }

    func testClearAllThenUndoKeepsRestoredAnnotationAlignedWithShiftedBaseImageOrigin() throws {
        let canvas = EditorCanvasView(image: TestSupport.solidImage(width: 100, height: 80, color: .systemBlue))
        // Shift baseImageOrigin away from (24, 24) as happens when centering a small capture.
        canvas.ensureDrawableAreaCoversVisibleSize(NSSize(width: 600, height: 400))
        let shiftedOrigin = canvas.baseImageBounds.origin
        XCTAssertGreaterThan(shiftedOrigin.x, 24)
        XCTAssertGreaterThan(shiftedOrigin.y, 24)

        canvas.setTool(.arrow)
        let start = NSPoint(x: shiftedOrigin.x + 15, y: shiftedOrigin.y + 30)
        let end = NSPoint(x: shiftedOrigin.x + 75, y: shiftedOrigin.y + 30)
        canvas.mouseDown(with: try mouseEvent(type: .leftMouseDown, canvas: canvas, location: start))
        canvas.mouseDragged(with: try mouseEvent(type: .leftMouseDragged, canvas: canvas, location: end))
        canvas.mouseUp(with: try mouseEvent(type: .leftMouseUp, canvas: canvas, location: end))

        let beforeState = try XCTUnwrap(canvas.editableState())
        guard case let .arrow(beforeStart, beforeEnd, _, _)? = beforeState.items.first else {
            return XCTFail("Expected drawn arrow")
        }
        let beforeOrigin = try XCTUnwrap(beforeState.baseImageOrigin).nsPoint
        let relStartBefore = NSPoint(x: beforeStart.nsPoint.x - beforeOrigin.x,
                                     y: beforeStart.nsPoint.y - beforeOrigin.y)
        let relEndBefore = NSPoint(x: beforeEnd.nsPoint.x - beforeOrigin.x,
                                   y: beforeEnd.nsPoint.y - beforeOrigin.y)

        canvas.clearAll()
        XCTAssertTrue(try XCTUnwrap(canvas.editableState()).items.isEmpty)

        canvas.undo()
        let afterState = try XCTUnwrap(canvas.editableState())
        guard case let .arrow(afterStart, afterEnd, _, _)? = afterState.items.first else {
            return XCTFail("Expected restored arrow after undo")
        }
        let afterOrigin = try XCTUnwrap(afterState.baseImageOrigin).nsPoint
        let relStartAfter = NSPoint(x: afterStart.nsPoint.x - afterOrigin.x,
                                    y: afterStart.nsPoint.y - afterOrigin.y)
        let relEndAfter = NSPoint(x: afterEnd.nsPoint.x - afterOrigin.x,
                                  y: afterEnd.nsPoint.y - afterOrigin.y)

        XCTAssertEqual(relStartAfter.x, relStartBefore.x, accuracy: 0.01)
        XCTAssertEqual(relStartAfter.y, relStartBefore.y, accuracy: 0.01)
        XCTAssertEqual(relEndAfter.x, relEndBefore.x, accuracy: 0.01)
        XCTAssertEqual(relEndAfter.y, relEndBefore.y, accuracy: 0.01)
        XCTAssertTrue(canvas.selectEditableItem(at: NSPoint(x: canvas.baseImageBounds.minX + 45,
                                                            y: canvas.baseImageBounds.minY + 30)),
                      "Restored arrow must hit-test at the exact same position relative to baseImageBounds")
    }

    func testPerformKeyEquivalentWorksWithCapsLockActive() throws {
        let canvas = EditorCanvasView(image: TestSupport.solidImage(width: 100, height: 80))
        var received: [EditorCanvasView.KeyCommand] = []
        canvas.onKeyCommand = { received.append($0) }

        let cases: [(UInt16, NSEvent.ModifierFlags, String, EditorCanvasView.KeyCommand)] = [
            (UInt16(kVK_ANSI_Z), [.command, .capsLock], "z", .undo),
            (UInt16(kVK_ANSI_Z), [.command, .shift, .capsLock], "Z", .redo),
            (UInt16(kVK_ANSI_C), [.command, .capsLock], "c", .copyToClipboard),
            (UInt16(kVK_ANSI_X), [.command, .capsLock], "x", .cutSelectionToClipboard),
            (UInt16(kVK_ANSI_V), [.command, .capsLock], "v", .pasteSelectionInCanvas)
        ]

        for (code, flags, chars, expected) in cases {
            received.removeAll()
            XCTAssertTrue(canvas.performKeyEquivalent(with: try keyEvent(keyCode: code, modifierFlags: flags, characters: chars)),
                          "Expected performKeyEquivalent to handle \(expected) with Caps Lock active")
            XCTAssertEqual(received, [expected])
        }
    }

    func testCancellingEmptyNewTextBoxPreservesUndoAndRedoStacks() throws {
        let canvas = EditorCanvasView(image: TestSupport.solidImage(width: 200, height: 120))
        canvas.setTool(.arrow)
        // Draw arrow 1
        canvas.mouseDown(with: try mouseEvent(type: .leftMouseDown, canvas: canvas, location: NSPoint(x: 30, y: 40)))
        canvas.mouseUp(with: try mouseEvent(type: .leftMouseUp, canvas: canvas, location: NSPoint(x: 80, y: 40)))
        // Draw arrow 2
        canvas.mouseDown(with: try mouseEvent(type: .leftMouseDown, canvas: canvas, location: NSPoint(x: 30, y: 70)))
        canvas.mouseUp(with: try mouseEvent(type: .leftMouseUp, canvas: canvas, location: NSPoint(x: 80, y: 70)))
        XCTAssertEqual(canvas.editableState()?.items.count, 2)

        // Undo arrow 2 so redoStack has [arrow1, arrow2] and undoStack has [[]].
        canvas.undo()
        XCTAssertEqual(canvas.editableState()?.items.count, 1)

        // Open a new text box and cancel via Escape.
        canvas.setTool(.text)
        canvas.mouseDown(with: try mouseEvent(type: .leftMouseDown, canvas: canvas, location: NSPoint(x: 100, y: 60)))
        let escEditor = try XCTUnwrap(canvas.subviews.compactMap { $0 as? NSTextView }.first)
        escEditor.keyDown(with: try keyEvent(keyCode: 53, modifierFlags: [], characters: ""))
        XCTAssertEqual(canvas.editableState()?.items.count, 1)

        // Open another new text box and commit empty by clicking away.
        canvas.mouseDown(with: try mouseEvent(type: .leftMouseDown, canvas: canvas, location: NSPoint(x: 100, y: 60)))
        canvas.textDidEndEditing(Notification(name: NSText.didEndEditingNotification))
        XCTAssertEqual(canvas.editableState()?.items.count, 1)

        // Redo must still restore arrow 2 (redoStack was not wiped).
        canvas.redo()
        XCTAssertEqual(canvas.editableState()?.items.count, 2, "Cancelling an empty text box must not wipe redoStack")

        // Two undos must take us from 2 -> 1 -> 0 with no phantom no-op undo step.
        canvas.undo()
        XCTAssertEqual(canvas.editableState()?.items.count, 1)
        canvas.undo()
        XCTAssertEqual(canvas.editableState()?.items.count, 0, "Cancelling an empty text box must not leave a phantom undo step")
    }

    func testUndoAndRedoWhileActivelyTypingCommitTextFirst() throws {
        let canvas = EditorCanvasView(image: TestSupport.solidImage(width: 200, height: 120))
        canvas.setTool(.text)
        canvas.mouseDown(with: try mouseEvent(type: .leftMouseDown, canvas: canvas, location: NSPoint(x: 50, y: 50)))
        let editor = try XCTUnwrap(canvas.subviews.compactMap { $0 as? NSTextView }.first)
        editor.string = "Typed text"

        // Calling undo() while actively typing commits "Typed text" first, then undoes it cleanly.
        canvas.undo()
        XCTAssertFalse(canvas.subviews.contains { $0 is NSTextView })
        XCTAssertEqual(canvas.editableState()?.items.count, 0)

        // Redo restores the committed text rather than having dropped it.
        canvas.redo()
        guard case .text(let restored)? = canvas.editableState()?.items.first else {
            return XCTFail("Expected redo to restore committed typed text")
        }
        XCTAssertEqual(restored.text, "Typed text")

        // Calling redo() while actively typing another text box commits it instead of dropping it.
        canvas.setTool(.text)
        canvas.mouseDown(with: try mouseEvent(type: .leftMouseDown, canvas: canvas, location: NSPoint(x: 120, y: 100)))
        let secondEditor = try XCTUnwrap(canvas.subviews.compactMap { $0 as? NSTextView }.first)
        secondEditor.string = "Keep me"
        canvas.redo()
        XCTAssertFalse(canvas.subviews.contains { $0 is NSTextView })
        let texts = (canvas.editableState()?.items ?? []).compactMap { item -> String? in
            if case .text(let t) = item { return t.text }
            return nil
        }
        XCTAssertEqual(texts, ["Typed text", "Keep me"])
    }
}
