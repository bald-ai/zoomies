import AppKit
import Carbon
import XCTest
@testable import Zoomies

final class EditorWindowControllerTests: XCTestCase {
    func testScrollIsLockedWhenCanvasFitsAndZoomedViewportCanPan() throws {
        _ = NSApplication.shared
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let controller = EditorWindowController(image: TestSupport.solidImage(width: 100, height: 80),
            settingsStore: SettingsStore(fileURL: root.appendingPathComponent("settings.json")))
        defer { controller.dismissWithoutCompletion() }
        let canvas = try XCTUnwrap(findCanvas(in: controller.window?.contentView))
        let scroll = try XCTUnwrap(canvas.enclosingScrollView)
        let cg = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -40, wheel2: 0, wheel3: 0))
        let event = try XCTUnwrap(NSEvent(cgEvent: cg))
        let initial = scroll.contentView.bounds.origin
        scroll.scrollWheel(with: event)
        XCTAssertEqual(scroll.contentView.bounds.origin, initial)
        let initialMagnification = scroll.magnification
        for _ in 0..<10 { canvas.onKeyCommand?(.zoomIn) }
        XCTAssertGreaterThan(scroll.magnification, initialMagnification)
        let zoomed = scroll.contentView.bounds.origin
        scroll.scrollWheel(with: event)
        XCTAssertGreaterThanOrEqual(scroll.contentView.bounds.origin.y, zoomed.y)
        XCTAssertFalse(try XCTUnwrap(controller.window).isVisible)
    }

    func testAddingNoteGrowsWindowSoCanvasStaysUnscrollable() throws {
        _ = NSApplication.shared
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let controller = EditorWindowController(image: TestSupport.solidImage(width: 600, height: 120),
            settingsStore: SettingsStore(fileURL: root.appendingPathComponent("settings.json")))
        defer { controller.dismissWithoutCompletion() }
        let window = try XCTUnwrap(controller.window)
        let canvas = try XCTUnwrap(findCanvas(in: window.contentView))
        let scroll = try XCTUnwrap(canvas.enclosingScrollView)
        let clipHeight = scroll.contentView.bounds.height
        let windowHeight = window.frame.height

        controller.updateNotePreview("1: test\n2: another line")

        XCTAssertGreaterThan(window.frame.height, windowHeight)
        XCTAssertEqual(scroll.contentView.bounds.height, clipHeight, accuracy: 1)
        let cg = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -40, wheel2: 0, wheel3: 0))
        let initial = scroll.contentView.bounds.origin
        scroll.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: cg)))
        XCTAssertEqual(scroll.contentView.bounds.origin, initial)

        controller.updateNotePreview("")
        XCTAssertEqual(window.frame.height, windowHeight, accuracy: 1)
    }

    func testAddingNoteKeepsAutoZoomedSmallImageSize() throws {
        _ = NSApplication.shared
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        for size in [NSSize(width: 300, height: 100), NSSize(width: 100, height: 80)] {
            let controller = EditorWindowController(image: TestSupport.solidImage(width: size.width, height: size.height),
                settingsStore: SettingsStore(fileURL: root.appendingPathComponent("settings.json")))
            defer { controller.dismissWithoutCompletion() }
            let canvas = try XCTUnwrap(findCanvas(in: controller.window?.contentView))
            let scroll = try XCTUnwrap(canvas.enclosingScrollView)
            let openingMagnification = scroll.magnification

            controller.updateNotePreview("1: test")
            XCTAssertEqual(scroll.magnification, openingMagnification, accuracy: 0.0001, "\(size)")
            controller.updateNotePreview("1: test\n2: another")
            XCTAssertEqual(scroll.magnification, openingMagnification, accuracy: 0.0001, "\(size)")
            controller.updateNotePreview("")
            XCTAssertEqual(scroll.magnification, openingMagnification, accuracy: 0.0001, "\(size)")
        }
    }

    func testMassiveNoteOnFullSizeImageCapsBarAndRefitsImage() throws {
        _ = NSApplication.shared
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let controller = EditorWindowController(image: TestSupport.solidImage(width: 3000, height: 2000),
            settingsStore: SettingsStore(fileURL: root.appendingPathComponent("settings.json")))
        defer { controller.dismissWithoutCompletion() }
        let window = try XCTUnwrap(controller.window)
        let canvas = try XCTUnwrap(findCanvas(in: window.contentView))
        let scroll = try XCTUnwrap(canvas.enclosingScrollView)
        let openingMagnification = scroll.magnification

        let massive = (1...40).map { "\($0): " + String(repeating: "long note text ", count: 2) }.joined(separator: "\n")
        controller.updateNotePreview(massive)

        let bar = try XCTUnwrap(findView(EditorNotePreviewBar.self, in: window.contentView))
        XCTAssertLessThanOrEqual(bar.frame.height, bar.maxHeight + 0.5)
        XCTAssertLessThan(bar.frame.height, bar.textHeight(forWidth: bar.frame.width))
        XCTAssertLessThan(scroll.magnification, openingMagnification)
        try assertCanvasIsNotScrollable(scroll)

        controller.updateNotePreview("")
        XCTAssertEqual(scroll.magnification, openingMagnification, accuracy: 0.0001)
        try assertCanvasIsNotScrollable(scroll)
    }

    func testOpeningWithLongNoteKeepsImageOnlyWindowWidth() throws {
        _ = NSApplication.shared
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let store = SettingsStore(fileURL: root.appendingPathComponent("settings.json"))
        let image = TestSupport.solidImage(width: 3000, height: 2000)
        let plain = EditorWindowController(image: image, settingsStore: store)
        defer { plain.dismissWithoutCompletion() }
        let note = String(repeating: "A long note that wraps across the whole bar. ", count: 30)
        let noted = EditorWindowController(image: image, settingsStore: store, notePreview: note)
        defer { noted.dismissWithoutCompletion() }

        let plainWindow = try XCTUnwrap(plain.window)
        let notedWindow = try XCTUnwrap(noted.window)
        XCTAssertEqual(notedWindow.frame.width, plainWindow.frame.width, accuracy: 1)
        XCTAssertGreaterThan(notedWindow.frame.height, 0)
    }

    func testManualZoomIsKeptWhenNoteChanges() throws {
        _ = NSApplication.shared
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let controller = EditorWindowController(image: TestSupport.solidImage(width: 3000, height: 2000),
            settingsStore: SettingsStore(fileURL: root.appendingPathComponent("settings.json")))
        defer { controller.dismissWithoutCompletion() }
        let canvas = try XCTUnwrap(findCanvas(in: controller.window?.contentView))
        let scroll = try XCTUnwrap(canvas.enclosingScrollView)
        canvas.onKeyCommand?(.zoomIn)
        let zoomed = scroll.magnification

        controller.updateNotePreview((1...40).map { "\($0): note" }.joined(separator: "\n"))

        XCTAssertEqual(scroll.magnification, zoomed, accuracy: 0.0001)
    }

    func testZoomingOutAndBackLeavesNoBlankScrollableMargin() throws {
        _ = NSApplication.shared
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let controller = EditorWindowController(image: TestSupport.solidImage(width: 600, height: 120),
            settingsStore: SettingsStore(fileURL: root.appendingPathComponent("settings.json")))
        defer { controller.dismissWithoutCompletion() }
        let canvas = try XCTUnwrap(findCanvas(in: controller.window?.contentView))
        let scroll = try XCTUnwrap(canvas.enclosingScrollView)

        for _ in 0..<3 { canvas.onKeyCommand?(.zoomOut) }
        canvas.onKeyCommand?(.zoomReset)

        try assertCanvasIsNotScrollable(scroll)
    }

    func testDragFromEmptyChromeDrawsAndShowsOnInkLayer() throws {
        _ = NSApplication.shared
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let controller = EditorWindowController(image: TestSupport.solidImage(width: 900, height: 500),
            settingsStore: SettingsStore(fileURL: root.appendingPathComponent("settings.json")))
        defer { controller.dismissWithoutCompletion() }
        let window = try XCTUnwrap(controller.window)
        let content = try XCTUnwrap(window.contentView)
        content.layoutSubtreeIfNeeded()
        let ink = try XCTUnwrap(findView(EditorChromeInkView.self, in: content))
        let start = NSPoint(x: 80, y: content.bounds.height - 60)
        let end = NSPoint(x: 300, y: content.bounds.height / 2)

        XCTAssertTrue(controller.handleChromeMouseEvent(try mouseEvent(.leftMouseDown, at: start, in: window), isKeyWindow: true))
        ink.needsDisplay = false
        XCTAssertTrue(controller.handleChromeMouseEvent(try mouseEvent(.leftMouseDragged, at: end, in: window), isKeyWindow: true))
        XCTAssertTrue(ink.needsDisplay)
        XCTAssertTrue(controller.handleChromeMouseEvent(try mouseEvent(.leftMouseUp, at: end, in: window), isKeyWindow: true))
        XCTAssertEqual(controller.currentEditableState()?.items.count, 1)
    }

    func testInteriorDragSkipsChromeInkInvalidationAndClearingChromeInkRunsOnce() throws {
        _ = NSApplication.shared
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let controller = EditorWindowController(image: TestSupport.solidImage(width: 900, height: 500),
            settingsStore: SettingsStore(fileURL: root.appendingPathComponent("settings.json")))
        defer { controller.dismissWithoutCompletion() }
        let window = try XCTUnwrap(controller.window)
        let content = try XCTUnwrap(window.contentView)
        content.layoutSubtreeIfNeeded()
        let canvas = try XCTUnwrap(findCanvas(in: content))
        let ink = try XCTUnwrap(findView(EditorChromeInkView.self, in: content))

        var chromeInvalidations: [NSRect?] = []
        controller.onChromeInkInvalidation = { chromeInvalidations.append($0) }

        // Start clean: draw entirely inside the visible viewport.
        canvas.setTool(.pen)
        chromeInvalidations.removeAll()
        let innerStart = NSPoint(x: canvas.baseImageBounds.minX + 30, y: canvas.baseImageBounds.minY + 30)
        let innerEnd = NSPoint(x: canvas.baseImageBounds.minX + 120, y: canvas.baseImageBounds.minY + 90)
        canvas.mouseDown(with: mouseEvent(type: .leftMouseDown, canvas: canvas, location: innerStart))
        XCTAssertTrue(chromeInvalidations.isEmpty, "Interior mouseDown must not invalidate chromeInkView")
        canvas.mouseDragged(with: mouseEvent(type: .leftMouseDragged, canvas: canvas, location: innerEnd))
        XCTAssertTrue(chromeInvalidations.isEmpty, "Interior drag must not invalidate chromeInkView")
        canvas.mouseUp(with: mouseEvent(type: .leftMouseUp, canvas: canvas, location: innerEnd))
        XCTAssertTrue(chromeInvalidations.isEmpty, "Interior mouseUp must not invalidate chromeInkView")

        // Now draw from empty chrome into the viewport -> chromeInkView MUST invalidate
        // (and drag must use a partial rect smaller than chromeInkView.bounds).
        let chromeStart = NSPoint(x: 80, y: content.bounds.height - 60)
        let chromeEnd = NSPoint(x: 300, y: content.bounds.height / 2)
        XCTAssertTrue(controller.handleChromeMouseEvent(try mouseEvent(.leftMouseDown, at: chromeStart, in: window), isKeyWindow: true))
        XCTAssertEqual(chromeInvalidations.count, 1)
        chromeInvalidations.removeAll()
        XCTAssertTrue(controller.handleChromeMouseEvent(try mouseEvent(.leftMouseDragged, at: chromeEnd, in: window), isKeyWindow: true))
        XCTAssertEqual(chromeInvalidations.count, 1)
        let partialRect = try XCTUnwrap(chromeInvalidations.first ?? nil)
        XCTAssertTrue(partialRect.width < ink.bounds.width || partialRect.height < ink.bounds.height,
                      "Chrome drag must invalidate a partial dirty rect rather than the full bounds")
        XCTAssertTrue(controller.handleChromeMouseEvent(try mouseEvent(.leftMouseUp, at: chromeEnd, in: window), isKeyWindow: true))

        // Undoing the chrome stroke needs one clearing invalidation, and a subsequent
        // interior invalidation must skip chromeInkView again.
        chromeInvalidations.removeAll()
        canvas.undo()
        XCTAssertEqual(chromeInvalidations.count, 1, "Clearing the last overflowing stroke must invalidate chromeInkView once")
        chromeInvalidations.removeAll()
        canvas.needsDisplay = true
        XCTAssertTrue(chromeInvalidations.isEmpty, "Once chrome ink is clean, further interior redraws must skip chromeInkView")
    }

    func testEditorNotePreviewBarMemoizesHeightAndUpdatesOnTextOrWidthChange() {
        let bar = EditorNotePreviewBar(text: "First line of note text", maxHeight: 200)
        let initial = bar.textHeight(forWidth: 300)
        XCTAssertGreaterThan(initial, 0)
        XCTAssertEqual(bar.textHeight(forWidth: 300), initial, accuracy: 0.01)

        // Narrower width wraps and increases height.
        let narrow = bar.textHeight(forWidth: 80)
        XCTAssertGreaterThan(narrow, initial)

        // Changing text invalidates the memoized height.
        bar.text = "Line 1\nLine 2\nLine 3\nLine 4"
        let taller = bar.textHeight(forWidth: 300)
        XCTAssertGreaterThan(taller, initial)
    }

    func testChromePressLeavesClickToolsControlsAndInactiveWindowsAlone() throws {
        _ = NSApplication.shared
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let controller = EditorWindowController(image: TestSupport.solidImage(width: 900, height: 500),
            settingsStore: SettingsStore(fileURL: root.appendingPathComponent("settings.json")))
        defer { controller.dismissWithoutCompletion() }
        let window = try XCTUnwrap(controller.window)
        let content = try XCTUnwrap(window.contentView)
        content.layoutSubtreeIfNeeded()
        let canvas = try XCTUnwrap(findCanvas(in: content))
        let chrome = try mouseEvent(.leftMouseDown, at: NSPoint(x: 80, y: content.bounds.height - 60), in: window)

        XCTAssertFalse(controller.handleChromeMouseEvent(chrome, isKeyWindow: false))
        canvas.onKeyCommand?(.selectTool(.text))
        XCTAssertFalse(controller.handleChromeMouseEvent(chrome, isKeyWindow: true))
        canvas.onKeyCommand?(.selectTool(.marker))
        XCTAssertFalse(controller.handleChromeMouseEvent(chrome, isKeyWindow: true))
        canvas.onKeyCommand?(.selectTool(.pen))
        // Presses on the canvas itself and on toolbar buttons keep their normal routing.
        let scroll = try XCTUnwrap(canvas.enclosingScrollView)
        let onCanvas = scroll.convert(NSPoint(x: scroll.bounds.midX, y: scroll.bounds.midY), to: nil)
        XCTAssertFalse(controller.handleChromeMouseEvent(try mouseEvent(.leftMouseDown, at: onCanvas, in: window), isKeyWindow: true))
        let button = try XCTUnwrap(findView(NSButton.self, in: content))
        let onButton = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
        XCTAssertFalse(controller.handleChromeMouseEvent(try mouseEvent(.leftMouseDown, at: onButton, in: window), isKeyWindow: true))
        // The strip straight above the toolbar is not drawable.
        let aboveToolbar = NSPoint(x: onButton.x, y: content.bounds.height - 4)
        XCTAssertFalse(controller.handleChromeMouseEvent(try mouseEvent(.leftMouseDown, at: aboveToolbar, in: window), isKeyWindow: true))
        XCTAssertEqual(controller.currentEditableState()?.items.count ?? 0, 0)
    }

    func testEditorFinalActionsDeliverImageAndEditableStateOnlyForSavingActions() throws {
        for action: ScreenshotFinalAction in [.saveOnly, .copyAndSave, .copyAndDelete, .deleteOnly, .closeOnly] {
            let root = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.removeIfExists(root) }
            let store = SettingsStore(fileURL: root.appendingPathComponent("settings.json"))
            store.update { $0.confirmBeforeClosing = true }
            let controller = EditorWindowController(image: TestSupport.solidImage(width: 100, height: 80), settingsStore: store)
            let canvas = try XCTUnwrap(findCanvas(in: controller.window?.contentView))
            drawStroke(on: canvas, from: NSPoint(x: 10, y: 20), to: NSPoint(x: 70, y: 20))
            var confirmed = false
            controller.onConfirmDelete = { confirmed }
            controller.onConfirmClose = { confirmed }
            var delivered: [ScreenshotFinalAction] = []
            controller.onComplete = { image, result, state in
                delivered.append(result)
                if result == .deleteOnly || result == .closeOnly {
                    XCTAssertNil(image)
                    XCTAssertNil(state)
                } else {
                    XCTAssertNotNil(image)
                    XCTAssertEqual(state?.items.count, 1)
                }
            }
            if action == .deleteOnly || action == .closeOnly {
                canvas.onKeyCommand?(.finalAction(action))
                XCTAssertTrue(delivered.isEmpty)
                XCTAssertEqual(controller.currentEditableState()?.items.count, 1)
            }
            confirmed = true
            canvas.onKeyCommand?(.finalAction(action))
            XCTAssertEqual(delivered, [action])
            XCTAssertFalse(try XCTUnwrap(controller.window).isVisible)
        }
    }

    func testCanvasKeyCommandsReachTheirEditorActions() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let controller = EditorWindowController(image: TestSupport.solidImage(width: 100, height: 80),
            settingsStore: SettingsStore(fileURL: root.appendingPathComponent("settings.json")))
        defer { controller.dismissWithoutCompletion() }
        let canvas = try XCTUnwrap(findCanvas(in: controller.window?.contentView))
        let scroll = try XCTUnwrap(canvas.enclosingScrollView)
        let colors = EditorPalette.colors(for: EditorPalette.defaultIDs).map(\.color)
        let send = { (command: EditorCanvasView.KeyCommand) in canvas.onKeyCommand?(command) }

        send(.selectTool(.rectangle))
        XCTAssertEqual(canvas.currentTool, .rectangle)

        XCTAssertEqual(canvas.currentColor, colors[0])
        send(.cycleColor)
        XCTAssertEqual(canvas.currentColor, colors[1])

        drawStroke(on: canvas, from: NSPoint(x: 10, y: 20), to: NSPoint(x: 70, y: 20))
        XCTAssertEqual(controller.currentEditableState()?.items.count, 1)
        send(.undo)
        XCTAssertEqual(controller.currentEditableState()?.items.count, 0)
        send(.redo)
        XCTAssertEqual(controller.currentEditableState()?.items.count, 1)
        send(.clear)
        XCTAssertEqual(controller.currentEditableState()?.items.count, 0)

        let initialMagnification = scroll.magnification
        for _ in 0..<3 { send(.zoomIn) }
        let zoomedIn = scroll.magnification
        XCTAssertGreaterThan(zoomedIn, initialMagnification)
        send(.zoomOut)
        XCTAssertLessThan(scroll.magnification, zoomedIn)
        send(.zoomReset)
        XCTAssertEqual(scroll.magnification, initialMagnification, accuracy: 0.001)

        var backToNoteCount = 0
        controller.onBackToNote = { backToNoteCount += 1 }
        send(.backToNote)
        XCTAssertEqual(backToNoteCount, 1)
    }

    func testMonitorUndoRedoOnlyConsumesEditorCommandKeysInItsOwnWindow() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let controller = EditorWindowController(image: TestSupport.solidImage(width: 100, height: 80),
            settingsStore: SettingsStore(fileURL: root.appendingPathComponent("settings.json")))
        defer { controller.dismissWithoutCompletion() }
        let canvas = try XCTUnwrap(findCanvas(in: controller.window?.contentView))
        drawStroke(on: canvas, from: NSPoint(x: 10, y: 20), to: NSPoint(x: 70, y: 20))
        let undo = try keyEvent(keyCode: UInt16(kVK_ANSI_Z), modifierFlags: [.command], characters: "z")
        XCTAssertTrue(controller.handleMonitoredEvent(undo, isKeyWindow: false, isEditingText: false) === undo)
        XCTAssertTrue(controller.handleMonitoredEvent(undo, isKeyWindow: true, isEditingText: true) === undo)
        XCTAssertEqual(controller.currentEditableState()?.items.count, 1)
        XCTAssertNil(controller.handleMonitoredEvent(undo, isKeyWindow: true, isEditingText: false))
        XCTAssertEqual(controller.currentEditableState()?.items.count, 0)
        let redo = try keyEvent(keyCode: UInt16(kVK_ANSI_Z), modifierFlags: [.command, .shift], characters: "Z")
        XCTAssertNil(controller.handleMonitoredEvent(redo, isKeyWindow: true, isEditingText: false))
        XCTAssertEqual(controller.currentEditableState()?.items.count, 1)
        for event in [try keyEvent(keyCode: UInt16(kVK_ANSI_Z), modifierFlags: [], characters: "z"),
                      try keyEvent(keyCode: UInt16(kVK_ANSI_A), modifierFlags: [.command], characters: "a")] {
            XCTAssertTrue(controller.handleMonitoredEvent(event, isKeyWindow: true, isEditingText: false) === event)
        }
        XCTAssertEqual(controller.currentEditableState()?.items.count, 1)
        XCTAssertFalse(try XCTUnwrap(controller.window).isVisible)
    }

    func testWindowCommandUndoRedoAndNewStrokeInvalidatesRedo() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(directory) }

        let settingsStore = SettingsStore(
            fileManager: .default,
            fileURL: directory.appendingPathComponent("settings.json")
        )
        let controller = EditorWindowController(
            image: TestSupport.solidImage(width: 100, height: 80),
            settingsStore: settingsStore
        )
        defer { controller.dismissWithoutCompletion() }

        let window = try XCTUnwrap(controller.window)
        let canvas = try XCTUnwrap(findCanvas(in: window.contentView))
        XCTAssertTrue(window.makeFirstResponder(canvas))

        drawStroke(on: canvas,
                   from: NSPoint(x: 10, y: 20),
                   to: NSPoint(x: 70, y: 20))
        XCTAssertEqual(controller.currentEditableState()?.items.count, 1)

        XCTAssertTrue(window.performKeyEquivalent(with: try keyEvent(
            keyCode: UInt16(kVK_ANSI_Z), modifierFlags: [.command], characters: "z"
        )))
        XCTAssertEqual(controller.currentEditableState()?.items.count, 0)

        XCTAssertTrue(window.performKeyEquivalent(with: try keyEvent(
            keyCode: UInt16(kVK_ANSI_Z), modifierFlags: [.command, .shift], characters: "Z"
        )))
        XCTAssertEqual(controller.currentEditableState()?.items.count, 1)

        XCTAssertTrue(window.performKeyEquivalent(with: try keyEvent(
            keyCode: UInt16(kVK_ANSI_Z), modifierFlags: [.command], characters: "z"
        )))
        XCTAssertEqual(controller.currentEditableState()?.items.count, 0)

        drawStroke(on: canvas,
                   from: NSPoint(x: 10, y: 50),
                   to: NSPoint(x: 70, y: 50))
        XCTAssertEqual(controller.currentEditableState()?.items.count, 1)

        XCTAssertTrue(window.performKeyEquivalent(with: try keyEvent(
            keyCode: UInt16(kVK_ANSI_Z), modifierFlags: [.command, .shift], characters: "Z"
        )))
        XCTAssertEqual(controller.currentEditableState()?.items.count, 1)
    }

    func testApplicationKeyDispatchRoutesUndoToVisibleEditor() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(directory) }

        let settingsStore = SettingsStore(
            fileManager: .default,
            fileURL: directory.appendingPathComponent("settings.json")
        )
        let controller = EditorWindowController(
            image: TestSupport.solidImage(width: 100, height: 80),
            settingsStore: settingsStore
        )
        defer { controller.dismissWithoutCompletion() }
        controller.show()

        let window = try XCTUnwrap(controller.window)
        let canvas = try XCTUnwrap(findCanvas(in: window.contentView))
        drawStroke(on: canvas,
                   from: NSPoint(x: 10, y: 20),
                   to: NSPoint(x: 70, y: 20))
        XCTAssertEqual(controller.currentEditableState()?.items.count, 1)

        NSApp.sendEvent(try keyEvent(
            keyCode: UInt16(kVK_ANSI_Z),
            modifierFlags: [.command],
            characters: "z",
            windowNumber: window.windowNumber
        ))

        XCTAssertEqual(controller.currentEditableState()?.items.count, 0)
    }

    func testToolbarRedoButtonRestoresUndoneStroke() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(directory) }

        let settingsStore = SettingsStore(
            fileManager: .default,
            fileURL: directory.appendingPathComponent("settings.json")
        )
        let controller = EditorWindowController(
            image: TestSupport.solidImage(width: 100, height: 80),
            settingsStore: settingsStore
        )
        defer { controller.dismissWithoutCompletion() }

        let window = try XCTUnwrap(controller.window)
        let canvas = try XCTUnwrap(findCanvas(in: window.contentView))
        drawStroke(on: canvas,
                   from: NSPoint(x: 10, y: 20),
                   to: NSPoint(x: 70, y: 20))
        canvas.undo()
        XCTAssertEqual(controller.currentEditableState()?.items.count, 0)

        let redoButton = try XCTUnwrap(findButton(
            in: window.contentView,
            toolTip: "Redo (Cmd+Shift+Z)"
        ))
        redoButton.performClick(nil)

        XCTAssertEqual(controller.currentEditableState()?.items.count, 1)
    }

    func testEditableStateUsesCleanBaseInsteadOfPendingComposite() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(directory) }

        let basePNG = try TestSupport.solidImagePNGData(width: 100, height: 80, color: .systemBlue)
        let state = EditorCanvasState(baseImagePNG: basePNG, items: [
            .arrow(start: .init(NSPoint(x: 30, y: 40)), end: .init(NSPoint(x: 70, y: 40)),
                   color: .init(NSColor(deviceRed: 1, green: 0, blue: 0, alpha: 0.5)), lineWidth: 4)
        ])
        let baseImage = try XCTUnwrap(NSImage(data: basePNG))
        let sourceCanvas = EditorCanvasView(image: baseImage, initialState: state)
        let pendingComposite = sourceCanvas.compositeImage()
        let settingsStore = SettingsStore(
            fileManager: .default,
            fileURL: directory.appendingPathComponent("settings.json")
        )

        let controller = EditorWindowController(image: pendingComposite,
                                                settingsStore: settingsStore,
                                                initialState: state)
        defer { controller.dismissWithoutCompletion() }

        let expected = try color(in: pendingComposite, at: NSPoint(x: 26, y: 16))
        let actual = try color(in: controller.currentCompositeImage(), at: NSPoint(x: 26, y: 16))
        XCTAssertEqual(actual.redComponent, expected.redComponent, accuracy: 0.02)
        XCTAssertEqual(actual.greenComponent, expected.greenComponent, accuracy: 0.02)
        XCTAssertEqual(actual.blueComponent, expected.blueComponent, accuracy: 0.02)
    }

    func testRedCloseDeletesNewScreenshotLikeEscape() throws {
        try assertRedCloseAction(escapeKeyDeletesFile: true) { action in
            guard case .deleteOnly = action else {
                return XCTFail("Expected red close to delete a new screenshot")
            }
        }
    }

    func testRedCloseDiscardsEditsToExistingImageLikeEscape() throws {
        try assertRedCloseAction(escapeKeyDeletesFile: false) { action in
            guard case .closeOnly = action else {
                return XCTFail("Expected red close to discard edits without deleting the original")
            }
        }
    }

    func testRedCloseCancelledByConfirmationKeepsWindowOpen() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(directory) }

        let settingsStore = SettingsStore(
            fileManager: .default,
            fileURL: directory.appendingPathComponent("settings.json")
        )
        let controller = EditorWindowController(
            image: TestSupport.solidImage(),
            settingsStore: settingsStore,
            escapeKeyDeletesFile: true
        )
        var completed = false
        var prompts = 0
        controller.onComplete = { _, _, _ in completed = true }
        controller.onConfirmDelete = { prompts += 1; return false }

        // performClose simulates a real red-X click (programmatic close()
        // skips the should-close query).
        controller.window?.performClose(nil)

        XCTAssertEqual(prompts, 1, "Cancelling must ask exactly once.")
        XCTAssertFalse(completed, "Cancelling must not complete the workflow, so the editor stays open.")
    }

    func testRedCloseConfirmedAsksOnceAndDeletes() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(directory) }

        let settingsStore = SettingsStore(
            fileManager: .default,
            fileURL: directory.appendingPathComponent("settings.json")
        )
        let controller = EditorWindowController(
            image: TestSupport.solidImage(),
            settingsStore: settingsStore,
            escapeKeyDeletesFile: true
        )
        var receivedAction: ScreenshotFinalAction?
        var prompts = 0
        controller.onComplete = { _, action, _ in receivedAction = action }
        controller.onConfirmDelete = { prompts += 1; return true }

        controller.window?.performClose(nil)

        XCTAssertEqual(prompts, 1, "One red-close must ask exactly once.")
        guard let receivedAction else {
            return XCTFail("Expected closing the editor window to complete the workflow")
        }
        guard case .deleteOnly = receivedAction else {
            return XCTFail("Expected a confirmed red close to delete")
        }
    }

    private func assertRedCloseAction(
        escapeKeyDeletesFile: Bool,
        verify: (ScreenshotFinalAction) -> Void
    ) throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(directory) }

        let settingsStore = SettingsStore(
            fileManager: .default,
            fileURL: directory.appendingPathComponent("settings.json")
        )
        let controller = EditorWindowController(
            image: TestSupport.solidImage(),
            settingsStore: settingsStore,
            escapeKeyDeletesFile: escapeKeyDeletesFile
        )
        var receivedAction: ScreenshotFinalAction?
        controller.onComplete = { _, action, _ in
            receivedAction = action
        }

        controller.window?.close()

        guard let receivedAction else {
            return XCTFail("Expected closing the editor window to complete the workflow")
        }
        verify(receivedAction)
    }

    func testRedCloseDoesNotCompositeDiscardedEdits() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(directory) }

        let settingsStore = SettingsStore(
            fileManager: .default,
            fileURL: directory.appendingPathComponent("settings.json")
        )
        let controller = EditorWindowController(
            image: TestSupport.solidImage(),
            settingsStore: settingsStore,
            escapeKeyDeletesFile: true
        )
        var receivedImage: NSImage?
        var receivedState: EditorCanvasState?
        var receivedAction: ScreenshotFinalAction?
        controller.onComplete = { image, action, state in
            receivedImage = image
            receivedState = state
            receivedAction = action
        }

        controller.window?.close()

        XCTAssertEqual(receivedAction, .deleteOnly)
        XCTAssertNil(receivedImage)
        XCTAssertNil(receivedState)
    }

    func testUnsafeInitialEditorStateUsesFlattenedImage() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(directory) }

        let flattenedPNG = try TestSupport.solidImagePNGData(width: 80, height: 40, color: .systemGreen)
        let flattened = try XCTUnwrap(NSImage(data: flattenedPNG))
        let basePNG = try TestSupport.solidImagePNGData(width: 80, height: 40, color: .systemBlue)
        let unsafe = EditorCanvasState(
            baseImagePNG: basePNG,
            items: [.arrow(start: .init(NSPoint(x: CGFloat.nan, y: 1)),
                           end: .init(NSPoint(x: 10, y: 10)),
                           color: .init(.systemRed),
                           lineWidth: 4)]
        )
        let settingsStore = SettingsStore(
            fileManager: .default,
            fileURL: directory.appendingPathComponent("settings.json")
        )
        let controller = EditorWindowController(
            image: flattened,
            settingsStore: settingsStore,
            initialState: unsafe
        )
        defer { controller.dismissWithoutCompletion() }

        XCTAssertEqual(controller.currentEditableState()?.items.count, 0)
        XCTAssertEqual(controller.currentCompositeImage().size.width, 80, accuracy: 1.0)
        XCTAssertEqual(controller.currentCompositeImage().size.height, 40, accuracy: 1.0)
    }

    // MARK: - Annotation creation scale

    /// Annotation size follows the source image width, independently of fit.
    func testSmallImageUsesSmallAnnotations() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(directory) }
        let controller = EditorWindowController(
            image: TestSupport.solidImage(width: 100, height: 80),
            settingsStore: SettingsStore(fileManager: .default,
                                         fileURL: directory.appendingPathComponent("settings.json"))
        )
        defer { controller.dismissWithoutCompletion() }

        let window = try XCTUnwrap(controller.window)
        let canvas = try XCTUnwrap(findCanvas(in: window.contentView))
        let magnification = try XCTUnwrap(canvas.enclosingScrollView?.magnification)

        let fontSize = try newTextEditorFontSize(on: canvas)
        XCTAssertEqual(fontSize, 16, accuracy: 0.01)
        XCTAssertLessThan(fontSize * magnification, 38.4)

        let diameter = try placeMarkerAndGetDiameter(on: canvas, at: NSPoint(x: 60, y: 40))
        XCTAssertEqual(diameter, fontSize, accuracy: 0.01,
                       "marker diameter shares the text font-size calculation")
        XCTAssertEqual(diameter / canvas.baseImage.size.width, fontSize / canvas.baseImage.size.width, accuracy: 0.001)
    }

    func testLargeImageUsesProportionalAnnotations() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(directory) }
        // 4000×2000 px forces a downscale fit (baseScale << 1) in any window.
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil,
                                                 pixelsWide: 4000,
                                                 pixelsHigh: 2000,
                                                 bitsPerSample: 8,
                                                 samplesPerPixel: 4,
                                                 hasAlpha: true,
                                                 isPlanar: false,
                                                 colorSpaceName: .deviceRGB,
                                                 bytesPerRow: 0,
                                                 bitsPerPixel: 0))
        let image = NSImage(size: NSSize(width: 4000, height: 2000))
        image.addRepresentation(rep)
        let controller = EditorWindowController(
            image: image,
            settingsStore: SettingsStore(fileManager: .default,
                                         fileURL: directory.appendingPathComponent("settings.json"))
        )
        defer { controller.dismissWithoutCompletion() }

        let window = try XCTUnwrap(controller.window)
        let canvas = try XCTUnwrap(findCanvas(in: window.contentView))
        let magnification = try XCTUnwrap(canvas.enclosingScrollView?.magnification)
        XCTAssertLessThan(magnification, 0.95, "large capture must be downscaled to fit")

        let fontSize = try newTextEditorFontSize(on: canvas)
        XCTAssertGreaterThan(fontSize, 38.4,
                             "downscaled captures need a larger canvas-space size")
        XCTAssertEqual(fontSize, 40 * pow(4, 0.65), accuracy: 0.01)
        XCTAssertLessThanOrEqual(fontSize, ImageSafetyLimits.runtime.maxFontSize)

        let diameter = try placeMarkerAndGetDiameter(on: canvas, at: NSPoint(x: 200, y: 160))
        XCTAssertEqual(diameter, fontSize, accuracy: 0.01)
        XCTAssertEqual(diameter / canvas.baseImage.size.width, fontSize / canvas.baseImage.size.width, accuracy: 0.001)
    }

    func testManualZoomDoesNotChangeAnnotationCreationSize() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(directory) }
        let controller = EditorWindowController(
            image: TestSupport.solidImage(width: 100, height: 80),
            settingsStore: SettingsStore(fileManager: .default,
                                         fileURL: directory.appendingPathComponent("settings.json"))
        )
        defer { controller.dismissWithoutCompletion() }

        let window = try XCTUnwrap(controller.window)
        let canvas = try XCTUnwrap(findCanvas(in: window.contentView))
        let magnificationBefore = try XCTUnwrap(canvas.enclosingScrollView?.magnification)
        let fontSizeBefore = try newTextEditorFontSize(on: canvas)

        // Cmd+= zooms in through the canvas key-command path.
        canvas.keyDown(with: try keyEvent(keyCode: 24, modifierFlags: [.command], characters: "="))
        let magnificationAfter = try XCTUnwrap(canvas.enclosingScrollView?.magnification)
        XCTAssertNotEqual(magnificationBefore, magnificationAfter, accuracy: 0.001,
                          "zoom command should change live magnification")

        let fontSizeAfter = try newTextEditorFontSize(on: canvas)
        XCTAssertEqual(fontSizeBefore, fontSizeAfter, accuracy: 0.01,
                       "manual zoom must not resize subsequently created annotations")
        let diameterAfter = try placeMarkerAndGetDiameter(on: canvas, at: NSPoint(x: 150, y: 40))
        XCTAssertEqual(diameterAfter, fontSizeAfter, accuracy: 0.01)
    }

    func testClearAndUndoInEditorWindowReCentersAndAlignsAnnotations() throws {
        _ = NSApplication.shared
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let controller = EditorWindowController(image: TestSupport.solidImage(width: 100, height: 80),
            settingsStore: SettingsStore(fileURL: root.appendingPathComponent("settings.json")))
        defer { controller.dismissWithoutCompletion() }
        let canvas = try XCTUnwrap(findCanvas(in: controller.window?.contentView))
        let scroll = try XCTUnwrap(canvas.enclosingScrollView)

        let start = NSPoint(x: canvas.baseImageBounds.minX + 10, y: canvas.baseImageBounds.minY + 20)
        let end = NSPoint(x: canvas.baseImageBounds.minX + 70, y: canvas.baseImageBounds.minY + 20)
        drawStroke(on: canvas, from: start, to: end)
        XCTAssertEqual(controller.currentEditableState()?.items.count, 1)

        canvas.onKeyCommand?(.clear)
        XCTAssertEqual(controller.currentEditableState()?.items.count, 0)
        try assertCanvasIsNotScrollable(scroll)

        canvas.onKeyCommand?(.undo)
        XCTAssertEqual(controller.currentEditableState()?.items.count, 1)
        XCTAssertTrue(canvas.selectEditableItem(at: NSPoint(x: canvas.baseImageBounds.minX + 40,
                                                            y: canvas.baseImageBounds.minY + 20)))
    }

    func testCapsLockDoesNotBreakWindowMonitorOrMarkerNotePopoverShortcuts() throws {
        _ = NSApplication.shared
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let controller = EditorWindowController(image: TestSupport.solidImage(width: 100, height: 80),
            settingsStore: SettingsStore(fileURL: root.appendingPathComponent("settings.json")))
        defer { controller.dismissWithoutCompletion() }
        let window = try XCTUnwrap(controller.window)
        let canvas = try XCTUnwrap(findCanvas(in: window.contentView))
        XCTAssertTrue(window.makeFirstResponder(canvas))

        drawStroke(on: canvas, from: NSPoint(x: 10, y: 20), to: NSPoint(x: 70, y: 20))
        XCTAssertEqual(controller.currentEditableState()?.items.count, 1)

        // EditorWindow.performKeyEquivalent with Caps Lock
        XCTAssertTrue(window.performKeyEquivalent(with: try keyEvent(
            keyCode: UInt16(kVK_ANSI_Z), modifierFlags: [.command, .capsLock], characters: "z"
        )))
        XCTAssertEqual(controller.currentEditableState()?.items.count, 0)
        XCTAssertTrue(window.performKeyEquivalent(with: try keyEvent(
            keyCode: UInt16(kVK_ANSI_Z), modifierFlags: [.command, .shift, .capsLock], characters: "Z"
        )))
        XCTAssertEqual(controller.currentEditableState()?.items.count, 1)

        // EditorWindowController.handleMonitoredEvent with Caps Lock
        let capsUndo = try keyEvent(keyCode: UInt16(kVK_ANSI_Z), modifierFlags: [.command, .capsLock], characters: "z")
        XCTAssertNil(controller.handleMonitoredEvent(capsUndo, isKeyWindow: true, isEditingText: false))
        XCTAssertEqual(controller.currentEditableState()?.items.count, 0)
        let capsRedo = try keyEvent(keyCode: UInt16(kVK_ANSI_Z), modifierFlags: [.command, .shift, .capsLock], characters: "Z")
        XCTAssertNil(controller.handleMonitoredEvent(capsRedo, isKeyWindow: true, isEditingText: false))
        XCTAssertEqual(controller.currentEditableState()?.items.count, 1)

        // MarkerNoteField.handleEditingShortcut with Caps Lock
        let popoverHost = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 60),
                                   styleMask: [.titled], backing: .buffered, defer: false)
        popoverHost.isReleasedWhenClosed = false
        defer { popoverHost.close() }
        let field = MarkerNoteField(string: "hello")
        field.frame = NSRect(x: 10, y: 10, width: 300, height: 24)
        popoverHost.contentView?.addSubview(field)
        XCTAssertTrue(popoverHost.makeFirstResponder(field))
        XCTAssertNotNil(field.currentEditor())
        XCTAssertTrue(field.handleEditingShortcut(try keyEvent(keyCode: UInt16(kVK_ANSI_A), modifierFlags: [.command, .capsLock], characters: "a")))
        XCTAssertTrue(field.handleEditingShortcut(try keyEvent(keyCode: UInt16(kVK_ANSI_Z), modifierFlags: [.command, .capsLock], characters: "z")))
        XCTAssertTrue(field.handleEditingShortcut(try keyEvent(keyCode: UInt16(kVK_ANSI_Z), modifierFlags: [.command, .shift, .capsLock], characters: "Z")))
    }

    func testWindowSizingUsesTargetScreenBackingScaleFactor() throws {
        _ = NSApplication.shared
        final class StubScreen: NSScreen {
            private let stubScale: CGFloat
            private let stubVisibleFrame: NSRect
            init(scale: CGFloat, visibleFrame: NSRect) {
                self.stubScale = scale
                self.stubVisibleFrame = visibleFrame
                super.init()
            }
            override var backingScaleFactor: CGFloat { stubScale }
            override var visibleFrame: NSRect { stubVisibleFrame }
            override var frame: NSRect { stubVisibleFrame }
        }

        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let store = SettingsStore(fileURL: root.appendingPathComponent("settings.json"))
        let image = TestSupport.solidImage(width: 1200, height: 700)
        let screenFrame = NSRect(x: 0, y: 0, width: 2400, height: 1600)

        let oneX = EditorWindowController(image: image,
                                          settingsStore: store,
                                          targetScreen: StubScreen(scale: 1.0, visibleFrame: screenFrame))
        defer { oneX.dismissWithoutCompletion() }
        let twoX = EditorWindowController(image: image,
                                          settingsStore: store,
                                          targetScreen: StubScreen(scale: 2.0, visibleFrame: screenFrame))
        defer { twoX.dismissWithoutCompletion() }

        let oneXFrame = try XCTUnwrap(oneX.window).frame
        let twoXFrame = try XCTUnwrap(twoX.window).frame
        XCTAssertGreaterThan(oneXFrame.width, twoXFrame.width + 400,
                             "1x target screen must size window for 1200pt width vs 600pt on 2x target screen")
        XCTAssertGreaterThan(oneXFrame.height, twoXFrame.height + 250,
                             "1x target screen must size window for 700pt height vs 350pt on 2x target screen")
    }

    func testChromeInkViewDoesNotBleedIntoOverlappingExcludedRects() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = try XCTUnwrap(window.contentView)

        let canvas = EditorCanvasView(image: TestSupport.solidImage(width: 240, height: 140, color: .systemBlue))
        canvas.frame = NSRect(x: 0, y: 0, width: 300, height: 200)
        canvas.setColor(.systemRed)
        // Draw a thick red horizontal line spanning y=100 across the entire width.
        canvas.setTool(.line)
        canvas.mouseDown(with: mouseEvent(type: .leftMouseDown, canvas: canvas, location: NSPoint(x: 10, y: 100)))
        canvas.mouseUp(with: mouseEvent(type: .leftMouseUp, canvas: canvas, location: NSPoint(x: 290, y: 100)))

        let ink = EditorChromeInkView(frame: content.bounds)
        ink.canvas = canvas
        content.addSubview(ink)
        content.addSubview(canvas)
        content.layoutSubtreeIfNeeded()

        // Three overlapping exclusion rects crossing y=100 in ink coordinates (converted to window coords):
        // - rectA: x 60..160
        // - rectB: x 100..220 (overlaps rectA on 100..160 -> even-odd used to flip parity back ON!)
        // - rectC: x 120..180 (triple overlap on 120..160)
        let rectA = ink.convert(NSRect(x: 60, y: 80, width: 100, height: 40), to: nil)
        let rectB = ink.convert(NSRect(x: 100, y: 80, width: 120, height: 40), to: nil)
        let rectC = ink.convert(NSRect(x: 120, y: 80, width: 60, height: 40), to: nil)
        ink.excludedWindowRects = { [rectA, rectB, rectC] }

        let rep = try XCTUnwrap(ImageSafety.makeBitmapRep(pixelsWide: 300, pixelsHigh: 200))
        let bitmapContext = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep))
        let cg = bitmapContext.cgContext
        // Pre-fill with solid blue so we also verify `.clear` inside the transparency layer preserves background pixels.
        cg.setFillColor(NSColor.systemBlue.cgColor)
        cg.fill(CGRect(x: 0, y: 0, width: 300, height: 200))
        // Flip to match EditorChromeInkView.isFlipped == true.
        cg.translateBy(x: 0, y: 200)
        cg.scaleBy(x: 1, y: -1)

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: true)
        ink.draw(ink.bounds)
        NSGraphicsContext.restoreGraphicsState()

        func sample(x: Int, y: Int) throws -> NSColor {
            try XCTUnwrap(rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
        }

        // Outside excluded rects (x=30, x=260): red stroke must paint.
        let outsideLeft = try sample(x: 30, y: 100)
        XCTAssertGreaterThan(outsideLeft.redComponent, 0.7)
        let outsideRight = try sample(x: 260, y: 100)
        XCTAssertGreaterThan(outsideRight.redComponent, 0.7)

        // Single excluded rect (x=80): must remain blue (no red bleed, no alpha erase).
        let singleExcluded = try sample(x: 80, y: 100)
        XCTAssertLessThan(singleExcluded.redComponent, 0.2, "Single excluded rect must block chrome ink")
        XCTAssertGreaterThan(singleExcluded.blueComponent, 0.7, "Transparency layer clear must preserve underlying background")

        // Double-overlap excluded rect (x=110, x=170): even-odd would bleed red here; must remain blue!
        for x in [110, 170] {
            let doubleOverlap = try sample(x: x, y: 100)
            XCTAssertLessThan(doubleOverlap.redComponent, 0.2, "Overlapping excluded rects must not bleed ink at x=\(x)")
            XCTAssertGreaterThan(doubleOverlap.blueComponent, 0.7, "Background must remain intact at x=\(x)")
        }

        // Triple-overlap excluded rect (x=140): must remain blue!
        let tripleOverlap = try sample(x: 140, y: 100)
        XCTAssertLessThan(tripleOverlap.redComponent, 0.2, "Triple-overlapping excluded rects must not bleed ink")
        XCTAssertGreaterThan(tripleOverlap.blueComponent, 0.7)
    }

    private func newTextEditorFontSize(on canvas: EditorCanvasView) throws -> CGFloat {
        canvas.setTool(.text)
        canvas.mouseDown(with: mouseEvent(type: .leftMouseDown, canvas: canvas, location: NSPoint(x: 60, y: 40)))
        let editor = try XCTUnwrap(canvas.subviews.compactMap { $0 as? NSTextView }.first)
        let size = try XCTUnwrap(editor.font?.pointSize)
        // Escape cancels the fresh (empty) text edit and removes the item.
        editor.keyDown(with: try keyEvent(keyCode: 53, modifierFlags: [], characters: ""))
        return size
    }

    private func placeMarkerAndGetDiameter(on canvas: EditorCanvasView, at point: NSPoint) throws -> CGFloat {
        canvas.setTool(.marker)
        canvas.mouseDown(with: mouseEvent(type: .leftMouseDown, canvas: canvas, location: point))
        canvas.mouseUp(with: mouseEvent(type: .leftMouseUp, canvas: canvas, location: point))
        guard case .marker(let marker) = canvas.editableState()?.items.last else {
            throw NSError(domain: "EditorWindowControllerTests", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "expected a placed marker"])
        }
        return marker.diameter
    }

    private func color(in image: NSImage, at point: NSPoint) throws -> NSColor {
        let rep = try XCTUnwrap(image.representations.compactMap { $0 as? NSBitmapImageRep }.first)
        return try XCTUnwrap(rep.colorAt(x: Int(point.x), y: Int(point.y))?.usingColorSpace(.deviceRGB))
    }

    private func assertCanvasIsNotScrollable(_ scroll: NSScrollView,
                                             file: StaticString = #filePath, line: UInt = #line) throws {
        for (dy, dx): (Int32, Int32) in [(-40, 0), (40, 0), (0, -40), (0, 40)] {
            let cg = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                           wheel1: dy, wheel2: dx, wheel3: 0), file: file, line: line)
            let initial = scroll.contentView.bounds.origin
            scroll.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: cg), file: file, line: line))
            XCTAssertEqual(scroll.contentView.bounds.origin, initial, file: file, line: line)
        }
    }

    private func findView<T: NSView>(_ type: T.Type, in view: NSView?) -> T? {
        guard let view else { return nil }
        if let match = view as? T { return match }
        for subview in view.subviews {
            if let match = findView(type, in: subview) { return match }
        }
        return nil
    }

    private func mouseEvent(_ type: NSEvent.EventType, at location: NSPoint, in window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: 0,
                                         windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                         clickCount: 1, pressure: 1))
    }

    private func findCanvas(in view: NSView?) -> EditorCanvasView? {
        guard let view else { return nil }
        if let canvas = view as? EditorCanvasView { return canvas }
        for subview in view.subviews {
            if let canvas = findCanvas(in: subview) { return canvas }
        }
        return nil
    }

    private func findButton(in view: NSView?, toolTip: String) -> NSButton? {
        guard let view else { return nil }
        if let button = view as? NSButton, button.toolTip == toolTip { return button }
        for subview in view.subviews {
            if let button = findButton(in: subview, toolTip: toolTip) { return button }
        }
        return nil
    }

    private func drawStroke(on canvas: EditorCanvasView, from start: NSPoint, to end: NSPoint) {
        canvas.setTool(.pen)
        canvas.mouseDown(with: mouseEvent(type: .leftMouseDown, canvas: canvas, location: start))
        canvas.mouseDragged(with: mouseEvent(type: .leftMouseDragged, canvas: canvas, location: end))
        canvas.mouseUp(with: mouseEvent(type: .leftMouseUp, canvas: canvas, location: end))
    }

    private func mouseEvent(type: NSEvent.EventType,
                            canvas: EditorCanvasView,
                            location: NSPoint) -> NSEvent {
        NSEvent.mouseEvent(with: type,
                           location: canvas.convert(location, to: nil),
                           modifierFlags: [],
                           timestamp: 0,
                           windowNumber: 0,
                           context: nil,
                           eventNumber: 0,
                           clickCount: 1,
                           pressure: 0)!
    }

    private func keyEvent(keyCode: UInt16,
                          modifierFlags: NSEvent.ModifierFlags,
                          characters: String,
                          windowNumber: Int = 0) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown,
                                       location: .zero,
                                       modifierFlags: modifierFlags,
                                       timestamp: 0,
                                       windowNumber: windowNumber,
                                       context: nil,
                                       characters: characters,
                                       charactersIgnoringModifiers: characters.lowercased(),
                                       isARepeat: false,
                                       keyCode: keyCode))
    }
}
