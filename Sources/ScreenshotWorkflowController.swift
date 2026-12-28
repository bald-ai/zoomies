import AppKit

/// Coordinates the post-capture flow for a single screenshot:
/// rename popup, optional note popup, and final actions
/// (save, copy+save, copy+delete, delete).
///
/// One instance exists per screenshot and is owned by `ScreenshotService`.
final class ScreenshotWorkflowController {
    typealias ImageDataWriter = (_ data: Data, _ outputURL: URL, _ originalURL: URL) throws -> URL
    typealias DetailedImageDataWriter = (_ data: Data, _ outputURL: URL, _ originalURL: URL) throws -> WorkflowImageWriteResult
    typealias ErrorPresenter = (_ title: String, _ message: String) -> Void
    typealias FileRemover = (_ url: URL) throws -> Void
    typealias DeleteConfirmer = () -> Bool
    typealias CloseConfirmer = () -> Bool

    struct Presentation {
        var rename: (RenamePanelController) -> Void = { $0.show() }
        var note: (ScreenshotNotePanelController) -> Void = { $0.show() }
        var editor: (EditorWindowController) -> Void = { $0.show() }
    }
    private let presentation: Presentation

    private var fileURL: URL
    private var fileVersion: WorkflowFileVersion?
    private var initialImage: NSImage?
    private var initialFilePersistence: Task<ScreenshotService.PersistedCapture, Error>?
    private var initialFileReadyURL: URL?
    private var pendingInitialRenameName: String?
    private let initialScreenshotCounter: Int?
    private let settingsStore: SettingsStore
    private let clipboardService: ClipboardService
    private let backupService: BackupService
    private let sourceScreen: NSScreen?
    private let escapeKeyDeletesFile: Bool
    private let imageDataWriter: DetailedImageDataWriter
    private let errorPresenter: ErrorPresenter
    private let removeFile: FileRemover
    private let deleteConfirmer: DeleteConfirmer
    private let closeConfirmer: CloseConfirmer
    private let runInBackground: (@escaping () -> Void) -> Void
    private let deliverOnMain: (@escaping () -> Void) -> Void
    private let persistenceTracker: PersistenceActivityTracker
    private let safetyLimits: ImageSafetyLimits

    /// The clean (pre-note) PNG bytes recovered on reopen or encoded when a
    /// note is first burned in this workflow, so editing or clearing a note
    /// after a failed Copy+Save never reads back the already-burned file.
    private var retainedCleanOriginalPNG: Data?
    /// The capture as taken, retained as a clean pre-note fallback even after
    /// `initialImage` is released on initial persistence.
    private let freshCaptureImage: NSImage?
    private let initialEditorState: EditorCanvasState?
    private let initialReopenedPrompt: String
    private var hadReopenedBurnedPrompt: Bool

    private var renameController: RenamePanelController?
    private var noteController: ScreenshotNotePanelController?
    private var editorController: EditorWindowController?

    var pendingNoteText: String = "" {
        didSet {
            if oldValue != pendingNoteText {
                publishedCopyAndDelete = nil
            }
        }
    }
    private var pendingEditorDraft: EditorDraft?
    private var pendingEditedImage: NSImage?
    private var pendingEditorState: EditorCanvasState?
    private var editorRevision = 0
    private var lastSavedImage: NSImage?
    private var burnedNoteText: String = ""
    private var hasCreatedBackup = false
    private var backupOriginalURL: URL?
    private var isFinalActionInProgress = false {
        didSet { updatePanelEditingEnabled() }
    }
    private var hasFinished = false

    private struct PublishedCopyAndDelete {
        struct Fingerprint: Equatable {
            let sourceURL: URL
            let noteText: String?
            let editorRevision: Int
        }

        let url: URL
        let cachedVersion: WorkflowFileVersion
        let changeCount: Int
        let preloadedImage: NSImage?
        let fingerprint: Fingerprint
    }

    private var publishedCopyAndDelete: PublishedCopyAndDelete?

    /// Optional callback invoked once the workflow has fully completed.
    var onFinish: (() -> Void)?

    var hasInFlightPersistence: Bool { persistenceTracker.hasActiveOperations }

    init(fileURL: URL,
         initialImage: NSImage? = nil,
         initialFilePersistence: Task<ScreenshotService.PersistedCapture, Error>? = nil,
         initialScreenshotCounter: Int? = nil,
         preloadedMetadata: WorkflowReopenMetadata? = nil,
         settingsStore: SettingsStore,
         clipboardService: ClipboardService,
         backupService: BackupService,
         sourceScreen: NSScreen?,
         escapeKeyDeletesFile: Bool,
         imageDataWriter: ImageDataWriter? = nil,
         detailedImageDataWriter: DetailedImageDataWriter? = nil,
         errorPresenter: @escaping ErrorPresenter = { title, message in
             AlertPresenter.presentWarning(title: title, message: message)
         },
         removeFile: @escaping FileRemover = { url in
             try FileManager.default.removeItem(at: url)
         },
         deleteConfirmer: DeleteConfirmer? = nil,
         closeConfirmer: CloseConfirmer? = nil,
         presentation: Presentation = Presentation(),
         persistenceTracker: PersistenceActivityTracker = PersistenceActivityTracker(),
         safetyLimits: ImageSafetyLimits = .runtime,
         runInBackground: @escaping (@escaping () -> Void) -> Void = { work in
             DispatchQueue.global(qos: .userInitiated).async(execute: work)
         },
         deliverOnMain: @escaping (@escaping () -> Void) -> Void = { work in
             DispatchQueue.main.async(execute: work)
         }) {
        self.presentation = presentation
        self.persistenceTracker = persistenceTracker
        self.safetyLimits = safetyLimits
        self.fileURL = fileURL
        self.fileVersion = initialFilePersistence == nil ? WorkflowFileVersion(at: fileURL) : nil
        self.initialFilePersistence = initialFilePersistence
        self.initialScreenshotCounter = initialScreenshotCounter
        self.settingsStore = settingsStore
        self.clipboardService = clipboardService
        self.backupService = backupService
        self.sourceScreen = sourceScreen
        self.escapeKeyDeletesFile = escapeKeyDeletesFile
        if let detailedImageDataWriter {
            self.imageDataWriter = detailedImageDataWriter
        } else if let imageDataWriter {
            self.imageDataWriter = { data, outputURL, originalURL in
                let writtenURL = try imageDataWriter(data, outputURL, originalURL)
                return WorkflowImageWriteResult(writtenURL: writtenURL, writtenVersion: WorkflowFileVersion(at: writtenURL))
            }
        } else {
            self.imageDataWriter = { data, outputURL, originalURL in
                try WorkflowImagePersistenceLogic.writeEncodedImageDataWithDetails(
                    data,
                    to: outputURL,
                    originalURL: originalURL
                )
            }
        }
        self.errorPresenter = errorPresenter
        self.removeFile = removeFile
        self.runInBackground = runInBackground
        self.deliverOnMain = deliverOnMain
        self.deleteConfirmer = deleteConfirmer ?? {
            ScreenshotWorkflowController.defaultDeleteConfirmation(
                confirmBeforeClosing: settingsStore.settings.confirmBeforeClosing
            )
        }
        self.closeConfirmer = closeConfirmer ?? {
            ScreenshotWorkflowController.defaultCloseConfirmation()
        }

        let reopen = preloadedMetadata ?? WorkflowReopenMetadataLogic.resolve(fileURL: fileURL, initialImage: initialImage, limits: safetyLimits)
        self.retainedCleanOriginalPNG = reopen.cleanOriginalPNG
        self.freshCaptureImage = initialImage
        self.initialEditorState = reopen.editorState
        self.initialReopenedPrompt = reopen.prompt ?? ""
        self.hadReopenedBurnedPrompt = reopen.prompt != nil
        // Swap the burned-on-disk image for the recovered clean original and
        // pre-fill the prompt the user previously typed.
        self.initialImage = reopen.image ?? initialImage
        if let prompt = reopen.prompt {
            self.pendingNoteText = prompt
        }
    }

