import Foundation

/// Fetches the currently selected item in Finder via AppleScript.
///
/// Note: this requires the user to allow the app to control Finder
/// in System Settings > Privacy & Security > Automation.
enum FinderSelectionService {
    enum Selection: Equatable {
        case none
        case multiple(count: Int)
        case single(url: URL)
    }

    /// Returns Finder selection state (none / multiple / single file URL).
    static func selection(scriptRunner: (String) throws -> String = { try runAppleScriptReturningString($0) }) throws -> Selection {
        // Finder can report no selection when it is not frontmost, especially for
        // Desktop icons. Try once passively, then bring Finder forward and retry.
        let scriptNoBringToFront = """
        tell application "Finder"
            try
                set s to (get selection)
                set n to (count of s)
                if n is 0 then return "NONE"
                if n is not 1 then return "MULTI:" & n
                set theItem to item 1 of s
                return "ONE:" & POSIX path of (theItem as alias)
            on error
                return "NONE"
            end try
        end tell
        """

        let scriptBringToFront = """
        tell application "Finder"
            set visible to true
            set frontmost to true
            activate
            delay 0.15
            try
                set s to (get selection)
                set n to (count of s)
                if n is 0 then return "NONE"
                if n is not 1 then return "MULTI:" & n
                set theItem to item 1 of s
                return "ONE:" & POSIX path of (theItem as alias)
            on error
                return "NONE"
            end try
        end tell
        """

        let raw1 = try scriptRunner(scriptNoBringToFront)
        let parsed1 = FinderSelectionParser.parseSelectionResult(raw1)
        switch parsed1 {
        case .none:
            break
        case .multiple, .single:
            return parsed1
        }

        let raw2 = try scriptRunner(scriptBringToFront)
        let parsed2 = FinderSelectionParser.parseSelectionResult(raw2)
        switch parsed2 {
        case .none:
            return .none
        case .multiple, .single:
            return parsed2
        }
    }

    struct ScriptResult {
        let string: String?
        let error: NSDictionary?
    }

