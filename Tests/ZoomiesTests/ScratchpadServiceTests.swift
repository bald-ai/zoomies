import XCTest
import AppKit
@testable import Zoomies

@MainActor
final class ScratchpadServiceTests: XCTestCase {
    @MainActor private final class Fixture {
        let root: URL
        var shownNotes: [DedicatedNotePanelController] = []
        var shownRenames: [RenamePanelController] = []
        var shownEditors: [InkNoteWindowController] = []
        var errors: [String] = []
        var copied: [URL] = []
        var acceptsClipboard = true
        var confirms = 0
        var confirmAnswer = true
        var service: ScratchpadService!
        var desktop: URL { root.appendingPathComponent("desktop") }

        init(settingsStore: SettingsStore? = nil, drawingEditorEnabled: Bool? = true) throws {
            _ = NSApplication.shared
            root = try TestSupport.makeTemporaryDirectory()
            let clipboard = ClipboardService(cacheDirectory: root.appendingPathComponent("cache"), pasteboardWriter: { [unowned self] objects in
                guard acceptsClipboard else { return false }
                copied.append(objects[0] as! URL); return true
            })
            service = ScratchpadService(clipboardService: clipboard, settingsStore: settingsStore,
                                        drawingEditorEnabled: drawingEditorEnabled, desktopDirectory: desktop,
                                        showNote: { [unowned self] in shownNotes.append($0) },
                                        showRename: { [unowned self] in shownRenames.append($0) },
                                        showEditor: { [unowned self] in shownEditors.append($0) },
                                        errorPresenter: { [unowned self] title, _ in errors.append(title) },
                                        confirmDiscard: { [unowned self] in confirms += 1; return confirmAnswer },
                                        runInBackground: { $0() },
                                        deliverOnMain: { work in MainActor.assumeIsolated(work) })
        }
        func files() -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: desktop.path))?.sorted() ?? [] }
        deinit { TestSupport.removeIfExists(root) }
    }

    private var date: Date { Date(timeIntervalSince1970: 1_790_000_000) }
    private var defaultName: String { ScratchpadFilenameLogic.defaultBaseName(date: date) }

    func testANewNoteStartsOnTheNoteWindowAndTabsBetweenRenameNoteAndEditor() throws {
        let f = try Fixture()
        f.service.open(date: date)
        XCTAssertEqual(f.service.presentedPanel, .note)
        XCTAssertEqual(f.shownNotes.count, 1)
        XCTAssertFalse(f.service.isBusyForUserCommands, "An open note never blocks a capture")

        f.service.handleNoteAction(.goToEditor(text: "Check the header"))
        XCTAssertEqual(f.service.presentedPanel, .editor)
        let editor = try XCTUnwrap(f.shownEditors.last)
        XCTAssertEqual(editor.noteDocument.note, "Check the header")
        XCTAssertEqual(InkNoteRenderer.pageText(editor.noteDocument), "Check the header", "The note window's text is the page")
        XCTAssertTrue(editor.noteBar.isHidden, "No marker lines yet, so no Note box")
        XCTAssertEqual(editor.window?.title, defaultName)
        XCTAssertNil(f.service.notePanel, "Only one screen of the flow is open at a time")

        editor.perform(.tool(.marker))
        editor.addMarker(at: CGPoint(x: 100, y: 100))
        editor.setMarkerNote(1, text: "too small")
        editor.perform(.backToNote)
        XCTAssertEqual(f.service.presentedPanel, .note)
        XCTAssertEqual(f.service.notePanel?.text, "Check the header\n\n\n1: too small", "Marker lines are part of the note")
        XCTAssertEqual(f.service.document.markers.count, 1, "The drawing survives going back to the note")

        f.service.handleNoteAction(.backToRename(text: "Check the header"))
        XCTAssertEqual(f.service.presentedPanel, .rename)
        XCTAssertEqual(f.shownRenames.count, 1)
        f.service.handleRenameAction(.goToNote(newName: "Header"))
        XCTAssertEqual(f.service.presentedPanel, .note)
        f.service.handleNoteAction(.goToEditor(text: "Check the header"))
        XCTAssertEqual(f.shownEditors.last?.window?.title, "Header")
        XCTAssertEqual(f.shownEditors.last?.noteDocument.markers.count, 1)
    }

    func testOpeningAgainBringsTheOpenNoteForward() throws {
        let f = try Fixture()
        f.service.open(date: date)
        f.service.handleNoteAction(.goToEditor(text: "One"))
        f.service.open(date: date)
        XCTAssertEqual(f.shownEditors.count, 2, "The open editor is shown again")
        XCTAssertTrue(f.shownEditors[0] === f.shownEditors[1])
        XCTAssertEqual(f.shownNotes.count, 1, "No second note is started")
    }

    func testEnterSavesAPNGWithTheNoteBurnedInAndTheEditableNoteInside() throws {
        let f = try Fixture()
        f.service.open(date: date)
        f.service.handleNoteAction(.save(text: "Fix the label clipping."))
        XCTAssertNil(f.service.presentedPanel)
        XCTAssertEqual(f.files(), [defaultName + ".png"])
        let data = try Data(contentsOf: f.desktop.appendingPathComponent(defaultName + ".png"))
        XCTAssertNotNil(NSImage(data: data))
        XCTAssertEqual(PNGMetadata.extractInkNote(fromPNG: data)?.note, "Fix the label clipping.")
        XCTAssertTrue(f.copied.isEmpty)
    }

    func testAnUntouchedNoteLeavesNoFile() throws {
        let f = try Fixture()
        f.service.open(date: date)
        f.service.handleNoteAction(.save(text: "  "))
        XCTAssertNil(f.service.presentedPanel)
        XCTAssertEqual(f.files(), [])
        f.service.open(date: date)
        f.service.handleNoteAction(.close)
        XCTAssertEqual(f.confirms, 0, "Nothing to lose, nothing to ask")
    }

    func testSavingFromTheEditorAndRenameCopiesAndReopenReplacesTheFile() throws {
        let f = try Fixture()
        f.service.open(date: date)
        f.service.handleNoteAction(.goToEditor(text: "Note"))
        let editor = try XCTUnwrap(f.shownEditors.last)
        editor.perform(.tool(.marker))
        editor.addMarker(at: CGPoint(x: 200, y: 150))
        editor.perform(.copyAndSave)
        let url = f.desktop.appendingPathComponent(defaultName + ".png")
        XCTAssertEqual(f.copied, [url])
        XCTAssertEqual(f.files(), [url.lastPathComponent])
        let saved = try XCTUnwrap(PNGMetadata.extractInkNote(fromPNG: Data(contentsOf: url)))
        XCTAssertEqual(saved.markers.count, 1)

        f.service.open(existing: url, document: saved)
        XCTAssertEqual(f.service.presentedPanel, .note, "A reopened note starts on its note window too")
        XCTAssertEqual(f.service.notePanel?.text, "Note")
        f.service.handleNoteAction(.save(text: "Note, edited"))
        XCTAssertEqual(f.files(), [url.lastPathComponent], "Saving a reopened note replaces it")
        XCTAssertEqual(PNGMetadata.extractInkNote(fromPNG: try Data(contentsOf: url))?.note, "Note, edited")
        XCTAssertEqual(PNGMetadata.extractInkNote(fromPNG: try Data(contentsOf: url))?.markers.count, 1)

        f.service.open(existing: url, document: try XCTUnwrap(PNGMetadata.extractInkNote(fromPNG: Data(contentsOf: url))))
        f.service.handleNoteAction(.backToRename(text: "Note, edited"))
        f.service.handleRenameAction(.save(newName: "Login bug.png"))
        XCTAssertEqual(f.files(), ["Login bug.png"], "Renaming a saved note moves it")
    }

    func testANewNoteNeverOverwritesAnExistingFile() throws {
        let f = try Fixture()
        try FileManager.default.createDirectory(at: f.desktop, withIntermediateDirectories: true)
        try Data("other".utf8).write(to: f.desktop.appendingPathComponent(defaultName + ".png"))
        f.service.open(date: date)
        f.service.handleNoteAction(.save(text: "New"))
        XCTAssertEqual(f.files().count, 2)
        XCTAssertEqual(try Data(contentsOf: f.desktop.appendingPathComponent(defaultName + ".png")), Data("other".utf8))
    }

    func testEscapeAsksBeforeDiscardingUnlessTurnedOff() throws {
        let f = try Fixture()
        f.service.open(date: date)
        f.service.handleNoteAction(.goToEditor(text: "Important"))
        f.confirmAnswer = false
        f.shownEditors.last?.perform(.close)
        XCTAssertEqual(f.confirms, 1)
        XCTAssertEqual(f.service.presentedPanel, .editor, "Go Back keeps the note open")
        f.confirmAnswer = true
        f.shownEditors.last?.perform(.close)
        XCTAssertNil(f.service.presentedPanel)
        XCTAssertEqual(f.files(), [])

        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let store = SettingsStore(fileURL: root.appendingPathComponent("settings.json"))
        store.update { $0.confirmBeforeClosing = false }
        let quiet = try Fixture(settingsStore: store)
        quiet.service.open(date: date)
        quiet.service.notePanel?.text = "Typed but not saved"
        quiet.service.handleNoteAction(.close)
        XCTAssertEqual(quiet.confirms, 0)
        XCTAssertNil(quiet.service.presentedPanel)
    }

    func testCopyFailureSavesAndKeepsTheNoteOpenForRetry() throws {
        let f = try Fixture()
        f.service.open(date: date)
        f.acceptsClipboard = false
        f.service.handleNoteAction(.copyAndSave(text: "Keep this note"))
        XCTAssertEqual(f.errors, ["Couldn't copy note"])
        XCTAssertEqual(f.service.presentedPanel, .note, "Clipboard failure must leave the note available for retry")
        XCTAssertEqual(f.files(), [defaultName + ".png"], "The save itself went through")

        f.acceptsClipboard = true
        f.service.handleNoteAction(.copyAndSave(text: "Keep this note"))
        XCTAssertEqual(f.copied, [f.desktop.appendingPathComponent(defaultName + ".png")])
        XCTAssertEqual(f.files(), [defaultName + ".png"], "The retry saves over the same file")
        XCTAssertNil(f.service.presentedPanel)
    }

    func testWithTheExperimentalToggleOffTabNeverReachesTheDrawingEditor() throws {
        let f = try Fixture(drawingEditorEnabled: nil)
        XCTAssertFalse(f.service.drawingEditorEnabled, "Off unless turned on in Settings")
        f.service.open(date: date)
        let note = try XCTUnwrap(f.shownNotes.last)
        let labels = note.window?.contentView.map(Self.labelText) ?? ""
        XCTAssertTrue(labels.contains("Shift+Tab: Rename"))
        XCTAssertFalse(labels.contains("Tab: Editor"), "No hint for a screen that can't be reached")

        f.service.handleNoteAction(.goToEditor(text: "Check the header"))
        XCTAssertEqual(f.service.presentedPanel, .note)
        XCTAssertTrue(f.shownEditors.isEmpty)
        f.service.handleNoteAction(.backToRename(text: "Check the header"))
        XCTAssertEqual(f.service.presentedPanel, .rename, "Rename and note still swap")
    }

    func testTheToggleIsReadOnceSoChangingItMidFlowChangesNothing() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let store = SettingsStore(fileURL: root.appendingPathComponent("settings.json"))
        store.update { $0.experimentalNoteEditor = true }
        let f = try Fixture(settingsStore: store, drawingEditorEnabled: nil)
        store.update { $0.experimentalNoteEditor = false }
        f.service.open(date: date)
        f.service.handleNoteAction(.goToEditor(text: "x"))
        XCTAssertEqual(f.service.presentedPanel, .editor)
    }

    func testAsyncOffMainSaveWritesFileAndCopiesPreloadedImageOnMain() async throws {
        _ = NSApplication.shared
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let desktop = root.appendingPathComponent("desktop")

        var copiedObjects: [any NSPasteboardWriting] = []
        var copiedOnMain = false
        let clipboard = ClipboardService(cacheDirectory: root.appendingPathComponent("cache"),
                                         pasteboardWriter: { objects in
                                             copiedOnMain = Thread.isMainThread
                                             copiedObjects = objects
                                             return true
                                         })
        // Uses default async background + main-thread delivery runners.
        let service = ScratchpadService(clipboardService: clipboard,
                                        drawingEditorEnabled: false,
                                        desktopDirectory: desktop,
                                        showNote: { _ in },
                                        showRename: { _ in },
                                        showEditor: { _ in },
                                        errorPresenter: { title, msg in XCTFail("Unexpected error: \(title): \(msg)") },
                                        confirmDiscard: { true })
        service.open(date: date)
        service.handleNoteAction(.copyAndSave(text: "Saved off main"))

        for _ in 0..<200 {
            if service.presentedPanel == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(service.presentedPanel)
        XCTAssertTrue(copiedOnMain)
        XCTAssertEqual(copiedObjects.count, 2, "Copy+Save must publish both URL and preloaded NSImage")
        let savedURL = try XCTUnwrap(copiedObjects.first as? URL)
        XCTAssertTrue(copiedObjects[1] is NSImage)
        let savedData = try Data(contentsOf: savedURL)
        XCTAssertEqual(PNGMetadata.extractInkNote(fromPNG: savedData)?.note, "Saved off main")
    }

    func testInFlightSaveBlocksNavigationAndPanelEditingThenReenablesOnFailure() throws {
        _ = NSApplication.shared
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let desktop = root.appendingPathComponent("desktop")

        var pendingBackgroundWork: [() -> Void] = []
        var acceptsClipboard = false
        var errors: [String] = []
        let clipboard = ClipboardService(cacheDirectory: root.appendingPathComponent("cache"),
                                         pasteboardWriter: { _ in acceptsClipboard })
        let service = ScratchpadService(clipboardService: clipboard,
                                        drawingEditorEnabled: true,
                                        desktopDirectory: desktop,
                                        showNote: { _ in },
                                        showRename: { _ in },
                                        showEditor: { _ in },
                                        errorPresenter: { title, _ in errors.append(title) },
                                        confirmDiscard: { true },
                                        runInBackground: { pendingBackgroundWork.append($0) },
                                        deliverOnMain: { work in MainActor.assumeIsolated(work) })

        service.open(date: date)
        let notePanel = try XCTUnwrap(service.notePanel)
        XCTAssertTrue(notePanel.isEditingEnabled)

        service.handleNoteAction(.copyAndSave(text: "Submitted text"))
        XCTAssertTrue(service.isSaving)
        XCTAssertFalse(notePanel.isEditingEnabled, "Editing must be disabled while background save is in flight")

        // Attempting to type or navigate while saving must be ignored.
        let textView = try XCTUnwrap(Self.findTextView(in: notePanel.window?.contentView))
        XCTAssertFalse(textView.shouldChangeText(in: NSRange(location: 0, length: 0), replacementString: "extra"))
        service.handleNoteAction(.goToEditor(text: "extra"))
        service.handleNoteAction(.backToRename(text: "extra"))
        service.handleNoteAction(.close)
        XCTAssertEqual(service.presentedPanel, .note)
        XCTAssertNil(service.editor)
        XCTAssertNil(service.renamePanel)

        // Complete the queued background save; clipboard fails so panel stays open and re-enables editing.
        XCTAssertEqual(pendingBackgroundWork.count, 1)
        pendingBackgroundWork.removeFirst()()
        XCTAssertFalse(service.isSaving)
        XCTAssertEqual(errors, ["Couldn't copy note"])
        XCTAssertEqual(service.presentedPanel, .note)
        XCTAssertTrue(notePanel.isEditingEnabled, "Editing must re-enable after save/copy failure for retry")
        XCTAssertTrue(textView.shouldChangeText(in: NSRange(location: 0, length: 0), replacementString: "ok"))

        // Also verify editor interaction locks while saving and re-enables on failure.
        service.handleNoteAction(.goToEditor(text: "Submitted text"))
        let editor = try XCTUnwrap(service.editor)
        XCTAssertTrue(editor.isInteractionEnabled)
        editor.perform(.copyAndSave)
        XCTAssertTrue(service.isSaving)
        XCTAssertFalse(editor.isInteractionEnabled)
        XCTAssertFalse(editor.textView.isEditable)
        service.handleEditorAction(.backToNote(editor.noteDocument))
        XCTAssertEqual(service.presentedPanel, .editor)

        pendingBackgroundWork.removeFirst()()
        XCTAssertFalse(service.isSaving)
        XCTAssertTrue(editor.isInteractionEnabled)
        XCTAssertTrue(editor.textView.isEditable)

        acceptsClipboard = true
        editor.perform(.copyAndSave)
        pendingBackgroundWork.removeFirst()()
        XCTAssertNil(service.presentedPanel)
    }

    func testNewNoteSaveDoesNotOverwriteConcurrentFileCreatedBeforeWrite() throws {
        _ = NSApplication.shared
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let desktop = root.appendingPathComponent("desktop")
        try FileManager.default.createDirectory(at: desktop, withIntermediateDirectories: true)

        var pendingBackgroundWork: [() -> Void] = []
        let clipboard = ClipboardService(cacheDirectory: root.appendingPathComponent("cache"),
                                         pasteboardWriter: { _ in true })
        let service = ScratchpadService(clipboardService: clipboard,
                                        drawingEditorEnabled: false,
                                        desktopDirectory: desktop,
                                        showNote: { _ in },
                                        showRename: { _ in },
                                        showEditor: { _ in },
                                        errorPresenter: { title, msg in XCTFail("Unexpected error: \(title): \(msg)") },
                                        confirmDiscard: { true },
                                        runInBackground: { pendingBackgroundWork.append($0) },
                                        deliverOnMain: { work in MainActor.assumeIsolated(work) })

        service.open(date: date)
        service.handleNoteAction(.save(text: "Scratchpad content"))
        XCTAssertEqual(pendingBackgroundWork.count, 1)

        // Another workflow claims defaultName.png before Scratchpad's background worker writes.
        let competing = desktop.appendingPathComponent(defaultName + ".png")
        try Data("competing screenshot".utf8).write(to: competing)

        pendingBackgroundWork.removeFirst()()
        XCTAssertEqual(try Data(contentsOf: competing), Data("competing screenshot".utf8),
                       "Concurrent save must never overwrite pre-existing file")
        let suffixed = desktop.appendingPathComponent(defaultName + "_2.png")
        XCTAssertTrue(FileManager.default.fileExists(atPath: suffixed.path))
        XCTAssertEqual(PNGMetadata.extractInkNote(fromPNG: try Data(contentsOf: suffixed))?.note, "Scratchpad content")
    }

    func testOversizedOrInvalidInkNoteIsRejectedWithoutOverwritingExistingFile() throws {
        _ = NSApplication.shared
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let desktop = root.appendingPathComponent("desktop")
        try FileManager.default.createDirectory(at: desktop, withIntermediateDirectories: true)

        // Save a valid note first.
        let existingURL = desktop.appendingPathComponent("existing.png")
        let initialDoc = InkNoteDocument(note: "Valid original note")
        let initialPNG = try XCTUnwrap(InkNoteRenderer.pngData(for: initialDoc))
        try initialPNG.write(to: existingURL)

        var errors: [(String, String)] = []
        let clipboard = ClipboardService(cacheDirectory: root.appendingPathComponent("cache"),
                                         pasteboardWriter: { _ in true })
        // Tight chunk cap so the updated note exceeds the reader limit.
        let service = ScratchpadService(clipboardService: clipboard,
                                        drawingEditorEnabled: true,
                                        desktopDirectory: desktop,
                                        showNote: { _ in },
                                        showRename: { _ in },
                                        showEditor: { _ in },
                                        errorPresenter: { title, msg in errors.append((title, msg)) },
                                        confirmDiscard: { true },
                                        runInBackground: { $0() },
                                        deliverOnMain: { work in MainActor.assumeIsolated(work) },
                                        maxInkNoteChunkBytes: 40)

        // 1. Oversized chunk rejection preserves existing saved file and keeps editor open.
        service.open(existing: existingURL, document: initialDoc)
        service.handleNoteAction(.save(text: "This updated text exceeds the 40-byte chunk limit"))
        XCTAssertEqual(errors.map(\.0), ["Couldn't save note"])
        XCTAssertEqual(service.presentedPanel, .note, "Panel must stay open after oversized-note rejection")
        XCTAssertEqual(try Data(contentsOf: existingURL), initialPNG,
                       "Existing editable note on disk must not be overwritten")

        // 2. Document failing isSafeToRestore (e.g. >999 markers) is also rejected before disk write.
        var invalidDoc = InkNoteDocument(note: "Too many markers")
        invalidDoc.markers = (1...(InkNoteDocument.maximumMarkers + 1)).map {
            .init(number: $0, x: 10, y: 10, color: "#ff3b30")
        }
        service.handleEditorAction(.save(invalidDoc))
        XCTAssertEqual(errors.count, 2)
        XCTAssertEqual(errors.last?.0, "Couldn't save note")
        XCTAssertEqual(try Data(contentsOf: existingURL), initialPNG)
    }

    func testRenameNoteWarnsWhenOldFileCannotBeRemovedWhileKeepingNewFile() throws {
        _ = NSApplication.shared
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let desktop = root.appendingPathComponent("desktop")
        try FileManager.default.createDirectory(at: desktop, withIntermediateDirectories: true)

        let oldURL = desktop.appendingPathComponent("old-note.png")
        let initialDoc = InkNoteDocument(note: "Original content")
        try XCTUnwrap(InkNoteRenderer.pngData(for: initialDoc)).write(to: oldURL)

        var warnings: [(title: String, message: String)] = []
        let clipboard = ClipboardService(cacheDirectory: root.appendingPathComponent("cache"),
                                         pasteboardWriter: { _ in true })
        let service = ScratchpadService(clipboardService: clipboard,
                                        drawingEditorEnabled: false,
                                        desktopDirectory: desktop,
                                        showNote: { _ in },
                                        showRename: { _ in },
                                        showEditor: { _ in },
                                        errorPresenter: { title, msg in warnings.append((title, msg)) },
                                        confirmDiscard: { true },
                                        runInBackground: { $0() },
                                        deliverOnMain: { work in MainActor.assumeIsolated(work) },
                                        removeFile: { _ in
                                            throw NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError,
                                                          userInfo: [NSLocalizedDescriptionKey: "Locked file"])
                                        })

        service.open(existing: oldURL, document: initialDoc)
        service.handleNoteAction(.backToRename(text: "Updated content"))
        service.handleRenameAction(.save(newName: "new-note.png"))

        let newURL = desktop.appendingPathComponent("new-note.png")
        XCTAssertTrue(FileManager.default.fileExists(atPath: newURL.path), "New renamed note must be saved intact")
        XCTAssertEqual(PNGMetadata.extractInkNote(fromPNG: try Data(contentsOf: newURL))?.note, "Updated content")
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldURL.path), "Locked old file still on disk")
        XCTAssertEqual(warnings.count, 1)
        XCTAssertEqual(warnings[0].title, "Couldn't remove old note file")
        XCTAssertTrue(warnings[0].message.contains("new-note.png"))
        XCTAssertTrue(warnings[0].message.contains("old-note.png"))
        XCTAssertNil(service.presentedPanel, "Warning is non-fatal and flow finishes with saved file intact")
    }

    func testSavingReopenedNotePreservesChangedFileForSameNameAndRename() throws {
        for requestedName in ["note.png", "renamed.png"] {
            let f = try Fixture()
            try FileManager.default.createDirectory(at: f.desktop, withIntermediateDirectories: true)
            let originalURL = f.desktop.appendingPathComponent("note.png")
            let original = InkNoteDocument(note: "original")
            let replacement = try XCTUnwrap(InkNoteRenderer.pngData(for: InkNoteDocument(note: "replacement")))
            try XCTUnwrap(InkNoteRenderer.pngData(for: original)).write(to: originalURL)
            f.service.open(existing: originalURL, document: original)
            try replacement.write(to: originalURL, options: .atomic)

            f.service.handleNoteAction(.backToRename(text: "Take this edit"))
            f.service.handleRenameAction(.save(newName: requestedName))

            let savedName = requestedName == "note.png" ? "note_2.png" : requestedName
            let saved = try Data(contentsOf: f.desktop.appendingPathComponent(savedName))
            XCTAssertEqual(try Data(contentsOf: originalURL), replacement)
            XCTAssertEqual(PNGMetadata.extractInkNote(fromPNG: saved)?.note, "Take this edit")
            XCTAssertEqual(f.errors, ["Couldn't remove old note file"])
            XCTAssertNil(f.service.presentedPanel)
        }
    }

    private static func findTextView(in view: NSView?) -> NSTextView? {
        guard let view else { return nil }
        if let textView = view as? NSTextView { return textView }
        for child in view.subviews {
            if let match = findTextView(in: child) { return match }
        }
        return nil
    }

    private static func labelText(in view: NSView) -> String {
        ((view as? NSTextField)?.stringValue ?? "") + view.subviews.map(labelText).joined(separator: "\n")
    }
}
