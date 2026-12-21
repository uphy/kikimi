import Foundation
import os

// MARK: - AsyncSerialLock

/// FIFO mutual exclusion that holds across `await`s.
///
/// Actor isolation alone does not serialize an actor method that awaits: the actor is free again at
/// every suspension point, so a second call enters while the first is still suspended (actor
/// reentrancy). On top of that, a `nonisolated async` method of a non-`Sendable` class called from
/// the actor runs on the global executor, outside the actor. Batch decoders wrap engines that are not
/// safe for concurrent use (`HaasTranscriber` keeps per-window Core ML input buffers and a lazily
/// filled window dictionary; FluidAudio's `AsrManager` interleaves at its own awaits), so they take
/// this lock around a whole decode. The 2026-12-21 crash was two meeting sources entering
/// `HaasTranscriber.transcribe` at once and resizing `Encoder.windows` concurrently.
///
/// Waiters are resumed in arrival order. Waiting ignores task cancellation: a cancelled caller still
/// takes its turn, which matches the decoders' own behavior (they never check cancellation).
final class AsyncSerialLock: Sendable {
    private struct State {
        var isHeld = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    init() {}

    /// Runs `body` once every earlier caller's `body` has finished. `body` runs on the caller's
    /// isolation, so an actor method can keep touching its own state inside it.
    func withLock<T>(
        isolation: isolated (any Actor)? = #isolation,
        _ body: () async throws -> T
    ) async rethrows -> T {
        await acquire()
        defer { release() }
        return try await body()
    }

    /// Number of callers waiting for their turn (the current holder is not counted).
    var queuedCountForTesting: Int {
        state.withLock { $0.waiters.count }
    }

    private func acquire() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let acquiredNow = state.withLock { state -> Bool in
                if !state.isHeld {
                    state.isHeld = true
                    return true
                }
                state.waiters.append(continuation)
                return false
            }
            if acquiredNow {
                continuation.resume()
            }
        }
    }

    /// Hands the lock straight to the oldest waiter (it stays held), or frees it when none waits.
    private func release() {
        let next = state.withLock { state -> CheckedContinuation<Void, Never>? in
            if state.waiters.isEmpty {
                state.isHeld = false
                return nil
            }
            return state.waiters.removeFirst()
        }
        next?.resume()
    }
}
