import AppKit

/// Runs the note flow with the screenshot flow's tab-swapping screens:
/// rename ⇄ note ⇄ editor (the editor only with the experimental Settings
/// toggle on). It starts on the note window; Shift+Tab goes to
/// rename and Tab to the note editor. A note saves as a PNG (the drawing with
/// the Note box burned in below it) carrying the editable note, so
/// Option+Shift+2 reopens it.
@MainActor
final class ScratchpadService {
    enum PresentedPanel: Equatable { case rename, note, editor }

    private let fileManager: FileManager
    private let clipboardService: ClipboardService
    private let settingsStore: SettingsStore?
    private let directory: URL
    private let showNote: @MainActor (DedicatedNotePanelController) -> Void
    private let showRename: @MainActor (RenamePanelController) -> Void
    private let showEditor: @MainActor (InkNoteWindowController) -> Void
    private let errorPresenter: (String, String) -> Void
    private let confirmDiscard: @MainActor () -> Bool
    private let runInBackground: (@escaping @Sendable () -> Void) -> Void
    private let deliverOnMain: @Sendable (@escaping @MainActor @Sendable () -> Void) -> Void
    private let removeFile: (@Sendable (URL) throws -> Void)?
    private let maxInkNoteChunkBytes: Int
    /// Whether Tab reaches the drawing editor. Fixed for the app's lifetime so
    /// flipping the Settings toggle can't change an open flow.
    let drawingEditorEnabled: Bool

    private(set) var renamePanel: RenamePanelController?
    private(set) var notePanel: DedicatedNotePanelController?
    private(set) var editor: InkNoteWindowController?
    /// Which screen the flow is showing; `nil` when no note is open.
    private(set) var presentedPanel: PresentedPanel?
    private(set) var document = InkNoteDocument(note: "")
    private var savedDocument = InkNoteDocument(note: "")
    private var baseName = ""
    /// The file this note was opened from or last saved to; saving replaces it.
    private(set) var fileURL: URL?
    private var fileVersion: WorkflowFileVersion?
    private(set) var isSaving = false
    private var pendingCopyImage: NSImage?
    private let persistenceTracker = PersistenceActivityTracker()

    /// Notes never block captures: screenshotting while writing a note is normal.
    var isBusyForUserCommands: Bool { false }

    var hasInFlightPersistence: Bool { persistenceTracker.hasActiveOperations }

    func waitForInFlightPersistence(completion: @escaping @MainActor (Bool) -> Void) -> Bool {
        persistenceTracker.waitForActiveOperations(completion)
    }

    init(fileManager: FileManager = .default,
         clipboardService: ClipboardService,
         settingsStore: SettingsStore? = nil,
         drawingEditorEnabled: Bool? = nil,
         desktopDirectory: URL? = nil,
         showNote: @escaping @MainActor (DedicatedNotePanelController) -> Void = { $0.show() },
         showRename: @escaping @MainActor (RenamePanelController) -> Void = { $0.show() },
         showEditor: @escaping @MainActor (InkNoteWindowController) -> Void = { $0.present() },
         errorPresenter: @escaping (String, String) -> Void = { AlertPresenter.presentWarning(title: $0, message: $1) },
         confirmDiscard: @escaping @MainActor () -> Bool = ScratchpadService.defaultConfirmDiscard,
         runInBackground: @escaping (@escaping @Sendable () -> Void) -> Void = { work in
             DispatchQueue.global(qos: .userInitiated).async(execute: work)
         },
         deliverOnMain: @escaping @Sendable (@escaping @MainActor @Sendable () -> Void) -> Void = { work in
             DispatchQueue.main.async {
                 MainActor.assumeIsolated(work)
             }
         },
         removeFile: (@Sendable (URL) throws -> Void)? = nil,
         maxInkNoteChunkBytes: Int = PNGMetadata.maximumInkNoteChunkBytes) {
        self.fileManager = fileManager
        self.clipboardService = clipboardService
        self.settingsStore = settingsStore
        self.showNote = showNote
        self.showRename = showRename
        self.showEditor = showEditor
        self.errorPresenter = errorPresenter
        self.confirmDiscard = confirmDiscard
        self.runInBackground = runInBackground
        self.deliverOnMain = deliverOnMain
        self.removeFile = removeFile
        self.maxInkNoteChunkBytes = maxInkNoteChunkBytes
        self.drawingEditorEnabled = drawingEditorEnabled ?? settingsStore?.settings.experimentalNoteEditor ?? false
        directory = desktopDirectory
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Desktop", isDirectory: true)
    }

