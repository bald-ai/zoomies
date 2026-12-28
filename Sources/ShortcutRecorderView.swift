import AppKit
import Carbon

/// Simple keyboard shortcut recorder used in the Settings window.
///
/// It displays the currently configured shortcut as text (for example,
/// "⌘⇧6") and, when clicked or focused with Tab and given Space or Return,
/// captures the next key press (with modifiers) to update the value.
/// Validation of duplicates is handled by the settings controller.
final class ShortcutRecorderView: NSControl {
    struct RecordedShortcut {
        var keyCode: UInt32
        var carbonFlags: UInt32
    }

    /// Current shortcut value shown in the control.
    var recordedShortcut: RecordedShortcut? {
        didSet {
            needsDisplay = true
        }
    }

    /// Called whenever the user successfully records a new shortcut.
    var onChange: ((RecordedShortcut) -> Void)?
    var requestFocus: ((ShortcutRecorderView) -> Void)?
    var rejectKey: () -> Void = { NSSound.beep() }

    private var layoutObservation: KeyboardLayoutObservation?

    /// Global shortcuts are ignored while recording, so recording must end
    /// when its window closes or another window or app takes the keyboard.
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        for name in [NSWindow.willCloseNotification, NSWindow.didResignKeyNotification] {
            if let window { NotificationCenter.default.removeObserver(self, name: name, object: window) }
            if let newWindow {
                NotificationCenter.default.addObserver(self, selector: #selector(windowStoppedTakingKeys(_:)), name: name, object: newWindow)
            }
        }
    }

    @objc private func windowStoppedTakingKeys(_ notification: Notification) {
        guard isRecording else { return }
        isRecording = false
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        layoutObservation = window == nil ? nil : KeyboardLayoutObservation { [weak self] in
            self?.needsDisplay = true
        }
        needsDisplay = true
    }

    private var isRecording = false
    
    /// Exposed so other parts of the app can ignore global hotkeys while the
    /// user is actively recording a shortcut.
    var isRecordingShortcut: Bool { isRecording }

    override var intrinsicContentSize: NSSize {
        NSSize(width: 160, height: 24)
    }

    override var acceptsFirstResponder: Bool {
        true
    }

    override func mouseDown(with event: NSEvent) {
        beginRecording()
    }

    private func beginRecording() {
        if let requestFocus { requestFocus(self) } else { focusForRecording() }
        isRecording = true
        needsDisplay = true
    }

    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 4, yRadius: 4).fill()
    }

    private func focusForRecording() {
        let didBecomeFirstResponder = window?.makeFirstResponder(self) ?? false
        if !didBecomeFirstResponder {
            window?.makeKeyAndOrderFront(nil)
            _ = window?.makeFirstResponder(self)
        }
    }

    override func resignFirstResponder() -> Bool {
        isRecording = false
        needsDisplay = true
        return super.resignFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        guard isRecording else {
            let plain = event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
            let starts = [kVK_Space, kVK_Return, kVK_ANSI_KeypadEnter].map { UInt16($0) }.contains(event.keyCode)
            if plain, starts { beginRecording() } else { super.keyDown(with: event) }
            return
        }

        // Allow Escape to cancel recording without changing the shortcut.
        if event.keyCode == UInt16(kVK_Escape) {
            isRecording = false
            window?.makeFirstResponder(nil)
            needsDisplay = true
            return
        }

        let carbonFlags = HotKeyService.carbonModifierFlags(from: event.modifierFlags.subtracting(.capsLock))

        // Require at least one standard modifier (cmd/opt/ctrl/shift).
        if carbonFlags == 0 {
            rejectKey()
            return
        }

        let keyCode = UInt16(event.keyCode)

        // Only accept keys from the supported set.
        guard HotKeyService.isAllowedKeyCode(keyCode) else {
            rejectKey()
            return
        }

        let newValue = RecordedShortcut(keyCode: UInt32(keyCode), carbonFlags: carbonFlags)
        recordedShortcut = newValue
        onChange?(newValue)

        isRecording = false
        window?.makeFirstResponder(nil)
    }

    override func draw(_ dirtyRect: NSRect) {
        let bounds = self.bounds.insetBy(dx: 1, dy: 1)
        let path = NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6)

        // Soft fill like the Settings pop-ups; the app's muted teal while recording.
        let backgroundColor: NSColor = isRecording
            ? NSColor(srgbRed: 0.26, green: 0.34, blue: 0.38, alpha: 1)
            : NSColor(white: 1, alpha: 0.08)

        backgroundColor.setFill()
        path.fill()

        let text: String
        if isRecording {
            text = "Type shortcut…"
        } else if let shortcut = recordedShortcut {
            text = HotKeyService.describeShortcut(
                keyCode: shortcut.keyCode,
                carbonFlags: shortcut.carbonFlags
            )
        } else {
            text = "Click or press Space to record"
        }

        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: NSFont.systemFontSize),
            .foregroundColor: NSColor.labelColor
        ]

        let size = text.size(withAttributes: attributes)
        let textRect = NSRect(
            x: bounds.midX - size.width / 2.0,
            y: bounds.midY - size.height / 2.0,
            width: size.width,
            height: size.height
        )

        text.draw(in: textRect, withAttributes: attributes)
    }
}
