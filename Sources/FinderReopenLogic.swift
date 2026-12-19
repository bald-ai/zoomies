import Foundation

/// Resolves the selected file before AppDelegate performs any presentation.
/// File inspection is shared with normal reopening; Finder itself is never
/// needed to evaluate a selection result.
enum FinderReopenDecision: Equatable {
    case open(URL)
    /// A note PNG, reopened in the note flow with its text and drawing.
    case openNote(URL, InkNoteDocument)
    case warning(title: String, message: String, settingsURL: String?)
}

enum FinderReopenLogic {
    struct Resolved {
        let decision: FinderReopenDecision
        let workflowMetadata: WorkflowReopenMetadata?
        var fileVersion: WorkflowFileVersion? = nil
    }

    static let selectionChangedTitle = "Finder selection changed"
    static let selectionChangedMessage = "The selected file changed on disk. Select it again to open the current version."

    static func resolve(_ result: Result<FinderSelectionService.Selection, Error>) -> FinderReopenDecision {
        resolveWithMetadata(result).decision
    }

    /// Inspects the selected file once, reads full bytes only for PNGs (which
    /// may carry Zoomies metadata), and runs a single-pass PNG metadata scan so
    /// callers never re-inspect or re-parse on the main thread. Safe to invoke
    /// on a background queue.
    static func resolveWithMetadata(_ result: Result<FinderSelectionService.Selection, Error>,
                                    limits: ImageSafetyLimits = .runtime,
                                    readFileContents: (URL) throws -> Data = { try Data(contentsOf: $0) }) -> Resolved {
        switch result {
        case .success(let selection): return resolveSelection(selection, limits: limits, readFileContents: readFileContents)
        case .failure(let error): return Resolved(decision: resolve(error), workflowMetadata: nil)
        }
    }

    private static func resolveSelection(_ selection: FinderSelectionService.Selection,
                                         limits: ImageSafetyLimits,
                                         readFileContents: (URL) throws -> Data) -> Resolved {
        switch selection {
        case .none:
            return Resolved(decision: .warning(title: "No Finder Selection",
                                               message: "Select an image in Finder, then press the shortcut again.",
                                               settingsURL: nil),
                            workflowMetadata: nil)
        case .multiple(let count):
            return Resolved(decision: .warning(title: "Multiple Finder Items Selected",
                                               message: "Select exactly 1 image in Finder (you selected \(count)), then press the shortcut again.",
                                               settingsURL: nil),
                            workflowMetadata: nil)
        case .single(let url):
            return inspect(url, limits: limits, readFileContents: readFileContents)
        }
    }

    private static func inspect(_ url: URL,
                                limits: ImageSafetyLimits,
                                readFileContents: (URL) throws -> Data) -> Resolved {
        let version = WorkflowFileVersion(at: url)
        let inspected = ImageSafety.inspectAndReadFile(at: url,
                                                       limits: limits,
                                                       readDataOnlyWhenSafe: true,
                                                       readDataOnlyWhenPNG: true,
                                                       readContents: readFileContents)
        if let version, !version.matches(url) {
            return Resolved(decision: .warning(title: selectionChangedTitle, message: selectionChangedMessage,
                                               settingsURL: nil),
                            workflowMetadata: nil)
        }
        switch inspected.inspection {
        case .tooLarge:
            return Resolved(decision: .warning(title: "Image is too large",
                                               message: "This image is too large to open safely. Choose a smaller screenshot and try again.",
                                               settingsURL: nil),
                            workflowMetadata: nil)
        case .notAnImage:
            return Resolved(decision: .warning(title: "Not an Image",
                                               message: "The selected Finder item is not a readable image.",
                                               settingsURL: nil),
                            workflowMetadata: nil)
        case .safe:
            if inspected.isPNG, let data = inspected.data, PNGMetadata.isPNG(data) {
                let extracted = PNGMetadata.extractAll(fromPNG: data, limits: limits)
                if let inkNote = extracted.inkNote {
                    return Resolved(decision: .openNote(url, inkNote), workflowMetadata: nil, fileVersion: version)
                }
                let metadata = WorkflowReopenMetadataLogic.resolve(safePNGData: data, extracted: extracted, limits: limits)
                return Resolved(decision: .open(url), workflowMetadata: metadata, fileVersion: version)
            }
            return Resolved(decision: .open(url), workflowMetadata: WorkflowReopenMetadata(), fileVersion: version)
        }
    }

    private static func resolve(_ error: Error) -> FinderReopenDecision {
        let error = error as NSError
        guard error.domain == "FinderSelectionService" else {
            return .warning(title: "Finder Error", message: error.localizedDescription, settingsURL: nil)
        }
        switch error.code {
        case -2:
            return .warning(title: "Automation Permission Required",
                message: "Zoomies needs permission to communicate with Finder.\n\nOpen System Settings → Privacy & Security → Automation, and enable Finder under Zoomies.",
                settingsURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")
        case -3:
            return .warning(title: "Finder didn’t respond", message: error.localizedDescription, settingsURL: nil)
        default:
            return .warning(title: "Finder Error", message: error.localizedDescription, settingsURL: nil)
        }
    }
}