    static func runAppleScriptReturningString(_ source: String,
                                              execute: (String) -> ScriptResult? = executeAppleScript) throws -> String {
        guard let result = execute(source) else {
            throw NSError(domain: "FinderSelectionService", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Failed to create AppleScript."])
        }
        if let error = result.error {
            let message = (error[NSAppleScript.errorMessage] as? String)
                ?? (error["NSAppleScriptErrorMessage"] as? String)
                ?? "Unknown AppleScript error."
            throw NSError(domain: "FinderSelectionService", code: -2,
                          userInfo: [NSLocalizedDescriptionKey: message])
        }
        return result.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private static func executeAppleScript(_ source: String) -> ScriptResult? {
        guard let script = NSAppleScript(source: source) else { return nil }
        var error: NSDictionary?
        let result = script.executeAndReturnError(&error)
        return ScriptResult(string: result.stringValue, error: error)
    }

}

enum FinderSelectionLookupError: Error, Equatable {
    case timeout

    var asNSError: NSError {
        NSError(
            domain: "FinderSelectionService",
            code: -3,
            userInfo: [
                NSLocalizedDescriptionKey: "Finder didn’t respond in time. Select an image file and try the shortcut again."
            ]
        )
    }
}

/// Looks up the current Finder selection off the main UI thread, with a short
/// deadline and single-flight gating so a hung AppleScript cannot freeze the app
/// or stack duplicate lookups.
final class FinderSelectionLookupCoordinator {
    static let defaultTimeout: TimeInterval = 3

    typealias SelectionRunner = () throws -> FinderSelectionService.Selection
    typealias Completion = (Result<FinderSelectionService.Selection, Error>) -> Void

    /// True while an AppleScript worker is still alive, including after the
    /// user-facing timeout has already been delivered.
    private(set) var isLookupInProgress = false
    var timeout: TimeInterval
    var executeOffMain: (@escaping () -> Void) -> Void
    var scheduleTimeout: (_ delay: TimeInterval, _ work: @escaping () -> Void) -> Void
    var deliverOnMain: (@escaping () -> Void) -> Void

    private final class LookupAttemptState: @unchecked Sendable {
        private let lock = NSLock()
        private var selectionCompleted = false
        private var timedOut = false
        private var timeoutWorkItem: DispatchWorkItem?

        func attachTimeout(_ workItem: DispatchWorkItem) {
            lock.lock()
            let shouldCancel = selectionCompleted || timedOut
            if !shouldCancel {
                timeoutWorkItem = workItem
            }
            lock.unlock()
            if shouldCancel {
                workItem.cancel()
            }
        }

        /// Marks that Finder's AppleScript returned and cancels the AppleScript
        /// deadline before any post-selection file inspection begins.
        /// Returns `false` if the timeout already won the race.
        func markSelectionCompleted() -> Bool {
            lock.lock()
            if timedOut {
                lock.unlock()
                return false
            }
            selectionCompleted = true
            let item = timeoutWorkItem
            timeoutWorkItem = nil
            lock.unlock()
            item?.cancel()
            return true
        }

        /// Marks that the Finder AppleScript deadline elapsed.
        /// Returns `false` if Finder already returned before the deadline.
        func markTimedOut() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !selectionCompleted, !timedOut else { return false }
            timedOut = true
            timeoutWorkItem = nil
            return true
        }
    }

    private var lookupGeneration: UInt64 = 0
    private var didDeliverCurrentLookup = false
    private let usesCustomTimeoutScheduler: Bool

    init(
        timeout: TimeInterval = FinderSelectionLookupCoordinator.defaultTimeout,
        executeOffMain: @escaping (@escaping () -> Void) -> Void = { work in
            DispatchQueue.global(qos: .userInitiated).async(execute: work)
        },
        scheduleTimeout: ((TimeInterval, @escaping () -> Void) -> Void)? = nil,
        deliverOnMain: @escaping (@escaping () -> Void) -> Void = { work in
            if Thread.isMainThread {
                work()
            } else {
                DispatchQueue.main.async(execute: work)
            }
        }
    ) {
        self.timeout = timeout
        self.executeOffMain = executeOffMain
        self.usesCustomTimeoutScheduler = scheduleTimeout != nil
        self.scheduleTimeout = scheduleTimeout ?? { delay, work in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
        self.deliverOnMain = deliverOnMain
    }

    private func armTimeout(for attempt: LookupAttemptState, work: @escaping () -> Void) {
        if usesCustomTimeoutScheduler {
            scheduleTimeout(timeout, work)
        } else {
            let workItem = DispatchWorkItem(block: work)
            attempt.attachTimeout(workItem)
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: workItem)
        }
    }

    /// Starts a Finder selection lookup if one is not already pending.
    /// Duplicate requests while a lookup is in flight are ignored.
    func requestSelection(
        runSelection: @escaping SelectionRunner = { try FinderSelectionService.selection() },
        completion: @escaping Completion
    ) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.requestSelection(runSelection: runSelection, completion: completion)
            }
            return
        }

        guard !isLookupInProgress else { return }

        isLookupInProgress = true
        didDeliverCurrentLookup = false
        lookupGeneration += 1
        let generation = lookupGeneration
        let attempt = LookupAttemptState()

        executeOffMain { [weak self] in
            let result = Result { try runSelection() }
            _ = attempt.markSelectionCompleted()
            self?.deliverOnMain {
                self?.finishWorker(generation: generation, result: result, completion: completion)
            }
        }

        armTimeout(for: attempt) { [weak self] in
            guard attempt.markTimedOut() else { return }
            self?.deliverTimeout(generation: generation, completion: completion)
        }
    }

    /// Starts a Finder selection lookup AND resolves file inspection / PNG
    /// metadata parsing on the same background worker so reopening never reads
    /// files or scans PNG chunks on the main thread. The AppleScript deadline
    /// ends as soon as Finder answers, before file inspection begins.
    func requestReopen(
        runSelection: @escaping SelectionRunner = { try FinderSelectionService.selection() },
        resolve: @escaping (Result<FinderSelectionService.Selection, Error>) -> FinderReopenLogic.Resolved = {
            FinderReopenLogic.resolveWithMetadata($0)
        },
        completion: @escaping (FinderReopenLogic.Resolved) -> Void
    ) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.requestReopen(runSelection: runSelection, resolve: resolve, completion: completion)
            }
            return
        }

        guard !isLookupInProgress else { return }

        isLookupInProgress = true
        didDeliverCurrentLookup = false
        lookupGeneration += 1
        let generation = lookupGeneration
        let attempt = LookupAttemptState()

        executeOffMain { [weak self] in
            let selectionResult = Result { try runSelection() }
            guard attempt.markSelectionCompleted() else {
                // Finder timed out before answering; skip file inspection and release the single-flight gate.
                self?.deliverOnMain {
                    self?.releaseWorkerGate(generation: generation)
                }
                return
            }
            let resolved = resolve(selectionResult)
            self?.deliverOnMain {
                self?.finishWorker(generation: generation, value: resolved, completion: completion)
            }
        }

        armTimeout(for: attempt) { [weak self] in
            guard attempt.markTimedOut() else { return }
            self?.deliverTimeout(generation: generation,
                                 value: resolve(.failure(FinderSelectionLookupError.timeout.asNSError)),
                                 completion: completion)
        }
    }

    private func releaseWorkerGate(generation: UInt64) {
        guard generation == lookupGeneration else { return }
        isLookupInProgress = false
    }

    /// Delivers the retryable timeout once. The worker gate stays closed until
    /// that AppleScript actually returns, so a retry cannot start a second hung lookup.
    private func deliverTimeout(generation: UInt64, completion: Completion) {
        deliverTimeout(generation: generation, value: .failure(FinderSelectionLookupError.timeout.asNSError), completion: completion)
    }

    private func deliverTimeout<Value>(generation: UInt64, value: Value, completion: (Value) -> Void) {
        guard generation == lookupGeneration, !didDeliverCurrentLookup else { return }
        didDeliverCurrentLookup = true
        completion(value)
    }

    private func finishWorker(generation: UInt64,
                              result: Result<FinderSelectionService.Selection, Error>,
                              completion: Completion) {
        finishWorker(generation: generation, value: result, completion: completion)
    }

    private func finishWorker<Value>(generation: UInt64,
                                     value: Value,
                                     completion: (Value) -> Void) {
        guard generation == lookupGeneration else { return }
        isLookupInProgress = false
        guard !didDeliverCurrentLookup else { return }
        didDeliverCurrentLookup = true
        completion(value)
    }
}

enum FinderSelectionParser {
    static func parseSelectionResult(_ raw: String, fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> FinderSelectionService.Selection {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty || value == "NONE" {
            return .none
        }

        if value.hasPrefix("MULTI:") {
            let num = value.dropFirst("MULTI:".count)
            let count = Int(num) ?? 2
            return .multiple(count: max(2, count))
        }

        if value.hasPrefix("ONE:") {
            let path = String(value.dropFirst("ONE:".count))
            if let url = urlFromPath(path, fileExists: fileExists) {
                return .single(url: url)
            }
            return .none
        }

        // Unexpected output; treat as none.
        return .none
    }

    private static func urlFromPath(_ path: String, fileExists: (String) -> Bool) -> URL? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard fileExists(trimmed) else { return nil }
        return URL(fileURLWithPath: trimmed)
    }
}
