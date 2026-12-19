import AppKit

/// Post-recording rename flow for a saved video file.
///
/// Reuses `RenamePanelController` with note navigation disabled: no note
/// panel and no image editor. One instance exists per recording and is owned
/// by `AppDelegate`, which keeps it retained until the flow finishes.
final class VideoRenameWorkflowController {
    typealias ErrorPresenter = (_ title: String, _ message: String) -> Void
    typealias DeleteConfirmer = () -> Bool

    private var fileURL: URL
    private var fileVersion: WorkflowFileVersion?
    private let settingsStore: SettingsStore
    private let clipboardService: ClipboardService
    private let errorPresenter: ErrorPresenter
    private let deleteConfirmer: DeleteConfirmer
    private let presentPanel: (RenamePanelController) -> Void
    private let removeFile: (URL) throws -> Void
    private let runInBackground: (@escaping () -> Void) -> Void
    private let deliverOnMain: (@escaping () -> Void) -> Void

    private var renameController: RenamePanelController?
    private var hasFinished = false
    private var isCopyAndDeleteInProgress = false {
        didSet {
            renameController?.setEditingEnabled(!isCopyAndDeleteInProgress && !hasFinished)
        }
    }
    private struct PublishedCopyAndDelete {
        let url: URL
        let sourceURL: URL
        let cachedVersion: WorkflowFileVersion
        let changeCount: Int
    }

    private var publishedCopyAndDelete: PublishedCopyAndDelete?
    private let persistenceTracker = PersistenceActivityTracker()

    /// Optional callback invoked once the flow has fully completed.
    var onFinish: (() -> Void)?

    /// True from `start()` until the flow finishes. AppDelegate gates new
    /// recordings, screenshots, scratchpad, and Finder-reopen work on this.
    var isBusyForUserCommands: Bool { !hasFinished }

    var hasInFlightPersistence: Bool { persistenceTracker.hasActiveOperations }

    @MainActor
    func waitForInFlightPersistence(completion: @escaping @MainActor (Bool) -> Void) -> Bool {
        persistenceTracker.waitForActiveOperations(completion)
    }

