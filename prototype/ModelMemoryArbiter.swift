import Foundation
#if os(iOS)
import os
#endif

// One source of truth for which heavyweight MLX model owns the phone's
// unified memory.
//
// Hootz runs two MLX models at different times:
//
//   * Polyglot-Lion (transcription) — `PolyglotTranscriber`, resident only
//     while a transcription window is being decoded, released at the end of a
//     transcription pass;
//   * Qwen3-1.7B (Ask) — loaded on demand for one question and unloaded as
//     soon as the answer is produced.
//
// Neither may be resident at the same time: together they exceed the wired
// memory a phone sensibly gives an app that is also holding audio. This actor
// is the single place that decides. It is deliberately Foundation-only: it
// knows nothing about MLX, so the exclusion rules can be exercised by the
// host-side check (`check-qwen.swift`) without any weights, GPU, or package.

/// The small slice of a heavyweight Ask model the arbiter needs: acquire the
/// weights if they are not in memory, release them afterwards. `QwenAskModel`
/// is the production conformance; tests use a fake.
protocol QwenAskResidentModel: Sendable {
    /// Load the model if it is not already resident. Throws when the weights
    /// are missing or the load fails, in which case nothing stays resident.
    func loadIfNeeded() async throws
    /// Release the weights and any cache they own. Safe to call when nothing
    /// is loaded.
    func unload() async
}

