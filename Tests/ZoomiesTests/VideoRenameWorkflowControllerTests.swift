import AppKit
import XCTest
@testable import Zoomies

final class VideoRenameWorkflowControllerTests: XCTestCase {
    func testStartConfiguresHiddenRenamePanelAndRoutesItsSaveCallback() throws {
        _ = NSApplication.shared
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let file = root.appendingPathComponent("recording.mp4")
        try Data("video fixture".utf8).write(to: file)
        var panel: RenamePanelController?
        var finishes = 0
        let workflow = VideoRenameWorkflowController(fileURL: file,
            settingsStore: SettingsStore(fileURL: root.appendingPathComponent("settings.json")),
            clipboardService: ClipboardService(cacheDirectory: root.appendingPathComponent("cache"), pasteboardWriter: { _ in true }),
            errorPresenter: { _, _ in XCTFail("Unexpected error") }, presentPanel: { panel = $0 })
        workflow.onFinish = { finishes += 1 }
        workflow.start()
        let shown = try XCTUnwrap(panel)
        XCTAssertFalse(try XCTUnwrap(shown.window).isVisible)
        XCTAssertTrue(workflow.isBusyForUserCommands)
        shown.onAction?(.save(newName: "renamed"))
        XCTAssertEqual(finishes, 1)
        XCTAssertFalse(workflow.isBusyForUserCommands)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("renamed.mp4")), Data("video fixture".utf8))
    }

    func testDeleteConfirmationReturnsTheInjectedModalDecision() {
        _ = NSApplication.shared
        let activate = AlertPresenter.appActivator
        let modal = AlertPresenter.modalRunner
        defer { AlertPresenter.appActivator = activate; AlertPresenter.modalRunner = modal }
        AlertPresenter.appActivator = {}
        AlertPresenter.modalRunner = { alert in
            XCTAssertEqual(alert.messageText, "Delete this recording?")
            return .alertSecondButtonReturn
        }
        XCTAssertFalse(VideoRenameWorkflowController.defaultDeleteConfirmation())
        AlertPresenter.modalRunner = { _ in .alertFirstButtonReturn }
        XCTAssertTrue(VideoRenameWorkflowController.defaultDeleteConfirmation())
        XCTAssertTrue(VideoRenameWorkflowController.defaultDeleteConfirmation(confirmBeforeClosing: false))
    }

    private final class Fixture {
        let root: URL
        let original: URL
        let bytes = Data("controlled video bytes".utf8)
        var published: [URL] = []
        var errors: [String] = []
        var messages: [String] = []
        var finishes = 0
        var acceptsCopy = true
        var confirmsDelete = true
        var failsDelete = false
        var workflow: VideoRenameWorkflowController!

        init() throws {
            root = try TestSupport.makeTemporaryDirectory()
            original = root.appendingPathComponent("original.mp4")
            try bytes.write(to: original)
            let clipboard = ClipboardService(cacheDirectory: root.appendingPathComponent("cache"), pasteboardWriter: { [unowned self] objects in
                published.append(objects[0] as! URL)
                return acceptsCopy
            })
            workflow = VideoRenameWorkflowController(fileURL: original,
                settingsStore: SettingsStore(fileURL: root.appendingPathComponent("settings.json")),
                clipboardService: clipboard,
                errorPresenter: { [unowned self] title, message in
                    errors.append(title)
                    messages.append(message)
                },
                deleteConfirmer: { [unowned self] in confirmsDelete },
                removeFile: { [unowned self] url in
                    if failsDelete { throw NSError(domain: "controlled delete", code: 1) }
                    try FileManager.default.removeItem(at: url)
                },
                runInBackground: { $0() },
                deliverOnMain: { $0() })
            workflow.onFinish = { [unowned self] in finishes += 1 }
        }
        deinit { TestSupport.removeIfExists(root) }
    }

    func testSaveSanitizesNamePreservesExtensionAndNeverOverwritesCollision() throws {
        let f = try Fixture()
        let collision = f.root.appendingPathComponent("clip.mp4")
        try Data("existing".utf8).write(to: collision)
        f.workflow.handleRenameAction(.save(newName: " clip.mp4 "))
        XCTAssertEqual(try Data(contentsOf: collision), Data("existing".utf8))
        XCTAssertEqual(try Data(contentsOf: f.root.appendingPathComponent("clip_2.mp4")), f.bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.original.path))
        XCTAssertFalse(f.workflow.isBusyForUserCommands)
        XCTAssertEqual(f.finishes, 1)
        f.workflow.handleRenameAction(.delete)
        XCTAssertEqual(f.finishes, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: collision.path))
    }

    func testBlankAndUnchangedNamesKeepOriginal() throws {
        for name in [" \n", "original.mp4"] {
            let f = try Fixture()
            f.workflow.handleRenameAction(.save(newName: name))
            XCTAssertEqual(try Data(contentsOf: f.original), f.bytes)
            XCTAssertEqual(f.finishes, 1)
        }
    }

    func testRenameFailureLeavesWorkflowOpenWithoutCopying() throws {
        let f = try Fixture()
        try FileManager.default.removeItem(at: f.original)
        f.workflow.handleRenameAction(.copyAndSave(newName: "new"))
        XCTAssertEqual(f.errors, ["Rename failed"])
        XCTAssertTrue(f.published.isEmpty)
        XCTAssertEqual(f.finishes, 0)
        XCTAssertTrue(f.workflow.isBusyForUserCommands)
    }

    func testCopyAndSaveFailureKeepsRenamedFileAndAllowsRetry() throws {
        let f = try Fixture()
        f.acceptsCopy = false
        f.workflow.handleRenameAction(.copyAndSave(newName: "renamed"))
        let renamed = f.root.appendingPathComponent("renamed.mp4")
        XCTAssertEqual(try Data(contentsOf: renamed), f.bytes)
        XCTAssertEqual(f.errors, ["Copy failed"])
        XCTAssertEqual(f.messages, ["Zoomies couldn't copy the recording to the clipboard, but your save was kept. You can try Copy + Save again."])
        XCTAssertEqual(f.finishes, 0)
        f.acceptsCopy = true
        f.workflow.handleRenameAction(.copyAndSave(newName: "renamed"))
        XCTAssertEqual(f.published, [renamed, renamed])
        XCTAssertEqual(f.finishes, 1)
        XCTAssertEqual(try Data(contentsOf: renamed), f.bytes)
    }

    func testCopyAndDeleteFailurePreservesOriginalThenPublishesDurableCopyBeforeDeleting() throws {
        let f = try Fixture()
        f.acceptsCopy = false
        f.workflow.handleRenameAction(.copyAndDelete(newName: "original"))
        XCTAssertEqual(try Data(contentsOf: f.original), f.bytes)
        XCTAssertEqual(f.finishes, 0)
        XCTAssertEqual(f.errors, ["Copy failed"])
        XCTAssertEqual(f.messages, ["Zoomies couldn’t copy the recording to the clipboard, so the original file was left in place. You can try Copy + Delete again."])
        f.acceptsCopy = true
        f.workflow.handleRenameAction(.copyAndDelete(newName: "original"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.original.path))
        let cached = try XCTUnwrap(f.published.last)
        XCTAssertNotEqual(cached, f.original)
        XCTAssertEqual(try Data(contentsOf: cached), f.bytes)
        XCTAssertEqual(f.finishes, 1)
    }

    func testDeleteRetryReusesPublishedCopyUnlessCacheDisappears() throws {
        for cacheChange in ["unchanged", "removed", "replaced"] {
            let f = try Fixture()
            f.failsDelete = true
            let action = RenamePanelAction.copyAndDelete(newName: "original")
            f.workflow.handleRenameAction(action)
            XCTAssertEqual(f.errors, ["Couldn't delete recording"])
            XCTAssertEqual(try Data(contentsOf: f.original), f.bytes)
            XCTAssertEqual(f.finishes, 0)
            let cached = try XCTUnwrap(f.published.first)
            if cacheChange == "removed" {
                try FileManager.default.removeItem(at: cached)
            } else if cacheChange == "replaced" {
                try Data("unrelated cached video".utf8).write(to: cached, options: .atomic)
            }
            f.failsDelete = false
            f.workflow.handleRenameAction(action)
            XCTAssertEqual(f.published.count, cacheChange == "unchanged" ? 1 : 2)
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(f.published.last)), f.bytes)
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.original.path))
            XCTAssertEqual(f.finishes, 1)
        }
    }

    func testDeleteCancellationAndFailureKeepFileAndWorkflowOpen() throws {
        let f = try Fixture()
        f.confirmsDelete = false
        f.workflow.handleRenameAction(.delete)
        XCTAssertEqual(try Data(contentsOf: f.original), f.bytes)
        XCTAssertEqual(f.finishes, 0)
        f.confirmsDelete = true
        f.failsDelete = true
        f.workflow.handleRenameAction(.delete)
        XCTAssertEqual(f.errors, ["Couldn't delete recording"])
        XCTAssertEqual(f.finishes, 0)
        f.failsDelete = false
        f.workflow.handleRenameAction(.delete)
        XCTAssertEqual(f.finishes, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.original.path))
    }

    func testAlreadyMissingFileDeleteFinishesAndCloseNeverDeletes() throws {
        let f = try Fixture()
        f.workflow.handleRenameAction(.goToNote(newName: "ignored"))
        XCTAssertEqual(f.finishes, 0)
        f.workflow.handleRenameAction(.close)
        XCTAssertEqual(try Data(contentsOf: f.original), f.bytes)
        XCTAssertEqual(f.finishes, 1)
        let missing = try Fixture()
        try FileManager.default.removeItem(at: missing.original)
        missing.workflow.handleRenameAction(.delete)
        XCTAssertEqual(missing.finishes, 1)
        XCTAssertTrue(missing.errors.isEmpty)
    }

    func testCopyAndDeleteRunsCacheCopyOffMainAndDeletesAfterMainPublish() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let file = root.appendingPathComponent("clip.mp4")
        let bytes = Data("video payload".utf8)
        try bytes.write(to: file)

        var publishedOnMain = false
        var publishedURL: URL?
        let clipboard = ClipboardService(cacheDirectory: root.appendingPathComponent("cache"),
                                         pasteboardWriter: { objects in
                                             publishedOnMain = Thread.isMainThread
                                             publishedURL = objects.first as? URL
                                             return true
                                         })

        let finished = expectation(description: "async copy+delete finished on main")
        let workflow = VideoRenameWorkflowController(
            fileURL: file,
            settingsStore: SettingsStore(fileURL: root.appendingPathComponent("settings.json")),
            clipboardService: clipboard,
            errorPresenter: { title, msg in XCTFail("Unexpected error: \(title) - \(msg)") }
        )
        workflow.onFinish = {
            XCTAssertTrue(Thread.isMainThread)
            finished.fulfill()
        }

        workflow.handleRenameAction(.copyAndDelete(newName: "clip"))
        wait(for: [finished], timeout: 3.0)

        XCTAssertTrue(publishedOnMain)
        let cached = try XCTUnwrap(publishedURL)
        XCTAssertNotEqual(cached, file)
        XCTAssertEqual(try Data(contentsOf: cached), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testCopyAndDeleteRetryRepublishesWhenPasteboardChangedBeforeRetry() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let original = root.appendingPathComponent("clip.mp4")
        let bytes = Data("video bytes".utf8)
        try bytes.write(to: original)

        var pasteboardChangeCount = 10
        var published: [URL] = []
        var acceptsCopy = true
        var failsDelete = true
        var errors: [String] = []
        var finishes = 0

        let clipboard = ClipboardService(
            cacheDirectory: root.appendingPathComponent("cache"),
            pasteboardWriter: { objects in
                guard acceptsCopy else { return false }
                pasteboardChangeCount += 1
                published.append(objects[0] as! URL)
                return true
            },
            pasteboardChangeCount: { pasteboardChangeCount }
        )

        let workflow = VideoRenameWorkflowController(
            fileURL: original,
            settingsStore: SettingsStore(fileURL: root.appendingPathComponent("settings.json")),
            clipboardService: clipboard,
            errorPresenter: { title, _ in errors.append(title) },
            removeFile: { url in
                if failsDelete {
                    throw NSError(domain: "VideoRenameTests", code: 1)
                }
                try FileManager.default.removeItem(at: url)
            },
            runInBackground: { $0() },
            deliverOnMain: { $0() }
        )
        workflow.onFinish = { finishes += 1 }

        // First Copy+Delete caches and publishes, then fails delete.
        workflow.handleRenameAction(.copyAndDelete(newName: "clip"))
        XCTAssertEqual(published.count, 1)
        XCTAssertEqual(errors, ["Couldn't delete recording"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.path))
        XCTAssertEqual(finishes, 0)

        // External app copies something else to the clipboard -> changeCount advances.
        pasteboardChangeCount += 1

        // If re-publishing fails on retry, source must NOT be deleted.
        failsDelete = false
        acceptsCopy = false
        workflow.handleRenameAction(.copyAndDelete(newName: "clip"))
        XCTAssertEqual(errors.last, "Copy failed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.path),
                      "Must not delete video when clipboard changed and re-publish fails")
        XCTAssertEqual(finishes, 0)

        // Once re-publishing succeeds, cached video is placed back on clipboard and source is deleted.
        acceptsCopy = true
        workflow.handleRenameAction(.copyAndDelete(newName: "clip"))
        XCTAssertEqual(published.count, 2, "Cached video must be re-published after external clipboard change")
        XCTAssertEqual(published[0], published[1], "Should re-publish the existing cached file without duplicating cache")
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        XCTAssertEqual(finishes, 1)
    }
    func testCopyAndDeleteKeepsRecordingReplacedAfterCacheCopy() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let original = root.appendingPathComponent("clip.mp4")
        try Data("old video".utf8).write(to: original)
        var pendingDelivery: (() -> Void)?
        var publications = 0
        var errors: [String] = []
        var finishes = 0
        let clipboard = ClipboardService(cacheDirectory: root.appendingPathComponent("cache"), pasteboardWriter: { _ in
            publications += 1
            return true
        })
        let workflow = VideoRenameWorkflowController(
            fileURL: original, settingsStore: SettingsStore(fileURL: root.appendingPathComponent("settings.json")),
            clipboardService: clipboard, errorPresenter: { title, _ in errors.append(title) },
            runInBackground: { $0() }, deliverOnMain: { pendingDelivery = $0 }
        )
        workflow.onFinish = { finishes += 1 }

        workflow.handleRenameAction(.copyAndDelete(newName: "clip"))
        let replacement = Data("new recording".utf8)
        try replacement.write(to: original, options: .atomic)
        try XCTUnwrap(pendingDelivery)()
        pendingDelivery = nil

        XCTAssertEqual(try Data(contentsOf: original), replacement)
        XCTAssertEqual(publications, 0)
        XCTAssertEqual(errors, ["Copy failed"])
        XCTAssertEqual(finishes, 0)
    }

    func testCopyAndDeleteRetryKeepsRecordingEditedInPlace() throws {
        let f = try Fixture()
        f.failsDelete = true
        let action = RenamePanelAction.copyAndDelete(newName: "original")
        f.workflow.handleRenameAction(action)
        XCTAssertEqual(f.published.count, 1)

        // Same inode and byte count, but the payload changed since the copy.
        let edited = Data(repeating: 0, count: f.bytes.count)
        try edited.write(to: f.original)
        f.failsDelete = false
        f.workflow.handleRenameAction(action)

        XCTAssertEqual(try Data(contentsOf: f.original), edited)
        XCTAssertEqual(f.published.count, 1)
        XCTAssertEqual(f.errors, ["Couldn't delete recording", "Copy failed"])
        XCTAssertEqual(f.finishes, 0)
    }

}
