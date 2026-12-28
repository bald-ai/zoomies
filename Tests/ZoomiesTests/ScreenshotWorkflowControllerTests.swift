import XCTest
import AppKit
@testable import Zoomies

final class ScreenshotWorkflowControllerTests: XCTestCase {
    func testCloseAfterClipboardFailureRestoresOriginalBytesAndRemovesConvertedOutput() throws {
        for ext in ["png", "jpg"] {
            let root = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.removeIfExists(root) }
            let original = root.appendingPathComponent("original.\(ext)")
            let bytes: Data
            if ext == "jpg" {
                bytes = try XCTUnwrap(ImageEncoding.bitmapRepresentation(from: TestSupport.solidImage(width: 30, height: 20))?.representation(using: .jpeg, properties: [:]))
            } else { bytes = try TestSupport.noiseImagePNGData(width: 30, height: 20) }
            try bytes.write(to: original)
            var finishes = 0
            var errors: [String] = []
            let backup = BackupService(backupsDirectory: root.appendingPathComponent("backup"))
            let clipboard = ClipboardService(cacheDirectory: root.appendingPathComponent("cache"), pasteboardWriter: { _ in false })
            let workflow = try makeWorkflow(root: root, fileURL: original, clipboardDirectory: root.appendingPathComponent("cache"),
                writeOriginalFile: false, clipboardService: clipboard, customBackupService: backup,
                errorPresenter: { title, _ in errors.append(title) })
            workflow.onFinish = { finishes += 1 }
            workflow.handleNoteAction(.copyAndSave(text: "temporary annotation"))
            XCTAssertEqual(errors, ["Copy failed"])
            XCTAssertEqual(finishes, 0)
            let converted = root.appendingPathComponent("original.png")
            let saved = try Data(contentsOf: converted)
            XCTAssertNotEqual(saved, bytes)
            XCTAssertEqual(PNGMetadata.extract(fromPNG: saved)?.prompt, "temporary annotation")
            XCTAssertGreaterThan(try XCTUnwrap(PNGMetadata.pixelDimensions(ofPNG: saved)).height,
                                 try XCTUnwrap(NSBitmapImageRep(data: bytes)).pixelsHigh)
            // Retrying the same note must not burn another strip onto the image.
            workflow.handleNoteAction(.copyAndSave(text: "temporary annotation"))
            XCTAssertEqual(try Data(contentsOf: converted), saved)
            workflow.handleNoteAction(.close)
            XCTAssertEqual(finishes, 1)
            XCTAssertEqual(try Data(contentsOf: original), bytes)
            XCTAssertFalse(FileManager.default.fileExists(atPath: backup.backupURL(forOriginalURL: original).path))
            if ext == "jpg" { XCTAssertFalse(FileManager.default.fileExists(atPath: converted.path)) }
            workflow.handleRenameAction(.delete)
            XCTAssertEqual(finishes, 1)
            XCTAssertEqual(try Data(contentsOf: original), bytes)
        }
    }

    func testHandleEditorCompletionSaveOnlyPersistsEditedImage() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }

        let fileURL = root.appendingPathComponent("shot.png")
        let clipboardDirectory = root.appendingPathComponent("clipboard", isDirectory: true)
        let workflow = try makeWorkflow(root: root, fileURL: fileURL, clipboardDirectory: clipboardDirectory)

        let finished = expectation(description: "workflow finished")
        workflow.onFinish = { finished.fulfill() }

        let editedImage = TestSupport.solidImage(width: 180, height: 90, color: .systemRed)
        workflow.handleEditorCompletion(editedImage: editedImage, action: .saveOnly)
        wait(for: [finished], timeout: 2.0)

        let saved = try XCTUnwrap(NSImage(contentsOf: fileURL))
        XCTAssertEqual(saved.size.width, 180, accuracy: 1.0)
        XCTAssertEqual(saved.size.height, 90, accuracy: 1.0)

        let cachedFiles = try FileManager.default.contentsOfDirectory(at: clipboardDirectory,
                                                                      includingPropertiesForKeys: nil)
        XCTAssertTrue(cachedFiles.isEmpty)
    }

    func testHandleEditorCompletionCopyAndDeleteDeletesOriginalAndCachesEditedImage() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }

        let fileURL = root.appendingPathComponent("shot.png")
        let clipboardDirectory = root.appendingPathComponent("clipboard", isDirectory: true)
        let workflow = try makeWorkflow(root: root, fileURL: fileURL, clipboardDirectory: clipboardDirectory)

        let finished = expectation(description: "workflow finished")
        workflow.onFinish = { finished.fulfill() }

        let editedImage = TestSupport.solidImage(width: 140, height: 70, color: .systemGreen)
        workflow.handleEditorCompletion(editedImage: editedImage, action: .copyAndDelete)
        wait(for: [finished], timeout: 2.0)

        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))

        let cachedFiles = try FileManager.default.contentsOfDirectory(at: clipboardDirectory,
                                                                      includingPropertiesForKeys: nil)
        XCTAssertEqual(cachedFiles.count, 1)
        XCTAssertEqual(cachedFiles.first?.lastPathComponent, "shot.png")
    }

    func testRenameSaveBurnsPendingNoteFromPreviousNotePanelVisit() throws {
        // Regression: typing a note, returning to Rename via Shift+Tab, then saving
        // from Rename used to silently drop the note text.
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }

        let fileURL = root.appendingPathComponent("shot.png")
        let clipboardDirectory = root.appendingPathComponent("clipboard", isDirectory: true)
        let workflow = try makeWorkflow(root: root, fileURL: fileURL, clipboardDirectory: clipboardDirectory)

        let originalImage = try XCTUnwrap(NSImage(contentsOf: fileURL))
        let originalHeight = originalImage.size.height

        let finished = expectation(description: "workflow finished")
        workflow.onFinish = { finished.fulfill() }

        // Simulate: user typed text in the Note panel, then pressed Shift+Tab to return
        // to the Rename panel. (Setting the field directly avoids spawning a real window.)
        workflow.pendingNoteText = "prompt for the AI"
        // Then user pressed Enter on the Rename panel to save.
        workflow.handleRenameAction(.save(newName: fileURL.lastPathComponent))

        wait(for: [finished], timeout: 2.0)

        let saved = try XCTUnwrap(NSImage(contentsOf: fileURL))
        XCTAssertGreaterThan(saved.size.height,
                             originalHeight,
                             "Saved image should be taller because the carried-over note text was burned in.")
    }

    func testRenameSaveWithoutPendingNoteLeavesImageUntouched() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }

        let fileURL = root.appendingPathComponent("shot.png")
        let clipboardDirectory = root.appendingPathComponent("clipboard", isDirectory: true)
        let workflow = try makeWorkflow(root: root, fileURL: fileURL, clipboardDirectory: clipboardDirectory)

        let originalImage = try XCTUnwrap(NSImage(contentsOf: fileURL))
        let originalHeight = originalImage.size.height

        let finished = expectation(description: "workflow finished")
        workflow.onFinish = { finished.fulfill() }

        workflow.handleRenameAction(.save(newName: fileURL.lastPathComponent))

        wait(for: [finished], timeout: 2.0)

        let saved = try XCTUnwrap(NSImage(contentsOf: fileURL))
        XCTAssertEqual(saved.size.height, originalHeight, accuracy: 1.0)
    }

    func testHandleEditorCompletionWaitsForPendingInitialPersistence() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }

        let fileURL = root.appendingPathComponent("pending-shot.png")
        let clipboardDirectory = root.appendingPathComponent("clipboard", isDirectory: true)
        let initialImage = TestSupport.solidImage(width: 80, height: 40, color: .systemBlue)
        let initialPersistence = Task<ScreenshotService.PersistedCapture, Error> {
            try await Task.sleep(nanoseconds: 150_000_000)
            try TestSupport.writeSolidImagePNG(to: fileURL, width: 80, height: 40, color: .systemBlue)
            return .init(url: fileURL)
        }

        let workflow = try makeWorkflow(root: root,
                                        fileURL: fileURL,
                                        clipboardDirectory: clipboardDirectory,
                                        initialImage: initialImage,
                                        initialFilePersistence: initialPersistence,
                                        writeOriginalFile: false)

        let finished = expectation(description: "workflow finished")
        workflow.onFinish = { finished.fulfill() }

        let editedImage = TestSupport.solidImage(width: 180, height: 90, color: .systemRed)
        workflow.handleEditorCompletion(editedImage: editedImage, action: .saveOnly)
        wait(for: [finished], timeout: 3.0)

        let saved = try XCTUnwrap(NSImage(contentsOf: fileURL))
        XCTAssertEqual(saved.size.width, 180, accuracy: 1.0)
        XCTAssertEqual(saved.size.height, 90, accuracy: 1.0)
    }

    func testSaveThenReopenRoundTripsCleanImageAndPrompt() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }

        let fileURL = root.appendingPathComponent("shot.png")
        let clipboardDirectory = root.appendingPathComponent("clipboard", isDirectory: true)

        // Save a screenshot with a note. The burned PNG embeds the clean original + prompt.
        let saveWorkflow = try makeWorkflow(root: root, fileURL: fileURL, clipboardDirectory: clipboardDirectory)
        let originalHeight = try XCTUnwrap(NSImage(contentsOf: fileURL)).size.height

        let saved = expectation(description: "saved")
        saveWorkflow.onFinish = { saved.fulfill() }
        saveWorkflow.pendingNoteText = "round trip me"
        saveWorkflow.handleRenameAction(.save(newName: fileURL.lastPathComponent))
        wait(for: [saved], timeout: 2.0)

        // On disk the file is taller (note burned) yet still carries the clean original.
        let burned = try XCTUnwrap(NSImage(contentsOf: fileURL))
        XCTAssertGreaterThan(burned.size.height, originalHeight)

        let savedData = try Data(contentsOf: fileURL)
        let extracted = try XCTUnwrap(PNGMetadata.extract(fromPNG: savedData))
        XCTAssertEqual(extracted.prompt, "round trip me")
        let recovered = try XCTUnwrap(NSImage(data: extracted.originalPNG))
        XCTAssertEqual(recovered.size.width, 80, accuracy: 1.0)
        XCTAssertEqual(recovered.size.height, 40, accuracy: 1.0)

        // Reopening the saved file pre-fills the prompt (the Note panel reads pendingNoteText).
        let reopenWorkflow = try makeWorkflow(root: root,
                                              fileURL: fileURL,
                                              clipboardDirectory: clipboardDirectory,
                                              writeOriginalFile: false)
        XCTAssertEqual(reopenWorkflow.pendingNoteText, "round trip me")
    }

    func testFreshCaptureEncodesCleanOriginalOnlyWhenANoteIsBurned() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }

        let fileURL = root.appendingPathComponent("fresh-shot.png")
        let clipboardDirectory = root.appendingPathComponent("clipboard", isDirectory: true)
        let initialImage = TestSupport.solidImage(width: 80, height: 40, color: .systemBlue)
        XCTAssertNil(WorkflowReopenMetadataLogic.resolve(fileURL: fileURL, initialImage: initialImage).cleanOriginalPNG,
                     "Fresh captures must not be PNG-encoded up front")

        let persistence = Task<ScreenshotService.PersistedCapture, Error> {
            try XCTUnwrap(ImageEncoding.pngData(from: initialImage)).write(to: fileURL)
            return .init(url: fileURL)
        }
        let workflow = try makeWorkflow(root: root,
                                        fileURL: fileURL,
                                        clipboardDirectory: clipboardDirectory,
                                        initialImage: initialImage,
                                        initialFilePersistence: persistence,
                                        writeOriginalFile: false)
        let finished = expectation(description: "workflow finished")
        workflow.onFinish = { finished.fulfill() }
        workflow.pendingNoteText = "lazy baseline"
        workflow.handleRenameAction(.save(newName: fileURL.lastPathComponent))
        wait(for: [finished], timeout: 3.0)

        // The capture was released from `initialImage` once persisted, yet the
        // lazily encoded clean original still round-trips.
        let extracted = try XCTUnwrap(PNGMetadata.extract(fromPNG: try Data(contentsOf: fileURL)))
        XCTAssertEqual(extracted.prompt, "lazy baseline")
        XCTAssertEqual(extracted.originalPNG, ImageEncoding.pngData(from: initialImage))
    }

    func testResavePreservesOriginalOriginalNotOnceBurnedImage() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }

        let fileURL = root.appendingPathComponent("shot.png")
        let clipboardDirectory = root.appendingPathComponent("clipboard", isDirectory: true)

        // First save with a note.
        let first = try makeWorkflow(root: root, fileURL: fileURL, clipboardDirectory: clipboardDirectory)
        let firstDone = expectation(description: "first save")
        first.onFinish = { firstDone.fulfill() }
        first.pendingNoteText = "first"
        first.handleRenameAction(.save(newName: fileURL.lastPathComponent))
        wait(for: [firstDone], timeout: 2.0)

        let afterFirstData = try Data(contentsOf: fileURL)
        let afterFirst = try XCTUnwrap(PNGMetadata.extract(fromPNG: afterFirstData))

        // Reopen, change the note, and re-save.
        let second = try makeWorkflow(root: root,
                                      fileURL: fileURL,
                                      clipboardDirectory: clipboardDirectory,
                                      writeOriginalFile: false)
        XCTAssertEqual(second.pendingNoteText, "first")
        let secondDone = expectation(description: "second save")
        second.onFinish = { secondDone.fulfill() }
        second.pendingNoteText = "second"
        second.handleRenameAction(.save(newName: fileURL.lastPathComponent))
        wait(for: [secondDone], timeout: 2.0)

        let afterSecondData = try Data(contentsOf: fileURL)
        let afterSecond = try XCTUnwrap(PNGMetadata.extract(fromPNG: afterSecondData))
        XCTAssertEqual(afterSecond.prompt, "second")
        // The embedded original is still the true 80x40 original, NOT the once-burned taller image.
        let recovered = try XCTUnwrap(NSImage(data: afterSecond.originalPNG))
        XCTAssertEqual(recovered.size.width, 80, accuracy: 1.0)
        XCTAssertEqual(recovered.size.height, 40, accuracy: 1.0)
        XCTAssertEqual(afterSecond.originalPNG, afterFirst.originalPNG,
                       "Re-saving must preserve the original-original, never re-embed the burned image.")
    }

    func testEditorEditsBecomeNewBaselineAndOnlyNoteRoundTrips() throws {
        // Edge case: drawings/edits made in the Editor bake into the saved file and
        // become the new clean baseline. Only the note text is un-baked on reopen;
        // the editor edits are intentionally NOT reversible.
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }

        let fileURL = root.appendingPathComponent("shot.png") // clean original is 80x40
        let clipboardDirectory = root.appendingPathComponent("clipboard", isDirectory: true)
        let workflow = try makeWorkflow(root: root, fileURL: fileURL, clipboardDirectory: clipboardDirectory)
        workflow.pendingNoteText = "describe the drawing"

        let done = expectation(description: "saved")
        workflow.onFinish = { done.fulfill() }

        // Simulate an editor that produced a 120x60 flattened image (e.g. with drawings),
        // distinct from the 80x40 clean original.
        let edited = TestSupport.solidImage(width: 120, height: 60, color: .systemGreen)
        workflow.handleEditorCompletion(editedImage: edited, action: .saveOnly)
        wait(for: [done], timeout: 2.0)

        let savedData = try Data(contentsOf: fileURL)
        let extracted = try XCTUnwrap(PNGMetadata.extract(fromPNG: savedData))
        XCTAssertEqual(extracted.prompt, "describe the drawing")
        let baseline = try XCTUnwrap(NSImage(data: extracted.originalPNG))
        // The embedded baseline is the EDITED image (120x60), not the pre-edit 80x40 original.
        XCTAssertEqual(baseline.size.width, 120, accuracy: 1.0)
        XCTAssertEqual(baseline.size.height, 60, accuracy: 1.0)
    }

    func testEditorCompletionEmbedsEditableStateForFutureReopen() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }

        let fileURL = root.appendingPathComponent("foreign.png")
        let clipboardDirectory = root.appendingPathComponent("clipboard", isDirectory: true)
        let workflow = try makeWorkflow(root: root, fileURL: fileURL, clipboardDirectory: clipboardDirectory)

        let base = try Data(contentsOf: fileURL)
        let state = EditorCanvasState(
            baseImagePNG: base,
            items: [
                .arrow(start: .init(NSPoint(x: 5, y: 6)),
                       end: .init(NSPoint(x: 35, y: 18)),
                       color: .init(.systemRed),
                       lineWidth: 4),
                .text(.init(text: "delete me later",
                            origin: .init(NSPoint(x: 10, y: 12)),
                            color: .init(.systemBlue),
                            fontSize: 22))
            ]
        )

        let finished = expectation(description: "workflow finished")
        workflow.onFinish = { finished.fulfill() }

        let editedImage = TestSupport.solidImage(width: 80, height: 40, color: .systemGreen)
        workflow.handleEditorCompletion(editedImage: editedImage, action: .saveOnly, editorState: state)
        wait(for: [finished], timeout: 2.0)

        let savedData = try Data(contentsOf: fileURL)
        let extracted = try XCTUnwrap(PNGMetadata.extractEditorState(fromPNG: savedData))
        XCTAssertEqual(extracted.baseImagePNG, base)
        XCTAssertEqual(extracted.items, state.items)
    }

    func testJPEGNoteSaveReopensEditableAndReplacesWithoutAddingAnotherStrip() throws {
        // Exercise both note encoding paths, including saving a carried note
        // from the rename panel, without presenting any windows.
        for route in ["note", "rename", "editor"] {
            let root = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.removeIfExists(root) }
            let jpegURL = root.appendingPathComponent("shot.jpg")
            try TestSupport.solidImageJPEGData(width: 80, height: 40).write(to: jpegURL)
            let baseImage = try XCTUnwrap(NSImage(contentsOf: jpegURL))
            let expectedBaseline = try XCTUnwrap(ImageEncoding.pngData(from: baseImage))
            let cache = root.appendingPathComponent("clipboard")
            let first = try makeWorkflow(root: root, fileURL: jpegURL,
                                         clipboardDirectory: cache, writeOriginalFile: false)
            let saved = expectation(description: "JPEG saved through \(route)")
            first.onFinish = { saved.fulfill() }
            first.pendingNoteText = "First"
            switch route {
            case "note": first.handleNoteAction(.save(text: "First"))
            case "rename": first.handleRenameAction(.save(newName: "shot.jpg"))
            default: first.handleEditorCompletion(editedImage: baseImage, action: .saveOnly)
            }
            wait(for: [saved], timeout: 2)

            let pngURL = root.appendingPathComponent("shot.png")
            XCTAssertFalse(FileManager.default.fileExists(atPath: jpegURL.path))
            let firstBytes = try Data(contentsOf: pngURL)
            let firstMetadata = try XCTUnwrap(PNGMetadata.extract(fromPNG: firstBytes), route)
            XCTAssertEqual(firstMetadata.prompt, "First", route)
            XCTAssertEqual(firstMetadata.originalPNG, expectedBaseline, route)
            let originalSize = try XCTUnwrap(PNGMetadata.pixelDimensions(ofPNG: expectedBaseline))
            let firstSize = try XCTUnwrap(PNGMetadata.pixelDimensions(ofPNG: firstBytes))
            XCTAssertGreaterThan(firstSize.height, originalSize.height, route)

            let reopened = try makeWorkflow(root: root, fileURL: pngURL,
                                            clipboardDirectory: cache, writeOriginalFile: false)
            XCTAssertEqual(reopened.pendingNoteText, "First", route)
            let replaced = expectation(description: "Note replaced after \(route)")
            reopened.onFinish = { replaced.fulfill() }
            reopened.handleNoteAction(.save(text: "Other"))
            wait(for: [replaced], timeout: 2)
            let secondBytes = try Data(contentsOf: pngURL)
            let secondMetadata = try XCTUnwrap(PNGMetadata.extract(fromPNG: secondBytes))
            XCTAssertEqual(secondMetadata.prompt, "Other", route)
            XCTAssertEqual(secondMetadata.originalPNG, expectedBaseline, route)
            let secondSize = try XCTUnwrap(PNGMetadata.pixelDimensions(ofPNG: secondBytes))
            XCTAssertEqual(secondSize.width, firstSize.width, route)
            XCTAssertEqual(secondSize.height, firstSize.height, "Replacing the note must not append another strip: \(route)")
            let again = try makeWorkflow(root: root, fileURL: pngURL,
                                        clipboardDirectory: cache, writeOriginalFile: false)
            XCTAssertEqual(again.pendingNoteText, "Other", route)
        }
    }

    func testCopyAndDeleteIgnoresDuplicateFinalAction() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }

        let fileURL = root.appendingPathComponent("shot.png")
        let clipboardDirectory = root.appendingPathComponent("clipboard", isDirectory: true)
        let initialImage = TestSupport.solidImage(width: 80, height: 40, color: .systemBlue)
        let delayedPersistence = Task<ScreenshotService.PersistedCapture, Error> {
            try await Task.sleep(nanoseconds: 150_000_000)
            try TestSupport.writeSolidImagePNG(
                to: fileURL,
                width: 80,
                height: 40,
                color: .systemBlue
            )
            return .init(url: fileURL)
        }
        let workflow = try makeWorkflow(
            root: root,
            fileURL: fileURL,
            clipboardDirectory: clipboardDirectory,
            initialImage: initialImage,
            initialFilePersistence: delayedPersistence,
            initialScreenshotCounter: 1,
            writeOriginalFile: false
        )

        let finished = expectation(description: "workflow finished exactly once")
        var finishCount = 0
        workflow.onFinish = {
            finishCount += 1
            finished.fulfill()
        }

        let action = RenamePanelAction.copyAndDelete(newName: fileURL.lastPathComponent)
        workflow.handleRenameAction(action)
        workflow.handleRenameAction(action)
        wait(for: [finished], timeout: 2.0)

        XCTAssertEqual(finishCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        let cachedFiles = try FileManager.default.contentsOfDirectory(
            at: clipboardDirectory,
            includingPropertiesForKeys: nil
        )
        XCTAssertEqual(cachedFiles.count, 1)
    }

    func testEditorSaveFailureCanBeRetriedWithoutFinishingWorkflow() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }

        let fileURL = root.appendingPathComponent("shot.png")
        let clipboardDirectory = root.appendingPathComponent("clipboard", isDirectory: true)
        var writeCount = 0
        let errorShown = expectation(description: "save error shown")
        let workflow = try makeWorkflow(
            root: root,
            fileURL: fileURL,
            clipboardDirectory: clipboardDirectory,
            imageDataWriter: { data, outputURL, originalURL in
                writeCount += 1
                if writeCount == 1 {
                    throw NSError(
                        domain: "ZoomiesTests",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "simulated write failure"]
                    )
                }
                return try WorkflowImagePersistenceLogic.writeEncodedImageData(
                    data,
                    to: outputURL,
                    originalURL: originalURL
                )
            },
            errorPresenter: { title, _ in
                XCTAssertEqual(title, "Failed to save image")
                errorShown.fulfill()
            }
        )

        var finishCount = 0
        let finished = expectation(description: "workflow finishes after retry")
        workflow.onFinish = {
            finishCount += 1
            finished.fulfill()
        }
        let editedImage = TestSupport.solidImage(width: 180, height: 90, color: .systemRed)

        workflow.handleEditorCompletion(editedImage: editedImage, action: .saveOnly)
        wait(for: [errorShown], timeout: 2.0)
        XCTAssertEqual(finishCount, 0)

        workflow.handleEditorCompletion(editedImage: editedImage, action: .saveOnly)
        wait(for: [finished], timeout: 2.0)

        XCTAssertEqual(writeCount, 2)
        XCTAssertEqual(finishCount, 1)
        let saved = try XCTUnwrap(NSImage(contentsOf: fileURL))
        XCTAssertEqual(saved.size.width, 180, accuracy: 1.0)
        XCTAssertEqual(saved.size.height, 90, accuracy: 1.0)
    }

    func testFailedInitialCapturePersistenceCanBeRetriedFromSameWorkflow() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }

        let fileURL = root.appendingPathComponent("pending-shot.png")
        let clipboardDirectory = root.appendingPathComponent("clipboard", isDirectory: true)
        let initialImage = TestSupport.solidImage(width: 80, height: 40, color: .systemBlue)
        let failedPersistence = Task<ScreenshotService.PersistedCapture, Error> {
            throw NSError(
                domain: "ZoomiesTests",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "simulated initial save failure"]
            )
        }
        let errorShown = expectation(description: "initial save error shown")
        let workflow = try makeWorkflow(
            root: root,
            fileURL: fileURL,
            clipboardDirectory: clipboardDirectory,
            initialImage: initialImage,
            initialFilePersistence: failedPersistence,
            initialScreenshotCounter: 5,
            writeOriginalFile: false,
            errorPresenter: { title, _ in
                XCTAssertEqual(title, "Failed to save image")
                errorShown.fulfill()
            }
        )

        let finished = expectation(description: "workflow finishes after retry")
        workflow.onFinish = { finished.fulfill() }

        workflow.handleRenameAction(.save(newName: fileURL.lastPathComponent))
        wait(for: [errorShown], timeout: 2.0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))

        workflow.handleRenameAction(.save(newName: fileURL.lastPathComponent))
        wait(for: [finished], timeout: 2.0)

        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        let reloadedSettings = SettingsStore(
            fileManager: .default,
            fileURL: root.appendingPathComponent("settings.json")
        )
        reloadedSettings.load()
        XCTAssertEqual(reloadedSettings.settings.screenshotCounter, 6)
    }

    func testCaseOnlyRenamePreservesRequestedCapitalizationWithoutSuffix() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }

        let fileURL = root.appendingPathComponent("shot.png")
        let clipboardDirectory = root.appendingPathComponent("clipboard", isDirectory: true)
        let workflow = try makeWorkflow(
            root: root,
            fileURL: fileURL,
            clipboardDirectory: clipboardDirectory
        )
        let finished = expectation(description: "workflow finished")
        workflow.onFinish = { finished.fulfill() }

        workflow.handleRenameAction(.save(newName: "SHOT"))
        wait(for: [finished], timeout: 2.0)

        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertTrue(names.contains("SHOT.png"))
        XCTAssertFalse(names.contains("SHOT_2.png"))
    }

    func testCopyAndDeleteKeepsSourceWhenClipboardCopyFails() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }

        let fileURL = root.appendingPathComponent("shot.png")
        let clipboardDirectory = root.appendingPathComponent("clipboard", isDirectory: true)
        let errorShown = expectation(description: "copy error shown")
        let clipboardService = ClipboardService(
            fileManager: .default,
            cacheDirectory: clipboardDirectory,
            pasteboardWriter: { _ in false }
        )
        let workflow = try makeWorkflow(
            root: root,
            fileURL: fileURL,
            clipboardDirectory: clipboardDirectory,
            clipboardService: clipboardService,
            errorPresenter: { title, _ in
                XCTAssertEqual(title, "Copy failed")
                errorShown.fulfill()
            }
        )

        var finishCount = 0
        workflow.onFinish = { finishCount += 1 }

        workflow.handleRenameAction(.copyAndDelete(newName: fileURL.lastPathComponent))
        wait(for: [errorShown], timeout: 2.0)

        XCTAssertEqual(finishCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testCopyAndDeleteDeleteFailureCanBeRetriedIdempotently() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }

        let fileURL = root.appendingPathComponent("shot.png")
        let clipboardDirectory = root.appendingPathComponent("clipboard", isDirectory: true)
        var deleteAttempts = 0
        let errorShown = expectation(description: "delete error shown")
        var pasteboardWrites = 0
        let clipboardService = ClipboardService(
            fileManager: .default,
            cacheDirectory: clipboardDirectory,
            pasteboardWriter: { _ in
                pasteboardWrites += 1
                return true
            }
        )
        let workflow = try makeWorkflow(
            root: root,
            fileURL: fileURL,
            clipboardDirectory: clipboardDirectory,
            clipboardService: clipboardService,
            errorPresenter: { title, _ in
                XCTAssertEqual(title, "Couldn't delete screenshot")
                errorShown.fulfill()
            },
            removeFile: { url in
                deleteAttempts += 1
                if deleteAttempts == 1 {
                    throw NSError(
                        domain: "ZoomiesTests",
                        code: 4,
                        userInfo: [NSLocalizedDescriptionKey: "simulated delete failure"]
                    )
                }
                try FileManager.default.removeItem(at: url)
            }
        )

        var finishCount = 0
        let finished = expectation(description: "workflow finishes after retry")
        workflow.onFinish = {
            finishCount += 1
            finished.fulfill()
        }

        let action = RenamePanelAction.copyAndDelete(newName: fileURL.lastPathComponent)
        workflow.handleRenameAction(action)
        wait(for: [errorShown], timeout: 2.0)

        XCTAssertEqual(finishCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))

        workflow.handleRenameAction(action)
        wait(for: [finished], timeout: 2.0)

        XCTAssertEqual(deleteAttempts, 2)
        XCTAssertEqual(finishCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))

        let cachedFiles = try FileManager.default.contentsOfDirectory(
            at: clipboardDirectory,
            includingPropertiesForKeys: nil
        )
        XCTAssertEqual(cachedFiles.count, 1)
        XCTAssertEqual(pasteboardWrites, 1)
    }

    func testEditorCloseAndDeleteSkipImagePersistence() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }

        let fileURL = root.appendingPathComponent("shot.png")
        let clipboardDirectory = root.appendingPathComponent("clipboard", isDirectory: true)
        var writeCount = 0
        let closeWorkflow = try makeWorkflow(
            root: root,
            fileURL: fileURL,
            clipboardDirectory: clipboardDirectory,
            imageDataWriter: { data, outputURL, originalURL in
                writeCount += 1
                return try WorkflowImagePersistenceLogic.writeEncodedImageData(
                    data,
                    to: outputURL,
                    originalURL: originalURL
                )
            }
        )

        let originalData = try Data(contentsOf: fileURL)
        let closed = expectation(description: "close finished")
        closeWorkflow.onFinish = { closed.fulfill() }
        closeWorkflow.pendingNoteText = "should not burn"
        closeWorkflow.handleEditorCompletion(
            editedImage: TestSupport.solidImage(width: 180, height: 90, color: .systemRed),
            action: .closeOnly
        )
        wait(for: [closed], timeout: 2.0)

        XCTAssertEqual(writeCount, 0)
        XCTAssertEqual(try Data(contentsOf: fileURL), originalData)

        writeCount = 0
        let deleteFileURL = root.appendingPathComponent("delete-me.png")
        try TestSupport.writeSolidImagePNG(to: deleteFileURL, width: 80, height: 40)
        let deleteWorkflow = try makeWorkflow(
            root: root,
            fileURL: deleteFileURL,
            clipboardDirectory: clipboardDirectory,
            writeOriginalFile: false,
            imageDataWriter: { data, outputURL, originalURL in
                writeCount += 1
                return try WorkflowImagePersistenceLogic.writeEncodedImageData(
                    data,
                    to: outputURL,
                    originalURL: originalURL
                )
            }
        )
        let deleted = expectation(description: "delete finished")
        deleteWorkflow.onFinish = { deleted.fulfill() }
        deleteWorkflow.pendingNoteText = "should not burn"
        deleteWorkflow.handleEditorCompletion(
            editedImage: TestSupport.solidImage(width: 180, height: 90, color: .systemRed),
            action: .deleteOnly
        )
        wait(for: [deleted], timeout: 2.0)

        XCTAssertEqual(writeCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: deleteFileURL.path))
    }

    func testNoteOnlySaveOnReopenedAnnotatedFileKeepsAnnotationPixels() throws {
        // Data-loss regression test: a reopened editor-state-only PNG shows the
        // bare base in initialImage while the drawings live in
        // initialEditorState. A note-only save must composite first so the
        // visible drawings survive instead of being flattened away.
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }

        let fileURL = root.appendingPathComponent("annotated.png")
        let clipboardDirectory = root.appendingPathComponent("clipboard", isDirectory: true)

        let basePNG = try TestSupport.solidImagePNGData(width: 100, height: 80, color: .systemBlue)
        // Canvas coordinates: the base sits at the 24pt canvas inset.
        let midY: CGFloat = 24 + 40
        let penPoints = stride(from: 28, through: 120, by: 2).map {
            EditorCanvasState.Point(NSPoint(x: CGFloat($0), y: midY))
        }
        let state = EditorCanvasState(baseImagePNG: basePNG, items: [
            .pen(points: penPoints, color: .init(.systemRed), lineWidth: 8)
        ])
        let annotated = try XCTUnwrap(PNGMetadata.embed(intoPNG: basePNG, editorState: state))
        try annotated.write(to: fileURL, options: .atomic)

        let workflow = try makeWorkflow(root: root,
                                        fileURL: fileURL,
                                        clipboardDirectory: clipboardDirectory,
                                        writeOriginalFile: false)
        let done = expectation(description: "note saved")
        workflow.onFinish = { done.fulfill() }
        workflow.handleNoteAction(.save(text: "keep my drawing"))
        wait(for: [done], timeout: 2.0)

        let saved = try XCTUnwrap(NSImage(contentsOf: fileURL))
        let rep = try XCTUnwrap(saved.representations.compactMap { $0 as? NSBitmapImageRep }.first)
        var redPixels = 0
        for x in 0..<rep.pixelsWide {
            for y in 0..<rep.pixelsHigh {
                guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                if color.redComponent > 0.8 && color.greenComponent < 0.4 && color.blueComponent < 0.4 {
                    redPixels += 1
                }
            }
        }
        XCTAssertGreaterThan(redPixels, 0, "Note-only save must preserve annotation pixels.")
    }

    func testNoteOnlySaveOnReopenedAnnotatedFileKeepsPrompt() throws {
        // Companion to the pixel test above: the note text itself must also
        // round-trip through the embedded metadata, not just the drawings.
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }

        let fileURL = root.appendingPathComponent("annotated.png")
        let clipboardDirectory = root.appendingPathComponent("clipboard", isDirectory: true)

        let basePNG = try TestSupport.solidImagePNGData(width: 100, height: 80, color: .systemBlue)
        let midY: CGFloat = 24 + 40
        let penPoints = stride(from: 28, through: 120, by: 2).map {
            EditorCanvasState.Point(NSPoint(x: CGFloat($0), y: midY))
        }
        let state = EditorCanvasState(baseImagePNG: basePNG, items: [
            .pen(points: penPoints, color: .init(.systemRed), lineWidth: 8)
        ])
        let annotated = try XCTUnwrap(PNGMetadata.embed(intoPNG: basePNG, editorState: state))
        try annotated.write(to: fileURL, options: .atomic)

        let workflow = try makeWorkflow(root: root,
                                        fileURL: fileURL,
                                        clipboardDirectory: clipboardDirectory,
                                        writeOriginalFile: false)
        let done = expectation(description: "note saved")
        workflow.onFinish = { done.fulfill() }
        workflow.handleNoteAction(.save(text: "keep my drawing"))
        wait(for: [done], timeout: 2.0)

        let savedData = try Data(contentsOf: fileURL)
        let all = PNGMetadata.extractAll(fromPNG: savedData)
        XCTAssertNil(all.originalPNG, "Redundant Zoomies-OriginalPNG-v1 should be omitted when editorState is embedded.")
        XCTAssertEqual(all.prompt, "keep my drawing", "Note text must survive a note-only save on an annotated reopen.")
        XCTAssertEqual(all.editorState?.items.count, 1)
        let reopened = WorkflowReopenMetadataLogic.resolve(fileData: savedData)
        XCTAssertEqual(reopened.prompt, "keep my drawing")
        XCTAssertEqual(reopened.editorState?.items.count, 1)
    }

    func testDeleteConfirmationAlertWiring() {
        let alert = ScreenshotWorkflowController.makeDeleteConfirmationAlert()

        XCTAssertEqual(alert.buttons.count, 2)
        XCTAssertEqual(alert.buttons[0].title, "Delete (Esc)")
        XCTAssertEqual(alert.buttons[0].keyEquivalent, "\u{1b}", "Esc must confirm the delete.")
        XCTAssertEqual(alert.buttons[1].title, "Go Back (R)")
        XCTAssertEqual(alert.buttons[1].keyEquivalent, "r", "R must keep the file.")
        XCTAssertTrue(selectableTextFields(in: alert.window.contentView).isEmpty,
                       "Clicking the alert text must not steal the R shortcut.")
    }

    private func selectableTextFields(in view: NSView?) -> [NSTextField] {
        guard let view else { return [] }
        let own = (view as? NSTextField).map { $0.isSelectable ? [$0] : [] } ?? []
        return own + view.subviews.flatMap { selectableTextFields(in: $0) }
    }

    func testDisabledConfirmationProceedsWithoutShowingAlert() {
        XCTAssertTrue(ScreenshotWorkflowController.defaultDeleteConfirmation(confirmBeforeClosing: false))
    }

    func testCloseConfirmationPreservesOriginalImage() {
        let alert = ScreenshotWorkflowController.makeCloseConfirmationAlert()

        XCTAssertEqual(alert.buttons.count, 2)
        XCTAssertEqual(alert.buttons[0].title, "Close (Esc)")
        XCTAssertEqual(alert.buttons[0].keyEquivalent, "\u{1b}")
        XCTAssertTrue(alert.informativeText.contains("original image will not be deleted"))
        XCTAssertEqual(alert.buttons[1].title, "Go Back (R)")
        XCTAssertEqual(alert.buttons[1].keyEquivalent, "r", "R must return to editing.")
        XCTAssertTrue(selectableTextFields(in: alert.window.contentView).isEmpty,
                       "Clicking the alert text must not steal the R shortcut.")
    }

    func testCopyAndSaveFailureWarnsButKeepsSave() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }

        let fileURL = root.appendingPathComponent("shot.png")
        let clipboardDirectory = root.appendingPathComponent("clipboard", isDirectory: true)

        var errors: [(title: String, message: String)] = []
        let failingClipboard = ClipboardService(fileManager: .default,
                                                cacheDirectory: clipboardDirectory,
                                                pasteboardWriter: { _ in false })
        let workflow = try makeWorkflow(root: root,
                                        fileURL: fileURL,
                                        clipboardDirectory: clipboardDirectory,
                                        clipboardService: failingClipboard,
                                        errorPresenter: { title, message in
                                            errors.append((title, message))
                                        })
        var finished = false
        workflow.onFinish = { finished = true }
        workflow.pendingNoteText = "burn me first"
        workflow.handleRenameAction(.copyAndSave(newName: fileURL.lastPathComponent))

        XCTAssertFalse(finished, "A failed copy must stay open for retry.")
        XCTAssertTrue(errors.contains { $0.title == "Copy failed" })
        // The save already persisted before the copy was attempted.
        let saved = try XCTUnwrap(NSImage(contentsOf: fileURL))
        XCTAssertGreaterThan(saved.size.height, 40, "The note burn (save) must stand despite the copy failure.")
    }

    func testDeleteCancelledByConfirmationKeepsFileAndStaysOpen() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }

        let fileURL = root.appendingPathComponent("shot.png")
        let clipboardDirectory = root.appendingPathComponent("clipboard", isDirectory: true)
        let workflow = try makeWorkflow(root: root,
                                        fileURL: fileURL,
                                        clipboardDirectory: clipboardDirectory,
                                        deleteConfirmer: { return false })
        var finished = false
        workflow.onFinish = { finished = true }
        workflow.handleRenameAction(.delete)

        XCTAssertFalse(finished)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testDeleteConfirmedDeletesFile() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }

        let fileURL = root.appendingPathComponent("shot.png")
        let clipboardDirectory = root.appendingPathComponent("clipboard", isDirectory: true)
        let workflow = try makeWorkflow(root: root,
                                        fileURL: fileURL,
                                        clipboardDirectory: clipboardDirectory,
                                        deleteConfirmer: { return true })
        let done = expectation(description: "delete finished")
        workflow.onFinish = { done.fulfill() }
        workflow.handleNoteAction(.delete)
        wait(for: [done], timeout: 2.0)

        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testDeleteFreshCaptureAfterMetadataChanges() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let fileURL = root.appendingPathComponent("shot.png")
        let initialImage = TestSupport.solidImage(width: 80, height: 40)
        let persistence = Task<ScreenshotService.PersistedCapture, Error> {
            try TestSupport.writeSolidImagePNG(to: fileURL, width: 80, height: 40)
            let saved = ScreenshotService.PersistedCapture(url: fileURL)
            // Finder and sync tools can change file metadata after publication.
            let attribute = Data("Zoomies test metadata".utf8)
            let setResult = attribute.withUnsafeBytes { bytes in
                setxattr(fileURL.path, "com.apple.metadata:kMDItemFinderComment",
                         bytes.baseAddress, bytes.count, 0, 0)
            }
            XCTAssertEqual(setResult, 0)
            return saved
        }
        let done = expectation(description: "delete closes screenshot flow")
        let workflow = try makeWorkflow(root: root, fileURL: fileURL,
                                        clipboardDirectory: root.appendingPathComponent("clipboard"),
                                        initialImage: initialImage,
                                        initialFilePersistence: persistence,
                                        initialScreenshotCounter: 1,
                                        writeOriginalFile: false,
                                        errorPresenter: { title, _ in
                                            XCTFail(title)
                                            done.fulfill()
                                        })
        workflow.onFinish = { done.fulfill() }

        workflow.handleRenameAction(.delete)
        wait(for: [done], timeout: 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testDeleteClosesWorkflowAndKeepsReplacementAtScreenshotPath() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let fileURL = root.appendingPathComponent("shot.png")
        var warnings: [String] = []
        var finished = false
        let workflow = try makeWorkflow(root: root, fileURL: fileURL,
                                        clipboardDirectory: root.appendingPathComponent("clipboard"),
                                        errorPresenter: { title, _ in warnings.append(title) })
        workflow.onFinish = { finished = true }
        let replacement = Data("An unrelated file".utf8)
        try replacement.write(to: fileURL, options: .atomic)

        workflow.handleRenameAction(.delete)

        XCTAssertTrue(finished)
        XCTAssertEqual(try Data(contentsOf: fileURL), replacement)
        XCTAssertEqual(warnings, ["Screenshot kept"])
    }

    func testBackupFailureWarnsButSaveContinues() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }

        let fileURL = root.appendingPathComponent("shot.png")
        let clipboardDirectory = root.appendingPathComponent("clipboard", isDirectory: true)

        // A backups "directory" that is actually a regular file can never be
        // written to (init's createDirectory fails silently against it).
        let blocker = root.appendingPathComponent("blocker")
        try Data("blocked".utf8).write(to: blocker, options: .atomic)
        let backupService = BackupService(fileManager: .default, backupsDirectory: blocker)

        var errors: [(title: String, message: String)] = []
        let workflow = try makeWorkflow(root: root,
                                        fileURL: fileURL,
                                        clipboardDirectory: clipboardDirectory,
                                        customBackupService: backupService,
                                        errorPresenter: { title, message in
                                            errors.append((title, message))
                                        })
        // The source file exists now, so a false here proves the backups
        // directory itself rejects writes.
        XCTAssertFalse(backupService.createBackup(forOriginalURL: fileURL))
        let done = expectation(description: "save finished")
        workflow.onFinish = { done.fulfill() }
        workflow.pendingNoteText = "save despite backup failure"
        workflow.handleRenameAction(.save(newName: fileURL.lastPathComponent))
        wait(for: [done], timeout: 2.0)

        XCTAssertTrue(errors.contains { $0.title == "Couldn't back up screenshot" })
        let saved = try XCTUnwrap(NSImage(contentsOf: fileURL))
        XCTAssertGreaterThan(saved.size.height, 40, "The save must continue despite the backup failure.")
    }

    func testEditorSaveActionsWriteEditedImageRemoveBackupAndCopyOnlyForCopyAndSave() throws {
        for (action, expectedCopies) in [(ScreenshotFinalAction.saveOnly, 0), (.copyAndSave, 1)] {
            let root = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.removeIfExists(root) }
            let fileURL = root.appendingPathComponent("shot.png")
            let clipboardDirectory = root.appendingPathComponent("clipboard", isDirectory: true)
            let backup = BackupService(backupsDirectory: root.appendingPathComponent("backups", isDirectory: true))
            var copiedURLs: [URL] = []
            let clipboard = ClipboardService(fileManager: .default, cacheDirectory: clipboardDirectory,
                                             pasteboardWriter: { objects in
                                                 copiedURLs += objects.compactMap { $0 as? URL }
                                                 return true
                                             })
            let workflow = try makeWorkflow(root: root, fileURL: fileURL, clipboardDirectory: clipboardDirectory,
                                            clipboardService: clipboard, customBackupService: backup)
            let finished = expectation(description: "workflow finished")
            workflow.onFinish = { finished.fulfill() }

            workflow.handleEditorCompletion(editedImage: TestSupport.solidImage(width: 180, height: 90, color: .systemRed),
                                            action: action)
            wait(for: [finished], timeout: 2.0)

            let saved = try XCTUnwrap(NSImage(contentsOf: fileURL))
            XCTAssertEqual(saved.size.width, 180, accuracy: 1.0, "\(action)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: backup.backupURL(forOriginalURL: fileURL).path),
                           "\(action) must remove the backup made for the save")
            XCTAssertEqual(copiedURLs.count, expectedCopies, "\(action)")
            XCTAssertEqual(copiedURLs.first?.lastPathComponent, expectedCopies == 1 ? "shot.png" : nil)
        }
    }

    func testEditorSaveActionsWithoutEditedImageLeaveFileUntouched() throws {
        for action in [ScreenshotFinalAction.saveOnly, .copyAndSave] {
            let root = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.removeIfExists(root) }
            let fileURL = root.appendingPathComponent("shot.png")
            var writeCount = 0
            let workflow = try makeWorkflow(root: root, fileURL: fileURL,
                                            clipboardDirectory: root.appendingPathComponent("clipboard", isDirectory: true),
                                            imageDataWriter: { data, outputURL, originalURL in
                                                writeCount += 1
                                                return try WorkflowImagePersistenceLogic.writeEncodedImageData(
                                                    data, to: outputURL, originalURL: originalURL)
                                            })
            let original = try Data(contentsOf: fileURL)
            let finished = expectation(description: "workflow finished")
            workflow.onFinish = { finished.fulfill() }

            workflow.handleEditorCompletion(editedImage: nil, action: action)
            wait(for: [finished], timeout: 2.0)

            XCTAssertEqual(writeCount, 0, "\(action)")
            XCTAssertEqual(try Data(contentsOf: fileURL), original, "\(action)")
        }
    }

    func testEditorCopyAndDeleteNeverRewritesTheOriginal() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let fileURL = root.appendingPathComponent("shot.png")
        var writeCount = 0
        let workflow = try makeWorkflow(root: root, fileURL: fileURL,
                                        clipboardDirectory: root.appendingPathComponent("clipboard", isDirectory: true),
                                        imageDataWriter: { data, outputURL, originalURL in
                                            writeCount += 1
                                            return try WorkflowImagePersistenceLogic.writeEncodedImageData(
                                                data, to: outputURL, originalURL: originalURL)
                                        })
        let finished = expectation(description: "workflow finished")
        workflow.onFinish = { finished.fulfill() }

        workflow.handleEditorCompletion(editedImage: TestSupport.solidImage(width: 140, height: 70, color: .systemGreen),
                                        action: .copyAndDelete)
        wait(for: [finished], timeout: 2.0)

        XCTAssertEqual(writeCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testRenameSaveUsesEditedImageLeftByFailedEditorSaveAndRemovesBackup() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let fileURL = root.appendingPathComponent("shot.png") // original is 80x40
        let backup = BackupService(backupsDirectory: root.appendingPathComponent("backups", isDirectory: true))
        var writeCount = 0
        var errors: [String] = []
        let workflow = try makeWorkflow(root: root, fileURL: fileURL,
                                        clipboardDirectory: root.appendingPathComponent("clipboard", isDirectory: true),
                                        customBackupService: backup,
                                        imageDataWriter: { data, outputURL, originalURL in
                                            writeCount += 1
                                            if writeCount == 1 {
                                                throw NSError(domain: "ZoomiesTests", code: 1)
                                            }
                                            return try WorkflowImagePersistenceLogic.writeEncodedImageData(
                                                data, to: outputURL, originalURL: originalURL)
                                        },
                                        errorPresenter: { title, _ in errors.append(title) })
        var finishCount = 0
        workflow.onFinish = { finishCount += 1 }

        workflow.handleEditorCompletion(editedImage: TestSupport.solidImage(width: 500, height: 90, color: .systemRed),
                                        action: .saveOnly)
        XCTAssertEqual(errors, ["Failed to save image"])
        XCTAssertEqual(finishCount, 0)

        workflow.pendingNoteText = "carried note"
        workflow.handleRenameAction(.save(newName: fileURL.lastPathComponent))

        XCTAssertEqual(finishCount, 1)
        XCTAssertEqual(writeCount, 2)
        let extracted = try XCTUnwrap(PNGMetadata.extract(fromPNG: try Data(contentsOf: fileURL)))
        XCTAssertEqual(extracted.prompt, "carried note")
        // The clean baseline under the burned note is the edited image, not the 80x40 original.
        let baseline = try XCTUnwrap(NSImage(data: extracted.originalPNG))
        XCTAssertEqual(baseline.size.width, 500, accuracy: 1.0)
        XCTAssertEqual(baseline.size.height, 90, accuracy: 1.0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.backupURL(forOriginalURL: fileURL).path))
    }

    func testNoteSaveBurnsNoteAndRemovesBackup() throws {
        for action in [NotePanelAction.save(text: "burned"), .copyAndSave(text: "burned")] {
            let root = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.removeIfExists(root) }
            let fileURL = root.appendingPathComponent("shot.png")
            let backup = BackupService(backupsDirectory: root.appendingPathComponent("backups", isDirectory: true))
            let workflow = try makeWorkflow(root: root, fileURL: fileURL,
                                            clipboardDirectory: root.appendingPathComponent("clipboard", isDirectory: true),
                                            customBackupService: backup)
            var finishCount = 0
            workflow.onFinish = { finishCount += 1 }

            workflow.handleNoteAction(action)

            XCTAssertEqual(finishCount, 1, "\(action)")
            let saved = try XCTUnwrap(NSImage(contentsOf: fileURL))
            XCTAssertGreaterThan(saved.size.height, 40, "\(action)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: backup.backupURL(forOriginalURL: fileURL).path),
                           "\(action)")
        }
    }

    func testAnnotatedAndNotedSaveOmitsOriginalPNGChunkAndRoundTripsBoth() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let fileURL = root.appendingPathComponent("annotated-noted.png")
        let clipboardDirectory = root.appendingPathComponent("clipboard", isDirectory: true)
        let workflow = try makeWorkflow(root: root, fileURL: fileURL, clipboardDirectory: clipboardDirectory)

        let basePNG = try Data(contentsOf: fileURL)
        let state = EditorCanvasState(
            baseImagePNG: basePNG,
            items: [.rect(rect: .init(NSRect(x: 10, y: 10, width: 30, height: 15)),
                          color: .init(.systemRed), lineWidth: 4)]
        )
        workflow.pendingNoteText = "Fix alignment"
        let finished = expectation(description: "annotated+noted saved")
        workflow.onFinish = { finished.fulfill() }

        let edited = TestSupport.solidImage(width: 80, height: 40, color: .systemGreen)
        workflow.handleEditorCompletion(editedImage: edited, action: .saveOnly, editorState: state)
        wait(for: [finished], timeout: 2.0)

        let savedBytes = try Data(contentsOf: fileURL)
        XCTAssertNil(PNGMetadata.extract(fromPNG: savedBytes), "Zoomies-OriginalPNG-v1 must be omitted when editorState is embedded")

        let all = PNGMetadata.extractAll(fromPNG: savedBytes)
        XCTAssertNil(all.originalPNG)
        XCTAssertEqual(all.prompt, "Fix alignment")
        XCTAssertEqual(all.editorState?.items, state.items)

        // Reopen into a fresh workflow and verify both note and editor state survive.
        let reopened = try makeWorkflow(root: root, fileURL: fileURL, clipboardDirectory: clipboardDirectory, writeOriginalFile: false)
        XCTAssertEqual(reopened.pendingNoteText, "Fix alignment")
        let metadata = WorkflowReopenMetadataLogic.resolve(fileURL: fileURL, initialImage: nil)
        XCTAssertEqual(metadata.prompt, "Fix alignment")
        XCTAssertEqual(metadata.editorState?.items, state.items)
        XCTAssertNotNil(metadata.image)
    }

    func testOffMainSaveRunsWriterOffMainAndPublishesPreloadedImageOnMain() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let fileURL = root.appendingPathComponent("async-shot.png")
        try TestSupport.writeSolidImagePNG(to: fileURL, width: 80, height: 40)

        var wroteOffMain = false
        var copiedOnMain = false
        var copiedObjects: [any NSPasteboardWriting] = []
        let settingsStore = SettingsStore(fileManager: .default, fileURL: root.appendingPathComponent("settings.json"))
        settingsStore.load()
        let clipboard = ClipboardService(fileManager: .default,
                                         cacheDirectory: root.appendingPathComponent("clipboard", isDirectory: true),
                                         pasteboardWriter: { objects in
                                             copiedOnMain = Thread.isMainThread
                                             copiedObjects = objects
                                             return true
                                         })
        // Uses the default background + main-thread delivery runners.
        let workflow = ScreenshotWorkflowController(
            fileURL: fileURL,
            settingsStore: settingsStore,
            clipboardService: clipboard,
            backupService: BackupService(backupsDirectory: root.appendingPathComponent("backups", isDirectory: true)),
            sourceScreen: nil,
            escapeKeyDeletesFile: true,
            imageDataWriter: { data, outputURL, originalURL in
                wroteOffMain = !Thread.isMainThread
                return try WorkflowImagePersistenceLogic.writeEncodedImageData(data, to: outputURL, originalURL: originalURL)
            },
            errorPresenter: { title, msg in XCTFail("Unexpected error: \(title) - \(msg)") }
        )

        let finished = expectation(description: "async copy+save finished")
        workflow.onFinish = {
            XCTAssertTrue(Thread.isMainThread)
            finished.fulfill()
        }

        let edited = TestSupport.solidImage(width: 120, height: 60, color: .systemRed)
        workflow.handleEditorCompletion(editedImage: edited, action: .copyAndSave)
        wait(for: [finished], timeout: 3.0)

        XCTAssertTrue(wroteOffMain, "Encoding and file writing should run off the main thread")
        XCTAssertTrue(copiedOnMain, "Pasteboard publication must occur on the main thread")
        XCTAssertEqual(copiedObjects.count, 2)
        XCTAssertTrue((copiedObjects[1] as? NSImage) === edited, "Copy+Save must reuse the in-memory image without re-decoding from disk")
    }

    func testClearingNoteOnReopenedScreenshotRemovesBurnedNoteAcrossAllActions() throws {
        for route in ["save", "copyAndSave", "copyAndDelete", "noteThenRenameSave"] {
            let root = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.removeIfExists(root) }
            let fileURL = root.appendingPathComponent("noted.png")
            let clipboardDirectory = root.appendingPathComponent("clipboard", isDirectory: true)

            // 1. Save a screenshot with a burned-in note.
            let initialWorkflow = try makeWorkflow(root: root, fileURL: fileURL, clipboardDirectory: clipboardDirectory)
            let cleanDimensions = try XCTUnwrap(PNGMetadata.pixelDimensions(ofPNG: try Data(contentsOf: fileURL)))
            let initialDone = expectation(description: "initial save \(route)")
            initialWorkflow.onFinish = { initialDone.fulfill() }
            initialWorkflow.handleNoteAction(.save(text: "old burned note"))
            wait(for: [initialDone], timeout: 2.0)

            let burnedDimensions = try XCTUnwrap(PNGMetadata.pixelDimensions(ofPNG: try Data(contentsOf: fileURL)))
            XCTAssertGreaterThan(burnedDimensions.height, cleanDimensions.height, route)
            XCTAssertEqual(PNGMetadata.extractAll(fromPNG: try Data(contentsOf: fileURL)).prompt, "old burned note", route)

            // 2. Reopen the noted PNG, clear the note to "", and complete via each route.
            var copiedImages: [NSImage] = []
            let clipboard = ClipboardService(fileManager: .default,
                                             cacheDirectory: clipboardDirectory,
                                             pasteboardWriter: { objects in
                                                 copiedImages += objects.compactMap { $0 as? NSImage }
                                                 return true
                                             })
            let reopened = try makeWorkflow(root: root,
                                            fileURL: fileURL,
                                            clipboardDirectory: clipboardDirectory,
                                            writeOriginalFile: false,
                                            clipboardService: clipboard,
                                            escapeKeyDeletesFile: false,
                                            presentation: ScreenshotWorkflowController.Presentation(
                                                rename: { _ in }, note: { _ in }, editor: { _ in }
                                            ))
            XCTAssertEqual(reopened.pendingNoteText, "old burned note", route)

            let clearedDone = expectation(description: "cleared \(route)")
            reopened.onFinish = { clearedDone.fulfill() }

            switch route {
            case "save":
                reopened.handleNoteAction(.save(text: ""))
            case "copyAndSave":
                reopened.handleNoteAction(.copyAndSave(text: ""))
            case "copyAndDelete":
                reopened.handleNoteAction(.copyAndDelete(text: ""))
            case "noteThenRenameSave":
                reopened.handleNoteAction(.backToRename(text: ""))
                reopened.handleRenameAction(.save(newName: fileURL.lastPathComponent))
            default:
                XCTFail("Unknown route")
            }
            wait(for: [clearedDone], timeout: 2.0)

            if route == "copyAndDelete" {
                XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path), route)
                let cachedFiles = try FileManager.default.contentsOfDirectory(at: clipboardDirectory, includingPropertiesForKeys: nil)
                let cachedURL = try XCTUnwrap(cachedFiles.first, route)
                let cachedData = try Data(contentsOf: cachedURL)
                let cachedDims = try XCTUnwrap(PNGMetadata.pixelDimensions(ofPNG: cachedData), route)
                XCTAssertEqual(cachedDims.height, cleanDimensions.height, "Copy+Delete must copy the clean image without burned note")
                XCTAssertNil(PNGMetadata.extractAll(fromPNG: cachedData).prompt)
                XCTAssertEqual(copiedImages.first?.size.height ?? 0, 40, accuracy: 1.0)
            } else {
                let savedData = try Data(contentsOf: fileURL)
                let savedDims = try XCTUnwrap(PNGMetadata.pixelDimensions(ofPNG: savedData), route)
                XCTAssertEqual(savedDims.height, cleanDimensions.height, "Clearing note must remove burned-in footer: \(route)")
                let meta = PNGMetadata.extractAll(fromPNG: savedData)
                XCTAssertNil(meta.prompt, "Clearing note must remove Zoomies-Prompt-v1: \(route)")
                XCTAssertNil(meta.originalPNG, "Clean file needs no redundant Zoomies-OriginalPNG-v1: \(route)")
                if route == "copyAndSave" {
                    XCTAssertEqual(copiedImages.first?.size.height ?? 0, 40, accuracy: 1.0)
                }
            }
        }
    }

    func testClearingNoteOnReopenedAnnotatedScreenshotPreservesEditorState() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let fileURL = root.appendingPathComponent("annotated-noted.png")
        let clipboardDirectory = root.appendingPathComponent("clipboard", isDirectory: true)

        let basePNG = try TestSupport.solidImagePNGData(width: 80, height: 40, color: .systemBlue)
        let cleanDims = try XCTUnwrap(PNGMetadata.pixelDimensions(ofPNG: basePNG))
        let state = EditorCanvasState(
            baseImagePNG: basePNG,
            items: [.rect(rect: .init(NSRect(x: 28, y: 28, width: 30, height: 15)),
                          color: .init(.systemRed), lineWidth: 4)]
        )
        let first = try makeWorkflow(root: root, fileURL: fileURL, clipboardDirectory: clipboardDirectory)
        first.pendingNoteText = "remove me later"
        let firstDone = expectation(description: "first save")
        first.onFinish = { firstDone.fulfill() }
        first.handleEditorCompletion(editedImage: TestSupport.solidImage(width: 80, height: 40, color: .systemGreen),
                                     action: .saveOnly,
                                     editorState: state)
        wait(for: [firstDone], timeout: 2.0)

        let reopened = try makeWorkflow(root: root,
                                        fileURL: fileURL,
                                        clipboardDirectory: clipboardDirectory,
                                        writeOriginalFile: false,
                                        escapeKeyDeletesFile: false)
        let clearedDone = expectation(description: "cleared annotated save")
        reopened.onFinish = { clearedDone.fulfill() }
        reopened.handleNoteAction(.save(text: ""))
        wait(for: [clearedDone], timeout: 2.0)

        let savedData = try Data(contentsOf: fileURL)
        let dims = try XCTUnwrap(PNGMetadata.pixelDimensions(ofPNG: savedData))
        XCTAssertEqual(dims.height, cleanDims.height)
        let meta = PNGMetadata.extractAll(fromPNG: savedData)
        XCTAssertNil(meta.prompt)
        XCTAssertEqual(meta.editorState?.items, state.items)
    }

    func testEscapeCloseConfirmationOnReopenedImageGuardsUnsavedEdits() throws {
        // 1. No unsaved edits -> closes without prompting even when confirmBeforeClosing == true.
        do {
            let root = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.removeIfExists(root) }
            let fileURL = root.appendingPathComponent("plain.png")
            var prompts = 0
            let workflow = try makeWorkflow(root: root,
                                            fileURL: fileURL,
                                            clipboardDirectory: root.appendingPathComponent("clipboard"),
                                            escapeKeyDeletesFile: false,
                                            closeConfirmer: { prompts += 1; return true })
            var finished = false
            workflow.onFinish = { finished = true }
            workflow.handleRenameAction(.close)
            XCTAssertEqual(prompts, 0, "Closing with no unsaved edits must not prompt")
            XCTAssertTrue(finished)
        }

        // 2. Modified note text with confirmBeforeClosing == true -> prompts; rejecting keeps open, confirming closes.
        do {
            let root = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.removeIfExists(root) }
            let fileURL = root.appendingPathComponent("note-edit.png")
            var prompts = 0
            var confirm = false
            let workflow = try makeWorkflow(root: root,
                                            fileURL: fileURL,
                                            clipboardDirectory: root.appendingPathComponent("clipboard"),
                                            escapeKeyDeletesFile: false,
                                            closeConfirmer: { prompts += 1; return confirm })
            var finished = false
            workflow.onFinish = { finished = true }
            workflow.pendingNoteText = "unsaved note edit"

            workflow.handleNoteAction(.close)
            XCTAssertEqual(prompts, 1)
            XCTAssertFalse(finished, "Rejecting close confirmation must keep the workflow open")

            confirm = true
            workflow.handleNoteAction(.close)
            XCTAssertEqual(prompts, 2)
            XCTAssertTrue(finished, "Confirming close must finish the workflow")
        }

        // 3. Unsaved editor draft after returning from Editor (Shift+Tab) -> prompts on Escape from Note/Rename.
        do {
            let root = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.removeIfExists(root) }
            let fileURL = root.appendingPathComponent("editor-draft.png")
            var prompts = 0
            var confirm = false
            var capturedEditor: EditorWindowController?
            let presentation = ScreenshotWorkflowController.Presentation(
                rename: { _ in },
                note: { _ in },
                editor: { editor in capturedEditor = editor }
            )
            let workflow = try makeWorkflow(root: root,
                                            fileURL: fileURL,
                                            clipboardDirectory: root.appendingPathComponent("clipboard"),
                                            escapeKeyDeletesFile: false,
                                            closeConfirmer: { prompts += 1; return confirm },
                                            presentation: presentation)
            var finished = false
            workflow.onFinish = { finished = true }

            workflow.handleNoteAction(.goToEditor(text: ""))
            let editor = try XCTUnwrap(capturedEditor)
            // Simulate Shift+Tab returning from Editor to Note, storing pendingEditorDraft.
            editor.onBackToNote?()
            workflow.handleNoteAction(.backToRename(text: ""))

            workflow.handleRenameAction(.close)
            XCTAssertEqual(prompts, 1, "Unsaved editor draft must prompt before closing from Rename")
            XCTAssertFalse(finished)

            confirm = true
            workflow.handleRenameAction(.close)
            XCTAssertEqual(prompts, 2)
            XCTAssertTrue(finished)
        }

        // 4. confirmBeforeClosing == false -> closes without prompting even with unsaved edits.
        do {
            let root = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.removeIfExists(root) }
            let fileURL = root.appendingPathComponent("no-confirm.png")
            let settingsStore = SettingsStore(fileManager: .default, fileURL: root.appendingPathComponent("settings.json"))
            settingsStore.load()
            settingsStore.update { $0.confirmBeforeClosing = false }
            var prompts = 0
            let workflow = try makeWorkflow(root: root,
                                            fileURL: fileURL,
                                            clipboardDirectory: root.appendingPathComponent("clipboard"),
                                            settingsStore: settingsStore,
                                            escapeKeyDeletesFile: false,
                                            closeConfirmer: { prompts += 1; return false })
            var finished = false
            workflow.onFinish = { finished = true }
            workflow.pendingNoteText = "unsaved note edit"

            workflow.handleNoteAction(.close)
            XCTAssertEqual(prompts, 0, "confirmBeforeClosing == false must not prompt")
            XCTAssertTrue(finished)
        }
    }

    func testMultilineAndMarkerNotesPreserveLineBreaksWhenBurned() throws {
        let multilineNote = "1: first item\n2: second item\n3: third item"
        let baseImage = TestSupport.solidImage(width: 400, height: 100, color: .systemBlue)
        let collapsedHeight = try XCTUnwrap(WorkflowNoteRenderer.burn(note: multilineNote, into: baseImage, keepingLineBreaks: false)).size.height
        let multilineHeight = try XCTUnwrap(WorkflowNoteRenderer.burn(note: multilineNote, into: baseImage, keepingLineBreaks: true)).size.height
        XCTAssertGreaterThan(multilineHeight, collapsedHeight)

        // Note panel save path
        do {
            let root = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.removeIfExists(root) }
            let fileURL = root.appendingPathComponent("marker-note.png")
            try TestSupport.writeSolidImagePNG(to: fileURL, width: 400, height: 100, color: .systemBlue)
            let workflow = try makeWorkflow(root: root,
                                            fileURL: fileURL,
                                            clipboardDirectory: root.appendingPathComponent("clipboard"),
                                            writeOriginalFile: false)
            let done = expectation(description: "note save finished")
            workflow.onFinish = { done.fulfill() }
            workflow.handleNoteAction(.save(text: multilineNote))
            wait(for: [done], timeout: 2.0)

            let saved = try XCTUnwrap(NSImage(contentsOf: fileURL))
            XCTAssertEqual(saved.size.height, multilineHeight, accuracy: 1.0)
            XCTAssertGreaterThan(saved.size.height, collapsedHeight)
        }

        // Editor completion save path
        do {
            let root = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.removeIfExists(root) }
            let fileURL = root.appendingPathComponent("editor-marker-note.png")
            try TestSupport.writeSolidImagePNG(to: fileURL, width: 400, height: 100, color: .systemBlue)
            let workflow = try makeWorkflow(root: root,
                                            fileURL: fileURL,
                                            clipboardDirectory: root.appendingPathComponent("clipboard"),
                                            writeOriginalFile: false)
            workflow.pendingNoteText = multilineNote
            let done = expectation(description: "editor save finished")
            workflow.onFinish = { done.fulfill() }
            workflow.handleEditorCompletion(editedImage: baseImage, action: .saveOnly)
            wait(for: [done], timeout: 2.0)

            let saved = try XCTUnwrap(NSImage(contentsOf: fileURL))
            XCTAssertEqual(saved.size.height, multilineHeight, accuracy: 1.0)
            XCTAssertGreaterThan(saved.size.height, collapsedHeight)
        }
    }

    func testInFlightSaveDisablesNotePanelEditingAndReenablesOnFailure() throws {
        _ = NSApplication.shared
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let fileURL = root.appendingPathComponent("editing-lock.png")
        try TestSupport.writeSolidImagePNG(to: fileURL, width: 80, height: 40)

        var presentedNote: ScreenshotNotePanelController?
        var pendingBackgroundWork: [() -> Void] = []
        var shouldFailWrite = true

        let settingsStore = SettingsStore(fileManager: .default,
                                          fileURL: root.appendingPathComponent("settings.json"))
        settingsStore.load()
        let backupService = BackupService(fileManager: .default,
                                          backupsDirectory: root.appendingPathComponent("backups", isDirectory: true))
        let clipboardService = ClipboardService(fileManager: .default,
                                                cacheDirectory: root.appendingPathComponent("clipboard", isDirectory: true),
                                                pasteboardWriter: { _ in true })

        let workflow = ScreenshotWorkflowController(
            fileURL: fileURL,
            settingsStore: settingsStore,
            clipboardService: clipboardService,
            backupService: backupService,
            sourceScreen: nil,
            escapeKeyDeletesFile: false,
            imageDataWriter: { data, outputURL, originalURL in
                if shouldFailWrite {
                    throw NSError(domain: "ScreenshotWorkflowControllerTests", code: 500,
                                  userInfo: [NSLocalizedDescriptionKey: "Disk full"])
                }
                return try WorkflowImagePersistenceLogic.writeEncodedImageData(data, to: outputURL, originalURL: originalURL)
            },
            errorPresenter: { _, _ in },
            presentation: .init(rename: { _ in }, note: { presentedNote = $0 }, editor: { _ in }),
            runInBackground: { pendingBackgroundWork.append($0) },
            deliverOnMain: { $0() }
        )

        workflow.start()
        workflow.handleRenameAction(.goToNote(newName: fileURL.lastPathComponent))
        let notePanel = try XCTUnwrap(presentedNote)
        XCTAssertTrue(notePanel.isEditingEnabled)

        workflow.handleNoteAction(.save(text: "First draft"))
        XCTAssertFalse(notePanel.isEditingEnabled, "Note panel must lock editing while async save is in flight")
        let textView = try XCTUnwrap(findTextView(in: notePanel.window?.contentView))
        XCTAssertFalse(textView.shouldChangeText(in: NSRange(location: 0, length: 0), replacementString: "late edit"))

        // Release failing save -> editing re-enables for retry.
        XCTAssertEqual(pendingBackgroundWork.count, 1)
        pendingBackgroundWork.removeFirst()()
        XCTAssertTrue(notePanel.isEditingEnabled, "Note panel must re-enable editing after a failed save")
        XCTAssertTrue(textView.shouldChangeText(in: NSRange(location: 0, length: 0), replacementString: "retry"))

        shouldFailWrite = false
        var finished = false
        workflow.onFinish = { finished = true }
        workflow.handleNoteAction(.save(text: "Retry draft"))
        XCTAssertFalse(notePanel.isEditingEnabled)
        pendingBackgroundWork.removeFirst()()
        XCTAssertTrue(finished)
    }

    func testOversizedEditorStateSaveViaWorkflowFallsBackToEditableNoteOnReopen() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let fileURL = root.appendingPathComponent("oversized-editor-workflow.png")
        let baseImage = TestSupport.solidImage(width: 100, height: 60, color: .systemBlue)
        let basePNG = try XCTUnwrap(ImageEncoding.pngData(from: baseImage))
        try basePNG.write(to: fileURL)

        let pastedTile = try TestSupport.noiseImagePNGData(width: 48, height: 48)
        let oversizedState = EditorCanvasState(
            baseImagePNG: basePNG,
            items: [
                .image(pngData: pastedTile, rect: .init(NSRect(x: 0, y: 0, width: 48, height: 48))),
                .image(pngData: pastedTile, rect: .init(NSRect(x: 12, y: 12, width: 48, height: 48)))
            ]
        )
        let stateJSON = try JSONEncoder().encode(oversizedState)
        var tightLimits = ImageSafetyLimits.runtime
        tightLimits.maxEditorStateChunkBytes = max(32, stateJSON.count - 10)

        let settingsStore = SettingsStore(fileManager: .default,
                                          fileURL: root.appendingPathComponent("settings.json"))
        settingsStore.load()
        let workflow = ScreenshotWorkflowController(
            fileURL: fileURL,
            settingsStore: settingsStore,
            clipboardService: ClipboardService(cacheDirectory: root.appendingPathComponent("clipboard"), pasteboardWriter: { _ in true }),
            backupService: BackupService(backupsDirectory: root.appendingPathComponent("backups")),
            sourceScreen: nil,
            escapeKeyDeletesFile: false,
            errorPresenter: { title, msg in XCTFail("Unexpected error: \(title): \(msg)") },
            presentation: .init(rename: { _ in }, note: { _ in }, editor: { _ in }),
            safetyLimits: tightLimits,
            runInBackground: { $0() },
            deliverOnMain: { $0() }
        )
        workflow.pendingNoteText = "Editable even when editor state is huge"

        var finished = false
        workflow.onFinish = { finished = true }
        workflow.handleEditorCompletion(editedImage: baseImage, action: .saveOnly, editorState: oversizedState)
        XCTAssertTrue(finished)

        let savedData = try Data(contentsOf: fileURL)
        let reopened = WorkflowReopenMetadataLogic.resolve(fileData: savedData, limits: tightLimits)
        XCTAssertNil(reopened.editorState)
        XCTAssertEqual(reopened.prompt, "Editable even when editor state is huge")
        XCTAssertNotNil(reopened.cleanOriginalPNG)
        XCTAssertNotNil(reopened.image)
    }

    func testRetryingCopyAndSaveOnReopenedLegacyNotedPNGCopiesNotedImageNotCleanOriginal() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let fileURL = root.appendingPathComponent("legacy-noted.png")

        let cleanImage = TestSupport.solidImage(width: 240, height: 80, color: .systemBlue)
        let cleanPNG = try XCTUnwrap(ImageEncoding.pngData(from: cleanImage))
        let initialBurned = try XCTUnwrap(WorkflowNoteRenderer.burn(note: "old note", into: cleanImage, keepingLineBreaks: true))
        let initialBurnedPNG = try XCTUnwrap(ImageEncoding.pngData(from: initialBurned))
        let legacyPNG = try XCTUnwrap(PNGMetadata.embed(intoPNG: initialBurnedPNG, originalPNG: cleanPNG, prompt: "old note"))
        try legacyPNG.write(to: fileURL)

        var pasteboardAttempts = 0
        var lastCopiedImage: NSImage?
        let clipboard = ClipboardService(
            cacheDirectory: root.appendingPathComponent("clipboard"),
            pasteboardWriter: { objects in
                pasteboardAttempts += 1
                lastCopiedImage = objects.compactMap { $0 as? NSImage }.first
                return pasteboardAttempts >= 2
            }
        )

        var errors: [String] = []
        let workflow = try makeWorkflow(
            root: root,
            fileURL: fileURL,
            clipboardDirectory: root.appendingPathComponent("clipboard"),
            writeOriginalFile: false,
            clipboardService: clipboard,
            escapeKeyDeletesFile: false,
            errorPresenter: { title, _ in errors.append(title) }
        )

        var finishes = 0
        workflow.onFinish = { finishes += 1 }

        // First Copy+Save writes the updated noted PNG, then pasteboard fails.
        workflow.handleNoteAction(.copyAndSave(text: "updated note for retry"))
        XCTAssertEqual(pasteboardAttempts, 1)
        XCTAssertEqual(errors, ["Copy failed"])
        XCTAssertEqual(finishes, 0)

        let savedOnDisk = try XCTUnwrap(NSImage(contentsOf: fileURL))
        XCTAssertGreaterThan(savedOnDisk.size.height, cleanImage.size.height,
                             "Saved file on disk must have the burned note strip")

        // Second Copy+Save retries with the same note (skipping re-burn); clipboard must receive the NOTED image!
        lastCopiedImage = nil
        workflow.handleNoteAction(.copyAndSave(text: "updated note for retry"))
        XCTAssertEqual(pasteboardAttempts, 2)
        XCTAssertEqual(finishes, 1)

        let copiedImage = try XCTUnwrap(lastCopiedImage)
        XCTAssertEqual(copiedImage.size.height, savedOnDisk.size.height, accuracy: 1.0,
                       "Retried Copy+Save must copy the noted image, not the clean un-noted original")
        XCTAssertGreaterThan(copiedImage.size.height, cleanImage.size.height)
    }

    // MARK: - Round 2 Regression Tests

    func testInitialPersistenceInterveningFileAdoptsClaimedURLAndPreservesPendingRename() throws {
        // (a) No user rename: initial persistence writes shot_2.png because an intervening file
        // appeared at shot.png. Workflow must adopt shot_2.png without touching shot.png.
        do {
            let root = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.removeIfExists(root) }
            let predictedURL = root.appendingPathComponent("shot.png")
            let claimedURL = root.appendingPathComponent("shot_2.png")
            let initialImage = TestSupport.solidImage(width: 80, height: 40, color: .systemBlue)
            let persistence = Task<ScreenshotService.PersistedCapture, Error> {
                try Data("unrelated file".utf8).write(to: predictedURL, options: .atomic)
                try TestSupport.writeSolidImagePNG(to: claimedURL, width: 80, height: 40, color: .systemBlue)
                return .init(url: claimedURL)
            }
            let workflow = try makeWorkflow(root: root,
                                            fileURL: predictedURL,
                                            clipboardDirectory: root.appendingPathComponent("clipboard"),
                                            initialImage: initialImage,
                                            initialFilePersistence: persistence,
                                            initialScreenshotCounter: 1,
                                            writeOriginalFile: false)
            let done = expectation(description: "save adopted claimed URL")
            workflow.onFinish = { done.fulfill() }
            workflow.handleRenameAction(.save(newName: "shot.png"))
            wait(for: [done], timeout: 2.0)

            XCTAssertEqual(try Data(contentsOf: predictedURL), Data("unrelated file".utf8),
                           "Intervening file at predicted URL must remain untouched")
            XCTAssertTrue(PNGMetadata.isPNG(try Data(contentsOf: claimedURL)))
        }

        // (b) User typed a rename before initial persistence finished -> moves claimedURL to renamed target.
        do {
            let root = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.removeIfExists(root) }
            let predictedURL = root.appendingPathComponent("shot.png")
            let claimedURL = root.appendingPathComponent("shot_2.png")
            let initialImage = TestSupport.solidImage(width: 80, height: 40, color: .systemBlue)
            let persistence = Task<ScreenshotService.PersistedCapture, Error> {
                try await Task.sleep(nanoseconds: 50_000_000)
                try Data("unrelated file".utf8).write(to: predictedURL, options: .atomic)
                try TestSupport.writeSolidImagePNG(to: claimedURL, width: 80, height: 40, color: .systemBlue)
                return .init(url: claimedURL)
            }
            let workflow = try makeWorkflow(root: root,
                                            fileURL: predictedURL,
                                            clipboardDirectory: root.appendingPathComponent("clipboard"),
                                            initialImage: initialImage,
                                            initialFilePersistence: persistence,
                                            initialScreenshotCounter: 1,
                                            writeOriginalFile: false)
            let done = expectation(description: "pending rename applied")
            workflow.onFinish = { done.fulfill() }
            workflow.handleRenameAction(.save(newName: "custom-name"))
            wait(for: [done], timeout: 2.0)

            let renamedURL = root.appendingPathComponent("custom-name.png")
            XCTAssertEqual(try Data(contentsOf: predictedURL), Data("unrelated file".utf8))
            XCTAssertFalse(FileManager.default.fileExists(atPath: claimedURL.path))
            XCTAssertTrue(PNGMetadata.isPNG(try Data(contentsOf: renamedURL)))
        }
    }

    func testRetryInitialCaptureDoesNotOverwriteInterveningFileAndDeleteDoesNotTouchIt() throws {
        // (a) Failed initial capture retry must use exclusive unique write.
        do {
            let root = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.removeIfExists(root) }
            let fileURL = root.appendingPathComponent("pending.png")
            let initialImage = TestSupport.solidImage(width: 80, height: 40, color: .systemBlue)
            let failedPersistence = Task<ScreenshotService.PersistedCapture, Error> {
                throw NSError(domain: "ZoomiesTests", code: 10, userInfo: [NSLocalizedDescriptionKey: "disk error"])
            }
            let errorShown = expectation(description: "initial error shown")
            let workflow = try makeWorkflow(root: root,
                                            fileURL: fileURL,
                                            clipboardDirectory: root.appendingPathComponent("clipboard"),
                                            initialImage: initialImage,
                                            initialFilePersistence: failedPersistence,
                                            initialScreenshotCounter: 3,
                                            writeOriginalFile: false,
                                            errorPresenter: { _, _ in errorShown.fulfill() })
            workflow.handleRenameAction(.save(newName: fileURL.lastPathComponent))
            wait(for: [errorShown], timeout: 2.0)

            // An unrelated file appears at pending.png before retry.
            try Data("unrelated intervening".utf8).write(to: fileURL, options: .atomic)

            let finished = expectation(description: "retry succeeded")
            workflow.onFinish = { finished.fulfill() }
            workflow.handleRenameAction(.save(newName: fileURL.lastPathComponent))
            wait(for: [finished], timeout: 2.0)

            XCTAssertEqual(try Data(contentsOf: fileURL), Data("unrelated intervening".utf8),
                           "Retry must never overwrite an intervening file")
            let siblingURL = root.appendingPathComponent("pending_2.png")
            XCTAssertTrue(PNGMetadata.isPNG(try Data(contentsOf: siblingURL)))
        }

        // (b) Delete on a never-written initial capture must NOT overwrite or delete an intervening file.
        do {
            let root = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.removeIfExists(root) }
            let fileURL = root.appendingPathComponent("never-written.png")
            let initialImage = TestSupport.solidImage(width: 80, height: 40, color: .systemBlue)
            let failedPersistence = Task<ScreenshotService.PersistedCapture, Error> {
                throw NSError(domain: "ZoomiesTests", code: 11, userInfo: [NSLocalizedDescriptionKey: "disk error"])
            }
            let errorShown = expectation(description: "initial error shown")
            let workflow = try makeWorkflow(root: root,
                                            fileURL: fileURL,
                                            clipboardDirectory: root.appendingPathComponent("clipboard"),
                                            initialImage: initialImage,
                                            initialFilePersistence: failedPersistence,
                                            initialScreenshotCounter: 4,
                                            writeOriginalFile: false,
                                            errorPresenter: { _, _ in errorShown.fulfill() })
            workflow.handleRenameAction(.save(newName: fileURL.lastPathComponent))
            wait(for: [errorShown], timeout: 2.0)

            // An unrelated file appears at never-written.png before Delete.
            try Data("precious unrelated file".utf8).write(to: fileURL, options: .atomic)

            let deleted = expectation(description: "delete completed")
            workflow.onFinish = { deleted.fulfill() }
            workflow.handleRenameAction(.delete)
            wait(for: [deleted], timeout: 2.0)

            XCTAssertEqual(try Data(contentsOf: fileURL), Data("precious unrelated file".utf8),
                           "Deleting a never-written initial capture must never overwrite or delete an intervening file")
        }
    }

    func testCloseAfterConvertedSaveDoesNotDeleteUnrelatedFileAtOldJPEGPath() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }

        let originalJPG = root.appendingPathComponent("photo.jpg")
        let originalBytes = try TestSupport.solidImageJPEGData(width: 60, height: 40, color: .systemBlue)
        try originalBytes.write(to: originalJPG)

        let backup = BackupService(backupsDirectory: root.appendingPathComponent("backups"))
        let clipboard = ClipboardService(cacheDirectory: root.appendingPathComponent("clipboard"),
                                         pasteboardWriter: { _ in false })
        var errors: [String] = []
        let workflow = try makeWorkflow(root: root,
                                        fileURL: originalJPG,
                                        clipboardDirectory: root.appendingPathComponent("clipboard"),
                                        writeOriginalFile: false,
                                        clipboardService: clipboard,
                                        customBackupService: backup,
                                        escapeKeyDeletesFile: false,
                                        errorPresenter: { title, _ in errors.append(title) })
        var finishes = 0
        workflow.onFinish = { finishes += 1 }

        // Copy+Save converts photo.jpg -> photo.png (removing photo.jpg), then clipboard fails.
        workflow.handleNoteAction(.copyAndSave(text: "temp note"))
        XCTAssertEqual(errors, ["Copy failed"])
        XCTAssertEqual(finishes, 0)
        let convertedPNG = root.appendingPathComponent("photo.png")
        XCTAssertTrue(FileManager.default.fileExists(atPath: convertedPNG.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: originalJPG.path))

        // An unrelated file appears at the old photo.jpg path before the user closes.
        let unrelatedBytes = Data("unrelated new photo.jpg".utf8)
        try unrelatedBytes.write(to: originalJPG, options: .atomic)

        workflow.handleNoteAction(.close)
        XCTAssertEqual(finishes, 1)
        XCTAssertEqual(try Data(contentsOf: originalJPG), unrelatedBytes,
                       "Backup restore must NEVER delete or overwrite an unrelated file at the old .jpg path")
        let restoredSibling = root.appendingPathComponent("photo_2.jpg")
        XCTAssertEqual(try Data(contentsOf: restoredSibling), originalBytes,
                       "Backup should be restored exclusively to a sibling filename when original path is occupied")
        XCTAssertFalse(FileManager.default.fileExists(atPath: convertedPNG.path),
                       "Converted PNG should be removed once backup restoration succeeds")
    }

    func testCopyAndDeleteRetryRepublishesWhenNoteOrEditorOrPasteboardChanges() throws {
        // (a) Editing note between failed delete and retry copies the NEW note version.
        do {
            let root = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.removeIfExists(root) }
            let fileURL = root.appendingPathComponent("note-retry.png")
            try TestSupport.writeSolidImagePNG(to: fileURL, width: 120, height: 60, color: .systemBlue)

            let originalBytes = try Data(contentsOf: fileURL)
            var failsDelete = true
            var publishedURLs: [URL] = []
            let clipboard = ClipboardService(cacheDirectory: root.appendingPathComponent("clipboard"),
                                             pasteboardWriter: { objects in
                                                 if let url = objects.first as? URL {
                                                     publishedURLs.append(url)
                                                 }
                                                 return true
                                             })
            let workflow = try makeWorkflow(root: root,
                                            fileURL: fileURL,
                                            clipboardDirectory: root.appendingPathComponent("clipboard"),
                                            writeOriginalFile: false,
                                            clipboardService: clipboard,
                                            removeFile: { url in
                                                if failsDelete {
                                                    throw NSError(domain: "ZoomiesTests", code: 1)
                                                }
                                                try FileManager.default.removeItem(at: url)
                                            })
            var finishes = 0
            workflow.onFinish = { finishes += 1 }

            workflow.handleNoteAction(.copyAndDelete(text: "first note"))
            XCTAssertEqual(finishes, 0)
            XCTAssertEqual(publishedURLs.count, 1)
            XCTAssertEqual(try Data(contentsOf: fileURL), originalBytes)
            XCTAssertEqual(PNGMetadata.extract(fromPNG: try Data(contentsOf: publishedURLs[0]))?.prompt, "first note")

            // Edit note before retrying Copy+Delete.
            failsDelete = false
            workflow.handleNoteAction(.copyAndDelete(text: "updated second note"))
            XCTAssertEqual(finishes, 1)
            XCTAssertEqual(publishedURLs.count, 2, "Editing note must invalidate cached Copy+Delete copy and publish updated version")
            XCTAssertEqual(PNGMetadata.extract(fromPNG: try Data(contentsOf: try XCTUnwrap(publishedURLs.last)))?.prompt,
                           "updated second note")
            XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        }

        // (b) Editing drawing in Editor between failed delete and retry copies the NEW drawing.
        do {
            let root = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.removeIfExists(root) }
            let fileURL = root.appendingPathComponent("editor-retry.png")
            var failsDelete = true
            var copiedSizes: [NSSize] = []
            let clipboard = ClipboardService(cacheDirectory: root.appendingPathComponent("clipboard"),
                                             pasteboardWriter: { objects in
                                                 if let img = objects.compactMap({ $0 as? NSImage }).first {
                                                     copiedSizes.append(img.size)
                                                 }
                                                 return true
                                             })
            let workflow = try makeWorkflow(root: root,
                                            fileURL: fileURL,
                                            clipboardDirectory: root.appendingPathComponent("clipboard"),
                                            clipboardService: clipboard,
                                            removeFile: { url in
                                                if failsDelete {
                                                    throw NSError(domain: "ZoomiesTests", code: 2)
                                                }
                                                try FileManager.default.removeItem(at: url)
                                            })
            var finishes = 0
            workflow.onFinish = { finishes += 1 }

            workflow.handleEditorCompletion(editedImage: TestSupport.solidImage(width: 100, height: 50, color: .systemRed),
                                            action: .copyAndDelete)
            XCTAssertEqual(finishes, 0)
            XCTAssertEqual(copiedSizes.count, 1)

            failsDelete = false
            workflow.handleEditorCompletion(editedImage: TestSupport.solidImage(width: 220, height: 110, color: .systemGreen),
                                            action: .copyAndDelete)
            XCTAssertEqual(finishes, 1)
            XCTAssertEqual(copiedSizes.count, 2)
            XCTAssertEqual(copiedSizes.last?.width ?? 0, 220, accuracy: 1.0)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        }

        // (c) External clipboard change between failed delete and retry re-publishes cached item before deleting.
        do {
            let root = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.removeIfExists(root) }
            let fileURL = root.appendingPathComponent("pb-retry.png")
            var changeCount = 5
            var acceptsCopy = true
            var failsDelete = true
            var pasteboardWrites = 0
            let clipboard = ClipboardService(cacheDirectory: root.appendingPathComponent("clipboard"),
                                             pasteboardWriter: { _ in
                                                 guard acceptsCopy else { return false }
                                                 changeCount += 1
                                                 pasteboardWrites += 1
                                                 return true
                                             },
                                             pasteboardChangeCount: { changeCount })
            let workflow = try makeWorkflow(root: root,
                                            fileURL: fileURL,
                                            clipboardDirectory: root.appendingPathComponent("clipboard"),
                                            clipboardService: clipboard,
                                            removeFile: { url in
                                                if failsDelete {
                                                    throw NSError(domain: "ZoomiesTests", code: 3)
                                                }
                                                try FileManager.default.removeItem(at: url)
                                            })
            var finishes = 0
            workflow.onFinish = { finishes += 1 }

            workflow.handleRenameAction(.copyAndDelete(newName: fileURL.lastPathComponent))
            XCTAssertEqual(pasteboardWrites, 1)
            XCTAssertEqual(finishes, 0)

            // User copies something else in another app.
            changeCount += 1

            // If re-publishing fails, source must NOT be deleted.
            failsDelete = false
            acceptsCopy = false
            workflow.handleRenameAction(.copyAndDelete(newName: fileURL.lastPathComponent))
            XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
            XCTAssertEqual(finishes, 0)

            // When re-publishing succeeds, clipboard gets our screenshot again and source is deleted.
            acceptsCopy = true
            workflow.handleRenameAction(.copyAndDelete(newName: fileURL.lastPathComponent))
            XCTAssertEqual(pasteboardWrites, 2, "Must re-publish cached screenshot when pasteboard changed before retry")
            XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
            XCTAssertEqual(finishes, 1)
        }
    }

    func testFreshCaptureNoteEditAndClearAfterFailedCopyAndSaveUsesCleanBase() throws {
        // Run both edit and clear scenarios on fresh capture after initial persistence clears initialImage.
        for clearNote in [false, true] {
            let root = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.removeIfExists(root) }
            let fileURL = root.appendingPathComponent("fresh-\(clearNote ? "clear" : "edit").png")
            let cleanImage = TestSupport.solidImage(width: 120, height: 60, color: .systemBlue)
            let cleanPNG = try XCTUnwrap(ImageEncoding.pngData(from: cleanImage))
            let cleanDims = try XCTUnwrap(PNGMetadata.pixelDimensions(ofPNG: cleanPNG))
            let persistence = Task<ScreenshotService.PersistedCapture, Error> {
                try cleanPNG.write(to: fileURL, options: .atomic)
                return .init(url: fileURL)
            }
            var acceptsCopy = false
            let clipboard = ClipboardService(cacheDirectory: root.appendingPathComponent("clipboard"),
                                             pasteboardWriter: { _ in acceptsCopy })
            let copyFailed = expectation(description: "copy failed \(clearNote)")
            let workflow = try makeWorkflow(root: root,
                                            fileURL: fileURL,
                                            clipboardDirectory: root.appendingPathComponent("clipboard"),
                                            initialImage: cleanImage,
                                            initialFilePersistence: persistence,
                                            initialScreenshotCounter: 1,
                                            writeOriginalFile: false,
                                            clipboardService: clipboard,
                                            errorPresenter: { title, _ in
                                                if title == "Copy failed" { copyFailed.fulfill() }
                                            })
            let finished = expectation(description: "finished \(clearNote)")
            workflow.onFinish = { finished.fulfill() }

            // First Copy+Save reconciles initial persistence (clearing initialImage), burns "first", then fails clipboard.
            workflow.handleNoteAction(.copyAndSave(text: "first"))
            wait(for: [copyFailed], timeout: 2.0)
            let firstBurnedDims = try XCTUnwrap(PNGMetadata.pixelDimensions(ofPNG: try Data(contentsOf: fileURL)))
            XCTAssertGreaterThan(firstBurnedDims.height, cleanDims.height)

            // Retry with edited note or cleared note.
            acceptsCopy = true
            workflow.handleNoteAction(.copyAndSave(text: clearNote ? "" : "other"))
            wait(for: [finished], timeout: 2.0)

            let finalData = try Data(contentsOf: fileURL)
            let finalDims = try XCTUnwrap(PNGMetadata.pixelDimensions(ofPNG: finalData))
            if clearNote {
                XCTAssertEqual(finalDims.height, cleanDims.height,
                               "Clearing note after failed Copy+Save on fresh capture must remove note strip")
                XCTAssertNil(PNGMetadata.extractAll(fromPNG: finalData).prompt)
            } else {
                XCTAssertEqual(finalDims.height, firstBurnedDims.height,
                               "Editing note after failed Copy+Save on fresh capture must burn only ONE strip")
                let extracted = try XCTUnwrap(PNGMetadata.extract(fromPNG: finalData))
                XCTAssertEqual(extracted.prompt, "other")
                XCTAssertEqual(try XCTUnwrap(PNGMetadata.pixelDimensions(ofPNG: extracted.originalPNG)).height,
                               cleanDims.height)
            }
        }

        // Also verify reopened JPEG converted to PNG after failed Copy+Save uses clean base on edit & clear.
        for clearNote in [false, true] {
            let root = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.removeIfExists(root) }
            let jpgURL = root.appendingPathComponent("reopen-jpg-\(clearNote ? "clear" : "edit").jpg")
            let pngURL = root.appendingPathComponent("reopen-jpg-\(clearNote ? "clear" : "edit").png")
            let jpgData = try TestSupport.solidImageJPEGData(width: 120, height: 60, color: .systemBlue)
            let cleanJPGHeight = try XCTUnwrap(NSBitmapImageRep(data: jpgData)).pixelsHigh
            try jpgData.write(to: jpgURL)
            var acceptsCopy = false
            let clipboard = ClipboardService(cacheDirectory: root.appendingPathComponent("clipboard"),
                                             pasteboardWriter: { _ in acceptsCopy })
            let workflow = try makeWorkflow(root: root,
                                            fileURL: jpgURL,
                                            clipboardDirectory: root.appendingPathComponent("clipboard"),
                                            writeOriginalFile: false,
                                            clipboardService: clipboard,
                                            escapeKeyDeletesFile: false)
            var finishes = 0
            workflow.onFinish = { finishes += 1 }

            workflow.handleNoteAction(.copyAndSave(text: "first"))
            XCTAssertEqual(finishes, 0)
            let firstBurnedDims = try XCTUnwrap(PNGMetadata.pixelDimensions(ofPNG: try Data(contentsOf: pngURL)))
            XCTAssertGreaterThan(firstBurnedDims.height, cleanJPGHeight)

            acceptsCopy = true
            workflow.handleNoteAction(.copyAndSave(text: clearNote ? "" : "other"))
            XCTAssertEqual(finishes, 1)

            let finalData = try Data(contentsOf: pngURL)
            let finalDims = try XCTUnwrap(PNGMetadata.pixelDimensions(ofPNG: finalData))
            if clearNote {
                XCTAssertEqual(finalDims.height, cleanJPGHeight,
                               "Clearing note after failed JPEG->PNG Copy+Save must remove note strip")
                XCTAssertNil(PNGMetadata.extractAll(fromPNG: finalData).prompt)
            } else {
                XCTAssertEqual(finalDims.height, firstBurnedDims.height,
                               "Editing note after failed JPEG->PNG Copy+Save must burn only ONE strip")
                XCTAssertEqual(PNGMetadata.extract(fromPNG: finalData)?.prompt, "other")
            }
        }
    }

    func testFailedEditorDeleteAndClosePreserveUnsavedAnnotations() throws {
        _ = NSApplication.shared

        // (a) Failed Delete from Editor preserves unsaved annotations when editor reopens.
        do {
            let root = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.removeIfExists(root) }
            let fileURL = root.appendingPathComponent("editor-delete-fail.png")
            var presentedEditors: [EditorWindowController] = []
            let reopened = expectation(description: "editor reopened after delete failure")
            let workflow = try makeWorkflow(root: root,
                                            fileURL: fileURL,
                                            clipboardDirectory: root.appendingPathComponent("clipboard"),
                                            escapeKeyDeletesFile: true,
                                            removeFile: { _ in
                                                throw NSError(domain: "ZoomiesTests", code: 99,
                                                              userInfo: [NSLocalizedDescriptionKey: "Cannot delete"])
                                            },
                                            deleteConfirmer: { true },
                                            presentation: .init(rename: { _ in }, note: { _ in }, editor: { editor in
                                                presentedEditors.append(editor)
                                                if presentedEditors.count == 2 {
                                                    reopened.fulfill()
                                                }
                                            }))
            defer { workflow.cancel() }

            workflow.handleNoteAction(.goToEditor(text: ""))
            let firstEditor = try XCTUnwrap(presentedEditors.first)
            let canvas = try XCTUnwrap(findEditorCanvas(in: firstEditor.window?.contentView))
            let start = NSPoint(x: canvas.baseImageBounds.minX + 10, y: canvas.baseImageBounds.minY + 10)
            let end = NSPoint(x: canvas.baseImageBounds.minX + 50, y: canvas.baseImageBounds.minY + 25)
            drawStrokeOnEditorCanvas(canvas, from: start, to: end)
            XCTAssertEqual(firstEditor.currentEditableState()?.items.count, 1)

            // Trigger red close button (which fires deleteOnly when escapeKeyDeletesFile == true).
            firstEditor.window?.close()
            wait(for: [reopened], timeout: 2.0)

            let reopenedEditor = try XCTUnwrap(presentedEditors.last)
            XCTAssertEqual(reopenedEditor.currentEditableState()?.items.count, 1,
                           "Failed delete from editor must preserve all unsaved annotations")
        }

        // (b) Failed Close/backup-restore from Editor preserves unsaved annotations when editor reopens.
        do {
            let root = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.removeIfExists(root) }
            let fileURL = root.appendingPathComponent("editor-close-fail.png")
            let backup = BackupService(backupsDirectory: root.appendingPathComponent("backups"))
            var acceptsCopy = false
            let clipboard = ClipboardService(cacheDirectory: root.appendingPathComponent("clipboard"),
                                             pasteboardWriter: { _ in acceptsCopy })
            var presentedEditors: [EditorWindowController] = []
            let reopenedAfterCloseFailure = expectation(description: "editor reopened after restore failure")
            let workflow = try makeWorkflow(root: root,
                                            fileURL: fileURL,
                                            clipboardDirectory: root.appendingPathComponent("clipboard"),
                                            clipboardService: clipboard,
                                            customBackupService: backup,
                                            escapeKeyDeletesFile: false,
                                            closeConfirmer: { true },
                                            presentation: .init(rename: { _ in }, note: { _ in }, editor: { editor in
                                                presentedEditors.append(editor)
                                                if presentedEditors.count == 2 {
                                                    reopenedAfterCloseFailure.fulfill()
                                                }
                                            }))
            defer { workflow.cancel() }

            // Create a backup via a Note Copy+Save whose clipboard fails.
            workflow.handleNoteAction(.copyAndSave(text: "backup seed"))
            acceptsCopy = true

            // Open Editor and draw a stroke.
            workflow.handleNoteAction(.goToEditor(text: "backup seed"))
            let firstEditor = try XCTUnwrap(presentedEditors.first)
            let canvas = try XCTUnwrap(findEditorCanvas(in: firstEditor.window?.contentView))
            let start = NSPoint(x: canvas.baseImageBounds.minX + 10, y: canvas.baseImageBounds.minY + 10)
            let end = NSPoint(x: canvas.baseImageBounds.minX + 50, y: canvas.baseImageBounds.minY + 25)
            drawStrokeOnEditorCanvas(canvas, from: start, to: end)
            XCTAssertEqual(firstEditor.currentEditableState()?.items.count, 1)

            // Replace the backup file with a directory so Data(contentsOf: backupURL) throws during restore.
            let backupURL = backup.backupURL(forOriginalURL: fileURL)
            try FileManager.default.removeItem(at: backupURL)
            try FileManager.default.createDirectory(at: backupURL, withIntermediateDirectories: true)

            // Close editor -> restore fails -> editor must reopen with the stroke still intact!
            firstEditor.window?.close()
            wait(for: [reopenedAfterCloseFailure], timeout: 2.0)

            let reopenedEditor = try XCTUnwrap(presentedEditors.last)
            XCTAssertEqual(reopenedEditor.currentEditableState()?.items.count, 1,
                           "Failed close/backup-restore from editor must preserve all unsaved annotations")
        }
    }

    func testDrawingTooLargeToExportKeepsTheScreenshotAndTheDrawing() throws {
        _ = NSApplication.shared
        let farAway: CGFloat = 20_000

        // From the editor: nothing is written, copied or deleted and the editor comes back with the drawing.
        for action in [ScreenshotFinalAction.saveOnly, .copyAndSave, .copyAndDelete] {
            let root = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.removeIfExists(root) }
            let fileURL = root.appendingPathComponent("shot.png")
            let clipboardDirectory = root.appendingPathComponent("clipboard")
            var editors: [EditorWindowController] = []
            var errors: [String] = []
            var finishes = 0
            let reopened = expectation(description: "editor reopened after \(action)")
            let workflow = try makeWorkflow(root: root, fileURL: fileURL, clipboardDirectory: clipboardDirectory,
                                            errorPresenter: { title, _ in errors.append(title) },
                                            presentation: .init(rename: { _ in }, note: { _ in }, editor: { editor in
                                                editors.append(editor)
                                                if editors.count == 2 { reopened.fulfill() }
                                            }))
            defer { workflow.cancel() }
            workflow.onFinish = { finishes += 1 }
            let original = try Data(contentsOf: fileURL)

            workflow.handleNoteAction(.goToEditor(text: ""))
            let editor = try XCTUnwrap(editors.first)
            let canvas = try XCTUnwrap(findEditorCanvas(in: editor.window?.contentView))
            let start = NSPoint(x: canvas.baseImageBounds.minX + 10, y: canvas.baseImageBounds.minY + 10)
            drawStrokeOnEditorCanvas(canvas, from: start, to: NSPoint(x: start.x + farAway, y: start.y))
            workflow.handleEditorDraftCompletion(draft: editor.currentDraft(), action: action)

            wait(for: [reopened], timeout: 2.0)
            XCTAssertEqual(try? Data(contentsOf: fileURL), original, "\(action) must leave the screenshot alone")
            XCTAssertEqual(errors, ["Failed to save image"], "\(action)")
            XCTAssertEqual(finishes, 0, "\(action)")
            XCTAssertEqual(editors.last?.currentEditableState()?.items.count, 1, "\(action) must keep the drawing")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: clipboardDirectory.path), [], "\(action)")
        }

        // From the note window, after going back to it from the editor.
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let fileURL = root.appendingPathComponent("shot.png")
        var editors: [EditorWindowController] = []
        var errors: [String] = []
        var finishes = 0
        let workflow = try makeWorkflow(root: root, fileURL: fileURL, clipboardDirectory: root.appendingPathComponent("clipboard"),
                                        errorPresenter: { title, _ in errors.append(title) },
                                        presentation: .init(rename: { _ in }, note: { _ in }, editor: { editors.append($0) }))
        defer { workflow.cancel() }
        workflow.onFinish = { finishes += 1 }
        let original = try Data(contentsOf: fileURL)
        workflow.handleNoteAction(.goToEditor(text: ""))
        let editor = try XCTUnwrap(editors.first)
        let canvas = try XCTUnwrap(findEditorCanvas(in: editor.window?.contentView))
        let start = NSPoint(x: canvas.baseImageBounds.minX + 10, y: canvas.baseImageBounds.minY + 10)
        drawStrokeOnEditorCanvas(canvas, from: start, to: NSPoint(x: start.x + farAway, y: start.y))
        editor.onBackToNote?()
        workflow.handleNoteAction(.save(text: "keep me"))
        XCTAssertEqual(try? Data(contentsOf: fileURL), original)
        XCTAssertEqual(errors, ["Failed to save image"])
        XCTAssertEqual(finishes, 0)
        workflow.handleNoteAction(.goToEditor(text: "keep me"))
        XCTAssertEqual(editors.last?.currentEditableState()?.items.count, 1, "The drawing is still there to fix")
    }

    func testConversionWarnsWhenOldFileCannotBeRemovedWhileKeepingNewFile() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let originalJPG = root.appendingPathComponent("locked-photo.jpg")
        try TestSupport.solidImageJPEGData(width: 80, height: 40, color: .systemBlue).write(to: originalJPG)

        var warnings: [(title: String, message: String)] = []
        let settingsStore = SettingsStore(fileManager: .default, fileURL: root.appendingPathComponent("settings.json"))
        settingsStore.load()
        let workflow = ScreenshotWorkflowController(
            fileURL: originalJPG,
            settingsStore: settingsStore,
            clipboardService: ClipboardService(cacheDirectory: root.appendingPathComponent("clipboard"), pasteboardWriter: { _ in true }),
            backupService: BackupService(backupsDirectory: root.appendingPathComponent("backups")),
            sourceScreen: nil,
            escapeKeyDeletesFile: false,
            detailedImageDataWriter: { data, outputURL, originalURL in
                try WorkflowImagePersistenceLogic.writeEncodedImageDataWithDetails(
                    data,
                    to: outputURL,
                    originalURL: originalURL,
                    removeOriginal: { _ in
                        throw NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError,
                                      userInfo: [NSLocalizedDescriptionKey: "File is locked"])
                    }
                )
            },
            errorPresenter: { title, msg in warnings.append((title, msg)) },
            runInBackground: { $0() },
            deliverOnMain: { $0() }
        )

        var finishes = 0
        workflow.onFinish = { finishes += 1 }
        workflow.handleNoteAction(.save(text: "converted with locked original"))

        let convertedPNG = root.appendingPathComponent("locked-photo.png")
        XCTAssertEqual(finishes, 1, "Conversion warning must be non-fatal and keep newly saved file")
        XCTAssertTrue(PNGMetadata.isPNG(try Data(contentsOf: convertedPNG)))
        XCTAssertTrue(FileManager.default.fileExists(atPath: originalJPG.path))
        XCTAssertEqual(warnings.count, 1)
        XCTAssertEqual(warnings[0].title, "Couldn't remove original file")
        XCTAssertTrue(warnings[0].message.contains("locked-photo.png"))
        XCTAssertTrue(warnings[0].message.contains("locked-photo.jpg"))
    }

    private func findEditorCanvas(in view: NSView?) -> EditorCanvasView? {
        guard let view else { return nil }
        if let canvas = view as? EditorCanvasView { return canvas }
        for child in view.subviews {
            if let match = findEditorCanvas(in: child) { return match }
        }
        return nil
    }

    private func drawStrokeOnEditorCanvas(_ canvas: EditorCanvasView, from start: NSPoint, to end: NSPoint) {
        let down = NSEvent.mouseEvent(with: .leftMouseDown,
                                      location: canvas.convert(start, to: nil),
                                      modifierFlags: [],
                                      timestamp: 0,
                                      windowNumber: canvas.window?.windowNumber ?? 0,
                                      context: nil,
                                      eventNumber: 1,
                                      clickCount: 1,
                                      pressure: 1)!
        let drag = NSEvent.mouseEvent(with: .leftMouseDragged,
                                      location: canvas.convert(end, to: nil),
                                      modifierFlags: [],
                                      timestamp: 0,
                                      windowNumber: canvas.window?.windowNumber ?? 0,
                                      context: nil,
                                      eventNumber: 2,
                                      clickCount: 1,
                                      pressure: 1)!
        let up = NSEvent.mouseEvent(with: .leftMouseUp,
                                    location: canvas.convert(end, to: nil),
                                    modifierFlags: [],
                                    timestamp: 0,
                                    windowNumber: canvas.window?.windowNumber ?? 0,
                                    context: nil,
                                    eventNumber: 3,
                                    clickCount: 1,
                                    pressure: 1)!
        canvas.mouseDown(with: down)
        canvas.mouseDragged(with: drag)
        canvas.mouseUp(with: up)
    }

    private func findTextView(in view: NSView?) -> NSTextView? {
        guard let view else { return nil }
        if let textView = view as? NSTextView { return textView }
        for child in view.subviews {
            if let match = findTextView(in: child) { return match }
        }
        return nil
    }

    func testDeferredRenameFailureKeepsRequestedNameUntilCorrected() throws {
        _ = NSApplication.shared
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let fileURL = root.appendingPathComponent("capture.png")
        let initialImage = TestSupport.solidImage(width: 80, height: 40, color: .systemBlue)
        let persistence = Task<ScreenshotService.PersistedCapture, Error> {
            try TestSupport.writeSolidImagePNG(to: fileURL, width: 80, height: 40)
            return .init(url: fileURL)
        }
        var errors: [String] = []
        var finishes = 0
        let firstFailure = expectation(description: "deferred rename failed")
        let workflow = try makeWorkflow(
            root: root, fileURL: fileURL, clipboardDirectory: root.appendingPathComponent("clipboard"),
            initialImage: initialImage, initialFilePersistence: persistence, initialScreenshotCounter: 1,
            writeOriginalFile: false,
            errorPresenter: { title, _ in
                errors.append(title)
                if errors.count == 1 { firstFailure.fulfill() }
            },
            presentation: .init(rename: { _ in }, note: { _ in }, editor: { _ in })
        )
        workflow.onFinish = { finishes += 1 }

        workflow.handleRenameAction(.goToNote(newName: String(repeating: "a", count: 300)))
        workflow.handleNoteAction(.save(text: "Keep this note"))
        wait(for: [firstFailure], timeout: 2)

        workflow.handleNoteAction(.save(text: "Keep this note"))
        XCTAssertEqual(errors, ["Rename failed", "Rename failed"])
        XCTAssertEqual(finishes, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))

        workflow.handleNoteAction(.backToRename(text: "Keep this note"))
        workflow.handleRenameAction(.save(newName: "corrected"))
        XCTAssertEqual(finishes, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        let saved = try Data(contentsOf: root.appendingPathComponent("corrected.png"))
        XCTAssertEqual(PNGMetadata.extract(fromPNG: saved)?.prompt, "Keep this note")
    }

    func testCopyAndDeleteKeepsReplacementInstalledDuringClipboardPublish() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let fileURL = root.appendingPathComponent("shot.png")
        let cache = root.appendingPathComponent("clipboard")
        let replacement = Data("replaced screenshot".utf8)
        var publications = 0
        let clipboard = ClipboardService(cacheDirectory: cache, pasteboardWriter: { _ in
            publications += 1
            do {
                try replacement.write(to: fileURL, options: .atomic)
                return true
            } catch {
                XCTFail("Couldn't replace the test source: \(error)")
                return false
            }
        })
        var errors: [String] = []
        var finishes = 0
        let workflow = try makeWorkflow(root: root, fileURL: fileURL, clipboardDirectory: cache,
                                        clipboardService: clipboard,
                                        errorPresenter: { title, _ in errors.append(title) })
        workflow.onFinish = { finishes += 1 }

        let action = RenamePanelAction.copyAndDelete(newName: fileURL.lastPathComponent)
        workflow.handleRenameAction(action)
        workflow.handleRenameAction(action)

        XCTAssertEqual(try Data(contentsOf: fileURL), replacement)
        XCTAssertEqual(publications, 1)
        XCTAssertEqual(errors, ["Couldn't delete screenshot", "Copy failed"])
        XCTAssertEqual(finishes, 0)
    }

    func testCloseAfterFailedCopyAndSavePreservesReplacementAtEditedPath() throws {
        for ext in ["jpg", "png"] {
            let root = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.removeIfExists(root) }
            let original = root.appendingPathComponent("photo.\(ext)")
            let edited = root.appendingPathComponent("photo.png")
            if ext == "jpg" {
                try TestSupport.solidImageJPEGData(width: 60, height: 40, color: .systemBlue).write(to: original)
            } else {
                try TestSupport.writeSolidImagePNG(to: original, width: 60, height: 40, color: .systemBlue)
            }
            let originalBytes = try Data(contentsOf: original)
            let replacement = Data("unrelated replacement".utf8)
            let cache = root.appendingPathComponent("clipboard")
            let clipboard = ClipboardService(cacheDirectory: cache, pasteboardWriter: { _ in false })
            var finishes = 0
            let workflow = try makeWorkflow(root: root, fileURL: original, clipboardDirectory: cache,
                                            writeOriginalFile: false, clipboardService: clipboard,
                                            escapeKeyDeletesFile: false)
            workflow.onFinish = { finishes += 1 }

            workflow.handleNoteAction(.copyAndSave(text: "temporary note"))
            XCTAssertEqual(finishes, 0)
            XCTAssertTrue(FileManager.default.fileExists(atPath: edited.path))
            try replacement.write(to: edited, options: .atomic)
            workflow.handleNoteAction(.close)

            XCTAssertEqual(finishes, 1)
            XCTAssertEqual(try Data(contentsOf: edited), replacement)
            let restored = ext == "jpg" ? original : root.appendingPathComponent("photo_2.png")
            XCTAssertEqual(try Data(contentsOf: restored), originalBytes)
        }
    }

    private func makeWorkflow(root: URL,
                              fileURL: URL,
                              clipboardDirectory: URL,
                              initialImage: NSImage? = nil,
                              initialFilePersistence: Task<ScreenshotService.PersistedCapture, Error>? = nil,
                              initialScreenshotCounter: Int? = nil,
                              writeOriginalFile: Bool = true,
                              settingsStore customSettingsStore: SettingsStore? = nil,
                              clipboardService: ClipboardService? = nil,
                              customBackupService: BackupService? = nil,
                              escapeKeyDeletesFile: Bool = true,
                              imageDataWriter: @escaping ScreenshotWorkflowController.ImageDataWriter = {
                                  data, outputURL, originalURL in
                                  try WorkflowImagePersistenceLogic.writeEncodedImageData(
                                      data,
                                      to: outputURL,
                                      originalURL: originalURL
                                  )
                              },
                              errorPresenter: @escaping ScreenshotWorkflowController.ErrorPresenter = {
                                  _, _ in
                              },
                              removeFile: @escaping ScreenshotWorkflowController.FileRemover = { url in
                                  try FileManager.default.removeItem(at: url)
                              },
                              deleteConfirmer: @escaping ScreenshotWorkflowController.DeleteConfirmer = { return true },
                              closeConfirmer: @escaping ScreenshotWorkflowController.CloseConfirmer = { return true },
                              presentation: ScreenshotWorkflowController.Presentation = ScreenshotWorkflowController.Presentation()) throws -> ScreenshotWorkflowController {
        if writeOriginalFile {
            try TestSupport.writeSolidImagePNG(to: fileURL, width: 80, height: 40)
        }

        let settingsStore: SettingsStore
        if let customSettingsStore {
            settingsStore = customSettingsStore
        } else {
            settingsStore = SettingsStore(fileManager: .default,
                                          fileURL: root.appendingPathComponent("settings.json"))
            settingsStore.load()
        }

        let backupService = customBackupService ?? BackupService(fileManager: .default,
                                          backupsDirectory: root.appendingPathComponent("backups", isDirectory: true))
        let resolvedClipboard = clipboardService ?? ClipboardService(fileManager: .default,
                                                                     cacheDirectory: clipboardDirectory, pasteboardWriter: { _ in true })

        return ScreenshotWorkflowController(fileURL: fileURL,
                                            initialImage: initialImage,
                                            initialFilePersistence: initialFilePersistence,
                                            initialScreenshotCounter: initialScreenshotCounter,
                                            settingsStore: settingsStore,
                                            clipboardService: resolvedClipboard,
                                            backupService: backupService,
                                            sourceScreen: nil,
                                            escapeKeyDeletesFile: escapeKeyDeletesFile,
                                            imageDataWriter: imageDataWriter,
                                            errorPresenter: errorPresenter,
                                            removeFile: removeFile,
                                            deleteConfirmer: deleteConfirmer,
                                            closeConfirmer: closeConfirmer,
                                            presentation: presentation,
                                            runInBackground: { $0() },
                                            deliverOnMain: { $0() })
    }
}
