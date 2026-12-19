import Foundation

/// Tracks in-flight background persistence work (and its main-actor completion)
/// so app termination can wait for already-submitted saves before quitting, and
/// cancel termination if any tracked save fails.
final class PersistenceActivityTracker: @unchecked Sendable {
    final class Token: @unchecked Sendable {
        private let onEnd: (Bool) -> Void
        private let lock = NSLock()
        private var ended = false

        fileprivate init(onEnd: @escaping (Bool) -> Void) {
            self.onEnd = onEnd
        }

        func finish(succeeded: Bool = true) {
            lock.lock()
            let shouldEnd = !ended
            ended = true
            lock.unlock()
            if shouldEnd {
                onEnd(succeeded)
            }
        }

        func end() {
            finish(succeeded: true)
        }

        deinit {
            finish(succeeded: true)
        }
    }

    private let lock = NSLock()
    private var activeCount = 0
    private var hadFailureInCurrentBatch = false
    private var waiters: [@MainActor (Bool) -> Void] = []

    var hasActiveOperations: Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeCount > 0
    }

    func begin() -> Token {
        lock.lock()
        activeCount += 1
        lock.unlock()
        return Token { [weak self] succeeded in
            self?.decrement(succeeded: succeeded)
        }
    }

    /// Checks for active work and subscribes to its result under the same lock.
    /// An idle tracker doesn't register or call the completion.
    @MainActor
    func waitForActiveOperations(_ completion: @escaping @MainActor (Bool) -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard activeCount > 0 else { return false }
        waiters.append(completion)
        return true
    }

    private func decrement(succeeded: Bool) {
        lock.lock()
        if !succeeded {
            hadFailureInCurrentBatch = true
        }
        activeCount = max(0, activeCount - 1)
        let pendingWaiters: [@MainActor (Bool) -> Void]
        let allSucceeded: Bool
        if activeCount == 0 {
            pendingWaiters = waiters
            waiters.removeAll()
            allSucceeded = !hadFailureInCurrentBatch
            hadFailureInCurrentBatch = false
        } else {
            pendingWaiters = []
            allSucceeded = true
        }
        lock.unlock()

        guard !pendingWaiters.isEmpty else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                for waiter in pendingWaiters { waiter(allSucceeded) }
            }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    for waiter in pendingWaiters { waiter(allSucceeded) }
                }
            }
        }
    }
}