/// Serializes the two heavyweight MLX users.
///
/// Rules, in the order they matter:
///
/// 1. At most one Ask lease is held at a time; a second ask waits.
/// 2. An Ask lease is granted only when no transcription lease is held, so a
///    Qwen load never starts on top of a decoding Polyglot window.
/// 3. A transcription lease is granted only when no Ask lease is held, so a
///    transcription window never starts while Qwen3 is resident.
/// 4. `withQwenAsk` always releases both the weights and the lease, whether
///    the body returned, threw, or was cancelled.
///
/// Waiting is a straight `CheckedContinuation` queue: waiters that are woken
/// re-check the predicate and go back to sleep if another waiter won. That is
/// what makes the exclusion deterministic instead of a race.
actor ModelMemoryArbiter {
    static let shared = ModelMemoryArbiter()
    #if os(iOS)
    private static let signposter = OSSignposter(subsystem: "com.hootz.gate0probe", category: "Model Performance")
    #endif

    /// What currently holds the heavyweight slot, for tests and diagnostics.
    enum Lease: Equatable, Sendable {
        case none
        case transcription(count: Int)
        case ask
    }

    struct Snapshot: Equatable, Sendable {
        let transcriptionLeases: Int
        let askLeaseHeld: Bool
        let qwenResident: Bool

        var lease: Lease {
            if askLeaseHeld { return .ask }
            if transcriptionLeases > 0 { return .transcription(count: transcriptionLeases) }
            return .none
        }
    }

    private var transcriptionLeases = 0
    private var askLeaseHeld = false
    private var qwenResident = false
    private struct AskWaiter {
        let id: UUID?
        let continuation: CheckedContinuation<Void, Never>
    }

    private var askWaiters: [AskWaiter] = []
    private var transcriptionWaiters: [CheckedContinuation<Void, Never>] = []

    /// Called once the Ask lease is held and before Qwen3 is loaded. The
    /// transcription engine registers `PolyglotTranscriber.unload` here so the
    /// idle-but-resident Polyglot weights are actually freed, not just
    /// excluded. Kept as a closure so this file stays Foundation-only.
    private var transcriptionEviction: (@Sendable () async -> Void)?

    init() {}

    // MARK: - Observation

    func snapshot() -> Snapshot {
        Snapshot(
            transcriptionLeases: transcriptionLeases,
            askLeaseHeld: askLeaseHeld,
            qwenResident: qwenResident
        )
    }

    var currentLease: Lease { snapshot().lease }
    var isQwenResident: Bool { qwenResident }
    /// True when a transcription window may begin decoding right now.
    var transcriptionMayStart: Bool { !askLeaseHeld }
    /// True when Qwen3 may begin loading right now.
    var askMayLoad: Bool { !askLeaseHeld && transcriptionLeases == 0 }

    // MARK: - Registration

    func registerTranscriptionEviction(_ hook: @escaping @Sendable () async -> Void) {
        transcriptionEviction = hook
    }

    // MARK: - Transcription lease

    /// Waits until no Ask lease is held, then takes one transcription lease.
    /// Imbalance is impossible: every acquire has exactly one release.
    func acquireTranscriptionLease() async {
        while askLeaseHeld {
            await withCheckedContinuation { transcriptionWaiters.append($0) }
        }
        transcriptionLeases += 1
    }

    func releaseTranscriptionLease() {
        guard transcriptionLeases > 0 else { return }
        transcriptionLeases -= 1
        wakeSomeWaiters()
    }

    // MARK: - Ask lease

    /// Waits until no transcription lease is held and no other ask is running,
    /// then takes the Ask lease. Holding it blocks new transcription leases.
    func acquireAskLease() async {
        while askLeaseHeld || transcriptionLeases > 0 {
            await withCheckedContinuation {
                askWaiters.append(AskWaiter(id: nil, continuation: $0))
            }
        }
        askLeaseHeld = true
    }

    private func acquireCancellableAskLease() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            while askLeaseHeld || transcriptionLeases > 0 {
                try Task.checkCancellation()
                await withCheckedContinuation {
                    askWaiters.append(AskWaiter(id: id, continuation: $0))
                }
            }
            try Task.checkCancellation()
            askLeaseHeld = true
        } onCancel: {
            Task { await self.cancelAskWait(id) }
        }
    }

    private func cancelAskWait(_ id: UUID) {
        guard let index = askWaiters.firstIndex(where: { $0.id == id }) else { return }
        askWaiters.remove(at: index).continuation.resume()
        wakeSomeWaiters()
    }

    func releaseAskLease() {
        guard askLeaseHeld else { return }
        askLeaseHeld = false
        qwenResident = false
        wakeSomeWaiters()
    }

    // MARK: - One Ask, start to finish

    /// Acquires the Ask lease, evicts idle transcription weights, loads Qwen3
    /// if needed, runs `body`, and always unloads and releases afterwards.
    ///
    /// Streaming is deliberately not done inside `body`: the caller consumes
    /// the stream and returns the finished text, so the weights are gone the
    /// moment the answer exists.
    func withQwenAsk<T: Sendable>(
        _ resident: any QwenAskResidentModel,
        _ body: @Sendable () async throws -> T
    ) async throws -> T {
        do {
            #if os(iOS)
            let wait = Self.signposter.beginInterval("Qwen lease wait", id: Self.signposter.makeSignpostID())
            defer { Self.signposter.endInterval("Qwen lease wait", wait) }
            #endif
            try await acquireCancellableAskLease()
        }

        do {
            try Task.checkCancellation()
            if let transcriptionEviction {
                await transcriptionEviction()
            }
            try Task.checkCancellation()
            try await load(resident)
            qwenResident = true
            let value = try await generate(body)
            await resident.unload()
            releaseAskLease()
            return value
        } catch {
            await resident.unload()
            releaseAskLease()
            throw error
        }
    }

    private func load(_ resident: any QwenAskResidentModel) async throws {
        #if os(iOS)
        let interval = Self.signposter.beginInterval("Qwen weight load", id: Self.signposter.makeSignpostID())
        defer { Self.signposter.endInterval("Qwen weight load", interval) }
        #endif
        try await resident.loadIfNeeded()
    }

    private func generate<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        #if os(iOS)
        let interval = Self.signposter.beginInterval("Qwen generation", id: Self.signposter.makeSignpostID())
        defer { Self.signposter.endInterval("Qwen generation", interval) }
        #endif
        return try await body()
    }

    // MARK: - Wake bookkeeping

    /// Grants the slot to the longest waiting ask first. Transcription only
    /// advances when no ask is queued at all, so a burst of questions cannot
    /// be starved by a live recording.
    private func wakeSomeWaiters() {
        guard !askLeaseHeld else { return }
        if !askWaiters.isEmpty {
            let waiters = askWaiters
            askWaiters.removeAll()
            for waiter in waiters { waiter.continuation.resume() }
            return
        }
        guard transcriptionLeases == 0, !transcriptionWaiters.isEmpty else { return }
        let waiters = transcriptionWaiters
        transcriptionWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
}