    init(fileURL: URL,
         settingsStore: SettingsStore,
         clipboardService: ClipboardService,
         errorPresenter: @escaping ErrorPresenter = { title, message in
             AlertPresenter.presentWarning(title: title, message: message)
         },
         deleteConfirmer: DeleteConfirmer? = nil,
         removeFile: @escaping (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) },
         presentPanel: @escaping (RenamePanelController) -> Void = { $0.show() },
         runInBackground: @escaping (@escaping () -> Void) -> Void = { work in
             DispatchQueue.global(qos: .userInitiated).async(execute: work)
         },
         deliverOnMain: @escaping (@escaping () -> Void) -> Void = { work in
             DispatchQueue.main.async(execute: work)
         }) {
        self.fileURL = fileURL
        self.fileVersion = WorkflowFileVersion(at: fileURL)
        self.settingsStore = settingsStore
        self.clipboardService = clipboardService
        self.errorPresenter = errorPresenter
        self.removeFile = removeFile
        self.presentPanel = presentPanel
        self.runInBackground = runInBackground
        self.deliverOnMain = deliverOnMain
        let store = settingsStore
        self.deleteConfirmer = deleteConfirmer ?? {
            VideoRenameWorkflowController.defaultDeleteConfirmation(
                confirmBeforeClosing: store.settings.confirmBeforeClosing
            )
        }
    }

    func start() {
        if Thread.isMainThread {
            presentRenamePanel()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.presentRenamePanel()
            }
        }
    }

    // MARK: - Panels

    private func presentRenamePanel() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.presentRenamePanel()
            }
            return
        }
        let controller = RenamePanelController(
            initialFilename: fileURL.lastPathComponent,
            allowsNoteNavigation: false
        )
        controller.onAction = { [weak self] action in
            self?.handleRenameAction(action)
        }
        renameController = controller
        centerOnScreenUnderMouse(controller.window)
        // Same as the image flow: avoid activating the app or switching Spaces.
        presentPanel(controller)
    }

    private func centerOnScreenUnderMouse(_ window: NSWindow?) {
        guard let window else { return }
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) {
            let frame = screen.visibleFrame
            let size = window.frame.size
            let origin = NSPoint(x: frame.midX - size.width / 2,
                                 y: frame.midY - size.height / 2)
            window.setFrameOrigin(origin)
        } else {
            window.center()
        }
    }

    // MARK: - Rename handling

    func handleRenameAction(_ action: RenamePanelAction) {
        guard !hasFinished, !isCopyAndDeleteInProgress else { return }

        // Video has no note panel, so navigation has no completion to perform.
        guard let completion = action.completion else { return }
        if let name = completion.newName, !applyRenameIfNeeded(newName: name) { return }
        if completion.action == .copyAndDelete {
            performCopyAndDelete()
            return
        }
        guard performCompletion(completion.action) else { return }
        closeAndFinish()
    }

    private func performCompletion(_ action: ScreenshotFinalAction) -> Bool {
        switch action {
        case .saveOnly, .closeOnly: return true
        case .copyAndSave:
            guard clipboardService.copyFile(at: fileURL, useCache: false) != nil else {
                presentError(title: "Copy failed",
                             message: "Zoomies couldn't copy the recording to the clipboard, but your save was kept. You can try Copy + Save again.")
                return false
            }
            return true
        case .copyAndDelete:
            return false
        case .deleteOnly: return deleteConfirmer() && deleteRecording()
        }
    }

    private func performCopyAndDelete() {
        let sourceURL = fileURL
        guard let sourceVersion = fileVersion, sourceVersion.matches(sourceURL) else {
            presentError(title: "Copy failed", message: "The recording changed on disk and was left in place.")
            return
        }

        if let published = publishedCopyAndDelete,
           published.sourceURL.standardizedFileURL == fileURL.standardizedFileURL,
           published.cachedVersion.matches(published.url) {
            if clipboardService.pasteboardChangeCount != published.changeCount {
                guard clipboardService.publishFileURL(published.url) != nil,
                      published.cachedVersion.matches(published.url) else {
                    presentError(title: "Copy failed",
                                 message: "Zoomies couldn’t copy the recording to the clipboard, so the original file was left in place. You can try Copy + Delete again.")
                    return
                }
                publishedCopyAndDelete = PublishedCopyAndDelete(
                    url: published.url,
                    sourceURL: fileURL,
                    cachedVersion: published.cachedVersion,
                    changeCount: clipboardService.pasteboardChangeCount
                )
            }
            if deleteRecording() {
                closeAndFinish()
            }
            return
        }

        isCopyAndDeleteInProgress = true
        let clipboard = clipboardService
        let persistenceToken = persistenceTracker.begin()
        runInBackground { [weak self] in
            let cachedURL = clipboard.cacheFileForClipboard(at: sourceURL)
            let cachedVersion = cachedURL.flatMap(WorkflowFileVersion.init(at:))
            self?.deliverOnMain {
                guard let self, !self.hasFinished else {
                    persistenceToken.finish(succeeded: cachedVersion != nil)
                    return
                }
                defer { self.isCopyAndDeleteInProgress = false }
                guard sourceVersion.matches(sourceURL) else {
                    persistenceToken.finish(succeeded: false)
                    self.presentError(title: "Copy failed", message: "The recording changed on disk and was left in place.")
                    return
                }
                guard let cachedURL, let cachedVersion,
                      cachedVersion.matches(cachedURL),
                      let published = clipboard.publishFileURL(cachedURL),
                      cachedVersion.matches(cachedURL) else {
                    persistenceToken.finish(succeeded: false)
                    self.presentError(title: "Copy failed",
                                      message: "Zoomies couldn’t copy the recording to the clipboard, so the original file was left in place. You can try Copy + Delete again.")
                    return
                }
                self.publishedCopyAndDelete = PublishedCopyAndDelete(
                    url: published,
                    sourceURL: sourceURL,
                    cachedVersion: cachedVersion,
                    changeCount: clipboard.pasteboardChangeCount
                )
                if self.deleteRecording(onFailureBeforeAlert: { persistenceToken.finish(succeeded: false) }) {
                    self.closeAndFinish()
                    persistenceToken.finish(succeeded: true)
                }
            }
        }
    }

    private func applyRenameIfNeeded(newName: String) -> Bool {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return true
        }

        let sanitizedFullName = WorkflowFilenameLogic.sanitizeFilename(trimmed, preservingExtensionOf: fileURL)
        if sanitizedFullName == fileURL.lastPathComponent {
            return true
        }

        let directory = fileURL.deletingLastPathComponent()
        let requestedURL = directory.appendingPathComponent(sanitizedFullName)
        let targetURL = urlsReferToSameFile(fileURL, requestedURL)
            ? requestedURL
            : WorkflowFilenameLogic.uniqueURL(forProposedName: sanitizedFullName, in: directory) { path in
                FileManager.default.fileExists(atPath: path)
            }

        do {
            guard fileVersion?.matches(fileURL) == true else {
                throw CocoaError(.fileNoSuchFile, userInfo: [
                    NSLocalizedDescriptionKey: "The recording changed on disk and was left in place."
                ])
            }
            try FileManager.default.moveItem(at: fileURL, to: targetURL)
            fileURL = targetURL
            fileVersion = WorkflowFileVersion(at: targetURL)
            publishedCopyAndDelete = nil
            return true
        } catch {
            presentError(title: "Rename failed", message: error.localizedDescription)
            return false
        }
    }

    private func urlsReferToSameFile(_ first: URL, _ second: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: second.path),
              let firstIdentifier = fileIdentifier(for: first),
              let secondIdentifier = fileIdentifier(for: second) else {
            return false
        }
        return firstIdentifier.isEqual(secondIdentifier)
    }

    private func fileIdentifier(for url: URL) -> NSObject? {
        guard let values = try? url.resourceValues(forKeys: [.fileResourceIdentifierKey]) else {
            return nil
        }
        return values.fileResourceIdentifier as? NSObject
    }

    private func deleteRecording(onFailureBeforeAlert: (() -> Void)? = nil) -> Bool {
        if FileManager.default.fileExists(atPath: fileURL.path) {
            guard fileVersion?.matches(fileURL) == true else {
                onFailureBeforeAlert?()
                presentError(title: "Couldn't delete recording",
                             message: "The recording changed on disk and was left in place.")
                return false
            }
            do {
                try removeFile(fileURL)
            } catch {
                onFailureBeforeAlert?()
                presentError(
                    title: "Couldn't delete recording",
                    message: "The original file is still on disk. You can try again."
                )
                return false
            }
        }
        return true
    }

    private func closeAndFinish() {
        guard !hasFinished else { return }
        hasFinished = true
        renameController?.close()
        renameController = nil
        onFinish?()
    }

    private func presentError(title: String, message: String) {
        errorPresenter(title, message)
    }

    /// When a confirmation is shown, Escape confirms and R returns to the workflow.
    static func makeDeleteConfirmationAlert() -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Delete this recording?"
        alert.informativeText = "This permanently deletes the recording file. This can't be undone.\n\nYou can disable this confirmation in Settings."
        alert.addButton(withTitle: "Delete (Esc)")
        alert.addButton(withTitle: "Go Back (R)")
        alert.buttons.first?.keyEquivalent = "\u{1b}"
        alert.buttons.first?.keyEquivalentModifierMask = []
        alert.buttons.last?.keyEquivalent = "r"
        alert.buttons.last?.keyEquivalentModifierMask = []
        AlertPresenter.keepLetterShortcutsWorking(in: alert)
        return alert
    }

    static func defaultDeleteConfirmation(confirmBeforeClosing: Bool = true) -> Bool {
        guard confirmBeforeClosing else { return true }
        var confirmed = false
        let ask = {
            confirmed = AlertPresenter.runModal(makeDeleteConfirmationAlert()) == .alertFirstButtonReturn
        }
        if Thread.isMainThread {
            ask()
        } else {
            DispatchQueue.main.sync(execute: ask)
        }
        return confirmed
    }
}
