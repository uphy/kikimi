import Foundation
@testable import Kikimi
import os
import Testing

/// Stands in for `HaasTranscriber`: a non-`Sendable` class whose `nonisolated async` work runs off
/// the calling actor and suspends midway (as `Encoder.prepare` does while loading a window). It
/// records how many calls are inside at once.
private final class NonThreadSafeEngine {
    private let inside = OSAllocatedUnfairLock(initialState: (current: 0, peak: 0))

    var peakConcurrentCalls: Int {
        inside.withLock { $0.peak }
    }

    func transcribe(_ label: String, suspendFor duration: Duration) async throws -> String {
        inside.withLock { state in
            state.current += 1
            state.peak = max(state.peak, state.current)
        }
        defer { inside.withLock { $0.current -= 1 } }
        try await Task.sleep(for: duration)
        return label
    }
}

/// Mirrors `HaasBatchDecoder`'s shape: an actor sharing one engine between callers.
private actor SharedDecoder {
    let engine = NonThreadSafeEngine()
    private let serialLock = AsyncSerialLock()
    private let serialized: Bool

    init(serialized: Bool) {
        self.serialized = serialized
    }

    func transcribe(_ label: String) async throws -> String {
        guard serialized else {
            return try await engine.transcribe(label, suspendFor: .milliseconds(200))
        }
        return try await serialLock.withLock {
            try await engine.transcribe(label, suspendFor: .milliseconds(50))
        }
    }
}

private struct ExpectedFailure: Error {}

@Suite("AsyncSerialLock keeps batch decodes one at a time across awaits")
struct AsyncSerialLockTests {
    @Test("actor isolation alone lets two callers into the shared engine at once (the 12/21 crash)")
    func actorAloneDoesNotSerialize() async throws {
        let decoder = SharedDecoder(serialized: false)
        async let mic = decoder.transcribe("mic")
        async let system = decoder.transcribe("system")
        _ = try await (mic, system)
        #expect(decoder.engine.peakConcurrentCalls == 2)
    }

    @Test("with the lock, concurrent callers enter the shared engine one at a time")
    func lockSerializes() async throws {
        let decoder = SharedDecoder(serialized: true)
        let results = try await withThrowingTaskGroup(of: String.self) { group in
            for index in 0..<4 {
                group.addTask { try await decoder.transcribe("source-\(index)") }
            }
            var collected: [String] = []
            for try await result in group {
                collected.append(result)
            }
            return collected
        }
        #expect(results.sorted() == ["source-0", "source-1", "source-2", "source-3"])
        #expect(decoder.engine.peakConcurrentCalls == 1)
    }

    @Test("waiters take their turn in arrival order")
    func fifoOrder() async throws {
        let lock = AsyncSerialLock()
        let order = OSAllocatedUnfairLock(initialState: [String]())
        let (holderEntered, enteredContinuation) = AsyncStream<Void>.makeStream()
        let (releaseHolder, releaseContinuation) = AsyncStream<Void>.makeStream()

        let holder = Task {
            await lock.withLock {
                enteredContinuation.yield()
                for await _ in releaseHolder { break }
                order.withLock { $0.append("holder") }
            }
        }
        for await _ in holderEntered { break }

        var waiters: [Task<Void, Never>] = []
        for name in ["first", "second", "third"] {
            let expectedQueued = waiters.count + 1
            waiters.append(Task {
                await lock.withLock { order.withLock { $0.append(name) } }
            })
            while lock.queuedCountForTesting < expectedQueued {
                await Task.yield()
            }
        }

        releaseContinuation.yield()
        await holder.value
        for waiter in waiters {
            await waiter.value
        }
        #expect(order.withLock { $0 } == ["holder", "first", "second", "third"])
        #expect(lock.queuedCountForTesting == 0)
    }

    @Test("a body that throws still hands the lock to the next caller")
    func throwingBodyReleases() async throws {
        let lock = AsyncSerialLock()
        await #expect(throws: ExpectedFailure.self) {
            try await lock.withLock { throw ExpectedFailure() }
        }
        let value = await lock.withLock { 42 }
        #expect(value == 42)
    }
}
