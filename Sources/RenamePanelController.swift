import AppKit

enum RenamePanelAction {
    case save(newName: String)
    case copyAndSave(newName: String)
    case copyAndDelete(newName: String)
    case delete
    case close
    case goToNote(newName: String)

    /// A completion carries the requested filename only when renaming applies.
    var completion: (action: ScreenshotFinalAction, newName: String?)? {
        switch self {
        case .save(let name): return (.saveOnly, name)
        case .copyAndSave(let name): return (.copyAndSave, name)
        case .copyAndDelete(let name): return (.copyAndDelete, name)
        case .delete: return (.deleteOnly, nil)
        case .close: return (.closeOnly, nil)
        case .goToNote: return nil
        }
    }
}

final class RenamePanelController: NSWindowController {
    var onAction: ((RenamePanelAction) -> Void)?

    private let textField = CommandAwareTextField()
    private let shortcutLabel = NSTextField(labelWithString: "")
    private var escapeKeyDeletesFile: Bool = true
    private var showsCopyAndDiscard: Bool = true

    private var originalBaseName: String = ""
    private var originalExtension: String = ""
    private var allowsNoteNavigation: Bool = true

    var isEditingEnabled: Bool {
        get { textField.isEditable }
        set {
            textField.isEditable = newValue
            if let fieldEditor = textField.currentEditor() as? NSTextView {
                fieldEditor.isEditable = newValue
            }
        }
    }

    func setEditingEnabled(_ enabled: Bool) {
        isEditingEnabled = enabled
    }

    convenience init(initialFilename: String,
                     escapeKeyDeletesFile: Bool = true,
                     showsCopyAndDiscard: Bool = true,
                     allowsNoteNavigation: Bool = true) {
        let contentRect = NSRect(x: 0, y: 0, width: 410, height: 215)
        let panel = FloatingInputPanel(contentRect: contentRect)
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true

        self.init(window: panel)
        self.escapeKeyDeletesFile = escapeKeyDeletesFile
        self.showsCopyAndDiscard = showsCopyAndDiscard
        self.allowsNoteNavigation = allowsNoteNavigation
        configureFilenameMetadata(initialFilename: initialFilename)
        configureUI(initialFilename: initialFilename)
    }

    override init(window: NSWindow?) {
        super.init(window: window)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func configureFilenameMetadata(initialFilename: String) {
        let ns = initialFilename as NSString
        originalExtension = ns.pathExtension
        originalBaseName = ns.deletingPathExtension
    }

    private func handleKeyCommand(_ command: KeyCommand) {
        guard isEditingEnabled else { return }
        let sanitized = sanitizedFilename(from: textField.stringValue)
        textField.stringValue = WorkflowFilenameLogic.editableFilename(sanitized)
        let name = textField.stringValue
        let actions: [KeyCommand: RenamePanelAction?] = [
            .enter: .save(newName: name),
            .commandEnter: .copyAndSave(newName: name),
            .commandShiftEnter: .copyAndSave(newName: name),
            .commandBackspace: showsCopyAndDiscard ? .copyAndDelete(newName: name) : nil,
            .escape: escapeKeyDeletesFile ? .delete : .close,
            .tab: allowsNoteNavigation ? .goToNote(newName: name) : nil,
            .shiftTab: nil
        ]
        if let action = actions[command] ?? nil { onAction?(action) }
    }

    private func configureUI(initialFilename: String) {
        guard let contentView = window?.contentView else { return }

        let container = MenuSurfaceMaterial.makeFillingView(frame: contentView.bounds)
        contentView.addSubview(container)

        let titleLabel = NSTextField(labelWithString: "Filename")
        titleLabel.font = NSFont.systemFont(ofSize: 13, weight: .medium)

        textField.stringValue = WorkflowFilenameLogic.editableFilename(initialFilename)
        textField.isBordered = true
        textField.focusRingType = .default
        textField.bezelStyle = .roundedBezel
        textField.font = NSFont.systemFont(ofSize: 13)
        textField.drawsBackground = true
        textField.backgroundColor = .textBackgroundColor
        textField.textColor = .textColor

        textField.keyCommandHandler = { [weak self] command in self?.handleKeyCommand(command) }

        let escapeLabel = escapeKeyDeletesFile ? "Delete" : "Close"
        var shortcutParts = ["Enter: Save", "⌘↩: Copy+Save"]
        if showsCopyAndDiscard {
            shortcutParts.append("⌘⌫: Copy+Delete")
        }
        shortcutParts.append("Esc: \(escapeLabel)")
        if allowsNoteNavigation {
            shortcutParts.append("Tab: Note")
        }
        shortcutLabel.stringValue = shortcutParts.joined(separator: "    ")
        shortcutLabel.font = NSFont.systemFont(ofSize: 11)
        shortcutLabel.textColor = NSColor.secondaryLabelColor
        shortcutLabel.lineBreakMode = .byWordWrapping

        [titleLabel, textField, shortcutLabel].forEach { view in
            view.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(view)
        }

        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: container.topAnchor, constant: 18),
            titleLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),

            textField.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 8),
            textField.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            textField.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),

            shortcutLabel.topAnchor.constraint(equalTo: textField.bottomAnchor, constant: 12),
            shortcutLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            shortcutLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20)
        ])

        window?.initialFirstResponder = textField
    }

    private func sanitizedFilename(from input: String) -> String {
        let fallbackBase = originalBaseName.isEmpty ? "Screenshot" : originalBaseName
        let fallbackName = originalExtension.isEmpty ? fallbackBase : "\(fallbackBase).\(originalExtension)"
        let fallbackURL = URL(fileURLWithPath: "/tmp/\(fallbackName)")
        return WorkflowFilenameLogic.sanitizeFilename(input, preservingExtensionOf: fallbackURL)
    }

    func show() {
        guard let window = window else {
            return
        }
        // Avoid activating the app / switching Spaces; still bring the panel forward.
        window.orderFrontRegardless()
        window.makeKey()
        window.makeFirstResponder(textField)
        textField.selectText(nil)
    }
}