    /// Starts a new note on the note window, or brings back the open one.
    func open(date: Date = Date()) {
        guard !bringFlowForward() else { return }
        start(InkNoteDocument(note: ""), baseName: ScratchpadFilenameLogic.defaultBaseName(date: date), fileURL: nil)
    }

    /// Opens an editable note and remembers the file version it was read from.
    func open(existing url: URL, document: InkNoteDocument) {
        guard !bringFlowForward() else { return }
        start(document, baseName: url.deletingPathExtension().lastPathComponent, fileURL: url)
    }

    private func start(_ document: InkNoteDocument, baseName: String, fileURL: URL?) {
        self.document = document
        savedDocument = document
        self.baseName = baseName
        self.fileURL = fileURL
        self.fileVersion = fileURL.flatMap(WorkflowFileVersion.init(at:))
        presentNotePanel()
    }

    private func bringFlowForward() -> Bool {
        switch presentedPanel {
        case .rename: renamePanel.map(showRename)
        case .note: notePanel.map(showNote)
        case .editor: editor.map(showEditor)
        case nil: return false
        }
        return true
    }

    // MARK: - Screens

    private func presentNotePanel() {
        let controller = DedicatedNotePanelController(initialText: document.note, allowsEditor: drawingEditorEnabled)
        controller.onAction = { [weak self] action in self?.handleNoteAction(action) }
        closeScreens()
        notePanel = controller
        presentedPanel = .note
        centerOnActiveScreen(controller.window)
        showNote(controller)
    }

    private func presentRenamePanel() {
        let controller = RenamePanelController(initialFilename: baseName + ".png",
                                               escapeKeyDeletesFile: false,
                                               showsCopyAndDiscard: false)
        controller.onAction = { [weak self] action in self?.handleRenameAction(action) }
        closeScreens()
        renamePanel = controller
        presentedPanel = .rename
        centerOnActiveScreen(controller.window)
        showRename(controller)
    }

    private func presentEditor() {
        let controller = InkNoteWindowController(noteDocument: document, title: baseName, settingsStore: settingsStore)
        controller.onAction = { [weak self] action in self?.handleEditorAction(action) }
        closeScreens()
        editor = controller
        presentedPanel = .editor
        showEditor(controller)
    }

    func handleNoteAction(_ action: NotePanelAction) {
        guard !isSaving else { return }
        switch action {
        case .save(let text):
            document.note = text
            save(copy: false)
        case .copyAndSave(let text):
            document.note = text
            save(copy: true)
        case .goToEditor(let text):
            guard drawingEditorEnabled else { return }
            document.note = text
            presentEditor()
        case .backToRename(let text):
            document.note = text
            presentRenamePanel()
        case .close, .delete:
            requestClose()
        case .copyAndDelete:
            break
        }
    }

    func handleRenameAction(_ action: RenamePanelAction) {
        guard !isSaving else { return }
        switch action {
        case .save(let name):
            baseName = ScratchpadFilenameLogic.resolveBaseName(userInput: name, fallback: baseName)
            save(copy: false)
        case .copyAndSave(let name):
            baseName = ScratchpadFilenameLogic.resolveBaseName(userInput: name, fallback: baseName)
            save(copy: true)
        case .goToNote(let name):
            baseName = ScratchpadFilenameLogic.resolveBaseName(userInput: name, fallback: baseName)
            presentNotePanel()
        case .close, .delete:
            requestClose()
        case .copyAndDelete:
            break
        }
    }

    func handleEditorAction(_ action: InkNoteWindowController.Action) {
        guard !isSaving else { return }
        switch action {
        case .save(let note):
            document = note
            save(copy: false)
        case .copyAndSave(let note):
            document = note
            save(copy: true)
        case .backToNote(let note):
            document = note
            presentNotePanel()
        case .close(let note):
            document = note
            requestClose()
        }
    }

