import AppKit
import Carbon
import XCTest
@testable import Zoomies

final class InkNoteModelTests: XCTestCase {
    private func line(from start: CGPoint, to end: CGPoint, steps: Int = 12) -> [InkPoint] {
        (0...steps).map { i in
            let t = CGFloat(i) / CGFloat(steps)
            return InkPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t, pressure: -1)
        }
    }

    func testStrokeEncodesCompactRoundedPoints() throws {
        let stroke = InkStroke(tool: .pen, color: "#ff3b30", width: 3.2,
                               points: [InkPoint(x: 1.234, y: 5.678, pressure: -1), InkPoint(x: 10, y: 2, pressure: 0.456)])
        let json = String(decoding: try JSONEncoder().encode(stroke), as: UTF8.self)
        XCTAssertTrue(json.contains("[1.2,5.7,-1,10,2,0.5]"), json)
        let decoded = try JSONDecoder().decode(InkStroke.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.points[0], InkPoint(x: 1.2, y: 5.7, pressure: -1))
        XCTAssertThrowsError(try JSONDecoder().decode(InkStroke.self, from: Data(##"{"tool":"pen","color":"#fff","width":3,"points":[1,2]}"##.utf8)))
    }

    func testOnlySaneVersion2NotesRestore() {
        var document = InkNoteDocument(note: "hello")
        XCTAssertTrue(document.isSafeToRestore)
        document.version = 1
        XCTAssertFalse(document.isSafeToRestore, "Notes from the old text-and-ink editor are not reopened as notes")
        document.version = 2
        document.markers = [.init(number: 0, x: 1, y: 1, color: "#fff")]
        XCTAssertFalse(document.isSafeToRestore)
        document.markers = [.init(number: 1, x: .infinity, y: 1, color: "#fff")]
        XCTAssertFalse(document.isSafeToRestore)
        document.markers = []
        document.note = String(repeating: "a", count: InkNoteDocument.maximumNoteLength + 1)
        XCTAssertFalse(document.isSafeToRestore)
        XCTAssertTrue(InkNoteDocument(note: " \n").isEmpty)
    }

    func testShapesMatchTheScreenshotEditorAndHitAlongTheirSides() {
        let start = CGPoint(x: 10, y: 10), end = CGPoint(x: 70, y: 30)
        let rectangle = InkShape.rectangle.points(from: start, to: end, constrained: false)
        XCTAssertEqual(rectangle, [CGPoint(x: 10, y: 10), CGPoint(x: 70, y: 10), CGPoint(x: 70, y: 30), CGPoint(x: 10, y: 30),
                                   CGPoint(x: 10, y: 10)])
        let square = InkShape.rectangle.points(from: end, to: start, constrained: true)
        XCTAssertEqual(square, [CGPoint(x: 10, y: -30), CGPoint(x: 70, y: -30), CGPoint(x: 70, y: 30), CGPoint(x: 10, y: 30),
                                CGPoint(x: 10, y: -30)],
                       "Shift makes a square from the start corner, in any direction")
        let circle = InkShape.ellipse.points(from: start, to: end, constrained: true)
        let xs = circle.map(\.x), ys = circle.map(\.y)
        XCTAssertEqual(xs.max()! - xs.min()!, ys.max()! - ys.min()!, accuracy: 0.01)
        let arrow = InkShape.arrow.points(from: start, to: end, constrained: false)
        XCTAssertEqual(arrow.last, end, "Arrows end on the tip")
        let wings = EditorImageRenderer.arrowHeadPoints(from: start, to: end)
        XCTAssertTrue(arrow.contains(wings.0) && arrow.contains(wings.1), "Same arrowhead as the screenshot editor")
        XCTAssertEqual(InkShape.line.points(from: start, to: end, constrained: true), [start, end])

        let stroke = InkStroke(tool: .shape, color: "#fff", width: 2.5,
                               points: rectangle.map { InkPoint(x: $0.x, y: $0.y, pressure: -1) })
        XCTAssertTrue(stroke.hits(CGPoint(x: 40, y: 11)), "The middle of a side has no point but still hits")
        XCTAssertFalse(stroke.hits(CGPoint(x: 40, y: 20)), "The inside of an outline does not")
        XCTAssertEqual(InkGeometry.path(for: stroke).boundingBoxOfPath, CGRect(x: 10, y: 10, width: 60, height: 20))
    }

    func testOutlineCoversTheStrokeWithItsWidth() {
        let points = line(from: CGPoint(x: 10, y: 20), to: CGPoint(x: 210, y: 20), steps: 40)
        let box = InkGeometry.outline(points, width: 4).boundingBoxOfPath
        XCTAssertEqual(box.minX, 10, accuracy: 3)
        XCTAssertEqual(box.maxX, 210, accuracy: 3)
        XCTAssertLessThanOrEqual(box.height, 5)
        XCTAssertGreaterThan(box.height, 1)
        XCTAssertFalse(InkGeometry.outline([InkPoint(x: 5, y: 5, pressure: -1)], width: 4).isEmpty, "A tap still leaves a dot")
    }

    func testNoteDataRoundTripsThroughPNGChunks() throws {
        let png = try XCTUnwrap(TestSupport.solidImagePNGData())
        var document = InkNoteDocument(note: "Fix 1\n\n\n1: wider")
        document.items = [.init(stroke: InkStroke(tool: .shape, color: "#3a8dff", width: 2.5,
                                                  points: [InkPoint(x: 0, y: 0, pressure: -1), InkPoint(x: 40, y: 0, pressure: -1)]),
                                x: 3, y: 5)]
        document.markers = [.init(number: 1, x: 20, y: 30, color: "#ff3b30")]
        let first = try XCTUnwrap(PNGMetadata.embed(intoPNG: png, inkNote: document))
        let again = try XCTUnwrap(PNGMetadata.embed(intoPNG: first, inkNote: document))
        XCTAssertEqual(PNGMetadata.extractInkNote(fromPNG: again), document)
        XCTAssertEqual(again.count, first.count, "Saving again replaces the note chunk instead of stacking another")
        XCTAssertNil(PNGMetadata.extractInkNote(fromPNG: png))

        // Invalid document (version 1 or > maximumMarkers) must be rejected by embed.
        var badVersion = document
        badVersion.version = 1
        XCTAssertNil(PNGMetadata.embed(intoPNG: png, inkNote: badVersion))

        var tooManyMarkers = document
        tooManyMarkers.markers = (1...(InkNoteDocument.maximumMarkers + 1)).map {
            .init(number: $0, x: 10, y: 10, color: "#ff3b30")
        }
        XCTAssertNil(PNGMetadata.embed(intoPNG: png, inkNote: tooManyMarkers))

        // Chunk exceeding maxChunkBytes must be rejected by embed.
        XCTAssertNil(PNGMetadata.embed(intoPNG: png, inkNote: document, maxChunkBytes: 32))
    }
}

final class InkNoteRendererTests: XCTestCase {
    private func pixel(_ image: NSImage, x: CGFloat, y: CGFloat) throws -> NSColor {
        let cgImage = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        return try XCTUnwrap(NSBitmapImageRep(cgImage: cgImage).colorAt(x: Int(x), y: Int(y))?.usingColorSpace(.sRGB))
    }

    func testTheTextIsThePageAndOnlyMarkerLinesAreBurnedBelow() throws {
        XCTAssertNil(InkNoteRenderer.image(for: InkNoteDocument(note: "  ")))
        let text = InkNoteDocument(note: "Ship it")
        let page = try XCTUnwrap(InkNoteRenderer.image(for: text))
        let scale = InkNoteRenderer.scale, margin = InkNoteRenderer.margin
        XCTAssertEqual(page.size.width, (InkNoteRenderer.columnWidth + margin * 2) * scale)
        XCTAssertEqual(page.size.height, (InkNoteRenderer.textRect(for: "Ship it").height + margin * 2) * scale,
                       "A text-only note is its page, with no Note box")
        XCTAssertGreaterThan(try pixel(page, x: (margin + 4) * scale, y: (margin + 8) * scale).redComponent, 0.5,
                             "The text is drawn on the page")

        var marked = InkNoteDocument(note: "Ship it\n\n\n1: the logo")
        marked.markers = [.init(number: 1, x: 300, y: 8, color: "#ff3b30")]
        let withLines = try XCTUnwrap(InkNoteRenderer.image(for: marked))
        XCTAssertGreaterThan(withLines.size.height, page.size.height, "Marker lines are burned in below the page")
        XCTAssertEqual(InkNoteRenderer.textRect(for: InkNoteRenderer.pageText(marked)), InkNoteRenderer.textRect(for: "Ship it"),
                       "Marker lines are not part of the page text")
    }

    func testTheDrawingIsCroppedWithAMarginAndTheNoteBurnedBelowIt() throws {
        var document = InkNoteDocument(note: "")
        document.items = [.init(stroke: InkStroke(tool: .shape, color: "#ffffff", width: 6,
                                                  points: [InkPoint(x: 0, y: 0, pressure: -1), InkPoint(x: 800, y: 0, pressure: -1)]),
                                x: 500, y: 400)]
        document.markers = [.init(number: 1, x: 900, y: 500, color: "#ff3b30")]
        let rect = try XCTUnwrap(InkNoteRenderer.canvasRect(for: document))
        XCTAssertEqual(rect.minX, 500 - 6 - InkNoteRenderer.margin, accuracy: 1, "Empty canvas left of the drawing is cropped")
        XCTAssertEqual(rect.minY, 400 - 6 - InkNoteRenderer.margin, accuracy: 1)
        let drawing = try XCTUnwrap(InkNoteRenderer.image(for: document))
        XCTAssertEqual(drawing.size.height, rect.height * InkNoteRenderer.scale)
        let scale = InkNoteRenderer.scale
        XCTAssertGreaterThan(try pixel(drawing, x: (900 - rect.minX) * scale, y: (400 - rect.minY) * scale).redComponent, 0.8,
                             "The stroke is drawn where it sits on the canvas")
        XCTAssertLessThan(try pixel(drawing, x: (900 - rect.minX) * scale, y: (440 - rect.minY) * scale).redComponent, 0.2)

        document.note = "1: wider field"
        let withNote = try XCTUnwrap(InkNoteRenderer.image(for: document))
        XCTAssertGreaterThan(withNote.size.height, drawing.size.height, "The Note box is burned in below the drawing")
        document.note = "1: wider field\n2: taller"
        let twoLines = try XCTUnwrap(InkNoteRenderer.image(for: document))
        XCTAssertGreaterThan(twoLines.size.height, withNote.size.height, "Each marker line gets its own line")
    }
}

final class InkNoteKeymapTests: XCTestCase {
    private func command(_ key: Int, _ chars: String = "", _ flags: NSEvent.ModifierFlags = [],
                         drawing: Bool = true) -> InkNoteKeymap.Command? {
        InkNoteKeymap.command(keyCode: UInt16(key), characters: chars, flags: flags, isDrawing: drawing)
    }

    func testCommandTTypesAndCommandDDrawsFromEitherMode() {
        for drawing in [true, false] {
            XCTAssertEqual(command(kVK_ANSI_T, "t", .command, drawing: drawing), .type)
            XCTAssertEqual(command(kVK_ANSI_D, "d", .command, drawing: drawing), .draw)
            XCTAssertEqual(command(kVK_Return, "\r", .command, drawing: drawing), .copyAndSave)
            XCTAssertEqual(command(kVK_Tab, "\t", .shift, drawing: drawing), .backToNote)
            XCTAssertEqual(command(kVK_ANSI_Z, "z", .command, drawing: drawing), .undo)
        }
        XCTAssertEqual(command(kVK_Escape, "\u{1b}", drawing: false), .draw, "Esc leaves typing for drawing")
        for (key, chars) in [(kVK_ANSI_W, "w"), (kVK_ANSI_Q, "q"), (kVK_Return, "\r"), (kVK_ANSI_K, "k")] {
            XCTAssertNil(command(key, chars, drawing: false), "While typing, \(chars) is text")
        }
        XCTAssertNil(command(kVK_Delete, "", .option, drawing: false), "Option+Backspace deletes a word while typing")
        XCTAssertEqual(command(kVK_Delete, ""), .deleteSelection)
        XCTAssertEqual(command(kVK_ForwardDelete, ""), .deleteSelection)
        XCTAssertNil(command(kVK_Delete, "", drawing: false), "Backspace is text while typing")
        XCTAssertEqual(command(kVK_ANSI_V, "v", .command, drawing: false), .paste)
    }

    func testToolLettersMatchTheScreenshotEditorAndOtherLettersDoNothing() {
        let keys: [(Int, InkNoteKeymap.Command)] = [(kVK_ANSI_W, .tool(.pen)), (kVK_ANSI_D, .tool(.line)),
            (kVK_ANSI_A, .tool(.arrow)), (kVK_ANSI_R, .tool(.rectangle)), (kVK_ANSI_E, .tool(.ellipse)),
            (kVK_ANSI_F, .tool(.marker)), (kVK_ANSI_S, .tool(.select)), (kVK_ANSI_H, .tool(.highlighter)),
            (kVK_ANSI_X, .tool(.eraser)),
            (kVK_ANSI_Q, .nextColor)]
        for (key, expected) in keys {
            XCTAssertEqual(command(key, "other layout", .capsLock), expected)
            for flag: NSEvent.ModifierFlags in [.shift, .control, .option] {
                XCTAssertNil(command(key, "", flag))
            }
        }
        for key in [kVK_ANSI_K, kVK_ANSI_T, kVK_ANSI_P, kVK_ANSI_1, kVK_Space] {
            XCTAssertNil(command(key, "k"), "Letters without a tool do nothing")
        }
    }

    func testSessionKeysMatchTheScreenshotEditor() {
        let cases: [(Int, String, NSEvent.ModifierFlags, InkNoteKeymap.Command)] = [
            (kVK_Return, "\r", [], .save), (kVK_ANSI_KeypadEnter, "\u{3}", [], .save),
            (kVK_Return, "\r", .command, .copyAndSave), (kVK_Escape, "\u{1b}", [], .close),
            (kVK_Tab, "\t", .shift, .backToNote), (kVK_ANSI_Z, "z", .command, .undo),
            (kVK_ANSI_Z, "Z", [.command, .shift], .redo), (kVK_Delete, "", .option, .clearInk)
        ]
        for (key, chars, flags, expected) in cases {
            XCTAssertEqual(command(key, chars, flags), expected, "\(key) \(flags)")
        }
        XCTAssertNil(command(kVK_ANSI_S, "s", .command), "Saving is Enter, as in the screenshot editor")
        XCTAssertNil(command(kVK_ANSI_W, "w", .command))
        XCTAssertNil(command(kVK_Tab, "\t"))
    }

    func testClipboardShortcutsAreDisabledInDrawModeAndEnabledInTypeMode() {
        let clipboardCases: [(Int, String, InkNoteKeymap.Command)] = [
            (kVK_ANSI_A, "a", .selectAll),
            (kVK_ANSI_C, "c", .copy),
            (kVK_ANSI_X, "x", .cut),
            (kVK_ANSI_V, "v", .paste)
        ]
        for (key, chars, expected) in clipboardCases {
            XCTAssertNil(command(key, chars, .command, drawing: true), "Draw mode must ignore Cmd+\(chars)")
            XCTAssertEqual(command(key, chars, .command, drawing: false), expected, "Type mode must allow Cmd+\(chars)")
        }
    }
}

@MainActor
final class InkNoteEditorTests: XCTestCase {
    private func editor(_ document: InkNoteDocument = InkNoteDocument(note: "")) -> InkNoteWindowController {
        _ = NSApplication.shared
        let editor = InkNoteWindowController(noteDocument: document, title: "Note")
        editor.window?.layoutIfNeeded()
        return editor
    }

    private func mouse(_ editor: InkNoteWindowController, _ type: NSEvent.EventType, _ point: CGPoint,
                       clicks: Int = 1) throws -> NSEvent {
        let origin = editor.pageOrigin
        let inCanvas = CGPoint(x: point.x + origin.x, y: point.y + origin.y)
        return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: editor.textView.convert(inCanvas, to: nil), modifierFlags: [],
                                         timestamp: 0, windowNumber: editor.window?.windowNumber ?? 0, context: nil,
                                         eventNumber: 0, clickCount: clicks, pressure: 1))
    }

    private func drag(_ editor: InkNoteWindowController, from start: CGPoint, to end: CGPoint) throws {
        editor.canvasMouseDown(try mouse(editor, .leftMouseDown, start))
        editor.canvasMouseDragged(try mouse(editor, .leftMouseDragged, CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2)))
        editor.canvasMouseDragged(try mouse(editor, .leftMouseDragged, end))
        editor.canvasMouseUp(try mouse(editor, .leftMouseUp, end))
    }

    /// Ends the undo group, as the run loop does between real events.
    private func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }

    private func click(_ editor: InkNoteWindowController, _ point: CGPoint, clicks: Int = 1) throws {
        editor.canvasMouseDown(try mouse(editor, .leftMouseDown, point, clicks: clicks))
        editor.canvasMouseUp(try mouse(editor, .leftMouseUp, point, clicks: clicks))
    }

    func testShapesDrawOnTheCanvasAndAClickDrawsNothing() throws {
        let editor = editor()
        defer { editor.window?.close() }
        editor.perform(.tool(.rectangle))
        try click(editor, CGPoint(x: 100, y: 100))
        XCTAssertTrue(editor.noteDocument.items.isEmpty, "A click with a shape tool draws nothing")

        editor.perform(.tool(.arrow))
        try drag(editor, from: CGPoint(x: 100, y: 100), to: CGPoint(x: 300, y: 60))
        let item = try XCTUnwrap(editor.noteDocument.items.first)
        XCTAssertEqual(editor.noteDocument.items.count, 1)
        XCTAssertEqual(item.stroke.tool, .shape)
        XCTAssertEqual(item.stroke.points.count, 6, "One arrow from the last drag position, not a trail")
        XCTAssertEqual(item.x + item.stroke.bounds.maxX, 300, accuracy: 1, "Drawn where the mouse was")
        settle()
        editor.perform(.undo)
        XCTAssertTrue(editor.noteDocument.items.isEmpty, "A shape is one undo step")
        settle()
        editor.perform(.redo)
        XCTAssertEqual(editor.noteDocument.items.count, 1)
    }

    func testMarkersStampOnTheCanvasAndTheirNotesGoInTheNoteBox() throws {
        let editor = editor(InkNoteDocument(note: "Login page"))
        defer { editor.window?.close() }
        editor.perform(.tool(.marker))
        try click(editor, CGPoint(x: 120, y: 80))
        try click(editor, CGPoint(x: 400, y: 200))
        XCTAssertEqual(editor.noteDocument.markers.map(\.number), [1, 2])
        XCTAssertEqual(editor.noteDocument.markers[1].x, 400)

        try click(editor, CGPoint(x: 400, y: 200), clicks: 2)
        XCTAssertNotNil(editor.markerNotePopover, "Double-clicking a marker opens its note, as in the screenshot editor")
        XCTAssertEqual(editor.noteDocument.markers.count, 2, "Double-clicking a marker does not add another")
        editor.markerNotePopover?.close()
        editor.setMarkerNote(2, text: "wider field")
        XCTAssertEqual(editor.noteDocument.note, "Login page\n\n\n2: wider field")
        XCTAssertEqual(editor.noteBar.text, "2: wider field", "The Note box holds the marker lines")
        XCTAssertEqual(InkNoteRenderer.pageText(editor.noteDocument), "Login page", "The typed text stays on the page")
        XCTAssertFalse(editor.noteBar.isHidden)
        settle()

        editor.perform(.tool(.eraser))
        try click(editor, CGPoint(x: 400, y: 200))
        XCTAssertEqual(editor.noteDocument.markers.map(\.number), [1])
        XCTAssertEqual(editor.noteDocument.note, "Login page", "Erasing a marker removes its line")
        settle()
        editor.perform(.undo)
        XCTAssertEqual(editor.noteDocument.markers.map(\.number), [1, 2])
        XCTAssertEqual(editor.noteDocument.note, "Login page\n\n\n2: wider field")

        editor.perform(.tool(.marker))
        try click(editor, CGPoint(x: 600, y: 300))
        XCTAssertEqual(editor.noteDocument.markers.last?.number, 3, "Numbers continue past the highest marker")
    }

    func testDraggingAMarkerMovesItInOneUndoStep() throws {
        let editor = editor()
        defer { editor.window?.close() }
        editor.perform(.tool(.marker))
        try click(editor, CGPoint(x: 100, y: 100))
        settle()
        try drag(editor, from: CGPoint(x: 102, y: 101), to: CGPoint(x: 302, y: 201))
        XCTAssertEqual(editor.noteDocument.markers.count, 1)
        XCTAssertEqual(editor.noteDocument.markers[0].x, 300, accuracy: 0.01)
        XCTAssertEqual(editor.noteDocument.markers[0].y, 200, accuracy: 0.01)
        settle()
        editor.perform(.undo)
        XCTAssertEqual(editor.noteDocument.markers[0].x, 100, accuracy: 0.01)
    }

    func testTypingOnThePageEditsTheNoteAndKeepsMarkerLines() throws {
        var document = InkNoteDocument(note: "Header\n\n\n1: logo")
        document.markers = [.init(number: 1, x: 10, y: 10, color: "#fff")]
        let editor = editor(document)
        defer { editor.window?.close() }
        XCTAssertEqual(editor.mode, .draw, "The editor opens for drawing")
        XCTAssertEqual(editor.textView.string, "Header", "The page shows the typed text, not the marker lines")
        editor.perform(.type)
        XCTAssertEqual(editor.mode, .type)
        editor.textView.setSelectedRange(NSRange(location: 6, length: 0))
        editor.textView.insertText(" overlaps", replacementRange: editor.textView.selectedRange())
        XCTAssertEqual(editor.noteDocument.note, "Header overlaps\n\n\n1: logo")
        XCTAssertEqual(editor.noteBar.text, "1: logo")
        settle()
        editor.perform(.tool(.marker))
        XCTAssertEqual(editor.mode, .draw, "Picking a tool starts drawing")
        try click(editor, CGPoint(x: 300, y: 200))
        XCTAssertEqual(editor.noteDocument.markers.count, 2)
        settle()
        editor.perform(.undo)
        XCTAssertEqual(editor.noteDocument.markers.count, 1)
        settle()
        editor.perform(.undo)
        XCTAssertEqual(editor.textView.string, "Header", "Typing and drawing share one undo history")
    }

    func testSelectPicksMovesAndDeletesLikeTheScreenshotEditor() throws {
        let editor = editor(InkNoteDocument(note: "Text"))
        defer { editor.window?.close() }
        var actions: [InkNoteWindowController.Action] = []
        editor.onAction = { actions.append($0) }
        editor.perform(.tool(.rectangle))
        try drag(editor, from: CGPoint(x: 100, y: 100), to: CGPoint(x: 200, y: 160))
        settle()
        editor.perform(.tool(.marker))
        try click(editor, CGPoint(x: 400, y: 300))
        editor.setMarkerNote(1, text: "here")
        settle()

        editor.perform(.tool(.select))
        try click(editor, CGPoint(x: 150, y: 150))
        XCTAssertNil(editor.selection, "The inside of an outline is not the shape")
        try click(editor, CGPoint(x: 150, y: 102))
        XCTAssertEqual(editor.selection, .item(0), "Clicking near a side picks the shape")
        let before = editor.noteDocument.items[0]
        try drag(editor, from: CGPoint(x: 150, y: 102), to: CGPoint(x: 190, y: 132))
        XCTAssertEqual(editor.noteDocument.items[0].x, before.x + 40, accuracy: 0.01)
        XCTAssertEqual(editor.noteDocument.items[0].y, before.y + 30, accuracy: 0.01)
        XCTAssertEqual(editor.noteDocument.items[0].stroke, before.stroke, "Moving never reshapes")
        settle()
        editor.perform(.undo)
        XCTAssertEqual(editor.noteDocument.items[0].x, before.x, accuracy: 0.01, "A move is one undo step")
        XCTAssertNil(editor.selection, "Undo lets go of the selection")
        settle()

        try click(editor, CGPoint(x: 400, y: 300))
        XCTAssertEqual(editor.selection, .marker(0))
        editor.perform(.close)
        XCTAssertNil(editor.selection, "Esc lets go of a selection first")
        XCTAssertTrue(actions.isEmpty, "Esc with a selection does not close")
        try click(editor, CGPoint(x: 400, y: 300))
        editor.perform(.deleteSelection)
        XCTAssertTrue(editor.noteDocument.markers.isEmpty)
        XCTAssertEqual(editor.noteDocument.note, "Text", "A deleted marker takes its line along")
        settle()
        editor.perform(.undo)
        XCTAssertEqual(editor.noteDocument.markers.count, 1)
        XCTAssertEqual(editor.noteDocument.note, "Text\n\n\n1: here")

        editor.perform(.tool(.select))
        try click(editor, CGPoint(x: 150, y: 102))
        editor.perform(.tool(.pen))
        XCTAssertNil(editor.selection, "Switching tools clears the selection")
        editor.perform(.close)
        XCTAssertEqual(actions.count, 1, "Esc closes once nothing is selected")
    }

    func testStrayLettersNeverChangeAnything() throws {
        let editor = editor()
        defer { editor.window?.close() }
        editor.perform(.tool(.rectangle))
        let before = editor.noteDocument
        let letter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "k", charactersIgnoringModifiers: "k", isARepeat: false,
            keyCode: UInt16(kVK_ANSI_K)))
        XCTAssertFalse(editor.handleKey(letter))
        editor.textView.keyDown(with: letter)
        XCTAssertEqual(editor.textView.string, "", "A stray letter is not typed while drawing")
        XCTAssertEqual(editor.tool, .rectangle, "A stray letter keeps the tool")
        XCTAssertEqual(editor.noteDocument, before)
    }

    func testEditorActionsCarryTheCurrentNote() throws {
        let editor = editor(InkNoteDocument(note: "Hi"))
        defer { editor.window?.close() }
        var actions: [InkNoteWindowController.Action] = []
        editor.onAction = { actions.append($0) }
        editor.perform(.tool(.pen))
        try drag(editor, from: CGPoint(x: 50, y: 50), to: CGPoint(x: 150, y: 90))
        for command: InkNoteKeymap.Command in [.save, .copyAndSave, .backToNote, .close] { editor.perform(command) }
        let note = editor.noteDocument
        XCTAssertEqual(note.items.count, 1)
        XCTAssertEqual(actions, [.save(note), .copyAndSave(note), .backToNote(note), .close(note)])
        XCTAssertFalse(editor.windowShouldClose(try XCTUnwrap(editor.window)), "The close button asks the flow instead")
        XCTAssertEqual(actions.last, .close(note))
    }

    func testClearIsOneUndoStepAndDropsMarkerLines() throws {
        var document = InkNoteDocument(note: "Text\n\n\n1: one")
        document.markers = [.init(number: 1, x: 50, y: 50, color: "#ff3b30")]
        document.items = [.init(stroke: InkStroke(tool: .pen, color: "#fff", width: 3, points: [InkPoint(x: 0, y: 0, pressure: -1)]),
                                x: 10, y: 10)]
        let editor = editor(document)
        defer { editor.window?.close() }
        editor.perform(.clearInk)
        XCTAssertTrue(editor.noteDocument.items.isEmpty && editor.noteDocument.markers.isEmpty)
        XCTAssertEqual(editor.noteDocument.note, "Text")
        settle()
        editor.perform(.undo)
        XCTAssertEqual(editor.noteDocument, document)
    }

    func testTextGoesOnThePageAndOnlyMarkerLinesGoInTheNoteBox() {
        let text = editor(InkNoteDocument(note: "  Check the header  "))
        defer { text.window?.close() }
        XCTAssertTrue(text.noteBar.isHidden, "Typed text is on the page, not in the Note box")
        XCTAssertEqual(InkNoteRenderer.pageText(text.noteDocument), "Check the header")
        var document = InkNoteDocument(note: "Check the header\n\n\n1: logo")
        document.markers = [.init(number: 1, x: 10, y: 10, color: "#fff")]
        let marked = editor(document)
        defer { marked.window?.close() }
        XCTAssertEqual(marked.noteBar.text, "1: logo")
        XCTAssertGreaterThan(marked.textView.frame.height, 0)
        XCTAssertGreaterThanOrEqual(marked.pageOrigin.x, InkNoteRenderer.margin, "The page is centered with a margin")
    }

    func testNotesUseTheSettingsPaletteWithoutColorsLostOnTheDarkBackground() throws {
        XCTAssertEqual(InkNoteWindowController.noteColors(forPaletteIDs: EditorPalette.defaultIDs).map(\.id),
                       ["red", "blue", "green", "yellow", "white"], "Black is dropped from the default palette")
        XCTAssertEqual(InkNoteWindowController.noteColors(forPaletteIDs: ["purple", "black", "orange"]).map(\.id), ["purple", "orange"])
        XCTAssertEqual(InkNoteWindowController.noteColors(forPaletteIDs: ["black"]).map(\.id), ["white"])

        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let store = SettingsStore(fileURL: root.appendingPathComponent("settings.json"))
        store.update { $0.editorColorIDs = ["cyan", "pink"] }
        let editor = InkNoteWindowController(noteDocument: InkNoteDocument(note: ""), title: "Note", settingsStore: store)
        defer { editor.window?.close() }
        XCTAssertEqual(editor.palette.map(\.id), ["cyan", "pink"])
        store.update { $0.editorColorIDs = ["pink", "white"] }
        XCTAssertEqual(editor.palette.map(\.id), ["pink", "white"], "Settings changes reach an open note")
        XCTAssertEqual(editor.colorHex, EditorPalette.available.first { $0.id == "pink" }?.hex)
    }

    func testEveryToolbarControlShowsItsShortcutAndTheToolbarFits() throws {
        let editor = editor()
        defer { editor.window?.close() }
        let window = try XCTUnwrap(editor.window)
        let host = try XCTUnwrap(window.contentView)
        func buttons(in view: NSView) -> [NSButton] {
            ((view as? NSButton).map { [$0] } ?? []) + view.subviews.flatMap(buttons)
        }
        let hinted = Set(editor.shortcutHints.map { ObjectIdentifier($0.view) })
        let toolbarButtons = buttons(in: host)
        XCTAssertEqual(toolbarButtons.filter { !($0 is InkSwatchButton) }.count, 17)
        for button in toolbarButtons {
            let tip = try XCTUnwrap(button.toolTip)
            XCTAssertTrue(tip.contains("(") && tip.contains(")"), "Tooltip names a shortcut: \(tip)")
            if !(button is InkSwatchButton) { XCTAssertTrue(hinted.contains(ObjectIdentifier(button)), tip) }
        }
        let bar = try XCTUnwrap((host.subviews.first as? NSStackView)?.arrangedSubviews.first as? NSStackView)
        XCTAssertLessThanOrEqual(bar.fittingSize.width, window.minSize.width)
        host.layoutSubtreeIfNeeded()
        for group in bar.arrangedSubviews where !group.subviews.isEmpty {
            XCTAssertEqual(group.frame.width, group.fittingSize.width, accuracy: 1, "Toolbar groups never stretch")
        }
    }

    func testShortcutBadgesSitUnderTheToolbarInsideTheWindow() throws {
        let editor = editor()
        defer { editor.window?.close() }
        let host = try XCTUnwrap(editor.window?.contentView)
        host.layoutSubtreeIfNeeded()
        let view = try XCTUnwrap(editor.shortcutOverlay).makeView(in: host)
        XCTAssertEqual(view.subviews.count, editor.shortcutHints.count + 1)
        let help = try XCTUnwrap(view.subviews.last)
        XCTAssertTrue(view.bounds.contains(help.frame))
        let badges = view.subviews.dropLast()
        for (i, badge) in badges.enumerated() {
            XCTAssertTrue(view.bounds.contains(badge.frame))
            XCTAssertFalse(badge.frame.intersects(help.frame))
            for other in badges.dropFirst(i + 1) { XCTAssertFalse(badge.frame.intersects(other.frame)) }
        }
    }

    func testUndoHistoryIsCappedAtFiftyLevels() {
        let editor = editor()
        defer { editor.window?.close() }
        XCTAssertEqual(editor.history.levelsOfUndo, 50)
    }

    func testTypingWithoutHeightChangeDoesNotForceFullTextViewRedraw() throws {
        var doc = InkNoteDocument(note: "Hello")
        doc.items = [.init(stroke: InkStroke(tool: .pen, color: "#ff3b30", width: 3.2,
                                             points: [InkPoint(x: 0, y: 0, pressure: -1), InkPoint(x: 50, y: 50, pressure: -1)]),
                           x: 20, y: 20)]
        let editor = editor(doc)
        defer { editor.window?.close() }
        editor.perform(.type)
        // First settle layout once after window?.layoutIfNeeded() changed scrollView.contentSize,
        // then simulate typing on the same line (no height/minSize change).
        editor.textDidChange(Notification(name: NSText.didChangeNotification, object: editor.textView))
        editor.textView.string = "Hello!"
        if let lm = editor.textView.layoutManager, let tc = editor.textView.textContainer {
            lm.ensureLayout(for: tc)
        }
        let fullRedrawsBefore = editor.textView.fullRedrawRequests
        editor.textDidChange(Notification(name: NSText.didChangeNotification, object: editor.textView))
        XCTAssertEqual(editor.textView.fullRedrawRequests, fullRedrawsBefore,
                       "Typing on the same line must not force a full textView redraw")
    }

    func testInkNoteRendererDirtyRectSkipsStrokesOutsideDirtyRegion() throws {
        var doc = InkNoteDocument(note: "")
        doc.items = [
            .init(stroke: InkStroke(tool: .shape, color: "#ff0000", width: 6,
                                    points: [InkPoint(x: 0, y: 0, pressure: -1), InkPoint(x: 40, y: 0, pressure: -1)]),
                  x: 10, y: 10),
            .init(stroke: InkStroke(tool: .shape, color: "#00ff00", width: 6,
                                    points: [InkPoint(x: 0, y: 0, pressure: -1), InkPoint(x: 40, y: 0, pressure: -1)]),
                  x: 200, y: 200)
        ]
        let rep = try XCTUnwrap(ImageSafety.makeBitmapRep(pixelsWide: 300, pixelsHigh: 300))
        let bitmapCtx = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep))
        let cg = bitmapCtx.cgContext
        cg.translateBy(x: 0, y: 300)
        cg.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: true)
        // Draw with a dirtyRect covering only the first stroke; second stroke at (200,200) must be culled.
        InkNoteRenderer.draw(doc, dirtyRect: CGRect(x: 0, y: 0, width: 80, height: 40), drawsText: false)
        NSGraphicsContext.restoreGraphicsState()

        let firstPixel = try XCTUnwrap(rep.colorAt(x: 25, y: 10)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(firstPixel.redComponent, 0.8)
        let culledPixel = try XCTUnwrap(rep.colorAt(x: 215, y: 200)?.usingColorSpace(.sRGB))
        XCTAssertLessThan(culledPixel.alphaComponent, 0.05, "Stroke outside dirtyRect must be culled")
    }

    func testDrawModeBlocksTextViewClipboardMutations() throws {
        let editor = editor(InkNoteDocument(note: "Keep this text"))
        defer { editor.window?.close() }
        XCTAssertEqual(editor.mode, .draw)
        editor.textView.setSelectedRange(NSRange(location: 0, length: 4))
        editor.textView.cut(nil)
        XCTAssertEqual(editor.textView.string, "Keep this text", "Cut must not mutate text while in draw mode")
        let cmdV = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command],
                                                  timestamp: 0, windowNumber: 0, context: nil,
                                                  characters: "v", charactersIgnoringModifiers: "v",
                                                  isARepeat: false, keyCode: UInt16(kVK_ANSI_V)))
        XCTAssertFalse(editor.handleKey(cmdV), "Cmd+V must not fire paste command in draw mode")
        XCTAssertEqual(editor.textView.string, "Keep this text")
    }

    func testTextViewEnforcesMaximumNoteLengthForInsertAndPaste() {
        var doc = InkNoteDocument(note: "\n\n\n1: marker note")
        doc.markers = [.init(number: 1, x: 20, y: 20, color: "#ff3b30")]
        let editor = editor(doc)
        defer { editor.window?.close() }
        editor.perform(.type)

        let overLimit = String(repeating: "x", count: InkNoteDocument.maximumNoteLength + 50)
        editor.textView.insertText(overLimit, replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(editor.textView.string, "", "Insertion exceeding maximumNoteLength must be rejected")
        XCTAssertTrue(editor.noteDocument.isSafeToRestore)

        // Insert right up to the safe budget leaving room for marker lines ("\n\n\n1: marker note").
        let markerOverhead = "\n\n\n1: marker note".count
        let exactFit = String(repeating: "a", count: InkNoteDocument.maximumNoteLength - markerOverhead)
        editor.textView.insertText(exactFit, replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(editor.textView.string.count, exactFit.count)
        XCTAssertEqual(editor.noteDocument.note.count, InkNoteDocument.maximumNoteLength)
        XCTAssertTrue(editor.noteDocument.isSafeToRestore)

        // One more character must be rejected because joined note would exceed maximumNoteLength.
        editor.textView.insertText("b", replacementRange: NSRange(location: exactFit.count, length: 0))
        XCTAssertEqual(editor.textView.string.count, exactFit.count)
        XCTAssertTrue(editor.noteDocument.isSafeToRestore)
    }

    func testMidDragUndoClearAndModeSwitchDoNotCrashOnSubsequentDrag() throws {
        // 1. Mid-drag marker + Undo
        do {
            let editor = editor()
            defer { editor.window?.close() }
            editor.perform(.tool(.marker))
            try click(editor, CGPoint(x: 100, y: 100))
            settle()
            editor.canvasMouseDown(try mouse(editor, .leftMouseDown, CGPoint(x: 100, y: 100)))
            editor.perform(.undo)
            editor.canvasMouseDragged(try mouse(editor, .leftMouseDragged, CGPoint(x: 180, y: 160)))
            editor.canvasMouseUp(try mouse(editor, .leftMouseUp, CGPoint(x: 180, y: 160)))
            XCTAssertTrue(editor.noteDocument.markers.isEmpty)
        }

        // 2. Mid-drag selected shape + Clear
        do {
            let editor = editor()
            defer { editor.window?.close() }
            editor.perform(.tool(.rectangle))
            try drag(editor, from: CGPoint(x: 100, y: 100), to: CGPoint(x: 200, y: 160))
            settle()
            editor.perform(.tool(.select))
            editor.canvasMouseDown(try mouse(editor, .leftMouseDown, CGPoint(x: 150, y: 102)))
            XCTAssertEqual(editor.selection, .item(0))
            editor.perform(.clearInk)
            editor.canvasMouseDragged(try mouse(editor, .leftMouseDragged, CGPoint(x: 220, y: 180)))
            editor.canvasMouseUp(try mouse(editor, .leftMouseUp, CGPoint(x: 220, y: 180)))
            XCTAssertTrue(editor.noteDocument.items.isEmpty)
        }

        // 3. Mid-drag marker + mode switch to Type
        do {
            let editor = editor()
            defer { editor.window?.close() }
            editor.perform(.tool(.marker))
            try click(editor, CGPoint(x: 100, y: 100))
            settle()
            editor.canvasMouseDown(try mouse(editor, .leftMouseDown, CGPoint(x: 100, y: 100)))
            editor.setMode(.type)
            editor.canvasMouseDragged(try mouse(editor, .leftMouseDragged, CGPoint(x: 250, y: 250)))
            editor.canvasMouseUp(try mouse(editor, .leftMouseUp, CGPoint(x: 250, y: 250)))
            XCTAssertEqual(editor.noteDocument.markers.first?.x ?? 0, 100, accuracy: 0.01)
        }
    }

    func testInterruptingEraserSweepAndMarkerDragRegistersUndoAndDropsErasedMarkerLines() throws {
        // 1. Mid-eraser-sweep interrupted by switching tool -> registers undo AND strips marker line.
        do {
            let editor = editor()
            defer { editor.window?.close() }
            editor.perform(.tool(.marker))
            try click(editor, CGPoint(x: 120, y: 120))
            editor.setMarkerNote(1, text: "erase me")
            settle()
            XCTAssertEqual(editor.noteDocument.markers.count, 1)
            XCTAssertEqual(editor.noteBar.text, "1: erase me")

            editor.perform(.tool(.eraser))
            editor.canvasMouseDown(try mouse(editor, .leftMouseDown, CGPoint(x: 120, y: 120)))
            XCTAssertTrue(editor.noteDocument.markers.isEmpty, "Eraser removes marker live during sweep")

            // Switch tool before mouseUp!
            editor.setTool(.pen)
            settle()
            XCTAssertEqual(editor.noteDocument.note, "", "Erased marker's note line must be removed on tool switch")
            XCTAssertTrue(editor.noteBar.isHidden)
            XCTAssertTrue(editor.history.canUndo, "Interrupted eraser sweep must register an undo step")

            editor.undo()
            XCTAssertEqual(editor.noteDocument.markers.count, 1, "Undo must restore the erased marker")
            XCTAssertEqual(editor.noteDocument.note, "1: erase me", "Undo must restore the erased marker's note line")
            XCTAssertEqual(editor.noteBar.text, "1: erase me")
        }

        // 2. Mid-marker-drag interrupted by switching mode -> commits move with undo step.
        do {
            let editor = editor()
            defer { editor.window?.close() }
            editor.perform(.tool(.marker))
            try click(editor, CGPoint(x: 100, y: 100))
            settle()

            editor.canvasMouseDown(try mouse(editor, .leftMouseDown, CGPoint(x: 100, y: 100)))
            editor.canvasMouseDragged(try mouse(editor, .leftMouseDragged, CGPoint(x: 200, y: 160)))
            XCTAssertEqual(editor.noteDocument.markers.first?.x ?? 0, 200, accuracy: 0.5)

            // Switch mode before mouseUp!
            editor.setMode(.type)
            settle()
            XCTAssertEqual(editor.noteDocument.markers.first?.x ?? 0, 200, accuracy: 0.5)
            XCTAssertTrue(editor.history.canUndo)

            editor.undo()
            XCTAssertEqual(editor.noteDocument.markers.first?.x ?? 0, 100, accuracy: 0.5,
                           "Undo after mode-interrupted drag must restore original marker position")
        }

        // 3. Mid-drag Undo cancels in-progress drag cleanly without losing the marker.
        do {
            let editor = editor()
            defer { editor.window?.close() }
            editor.perform(.tool(.marker))
            try click(editor, CGPoint(x: 100, y: 100))
            settle()

            editor.canvasMouseDown(try mouse(editor, .leftMouseDown, CGPoint(x: 100, y: 100)))
            editor.canvasMouseDragged(try mouse(editor, .leftMouseDragged, CGPoint(x: 220, y: 180)))
            editor.perform(.undo)
            XCTAssertEqual(editor.noteDocument.markers.count, 1, "Mid-drag Cmd+Z should cancel the drag first")
            XCTAssertEqual(editor.noteDocument.markers.first?.x ?? 0, 100, accuracy: 0.5)

            editor.perform(.undo)
            XCTAssertTrue(editor.noteDocument.markers.isEmpty, "Next Cmd+Z undoes placing the marker")
        }

        // 4. Mid-eraser-sweep Clear restores pre-sweep document on Undo.
        do {
            let editor = editor()
            defer { editor.window?.close() }
            editor.perform(.tool(.marker))
            try click(editor, CGPoint(x: 120, y: 120))
            editor.setMarkerNote(1, text: "keep on undo")
            settle()
            let beforeSweep = editor.noteDocument

            editor.perform(.tool(.eraser))
            editor.canvasMouseDown(try mouse(editor, .leftMouseDown, CGPoint(x: 120, y: 120)))
            editor.perform(.clearInk)
            settle()
            XCTAssertTrue(editor.noteDocument.markers.isEmpty)
            XCTAssertEqual(editor.noteDocument.note, "")

            editor.perform(.undo)
            XCTAssertEqual(editor.noteDocument, beforeSweep,
                           "Undoing Clear after mid-sweep interruption must restore the clean pre-sweep state")
        }
    }

    func testEqualLengthReplacementOfTrailingSpaceAtLimitIsRejectedWhileShrinkingIsAllowed() {
        var doc = InkNoteDocument(note: "\n\n\n1: marker note")
        doc.markers = [.init(number: 1, x: 20, y: 20, color: "#ff3b30")]
        let editor = editor(doc)
        defer { editor.window?.close() }
        editor.perform(.type)

        let markerOverhead = "\n\n\n1: marker note".count
        let exactFit = String(repeating: "a", count: InkNoteDocument.maximumNoteLength - markerOverhead)
        editor.textView.insertText(exactFit, replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(editor.noteDocument.note.count, InkNoteDocument.maximumNoteLength)

        // Appending a trailing space fits because joined note trims trailing whitespace.
        editor.textView.insertText(" ", replacementRange: NSRange(location: exactFit.count, length: 0))
        XCTAssertEqual(editor.textView.string.count, exactFit.count + 1)
        XCTAssertEqual(editor.noteDocument.note.count, InkNoteDocument.maximumNoteLength)

        // Equal-length replacement of that trailing space with a letter would push joined length to 10,001 -> must be rejected!
        let trailingSpaceRange = NSRange(location: exactFit.count, length: 1)
        XCTAssertFalse(editor.textView.shouldChangeText(in: trailingSpaceRange, replacementString: "b"),
                       "Equal-length replacement turning trailing whitespace into non-whitespace must be rejected at limit")
        editor.textView.insertText("b", replacementRange: trailingSpaceRange)
        XCTAssertEqual(editor.noteDocument.note.count, InkNoteDocument.maximumNoteLength)
        XCTAssertTrue(editor.noteDocument.isSafeToRestore)

        // Deleting/shrinking an already oversized note must remain allowed so the user can repair it.
        editor.textView.string = String(repeating: "z", count: InkNoteDocument.maximumNoteLength + 5)
        XCTAssertFalse(editor.textView.shouldChangeText(in: NSRange(location: 0, length: 1), replacementString: "q"),
                       "Non-shrinking edit on an already oversized note must be rejected")
        XCTAssertTrue(editor.textView.shouldChangeText(in: NSRange(location: 0, length: 1), replacementString: ""),
                      "Deleting from an already oversized note must be allowed")
    }

    func testEditorCapsMarkersAtInkNoteDocumentMaximumMarkers() {
        var doc = InkNoteDocument(note: "Many markers")
        doc.markers = (1...InkNoteDocument.maximumMarkers).map {
            .init(number: $0, x: CGFloat($0 % 50) * 10, y: CGFloat($0 / 50) * 10, color: "#ff3b30")
        }
        let editor = editor(doc)
        defer { editor.window?.close() }
        XCTAssertEqual(editor.noteDocument.markers.count, InkNoteDocument.maximumMarkers)
        XCTAssertTrue(editor.noteDocument.isSafeToRestore)

        editor.addMarker(at: CGPoint(x: 200, y: 200))
        XCTAssertEqual(editor.noteDocument.markers.count, InkNoteDocument.maximumMarkers,
                       "Editor must not allow adding a marker past InkNoteDocument.maximumMarkers")
        XCTAssertTrue(editor.noteDocument.isSafeToRestore)
    }
}