    // MARK: - Public API

    func start() {
        // Ensure UI operations happen on main thread
        if Thread.isMainThread {
            presentRenamePanel()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.presentRenamePanel()
            }
        }
    }

    func cancel() {
        guard !hasFinished else { return }
        hasFinished = true
        isFinalActionInProgress = false
        // Close any open panels
        renameController?.close()
        noteController?.close()
        editorController?.dismissWithoutCompletion()
        renameController = nil
        noteController = nil
        editorController = nil
        pendingEditorDraft = nil
        pendingEditedImage = nil
        pendingEditorState = nil
        lastSavedImage = nil
    }

    private func updatePanelEditingEnabled() {
        let enabled = !isFinalActionInProgress && !hasFinished
        noteController?.setEditingEnabled(enabled)
        renameController?.setEditingEnabled(enabled)
    }

    /// Returns an in-memory image only when it matches the pixels currently on
    /// disk at `fileURL`. Otherwise returns `nil` so `ClipboardService` reads
    /// the actual saved PNG from disk instead of reusing a clean pre-note baseline.
    private var currentOnDiskPreloadedImage: NSImage? {
        if let lastSavedImage {
            return lastSavedImage
        }
        guard !hadReopenedBurnedPrompt,
              burnedNoteText.isEmpty,
              initialEditorState == nil else {
            return nil
        }
        return initialImage
    }

    // MARK: - Panels

    private func presentRenamePanel() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.presentRenamePanel()
            }
            return
        }
        let controller = RenamePanelController(initialFilename: pendingInitialRenameName ?? fileURL.lastPathComponent,
                                               escapeKeyDeletesFile: escapeKeyDeletesFile)
        controller.onAction = { [weak self] action in
            self?.handleRenameAction(action)
        }
        renameController = controller
        center(controller.window, on: sourceScreen)
        // Do NOT activate or change activation policy here.
        // Activating the app can yank the user out of their current Space/fullscreen app
        // (it often looks like being “sent to Desktop”). We want a Spotlight-like panel.
        presentation.rename(controller)
    }

    private func presentNotePanel(existingText: String = "") {
        let initialText = existingText.isEmpty ? pendingNoteText : existingText
        let controller = ScreenshotNotePanelController(initialText: initialText,
                                             escapeKeyDeletesFile: escapeKeyDeletesFile)
        controller.onAction = { [weak self] action in
            self?.handleNoteAction(action)
        }
        noteController = controller
        center(controller.window, on: sourceScreen)
        // Same rationale as rename: avoid activating the app (Space/Desktop jump).
        presentation.note(controller)
    }

    private func center(_ window: NSWindow?, on screen: NSScreen?) {
        guard let window = window else { return }

        if let screen = screen {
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
        guard !hasFinished, !isFinalActionInProgress else { return }

        if let completion = action.completion {
            if let name = completion.newName, !applyRenameIfNeeded(newName: name) { return }
            let carriedNote = pendingNoteText.isEmpty ? nil : pendingNoteText
            complete(action: completion.action, note: carriedNote)
        } else if case .goToNote(let name) = action {
            openNote(newName: name)
        }
    }

    private func openNote(newName: String) {
        guard applyRenameIfNeeded(newName: newName) else { return }
        presentNotePanel(existingText: pendingNoteText)
        renameController?.close()
        renameController = nil
    }

    private func applyRenameIfNeeded(newName: String) -> Bool {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return true
        }

        let sanitizedFullName = sanitizeFilename(trimmed, preservingExtensionOf: fileURL)
        if isWaitingForInitialFilePersistence || hasUnpersistedInitialCapture {
            if sanitizedFullName != fileURL.lastPathComponent {
                pendingInitialRenameName = sanitizedFullName
                fileURL = fileURL.deletingLastPathComponent().appendingPathComponent(sanitizedFullName)
                publishedCopyAndDelete = nil
            }
            return true
        }
        return moveFile(toName: sanitizedFullName)
    }

    private func moveFile(toName name: String) -> Bool {
        if name == fileURL.lastPathComponent {
            pendingInitialRenameName = nil
            return true
        }

        let directory = fileURL.deletingLastPathComponent()
        let requestedURL = directory.appendingPathComponent(name)
        do {
            if let fileVersion, !fileVersion.matches(fileURL) {
                throw CocoaError(.fileNoSuchFile, userInfo: [
                    NSLocalizedDescriptionKey: "The screenshot changed on disk. Reopen it in Zoomies to work with the current file."
                ])
            }
            let movedURL: URL
            if urlsReferToSameFile(fileURL, requestedURL) {
                try FileManager.default.moveItem(at: fileURL, to: requestedURL)
                movedURL = requestedURL
            } else {
                movedURL = try UniqueFileURLLogic.moveFileUniquely(
                    from: fileURL,
                    proposedName: name,
                    preferredURL: requestedURL,
                    in: directory
                )
            }
            fileURL = movedURL
            fileVersion = WorkflowFileVersion(at: movedURL)
            pendingInitialRenameName = nil
            publishedCopyAndDelete = nil
            return true
        } catch {
            presentError(title: "Rename failed", message: error.localizedDescription)
            return false
        }
    }

    private func applyDeferredInitialRenameIfNeeded() -> Bool {
        guard let pendingInitialRenameName else { return true }
        return moveFile(toName: pendingInitialRenameName)
    }

    private func sanitizeFilename(_ input: String, preservingExtensionOf url: URL) -> String {
        WorkflowFilenameLogic.sanitizeFilename(input, preservingExtensionOf: url)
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
        guard let values = try? url.resourceValues(
            forKeys: [.fileResourceIdentifierKey]
        ) else {
            return nil
        }
        return values.fileResourceIdentifier as? NSObject
    }

    // MARK: - Note handling

    func handleNoteAction(_ action: NotePanelAction) {
        guard !hasFinished, !isFinalActionInProgress else { return }

        if let completion = action.completion {
            complete(action: completion.action, note: completion.note)
            return
        }
        switch action {
        case .backToRename(let text):
            pendingNoteText = text
            // Open the destination panel first, then close the source panel.
            // This avoids focus arbitration delays and "no key window" glitches.
            presentRenamePanel()
            noteController?.close()
            noteController = nil

        case .goToEditor(let text):
            pendingNoteText = text
            openEditor(withNote: text)
        default: break
        }
    }

    // MARK: - Editor

    private func openEditor(withNote text: String) {
        // Close the note panel; the rename panel is already closed by this point.
        noteController?.close()
        noteController = nil

        if let existing = editorController {
            // Keep the in-memory drawing without PNG encoding/decoding when
            // rebuilding the editor for an updated note preview.
            pendingEditorDraft = existing.currentDraft()
            pendingEditedImage = nil
            pendingEditorState = nil
            editorRevision += 1
            publishedCopyAndDelete = nil
            existing.dismissWithoutCompletion()
            editorController = nil
        }

        let editor: EditorWindowController?
        if let pendingEditorDraft {
            editor = EditorWindowController(image: pendingEditorDraft.drawing.baseImage,
                                            settingsStore: settingsStore,
                                            notePreview: text,
                                            targetScreen: sourceScreen,
                                            escapeKeyDeletesFile: escapeKeyDeletesFile,
                                            initialDraft: pendingEditorDraft)
        } else if let pendingEditedImage {
            editor = EditorWindowController(image: pendingEditedImage,
                                            settingsStore: settingsStore,
                                            notePreview: text,
                                            targetScreen: sourceScreen,
                                            escapeKeyDeletesFile: escapeKeyDeletesFile,
                                            initialState: pendingEditorState)
        } else if let initialImage {
            editor = EditorWindowController(image: initialImage,
                                            settingsStore: settingsStore,
                                            notePreview: text,
                                            targetScreen: sourceScreen,
                                            escapeKeyDeletesFile: escapeKeyDeletesFile,
                                            initialState: initialEditorState)
        } else if let cleanBase = retainedCleanOriginalPNG.flatMap({ ImageSafety.loadImageIfSafe($0, limits: safetyLimits) }) ?? freshCaptureImage {
            editor = EditorWindowController(image: cleanBase,
                                            settingsStore: settingsStore,
                                            notePreview: text,
                                            targetScreen: sourceScreen,
                                            escapeKeyDeletesFile: escapeKeyDeletesFile,
                                            initialState: initialEditorState)
        } else {
            editor = EditorWindowController(imageURL: fileURL,
                                            settingsStore: settingsStore,
                                            notePreview: text,
                                            targetScreen: sourceScreen,
                                            escapeKeyDeletesFile: escapeKeyDeletesFile)
        }

        guard let editor else {
            // If the editor fails to load, fall back to a regular save.
            complete(action: .saveOnly, note: nil)
            return
        }

        editor.onComplete = { [weak self] image, action, editorState in
            self?.handleEditorCompletion(editedImage: image, action: action, editorState: editorState)
        }
        editor.onCompleteDraft = { [weak self] draft, action in
            self?.handleEditorDraftCompletion(draft: draft, action: action)
        }
        // The editor confirms Esc/X cancellation itself so a Cancel leaves the
        // window open with drawings intact. The workflow never re-asks, which
        // also keeps fresh captures to a single prompt after persistence lands.
        editor.onConfirmDelete = deleteConfirmer
        editor.onConfirmClose = closeConfirmer
        editor.onBackToNote = { [weak self] in
            self?.returnToNoteFromEditor()
        }
        editor.markerNoteContext = { [weak self] number in
            let note = self?.pendingNoteText ?? ""
            return (MarkerNoteLogic.text(for: number, in: note),
                    MarkerNoteLogic.capacity(note: note, number: number, limit: WorkflowNoteRenderer.maxNoteLength))
        }
        editor.onMarkerNote = { [weak self, weak editor] number, text in
            guard let self else { return }
            self.pendingNoteText = MarkerNoteLogic.update(note: self.pendingNoteText, number: number, newText: text)
            editor?.updateNotePreview(self.pendingNoteText)
        }
        editor.onMarkerNumbersChanged = { [weak self, weak editor] numbers in
            guard let self else { return }
            let updated = MarkerNoteLogic.removingLines(notIn: numbers, from: self.pendingNoteText)
            guard updated != self.pendingNoteText else { return }
            self.pendingNoteText = updated
            editor?.updateNotePreview(updated)
        }

        editorController = editor
        presentation.editor(editor)
    }

    private func returnToNoteFromEditor() {
        if let editor = editorController {
            pendingEditorDraft = editor.currentDraft()
            pendingEditedImage = nil
            pendingEditorState = nil
            editorRevision += 1
            publishedCopyAndDelete = nil
            editor.dismissWithoutCompletion()
            editorController = nil
        }
        presentNotePanel(existingText: pendingNoteText)
    }

    private struct PreparedOutput {
        var image: NSImage
        var baselineImage: NSImage?
        var prompt: String?
        var editorState: EditorCanvasState?
        var editorStateSnapshot: EditorStateSnapshot?
    }

    func handleEditorDraftCompletion(draft: EditorDraft?, action: ScreenshotFinalAction) {
        guard !hasFinished, !isFinalActionInProgress else { return }
        let isDiscardAction = action == .deleteOnly || action == .closeOnly
        if isDiscardAction {
            // Preserve the current draft until delete/close/backup-restore actually succeeds.
            if let draft {
                pendingEditorDraft = draft
                pendingEditedImage = nil
                pendingEditorState = nil
            } else if pendingEditorDraft == nil, let current = editorController?.currentDraft() {
                pendingEditorDraft = current
                pendingEditedImage = nil
                pendingEditorState = nil
            }
        } else {
            pendingEditorDraft = draft
            pendingEditedImage = nil
            pendingEditorState = nil
            editorRevision += 1
            publishedCopyAndDelete = nil
        }
        let reopenOnFailure = editorController != nil
        if action != .closeOnly, isWaitingForInitialFilePersistence {
            isFinalActionInProgress = true
            waitForInitialFilePersistence(for: action) { [weak self] ready in
                guard let self else { return }
                self.isFinalActionInProgress = false
                guard ready else {
                    self.reopenEditorIfNeeded(afterFailure: reopenOnFailure)
                    return
                }
                self.handleEditorDraftCompletion(draft: draft, action: action)
            }
            return
        }
        isFinalActionInProgress = true
        let composite: NSImage?
        let stateSnapshot: EditorStateSnapshot?
        if isDiscardAction {
            composite = nil
            stateSnapshot = nil
        } else {
            composite = draft.flatMap { EditorImageRenderer.exportImage(of: $0.drawing) }
            guard draft == nil || composite != nil else {
                presentDrawingTooLargeError()
                editorController?.dismissWithoutCompletion()
                isFinalActionInProgress = false
                reopenEditorIfNeeded(afterFailure: reopenOnFailure)
                return
            }
            stateSnapshot = draft?.makeStateSnapshot()
        }
        finishEditorAction(image: composite,
                           action: action,
                           editorState: nil,
                           editorStateSnapshot: stateSnapshot,
                           reopenOnFailure: reopenOnFailure)
    }

    func handleEditorCompletion(editedImage: NSImage?, action: ScreenshotFinalAction, editorState: EditorCanvasState? = nil) {
        guard !hasFinished, !isFinalActionInProgress else { return }
        let isDiscardAction = action == .deleteOnly || action == .closeOnly
        if isDiscardAction {
            // Preserve unsaved annotations across Delete/Close until the operation succeeds.
            if pendingEditorDraft == nil, let current = editorController?.currentDraft() {
                pendingEditorDraft = current
                pendingEditedImage = nil
                pendingEditorState = nil
            } else if let editedImage {
                pendingEditorDraft = nil
                pendingEditedImage = editedImage
                pendingEditorState = editorState
            }
        } else {
            pendingEditorDraft = nil
            pendingEditedImage = editedImage
            pendingEditorState = editorState
            editorRevision += 1
            publishedCopyAndDelete = nil
        }
        let reopenOnFailure = editorController != nil
        if deferEditorCompletion(editedImage: editedImage, action: action,
                                 editorState: editorState, reopenOnFailure: reopenOnFailure) { return }
        isFinalActionInProgress = true
        finishEditorAction(image: isDiscardAction ? nil : editedImage,
                           action: action,
                           editorState: isDiscardAction ? nil : editorState,
                           editorStateSnapshot: nil,
                           reopenOnFailure: reopenOnFailure)
    }

    private func deferEditorCompletion(editedImage: NSImage?, action: ScreenshotFinalAction,
                                       editorState: EditorCanvasState?, reopenOnFailure: Bool) -> Bool {
        guard action != .closeOnly, isWaitingForInitialFilePersistence else { return false }
        isFinalActionInProgress = true
        waitForInitialFilePersistence(for: action) { [weak self] ready in
            guard let self else { return }
            self.isFinalActionInProgress = false
            guard ready else {
                self.reopenEditorIfNeeded(afterFailure: reopenOnFailure)
                return
            }
            self.handleEditorCompletion(editedImage: editedImage, action: action, editorState: editorState)
        }
        return true
    }

    private func finishEditorAction(image: NSImage?,
                                    action: ScreenshotFinalAction,
                                    editorState: EditorCanvasState?,
                                    editorStateSnapshot: EditorStateSnapshot?,
                                    reopenOnFailure: Bool) {
        let fail: () -> Void = { [weak self] in
            guard let self else { return }
            self.isFinalActionInProgress = false
            self.reopenEditorIfNeeded(afterFailure: reopenOnFailure)
        }
        let succeed: () -> Void = { [weak self] in
            guard let self else { return }
            self.clearPendingEditorState()
            self.finishWorkflow()
        }

        let requiresInitialDiskFile = action == .saveOnly || action == .copyAndSave
        if requiresInitialDiskFile {
            guard retryInitialCapturePersistenceIfNeeded(), applyDeferredInitialRenameIfNeeded() else {
                fail()
                return
            }
        }
        editorController?.dismissWithoutCompletion()
        editorController = nil

        switch action {
        case .closeOnly:
            // Closing discards changes and restores any original backup.
            guard restoreOriginalFromBackupIfAvailable() else { fail(); return }
            removeBackupIfNeeded()
            succeed()
        case .deleteOnly:
            if hasUnpersistedInitialCapture {
                // Never wrote a file to disk: do not overwrite or delete any intervening file.
                initialImage = nil
                removeBackupIfNeeded()
                succeed()
                return
            }
            guard deleteSourceFileAndBackup(closeIfSourceChanged: true) else { fail(); return }
            succeed()
        case .saveOnly, .copyAndSave:
            if let image,
               let output = prepareOutput(image: image,
                                          editorState: editorState,
                                          editorStateSnapshot: editorStateSnapshot,
                                          note: pendingNoteText,
                                          requireNoteRendering: false) {
                saveImageOffMain(output.image,
                                 baselinePNG: nil,
                                 baselineImage: output.baselineImage,
                                 prompt: output.prompt,
                                 editorState: output.editorState,
                                 editorStateSnapshot: output.editorStateSnapshot,
                                 errorTitle: "Failed to save image",
                                 onSuccess: { [weak self] persistenceToken in
                                     guard let self else { return }
                                     if action == .copyAndSave {
                                         guard self.copySavedScreenshot(
                                             preloadedImage: output.image,
                                             onFailureBeforeAlert: { persistenceToken.finish(succeeded: false) }
                                         ) else {
                                             fail()
                                             return
                                         }
                                     }
                                     self.removeBackupIfNeeded()
                                     succeed()
                                 },
                                 onFailure: fail)
            } else {
                if action == .copyAndSave {
                    guard copySavedScreenshot(preloadedImage: currentOnDiskPreloadedImage) else {
                        fail()
                        return
                    }
                }
                succeed()
            }
        case .copyAndDelete:
            // Copy + Delete never rewrites the original; it only copies the edited image.
            let output = (image ?? (hasUnpersistedInitialCapture ? initialImage : nil)).flatMap {
                prepareOutput(image: $0,
                              editorState: editorState,
                              editorStateSnapshot: editorStateSnapshot,
                              note: pendingNoteText,
                              requireNoteRendering: false)
            }
            let unpersisted = hasUnpersistedInitialCapture
            copyScreenshotForDeletionOffMain(output?.image,
                                             preloadedFileImage: currentOnDiskPreloadedImage,
                                             noteText: pendingNoteText) { [weak self] copied, persistenceToken in
                guard let self else { return }
                guard copied else {
                    fail()
                    return
                }
                if unpersisted {
                    self.initialImage = nil
                    self.removeBackupIfNeeded()
                    succeed()
                    return
                }
                guard self.deleteSourceFileAndBackup(onFailureBeforeAlert: {
                    persistenceToken?.finish(succeeded: false)
                }) else {
                    fail()
                    return
                }
                succeed()
            }
        }
    }

    /// Carry edits as a clean baseline and burn a note exactly once. The editor
    /// historically keeps its image if a note cannot render; the input-panel
    /// save instead reports that failure and stays open for retry.
    private func prepareOutput(image: NSImage,
                               editorState: EditorCanvasState?,
                               editorStateSnapshot: EditorStateSnapshot?,
                               note: String?,
                               requireNoteRendering: Bool) -> PreparedOutput? {
        var output = PreparedOutput(image: image,
                                    baselineImage: nil,
                                    prompt: nil,
                                    editorState: editorState,
                                    editorStateSnapshot: editorStateSnapshot)
        guard let note, let prepared = WorkflowNoteRenderer.prepareNoteText(note) else {
            burnedNoteText = ""
            return output
        }
        guard let noted = WorkflowNoteRenderer.burn(note: prepared, into: image, keepingLineBreaks: true) else {
            if requireNoteRendering {
                presentError(title: "Failed to apply note", message: "Could not render the note text.")
                return nil
            }
            burnedNoteText = ""
            return output
        }
        output.image = noted
        // Defer baseline PNG encoding to the background save worker (and skip it
        // entirely when editorState is embedded, per Item 4).
        output.baselineImage = image
        output.prompt = prepared
        return output
    }

    private func saveImageOffMain(_ image: NSImage,
                                  baselinePNG: Data?,
                                  baselineImage: NSImage?,
                                  prompt: String?,
                                  editorState: EditorCanvasState?,
                                  editorStateSnapshot: EditorStateSnapshot?,
                                  errorTitle: String,
                                  onSuccess: @escaping (PersistenceActivityTracker.Token) -> Void,
                                  onFailure: @escaping () -> Void) {
        guard let finalSnapshot = ImageEncoding.snapshotCGImage(from: image) else {
            presentError(title: errorTitle, message: "Could not encode the image.")
            onFailure()
            return
        }

        let needsBaselineSnapshot = (prompt != nil && !(prompt?.isEmpty ?? true)) && baselinePNG == nil
        let baselineSnapshot = needsBaselineSnapshot ? baselineImage.flatMap(ImageEncoding.snapshotCGImage(from:)) : nil

        let needsBackup = !hasCreatedBackup
        let originalURL = fileURL
        let originalVersion = fileVersion
        let backup = backupService
        let writer = imageDataWriter
        let limits = safetyLimits
        let persistenceToken = persistenceTracker.begin()

        runInBackground { [weak self] in
            var backupSucceeded = true
            if needsBackup {
                backupSucceeded = backup.createBackup(forOriginalURL: originalURL)
            }

            let resolvedEditorState = editorState ?? editorStateSnapshot?.buildState()
            var producedBaselinePNG: Data? = baselinePNG
            let cleanOriginalProvider: (() -> Data?)? = baselineSnapshot.map { snapshot in
                {
                    let encoded = ImageEncoding.pngData(from: snapshot.cgImage, pointSize: snapshot.pointSize)
                    producedBaselinePNG = encoded
                    return encoded
                }
            }

            let writeResult: Result<WorkflowImageWriteResult, Error>
            if let encoded = WorkflowImagePersistenceLogic.encodedImageData(
                from: finalSnapshot.cgImage,
                pointSize: finalSnapshot.pointSize,
                originalURL: originalURL,
                cleanOriginalPNG: baselinePNG,
                cleanOriginalPNGProvider: cleanOriginalProvider,
                prompt: prompt,
                editorState: resolvedEditorState,
                limits: limits,
                uniqueURL: { name, directory in
                    WorkflowFilenameLogic.uniqueURL(forProposedName: name,
                                                    in: directory,
                                                    fileExists: { FileManager.default.fileExists(atPath: $0) })
                }
            ) {
                do {
                    if let originalVersion, !originalVersion.matches(originalURL) {
                        throw CocoaError(.fileNoSuchFile, userInfo: [
                            NSLocalizedDescriptionKey: "The screenshot changed on disk. Reopen it in Zoomies to work with the current file."
                        ])
                    }
                    let written = try writer(encoded.data, encoded.outputURL, originalURL)
                    writeResult = .success(written)
                } catch {
                    writeResult = .failure(error)
                }
            } else {
                writeResult = .failure(NSError(domain: "ScreenshotWorkflowController", code: -1,
                                               userInfo: [NSLocalizedDescriptionKey: "Could not encode the image."]))
            }

            self?.deliverOnMain {
                defer { persistenceToken.finish(succeeded: true) }
                guard let self, !self.hasFinished else {
                    if case .failure = writeResult {
                        persistenceToken.finish(succeeded: false)
                    }
                    return
                }
                if needsBackup {
                    if backupSucceeded {
                        self.hasCreatedBackup = true
                        self.backupOriginalURL = originalURL
                    } else {
                        self.presentError(
                            title: "Couldn't back up screenshot",
                            message: "Zoomies couldn't back up the original file, so restoring it later may not work. Your save will continue."
                        )
                    }
                }
                switch writeResult {
                case .success(let result):
                    if result.writtenURL != self.fileURL {
                        self.fileURL = result.writtenURL
                    }
                    self.fileVersion = result.writtenVersion
                    self.publishedCopyAndDelete = nil
                    self.lastSavedImage = image
                    if let prompt, !prompt.isEmpty {
                        if let producedBaselinePNG {
                            self.retainedCleanOriginalPNG = producedBaselinePNG
                        }
                        self.burnedNoteText = prompt
                        self.hadReopenedBurnedPrompt = true
                    } else {
                        self.burnedNoteText = ""
                        self.hadReopenedBurnedPrompt = false
                    }
                    if let unremoved = result.unremovedOriginalURL {
                        self.presentError(
                            title: "Couldn't remove original file",
                            message: "Saved \(result.writtenURL.lastPathComponent), but Zoomies couldn't remove the old file \(unremoved.lastPathComponent). Both files remain on disk."
                        )
                    }
                    onSuccess(persistenceToken)
                case .failure(let error):
                    persistenceToken.finish(succeeded: false)
                    self.presentError(title: errorTitle, message: error.localizedDescription)
                    onFailure()
                }
            }
        }
    }

    private func removeBackupIfNeeded() {
        guard hasCreatedBackup else { return }
        backupService.removeBackup(forOriginalURL: backupOriginalURL ?? fileURL)
        hasCreatedBackup = false
        backupOriginalURL = nil
    }

    private var isWaitingForInitialFilePersistence: Bool {
        initialFileReadyURL == nil && initialFilePersistence != nil
    }

    private var hasUnpersistedInitialCapture: Bool {
        initialFileReadyURL == nil
            && initialFilePersistence == nil
            && initialImage != nil
            && initialScreenshotCounter != nil
    }

    private func retryInitialCapturePersistenceIfNeeded() -> Bool {
        guard hasUnpersistedInitialCapture else { return true }
        guard let initialImage,
              let imageData = ImageEncoding.pngData(from: initialImage) else {
            presentError(title: "Failed to save image", message: "Could not encode the screenshot.")
            return false
        }

        do {
            let directory = fileURL.deletingLastPathComponent()
            let proposedName = pendingInitialRenameName ?? fileURL.lastPathComponent
            let preferredURL = directory.appendingPathComponent(proposedName)
            let writtenURL = try UniqueFileURLLogic.writeUniqueFile(
                imageData,
                proposedName: proposedName,
                preferredURL: preferredURL,
                in: directory
            )
            if let initialScreenshotCounter {
                settingsStore.update { settings in
                    settings.screenshotCounter = max(
                        settings.screenshotCounter,
                        Settings.nextScreenshotCounter(after: initialScreenshotCounter)
                    )
                }
            }
            fileURL = writtenURL
            fileVersion = WorkflowFileVersion(at: writtenURL)
            initialFileReadyURL = writtenURL
            pendingInitialRenameName = nil
            self.initialImage = nil
            return true
        } catch {
            presentError(title: "Failed to save image", message: error.localizedDescription)
            return false
        }
    }

    private func waitForInitialFilePersistence(for action: ScreenshotFinalAction,
                                               completion: @escaping (Bool) -> Void) {
        guard let initialFilePersistence else {
            completion(true)
            return
        }

        let persistenceToken = persistenceTracker.begin()
        Task { [weak self] in
            guard let self else {
                persistenceToken.finish(succeeded: false)
                return
            }

            do {
                let saved = try await initialFilePersistence.value
                await MainActor.run {
                    defer { persistenceToken.finish(succeeded: true) }
                    // Adopt the URL actually claimed by the write before applying
                    // any pending rename. A failed move leaves the request intact.
                    self.fileURL = saved.url
                    self.fileVersion = saved.version
                    self.initialFileReadyURL = saved.url
                    self.initialFilePersistence = nil
                    self.initialImage = nil
                    if action != .deleteOnly {
                        let renamed = self.applyDeferredInitialRenameIfNeeded()
                        if !renamed { persistenceToken.finish(succeeded: false) }
                        completion(renamed)
                    } else {
                        completion(true)
                    }
                }
            } catch {
                await MainActor.run {
                    persistenceToken.finish(succeeded: false)
                    self.initialFilePersistence = nil
                    self.presentError(title: "Failed to save image", message: error.localizedDescription)
                    completion(false)
                }
            }
        }
    }

    // MARK: - Completion

    private func complete(action: ScreenshotFinalAction, note: String?) {
        guard !hasFinished, !isFinalActionInProgress else { return }
        if action == .closeOnly {
            closeWorkflowWithoutDeleting()
            return
        }
        if isWaitingForInitialFilePersistence {
            isFinalActionInProgress = true
            waitForInitialFilePersistence(for: action) { [weak self] ready in
                guard let self else { return }
                self.isFinalActionInProgress = false
                guard ready else { return }
                self.complete(action: action, note: note)
            }
            return
        }
        isFinalActionInProgress = true
        if action == .deleteOnly {
            if hasUnpersistedInitialCapture {
                guard deleteConfirmer() else {
                    isFinalActionInProgress = false
                    return
                }
                // Never wrote a file to disk: do not overwrite or delete any intervening file.
                initialImage = nil
                removeBackupIfNeeded()
                closeInputControllers()
                clearPendingEditorState()
                finishWorkflow()
                return
            }
            guard deleteConfirmer() && deleteSourceFileAndBackup(closeIfSourceChanged: true) else {
                isFinalActionInProgress = false
                return
            }
            closeInputControllers()
            clearPendingEditorState()
            finishWorkflow()
            return
        }
        if action == .copyAndDelete, hasUnpersistedInitialCapture {
            finishUnpersistedCopyAndDelete(note: note)
            return
        }
        guard retryInitialCapturePersistenceIfNeeded(),
              applyDeferredInitialRenameIfNeeded() else {
            isFinalActionInProgress = false
            return
        }
        finishInputAction(action, note: note)
    }

    /// Handles Copy+Delete for an initial capture whose disk write failed,
    /// copying the in-memory image (plus any edits/note) without writing or
    /// deleting anything at `fileURL`.
    private func finishUnpersistedCopyAndDelete(note: String?) {
        let imageToCopy: NSImage?
        let edited: PendingEditorImage?
        do { edited = try takePendingEditorImage() } catch {
            presentDrawingTooLargeError()
            isFinalActionInProgress = false
            return
        }
        if let pending = edited {
            guard let output = prepareOutput(image: pending.image,
                                             editorState: pending.editorState,
                                             editorStateSnapshot: pending.editorStateSnapshot,
                                             note: note,
                                             requireNoteRendering: true) else {
                isFinalActionInProgress = false
                return
            }
            imageToCopy = output.image
        } else if let base = loadNoteBaseImage() {
            if let preparedNote = note.flatMap(WorkflowNoteRenderer.prepareNoteText) {
                guard let burned = WorkflowNoteRenderer.burn(note: preparedNote, into: base, keepingLineBreaks: true) else {
                    presentError(title: "Failed to apply note", message: "Could not render the note text.")
                    isFinalActionInProgress = false
                    return
                }
                imageToCopy = burned
            } else {
                imageToCopy = base
            }
        } else {
            isFinalActionInProgress = false
            return
        }

        copyScreenshotForDeletionOffMain(imageToCopy,
                                         preloadedFileImage: imageToCopy,
                                         noteText: note) { [weak self] copied, _ in
            guard let self else { return }
            guard copied else {
                self.isFinalActionInProgress = false
                return
            }
            self.initialImage = nil
            self.removeBackupIfNeeded()
            self.closeInputControllers()
            self.clearPendingEditorState()
            self.finishWorkflow()
        }
    }

    /// Saves the pending edited image (or burns the note into the file on disk),
    /// then runs the save, copy or copy-and-delete effects.
    private func finishInputAction(_ action: ScreenshotFinalAction, note: String?) {
        let fail: () -> Void = { [weak self] in
            self?.isFinalActionInProgress = false
        }
        let finishAfterPersist: (NSImage?, PreparedOutput?, PersistenceActivityTracker.Token?) -> Void = { [weak self] inMemoryImage, copyAndDeleteOutput, saveToken in
            guard let self else { return }
            self.performFinalActionEffectsOffMain(action,
                                                  copyAndDeleteOutput: copyAndDeleteOutput,
                                                  preloadedFileImage: inMemoryImage ?? self.currentOnDiskPreloadedImage,
                                                  noteText: note,
                                                  saveToken: saveToken) { [weak self] ok in
                guard let self else { return }
                guard ok else {
                    self.isFinalActionInProgress = false
                    return
                }
                if action == .saveOnly || action == .copyAndSave {
                    self.removeBackupIfNeeded()
                }
                self.closeInputControllers()
                self.clearPendingEditorState()
                self.finishWorkflow()
            }
        }

        let edited: PendingEditorImage?
        do { edited = try takePendingEditorImage() } catch {
            presentDrawingTooLargeError()
            fail()
            return
        }
        if let pending = edited {
            guard let output = prepareOutput(image: pending.image,
                                             editorState: pending.editorState,
                                             editorStateSnapshot: pending.editorStateSnapshot,
                                             note: note,
                                             requireNoteRendering: true) else {
                fail()
                return
            }
            switch action {
            case .saveOnly, .copyAndSave:
                saveImageOffMain(output.image,
                                 baselinePNG: nil,
                                 baselineImage: output.baselineImage,
                                 prompt: output.prompt,
                                 editorState: output.editorState,
                                 editorStateSnapshot: output.editorStateSnapshot,
                                 errorTitle: "Failed to save image",
                                 onSuccess: { token in finishAfterPersist(output.image, nil, token) },
                                 onFailure: fail)
            case .copyAndDelete:
                finishAfterPersist(nil, output, nil)
            case .deleteOnly, .closeOnly:
                finishAfterPersist(output.image, nil, nil)
            }
            return
        }

        let preparedNote = note.flatMap(WorkflowNoteRenderer.prepareNoteText)
        if let preparedNote, preparedNote != burnedNoteText {
            guard let baseImage = loadNoteBaseImage() else {
                fail()
                return
            }
            guard let updated = WorkflowNoteRenderer.burn(note: preparedNote, into: baseImage, keepingLineBreaks: true) else {
                presentError(title: "Failed to apply note", message: "Could not render the note text.")
                fail()
                return
            }

            if action == .copyAndDelete {
                let output = PreparedOutput(image: updated,
                                            baselineImage: freshCaptureImage ?? baseImage,
                                            prompt: preparedNote,
                                            editorState: initialEditorState,
                                            editorStateSnapshot: nil)
                finishAfterPersist(nil, output, nil)
                return
            }

            // When no recovered PNG bytes exist, snapshot the clean baseline image
            // (freshCaptureImage for fresh captures, or the composited pre-note
            // image) so PNG encoding happens off-main.
            let baselineSource = freshCaptureImage ?? baseImage
            saveImageOffMain(updated,
                             baselinePNG: retainedCleanOriginalPNG,
                             baselineImage: baselineSource,
                             prompt: preparedNote,
                             editorState: initialEditorState,
                             editorStateSnapshot: nil,
                             errorTitle: "Failed to apply note",
                             onSuccess: { token in finishAfterPersist(updated, nil, token) },
                             onFailure: fail)
            return
        }

        if preparedNote == nil, (hadReopenedBurnedPrompt || !burnedNoteText.isEmpty) {
            guard let cleanImage = loadNoteBaseImage() else {
                fail()
                return
            }
            switch action {
            case .saveOnly, .copyAndSave:
                saveImageOffMain(cleanImage,
                                 baselinePNG: nil,
                                 baselineImage: nil,
                                 prompt: nil,
                                 editorState: initialEditorState,
                                 editorStateSnapshot: nil,
                                 errorTitle: "Failed to save image",
                                 onSuccess: { token in finishAfterPersist(cleanImage, nil, token) },
                                 onFailure: fail)
            case .copyAndDelete:
                let output = PreparedOutput(image: cleanImage, baselineImage: nil, prompt: nil,
                                            editorState: initialEditorState, editorStateSnapshot: nil)
                finishAfterPersist(nil, output, nil)
            case .deleteOnly, .closeOnly:
                finishAfterPersist(nil, nil, nil)
            }
            return
        }

        finishAfterPersist(nil, nil, nil)
    }

    private typealias PendingEditorImage = (image: NSImage, editorState: EditorCanvasState?, editorStateSnapshot: EditorStateSnapshot?)

    private struct DrawingTooLargeError: Error {}

    /// Throws when the drawing is too large to export; it stays pending, so
    /// the editor still opens with it.
    private func takePendingEditorImage() throws -> PendingEditorImage? {
        if let editor = editorController {
            let draft = editor.currentDraft()
            pendingEditorDraft = draft
            editor.dismissWithoutCompletion()
            editorController = nil
            guard let image = EditorImageRenderer.exportImage(of: draft.drawing) else { throw DrawingTooLargeError() }
            return (image, nil, draft.makeStateSnapshot())
        }
        if let draft = pendingEditorDraft {
            guard let image = EditorImageRenderer.exportImage(of: draft.drawing) else { throw DrawingTooLargeError() }
            return (image, nil, draft.makeStateSnapshot())
        }
        if let image = pendingEditedImage {
            return (image, pendingEditorState, nil)
        }
        return nil
    }

    private func deleteSourceFileAndBackup(closeIfSourceChanged: Bool = false,
                                           onFailureBeforeAlert: (() -> Void)? = nil) -> Bool {
        if FileManager.default.fileExists(atPath: fileURL.path) {
            if fileVersion?.matches(fileURL) == true {
                do {
                    try removeFile(fileURL)
                } catch {
                    onFailureBeforeAlert?()
                    presentError(
                        title: "Couldn't delete screenshot",
                        message: "The original file is still on disk. You can try again."
                    )
                    return false
                }
            } else if closeIfSourceChanged {
                presentError(title: "Screenshot kept",
                             message: "The file changed on disk. Zoomies will close this screenshot and leave the file in place.")
            } else {
                onFailureBeforeAlert?()
                presentError(title: "Couldn't delete screenshot",
                             message: "The screenshot changed on disk and was left in place.")
                return false
            }
        }
        backupService.removeBackup(forOriginalURL: backupOriginalURL ?? fileURL)
        hasCreatedBackup = false
        backupOriginalURL = nil
        return true
    }

    // MARK: - Note rendering

    private func loadNoteBaseImage() -> NSImage? {
        let base = initialImage
            ?? retainedCleanOriginalPNG.flatMap { ImageSafety.loadImageIfSafe($0, limits: safetyLimits) }
            ?? freshCaptureImage
            ?? NSImage(contentsOf: fileURL)
        guard let base, let annotated = annotatedBaseImage(from: base) else {
            presentError(title: "Failed to apply note", message: "Could not read the screenshot image.")
            return nil
        }
        return annotated
    }

    /// Rebuilds the visible annotated image for a note-only save on a reopened
    /// file. Returns the base unchanged when there is no carried editor state,
    /// or `nil` when the annotated image cannot be drawn.
    private func annotatedBaseImage(from base: NSImage) -> NSImage? {
        guard let state = initialEditorState,
              state.isSafeToRestore(),
              !state.items.isEmpty else {
            return base
        }
        // Mirror EditorWindowController: redraw the carried annotations over
        // the state's own clean base exactly once.
        let drawing = EditorDrawing(restoring: state, fallbackBaseImage: base)
        return EditorImageRenderer.exportImage(of: drawing)
    }

    private func performFinalActionEffectsOffMain(_ action: ScreenshotFinalAction,
                                                  copyAndDeleteOutput: PreparedOutput?,
                                                  preloadedFileImage: NSImage?,
                                                  noteText: String?,
                                                  saveToken: PersistenceActivityTracker.Token?,
                                                  completion: @escaping (Bool) -> Void) {
        switch action {
        case .saveOnly:
            completion(true)
        case .copyAndSave:
            completion(copySavedScreenshot(
                preloadedImage: preloadedFileImage,
                onFailureBeforeAlert: { saveToken?.finish(succeeded: false) }
            ))
        case .copyAndDelete:
            copyScreenshotForDeletionOffMain(copyAndDeleteOutput?.image,
                                             preloadedFileImage: preloadedFileImage,
                                             noteText: noteText,
                                             metadata: copyAndDeleteOutput) { [weak self] copied, copyToken in
                guard let self else { return }
                guard copied else {
                    completion(false)
                    return
                }
                completion(self.deleteSourceFileAndBackup(onFailureBeforeAlert: {
                    copyToken?.finish(succeeded: false)
                }))
            }
        case .deleteOnly:
            completion(deleteSourceFileAndBackup(closeIfSourceChanged: true))
        case .closeOnly:
            completion(false)
        }
    }

    private func copySavedScreenshot(preloadedImage: NSImage? = nil,
                                     onFailureBeforeAlert: (() -> Void)? = nil) -> Bool {
        guard clipboardService.copyFile(at: fileURL, useCache: false, preloadedImage: preloadedImage) != nil else {
            onFailureBeforeAlert?()
            presentError(title: "Copy failed",
                         message: "Zoomies couldn't copy the screenshot to the clipboard, but your save was kept. You can try Copy + Save again.")
            return false
        }
        return true
    }

    private func copyScreenshotForDeletionOffMain(_ image: NSImage?,
                                                  preloadedFileImage: NSImage?,
                                                  noteText: String?,
                                                  metadata: PreparedOutput? = nil,
                                                  completion: @escaping (Bool, PersistenceActivityTracker.Token?) -> Void) {
        let sourceURL = fileURL
        let sourceVersion = fileVersion
        let inMemoryOnly = hasUnpersistedInitialCapture
        let copyError = "Zoomies couldn’t copy the screenshot to the clipboard, so the original file was left in place. You can try Copy + Delete again."
        guard inMemoryOnly || sourceVersion?.matches(sourceURL) == true else {
            presentError(title: "Copy failed", message: "The screenshot changed on disk and was left in place.")
            completion(false, nil)
            return
        }

        let fingerprint = PublishedCopyAndDelete.Fingerprint(
            sourceURL: sourceURL.standardizedFileURL,
            noteText: noteText.flatMap(WorkflowNoteRenderer.prepareNoteText),
            editorRevision: editorRevision
        )
        let clipboard = clipboardService
        if let published = publishedCopyAndDelete,
           published.fingerprint == fingerprint,
           published.cachedVersion.matches(published.url) {
            if clipboard.pasteboardChangeCount == published.changeCount {
                completion(true, nil)
                return
            }
            if clipboard.publishFileURL(published.url, preloadedImage: published.preloadedImage) != nil,
               published.cachedVersion.matches(published.url) {
                publishedCopyAndDelete = PublishedCopyAndDelete(
                    url: published.url,
                    cachedVersion: published.cachedVersion,
                    changeCount: clipboard.pasteboardChangeCount,
                    preloadedImage: published.preloadedImage,
                    fingerprint: fingerprint
                )
                completion(true, nil)
                return
            }
            presentError(title: "Copy failed", message: copyError)
            completion(false, nil)
            return
        }

        let snapshot = image.flatMap(ImageEncoding.snapshotCGImage(from:))
        guard image == nil || snapshot != nil else {
            presentError(title: "Copy failed", message: copyError)
            completion(false, nil)
            return
        }
        let preloadedImage = image ?? preloadedFileImage
        let baselineSnapshot = metadata?.baselineImage.flatMap(ImageEncoding.snapshotCGImage(from:))
        let prompt = metadata?.prompt
        let editorState = metadata?.editorState
        let editorStateSnapshot = metadata?.editorStateSnapshot
        let limits = safetyLimits
        let persistenceToken = persistenceTracker.begin()
        runInBackground { [weak self] in
            let cachedURL: URL?
            if let snapshot {
                let baselineProvider: (() -> Data?)? = baselineSnapshot.map { base in
                    { ImageEncoding.pngData(from: base.cgImage, pointSize: base.pointSize) }
                }
                let encoded = WorkflowImagePersistenceLogic.encodedImageData(
                    from: snapshot.cgImage, pointSize: snapshot.pointSize, originalURL: sourceURL,
                    cleanOriginalPNGProvider: baselineProvider,
                    prompt: prompt, editorState: editorState ?? editorStateSnapshot?.buildState(),
                    limits: limits, uniqueURL: { name, directory in directory.appendingPathComponent(name) }
                )
                cachedURL = encoded.flatMap { clipboard.cachePNGDataForClipboard($0.data, fileName: sourceURL.lastPathComponent) }
            } else {
                cachedURL = clipboard.cacheFileForClipboard(at: sourceURL)
            }
            let cachedVersion = cachedURL.flatMap(WorkflowFileVersion.init(at:))
            self?.deliverOnMain {
                defer { persistenceToken.finish(succeeded: true) }
                guard let self, !self.hasFinished else {
                    persistenceToken.finish(succeeded: cachedVersion != nil)
                    return
                }
                guard inMemoryOnly || sourceVersion?.matches(sourceURL) == true else {
                    persistenceToken.finish(succeeded: false)
                    self.presentError(title: "Copy failed", message: "The screenshot changed on disk and was left in place.")
                    completion(false, persistenceToken)
                    return
                }
                guard let cachedURL, let cachedVersion,
                      cachedVersion.matches(cachedURL),
                      let published = clipboard.publishFileURL(cachedURL, preloadedImage: preloadedImage),
                      cachedVersion.matches(cachedURL) else {
                    persistenceToken.finish(succeeded: false)
                    self.presentError(title: "Copy failed", message: copyError)
                    completion(false, persistenceToken)
                    return
                }
                self.publishedCopyAndDelete = PublishedCopyAndDelete(
                    url: published,
                    cachedVersion: cachedVersion,
                    changeCount: clipboard.pasteboardChangeCount,
                    preloadedImage: preloadedImage,
                    fingerprint: fingerprint
                )
                completion(true, persistenceToken)
            }
        }
    }

    private func restoreOriginalFromBackupIfAvailable() -> Bool {
        guard hasCreatedBackup, lastSavedImage != nil, let originalURL = backupOriginalURL else { return true }
        let isSamePath = fileURL.standardizedFileURL == originalURL.standardizedFileURL

        do {
            guard let restoredURL = try backupService.restoreBackup(
                forOriginalURL: originalURL,
                replacingVersion: isSamePath ? fileVersion : nil
            ) else {
                return true
            }
            // Only remove a converted output if it still matches the write we made.
            if !isSamePath,
               fileURL.standardizedFileURL != restoredURL.standardizedFileURL,
               fileVersion?.matches(fileURL) == true {
                do {
                    try removeFile(fileURL)
                } catch let error as CocoaError where error.code == .fileNoSuchFile {
                    // The output was already removed.
                } catch {
                    presentError(title: "Couldn't remove edited file",
                                 message: "Restored \(restoredURL.lastPathComponent), but Zoomies couldn't remove \(fileURL.lastPathComponent).")
                }
            }
            fileURL = restoredURL
            lastSavedImage = nil
            return true
        } catch {
            presentError(title: "Failed to restore original", message: error.localizedDescription)
            return false
        }
    }

    private var hasUnsavedEdits: Bool {
        if pendingEditorDraft != nil || pendingEditedImage != nil || editorController != nil || hasCreatedBackup {
            return true
        }
        let currentNote = WorkflowNoteRenderer.prepareNoteText(noteController?.text ?? pendingNoteText)
        let initialNote = WorkflowNoteRenderer.prepareNoteText(initialReopenedPrompt)
        return currentNote != initialNote
    }

    private func closeWorkflowWithoutDeleting() {
        guard !hasFinished, !isFinalActionInProgress else { return }
        if settingsStore.settings.confirmBeforeClosing, hasUnsavedEdits {
            guard closeConfirmer() else { return }
        }
        isFinalActionInProgress = true

        // Cancel/close semantics for "reopen" flow: close panels without deleting the file.
        // If we have a backup (note/editor touched disk), restore it first.
        if !restoreOriginalFromBackupIfAvailable() {
            isFinalActionInProgress = false
            return
        }
        removeBackupIfNeeded()

        closeInputControllers()
        clearPendingEditorState()
        finishWorkflow()
    }

    private func closeInputControllers() {
        renameController?.close()
        noteController?.close()
        editorController?.dismissWithoutCompletion()
        renameController = nil
        noteController = nil
        editorController = nil
    }

    private func clearPendingEditorState() {
        pendingEditorDraft = nil
        pendingEditedImage = nil
        pendingEditorState = nil
        lastSavedImage = nil
        burnedNoteText = ""
    }

    private func reopenEditorIfNeeded(afterFailure shouldReopen: Bool) {
        guard shouldReopen else { return }
        editorController = nil
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  !self.hasFinished,
                  !self.isFinalActionInProgress,
                  self.editorController == nil else {
                return
            }
            self.openEditor(withNote: self.pendingNoteText)
        }
    }

    private func finishWorkflow() {
        guard !hasFinished else { return }
        hasFinished = true
        isFinalActionInProgress = false
        onFinish?()
    }

    // MARK: - Errors

    private func presentError(title: String, message: String) {
        errorPresenter(title, message)
    }

    private func presentDrawingTooLargeError() {
        presentError(title: "Failed to save image",
                     message: "Something you drew is too far from the screenshot to fit in one picture. Your screenshot was not changed. In the editor, press S and click the far-away part, then drag it closer or press Delete.")
    }

    /// When a confirmation is shown, Escape confirms and R returns to the workflow.
    static func makeDeleteConfirmationAlert() -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Delete this screenshot?"
        alert.informativeText = "This permanently deletes the screenshot file. This can't be undone.\n\nYou can disable this confirmation in Settings."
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
        return presentCancellationConfirmation(makeDeleteConfirmationAlert)
    }

    static func makeCloseConfirmationAlert() -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Close this editing session?"
        alert.informativeText = "Unsaved edits will be discarded. The original image will not be deleted.\n\nYou can disable this confirmation in Settings."
        alert.addButton(withTitle: "Close (Esc)")
        alert.addButton(withTitle: "Go Back (R)")
        alert.buttons.first?.keyEquivalent = "\u{1b}"
        alert.buttons.first?.keyEquivalentModifierMask = []
        alert.buttons.last?.keyEquivalent = "r"
        alert.buttons.last?.keyEquivalentModifierMask = []
        AlertPresenter.keepLetterShortcutsWorking(in: alert)
        return alert
    }

    static func defaultCloseConfirmation() -> Bool {
        presentCancellationConfirmation(makeCloseConfirmationAlert)
    }

    private static func presentCancellationConfirmation(_ makeAlert: @escaping () -> NSAlert) -> Bool {
        var confirmed = false
        let ask = {
            confirmed = AlertPresenter.runModal(makeAlert()) == .alertFirstButtonReturn
        }
        if Thread.isMainThread {
            ask()
        } else {
            DispatchQueue.main.sync(execute: ask)
        }
        return confirmed
    }
}