    // MARK: - Completion

    private struct NoteWriteResult: Sendable {
        let targetURL: URL
        let writtenVersion: WorkflowFileVersion?
        let unremovedOriginalURL: URL?
    }

    /// Writes the PNG. An untouched note leaves no file. If copying fails the
    /// note stays open, already saved, so Copy + Save can be tried again.
    private func save(copy: Bool) {
        guard !isSaving else { return }
        guard !document.isEmpty else {
            closeFlow()
            return
        }
        guard document.isSafeToRestore else {
            errorPresenter("Couldn't save note",
                           "This note exceeds Zoomies' size or safety limits and cannot be saved safely.")
            return
        }
        guard let renderedImage = InkNoteRenderer.image(for: document),
              let cgImage = renderedImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            errorPresenter("Couldn't save note", "The note could not be drawn into an image.")
            return
        }

        isSaving = true
        setActivePanelEditingEnabled(false)
        pendingCopyImage = renderedImage
        let persistenceToken = persistenceTracker.begin()
        let docSnapshot = document
        let existingFileURL = fileURL
        let existingVersion = fileVersion
        let folder = existingFileURL?.deletingLastPathComponent() ?? directory
        let name = baseName + ".png"
        let deliver = deliverOnMain
        let removeOriginal = removeFile
        let maxChunkBytes = maxInkNoteChunkBytes
        let weakSelf = WeakRef(self)

