import AppKit

/// Manages the NSStatusItem (menubar icon and menu).
final class TrayService {
    private struct RenderedRecordingState: Equatable {
        let state: ScreenRecordingService.State
        let displayedSeconds: Int?
    }

    private let statusItem: NSStatusItem?
    private let button: NSButton?
    private let onQuit: () -> Void
    private(set) var menu: NSMenu!
    private let onShowSettings: () -> Void
    private var lastRenderedRecording: RenderedRecordingState?

    convenience init(onShowSettings: @escaping () -> Void) {
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.init(statusItem: statusItem, button: statusItem.button, onShowSettings: onShowSettings)
    }

    init(statusItem: NSStatusItem? = nil, button: NSButton?, onShowSettings: @escaping () -> Void,
         onQuit: @escaping () -> Void = { NSApp.terminate(nil) }) {
        self.onShowSettings = onShowSettings
        self.onQuit = onQuit
        self.statusItem = statusItem
        self.button = button
        restoreStatusImage()
        menu = makeMenu()
        statusItem?.menu = menu
    }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        AppTheme.apply(to: menu)

        menu.addItem(NSMenuItem(title: "Settings", action: #selector(didSelectSettings), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())
        let quitItem = NSMenuItem(title: "Quit", action: #selector(didSelectQuit), keyEquivalent: "q")
        quitItem.keyEquivalentModifierMask = [.command]
        menu.addItem(quitItem)

        menu.items.forEach { item in
            item.target = self
        }

        return menu
    }

    /// Compact elapsed seconds, capped at the recording limit.
    @MainActor
    func updateRecording(state: ScreenRecordingService.State, elapsed: TimeInterval) {
        guard let button else { return }
        let displayedSeconds: Int?
        switch state {
        case .idle:
            displayedSeconds = nil
        case .starting:
            displayedSeconds = 0
        case .recording, .stopping:
            let limit = Int(ScreenRecordingService.maxDuration)
            displayedSeconds = min(limit, max(0, Int(elapsed)))
        }

        let rendered = RenderedRecordingState(state: state, displayedSeconds: displayedSeconds)
        guard rendered != lastRenderedRecording else { return }
        lastRenderedRecording = rendered

        switch state {
        case .idle:
            button.attributedTitle = NSAttributedString(string: "")
            button.contentTintColor = nil
            restoreStatusImage()
        case .starting:
            setRecordingTitle("0")
        case .recording, .stopping:
            setRecordingTitle(String(displayedSeconds ?? 0))
        }
    }

    private func setRecordingTitle(_ title: String) {
        guard let button else { return }
        button.image = nil
        button.attributedTitle = NSAttributedString(string: title, attributes: [
            .foregroundColor: NSColor.systemRed,
            .font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        ])
    }

    private func restoreStatusImage() {
        guard let button else { return }
        button.image = NSImage(systemSymbolName: "camera", accessibilityDescription: "Zoomies")
    }

    @objc private func didSelectSettings() {
        onShowSettings()
    }

    @objc private func didSelectQuit() {
        onQuit()
    }
}