        runInBackground {
            let writeResult = Self.encodeAndWriteNoteFile(cgImage: cgImage,
                                                          document: docSnapshot,
                                                          existingFileURL: existingFileURL,
                                                          existingVersion: existingVersion,
                                                          folder: folder,
                                                          fileName: name,
                                                          removeOriginal: removeOriginal,
                                                          maxChunkBytes: maxChunkBytes)
            deliver {
                guard let self = weakSelf.value else {
                    persistenceToken.finish(succeeded: (try? writeResult.get()) != nil)
                    return
                }
                let copyImage = self.pendingCopyImage
                self.pendingCopyImage = nil
                self.isSaving = false
                switch writeResult {
                case .failure(let error):
                    persistenceToken.finish(succeeded: false)
                    self.setActivePanelEditingEnabled(true)
                    self.errorPresenter("Couldn't save note", error.localizedDescription)
                case .success(let result):
                    let target = result.targetURL
                    self.fileURL = target
                    self.fileVersion = result.writtenVersion
                    self.baseName = target.deletingPathExtension().lastPathComponent
                    self.savedDocument = docSnapshot
                    if copy, self.clipboardService.copyFile(at: target, useCache: false, preloadedImage: copyImage) == nil {
                        persistenceToken.finish(succeeded: false)
                        self.setActivePanelEditingEnabled(true)
                        if let unremoved = result.unremovedOriginalURL {
                            self.errorPresenter("Couldn't remove old note file",
                                                "Saved \(target.lastPathComponent), but Zoomies couldn't remove the old file \(unremoved.lastPathComponent). Both files remain on disk.")
                        }
                        self.errorPresenter("Couldn't copy note",
                                            "\(target.lastPathComponent) was saved, but could not be copied to the clipboard. Try Copy + Save again.")
                        return
                    }
                    persistenceToken.finish(succeeded: true)
                    if let unremoved = result.unremovedOriginalURL {
                        self.errorPresenter("Couldn't remove old note file",
                                            "Saved \(target.lastPathComponent), but Zoomies couldn't remove the old file \(unremoved.lastPathComponent). Both files remain on disk.")
                    }
                    self.closeFlow()
                }
            }
        }
    }

    private func setActivePanelEditingEnabled(_ enabled: Bool) {
        notePanel?.setEditingEnabled(enabled)
        renamePanel?.setEditingEnabled(enabled)
        editor?.setEditingEnabled(enabled)
    }

    private final class WeakRef<T: AnyObject>: @unchecked Sendable {
        weak var value: T?
        init(_ value: T) { self.value = value }
    }

    private nonisolated static func encodeAndWriteNoteFile(cgImage: CGImage,
                                                           document: InkNoteDocument,
                                                           existingFileURL: URL?,
                                                           existingVersion: WorkflowFileVersion?,
                                                           folder: URL,
                                                           fileName: String,
                                                           removeOriginal: (@Sendable (URL) throws -> Void)?,
                                                           maxChunkBytes: Int) -> Result<NoteWriteResult, Error> {
        guard let data = InkNoteRenderer.pngData(fromCGImage: cgImage, for: document, maxChunkBytes: maxChunkBytes) else {
            return .failure(NSError(domain: "ScratchpadService", code: -1,
                                    userInfo: [NSLocalizedDescriptionKey: "The note could not be saved because its content exceeds Zoomies' metadata size limit or could not be encoded."]))
        }
        let fm = FileManager()
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            if let existingFileURL,
               existingFileURL.lastPathComponent == fileName,
               existingVersion?.matches(existingFileURL) == true {
                try data.write(to: existingFileURL, options: .atomic)
                return .success(NoteWriteResult(targetURL: existingFileURL,
                                                writtenVersion: WorkflowFileVersion(at: existingFileURL),
                                                unremovedOriginalURL: nil))
            }

            // A renamed note or a changed source needs a new filename.
            let target = try UniqueFileURLLogic.writeUniqueFile(data,
                                                                proposedName: fileName,
                                                                in: folder,
                                                                fileManager: fm)
            let writtenVersion = WorkflowFileVersion(at: target)
            var unremovedOriginalURL: URL?
            if let existingFileURL,
               existingFileURL.standardizedFileURL != target.standardizedFileURL,
               fm.fileExists(atPath: existingFileURL.path) {
                if existingVersion?.matches(existingFileURL) == true {
                    do {
                        if let removeOriginal {
                            try removeOriginal(existingFileURL)
                        } else {
                            try fm.removeItem(at: existingFileURL)
                        }
                    } catch let error as CocoaError where error.code == .fileNoSuchFile {
                        // The old file was already removed.
                    } catch {
                        unremovedOriginalURL = existingFileURL
                    }
                } else {
                    unremovedOriginalURL = existingFileURL
                }
            }
            return .success(NoteWriteResult(targetURL: target, writtenVersion: writtenVersion,
                                            unremovedOriginalURL: unremovedOriginalURL))
        } catch {
            return .failure(error)
        }
    }

    /// Esc anywhere in the flow. Unsaved text or drawing asks first, unless
    /// that confirmation is turned off in Settings.
    private func requestClose() {
        if let notePanel { document.note = notePanel.text }
        let unsaved = document != savedDocument && !document.isEmpty
        if unsaved, settingsStore?.settings.confirmBeforeClosing ?? true, !confirmDiscard() { return }
        closeFlow()
    }

    private func closeScreens() {
        renamePanel?.close()
        notePanel?.close()
        editor?.close()
        renamePanel = nil
        notePanel = nil
        editor = nil
    }

    private func closeFlow() {
        closeScreens()
        presentedPanel = nil
        document = InkNoteDocument(note: "")
        savedDocument = document
        baseName = ""
        fileURL = nil
        fileVersion = nil
    }

    static func defaultConfirmDiscard() -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Discard this note?"
        alert.informativeText = "Its text and drawing have not been saved.\n\nYou can disable this confirmation in Settings."
        alert.addButton(withTitle: "Discard (Esc)")
        alert.addButton(withTitle: "Go Back (R)")
        alert.buttons.first?.keyEquivalent = "\u{1b}"
        alert.buttons.first?.keyEquivalentModifierMask = []
        alert.buttons.last?.keyEquivalent = "r"
        alert.buttons.last?.keyEquivalentModifierMask = []
        AlertPresenter.keepLetterShortcutsWorking(in: alert)
        return AlertPresenter.runModal(alert) == .alertFirstButtonReturn
    }

    private func centerOnActiveScreen(_ window: NSWindow?) {
        guard let window else { return }
        let mouseLocation = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouseLocation, $0.frame, false) } ?? NSScreen.main
        guard let screen else {
            window.center()
            return
        }
        window.setFrameOrigin(FloatingPanelPositionLogic.centeredOrigin(windowSize: window.frame.size, in: screen.visibleFrame))
    }
}
