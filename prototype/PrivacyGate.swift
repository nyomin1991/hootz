import Combine
import Foundation
import LocalAuthentication

// Ownership / privacy authorization primitive (Gate 5, S2; Wave D2).
//
// One MainActor wrapper around LocalAuthentication. All device-owner checks
// use `.deviceOwnerAuthentication` (biometry when available, passcode
// fallback), never a biometric-only policy. The gate is deliberately
// fail-closed:
//
// - It starts locked.
// - If the device cannot evaluate `.deviceOwnerAuthentication` (no passcode,
//   unavailable hardware, system refusal), no grant is issued and the app
//   stays locked. There is no developer bypass and no silent fallback to
//   "unlocked".
// - Grants are purpose-bound, generation-bound and short-lived. A grant for
//   `export` cannot be replayed for `erase`, `restore` or any other purpose.
// - `lock()` revokes every grant, advances the generation and cancels the
//   automatic relock timer. `refreshLockState()` / `isAuthorized(_:for:)`
//   also notice an expired open-app grant and lock.
// - An authentication attempt belongs to the lock generation in which it
//   started. If `lock()` (or expiry-driven relocking) advances the generation
//   while the system prompt is up, the attempt is stale: its result is
//   discarded and `.locked` is returned. A prompt started before a lock can
//   therefore never unlock the app or issue a grant in the new generation,
//   even for purposes that are allowed to authenticate while locked.
// - `isLocked` is the single UI state for app lock and app-switcher / preview
//   covering. Recording is owned elsewhere and must not be stopped by this
//   gate; callers cover previews, not capture.
//
// Grant values contain no private content: only a purpose, timestamps, the
// authorization generation and an opaque nonce. Authentication reasons are
// generic strings, never meeting titles, transcript text, search queries,
// chat content or file names. This type never stores, logs or returns a
// passphrase or authentication context.
//
// Coordinator wiring (later, in SpeechProbe/root view):
// - On cold launch / foreground, require an `openApp` grant before showing
//   library content. Call `lock()` when leaving the foreground or entering the
//   app switcher, unless recording must remain visibly active (cover the UI,
//   do not interrupt capture).
// - Before export, backup, restore, erase or range deletion, require a fresh
//   grant for that exact purpose (`isAuthorized` or `authorize`) and validate
//   again after any `await` before committing the destructive/export step.
//   Visible app-lock-off screens that were never unlocked with `.openApp` use
//   `authorizeSensitiveAction(_:)` for that per-operation device-owner check:
//   it issues the same purpose-bound, generation-bound grant without changing
//   `isLocked` or unlocking the UI.
// - Siri uses `.siriRoute`: authenticate first, then show private response or
//   open the source; while locked, never render answer text before the grant.
// - Because grants are generation-bound, call `lock()` after restore/erase
//   completes so later work re-authorizes against the new library generation.
// - Revised backup policy: the archive can live in iCloud Drive or a CloudKit
//   private record. Its data key is wrapped by a passkey PRF slot (when the
//   AuthenticationServices PRF flow is available) and/or a synced iCloud
//   Keychain recovery slot, with an optional passphrase fallback; see
//   LibraryArchive.swift. Device-owner authentication here remains the
//   app-level authorization gate for backup and restore (and the reliable
//   fallback path); a passkey PRF assertion, when used, is obtained by the
//   coordinator and is never a bypass around `isLocked` or purpose grants.
//
// Test seam: the initializer can inject the clock and the authenticator, so
// the purpose/locking logic can be exercised without prompting the user. The
// default authenticator is the only path that touches LAContext.

/// Why the app is asking for device-owner authentication. Every case is a
/// separate capability; one purpose's grant never authorizes another.
enum PrivacyPurpose: String, CaseIterable, Codable, Hashable, Sendable {
    /// Unlock the app and open the library UI.
    case openApp
    /// Authenticate a Siri handoff before showing an answer or source.
    case siriRoute
    /// Export a user-selected readable copy of the library.
    case export
    /// Create a protected library backup.
    case backup
    /// Decode and adopt a protected backup.
    case restore
    /// Erase the complete local library.
    case erase
    /// Delete one session or a date range.
    case deleteRange

    /// Content-free LocalAuthentication reason. Never interpolate user data.
    var authenticationReason: String {
        switch self {
        case .openApp:
            return "Unlock Hootz"
        case .siriRoute:
            return "Authenticate to open the Hootz answer"
        case .export:
            return "Authenticate to export your library"
        case .backup:
            return "Authenticate to back up your library"
        case .restore:
            return "Authenticate to restore your library"
        case .erase:
            return "Authenticate to erase your library"
        case .deleteRange:
            return "Authenticate to delete conversations"
        }
    }

    /// Only opening the app and an authenticated Siri handoff may be
    /// requested while locked. All library-changing and export purposes
    /// require the app to be unlocked first.
    var mayAuthenticateWhileLocked: Bool {
        switch self {
        case .openApp, .siriRoute:
            return true
        case .export, .backup, .restore, .erase, .deleteRange:
            return false
        }
    }
}

/// Result of one device-owner authentication attempt. Kept deliberately
/// coarse and content-free.
enum PrivacyAuthOutcome: Equatable, Sendable {
    case authenticated
    case cancelled
    case unavailable
    case failed
}

/// Outcome of requesting a purpose grant. `.granted` carries only the opaque,
/// content-free capability; every other case means the caller must not act.
enum PrivacyAuthorizationResult: Equatable, Sendable {
    case granted(PrivacyGrant)
    case cancelled
    case unavailable
    case locked
    case failed
}

/// Short-lived capability for exactly one `PrivacyPurpose` in one
/// authorization generation. Holds no private content: no record IDs, titles,
/// queries, paths, passphrases or authentication context. The initializer is
/// file-private so callers cannot mint a grant without going through
/// `PrivacyGate`.
struct PrivacyGrant: Equatable, Sendable {
    let purpose: PrivacyPurpose
    let issuedAt: Date
    let expiresAt: Date
    let generation: UInt64
    let nonce: UUID

    fileprivate init(
        purpose: PrivacyPurpose,
        issuedAt: Date,
        expiresAt: Date,
        generation: UInt64,
        nonce: UUID = UUID()
    ) {
        self.purpose = purpose
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt
        self.generation = generation
        self.nonce = nonce
    }

    /// Expiry is exclusive: at `expiresAt` the grant is already invalid.
    func isExpired(at now: Date) -> Bool {
        now >= expiresAt
    }
}

/// MainActor device-owner authorization wrapper for Hootz.
@MainActor
final class PrivacyGate: ObservableObject {
    /// True until `authorize(.openApp)` succeeds. Published so the root view
    /// can cover private UI whenever the app leaves the foreground or an
    /// open-app grant expires.
    @Published private(set) var isLocked: Bool = true

    /// Maximum lifetime accepted at initialization. Grants are intentionally
    /// short so a stale grant cannot be used much later in the session.
    nonisolated static let maximumGrantLifetime: TimeInterval = 300
    nonisolated static let defaultGrantLifetime: TimeInterval = 120

    private let grantLifetime: TimeInterval
    private let now: () -> Date
    private let authenticator: @MainActor (String) async -> PrivacyAuthOutcome

    private var grants: [PrivacyPurpose: PrivacyGrant] = [:]
    private var generation: UInt64 = 0
    private var relockTask: Task<Void, Never>?

    /// - Parameters:
    ///   - grantLifetime: Lifetime of every issued grant, clamped to
    ///     1...`maximumGrantLifetime` seconds.
    ///   - now: Clock seam for expiry tests; production uses `Date()`.
    ///   - authenticator: Authentication seam; nil uses `LAContext` with
    ///     `.deviceOwnerAuthentication`. The injected path never changes the
    ///     policy used by the default implementation.
    init(
        grantLifetime: TimeInterval = PrivacyGate.defaultGrantLifetime,
        now: @escaping () -> Date = { Date() },
        authenticator: (@MainActor (String) async -> PrivacyAuthOutcome)? = nil
    ) {
        self.grantLifetime = min(max(grantLifetime, 1), PrivacyGate.maximumGrantLifetime)
        self.now = now
        self.authenticator = authenticator ?? PrivacyGate.deviceOwnerAuthenticator
    }

    /// Requests a grant for exactly `purpose`.
    ///
    /// - Reuses an existing, unexpired grant for the same purpose only.
    /// - Returns `.locked` without prompting for content purposes while
    ///   locked.
    /// - On `.unavailable` or `.failed`, issues nothing and leaves the app
    ///   locked (fail closed).
    /// - `.openApp` success unlocks and starts the automatic relock timer.
    /// - `.siriRoute` may succeed while locked but does not unlock the app.
    /// - An attempt that started in an older lock generation (because
    ///   `lock()` or an expiry-driven relock ran while the system prompt was
    ///   up) returns `.locked` and issues nothing.
    func authorize(_ purpose: PrivacyPurpose) async -> PrivacyAuthorizationResult {
        refreshLockState()

        if let existing = grants[purpose], isGrantValid(existing, for: purpose) {
            return .granted(existing)
        }
        grants.removeValue(forKey: purpose)

        if isLocked && !purpose.mayAuthenticateWhileLocked {
            return .locked
        }

        return await authenticate(purpose, requiringUnlockedApp: true)
    }

    /// Requests device-owner authentication for one sensitive purpose
    /// (`export`, `backup`, `restore`, `erase`, `deleteRange`) without
    /// requiring an open-app unlock first and without changing `isLocked`.
    ///
    /// `authorize(_:)` refuses those purposes while the gate is locked. The
    /// gate starts locked and stays locked when the optional app lock is off,
    /// so a visible, app-lock-off UI still needs a way to request the
    /// per-operation device-owner check. This method prompts for that check
    /// only: it never unlocks the UI, never issues an open-app grant and never
    /// extends the automatic relock timer. Callers must offer the action only
    /// from an already-visible, unlocked screen; while the optional app lock is
    /// engaged the lock screen covers that UI. If `lock()` runs while the
    /// prompt is up, the attempt is stale and `.locked` is returned without
    /// issuing a grant.
    ///
    /// `openApp` and `siriRoute` are not standalone sensitive operations; they
    /// delegate to `authorize(_:)`.
    ///
    /// Unlike `authorize(_:)`, this does not reuse an earlier grant for the
    /// same purpose: every call prompts again and any previous grant for that
    /// purpose is revoked first, so each export, backup or restore action gets
    /// its own device-owner check.
    func authorizeSensitiveAction(_ purpose: PrivacyPurpose) async -> PrivacyAuthorizationResult {
        if purpose.mayAuthenticateWhileLocked {
            return await authorize(purpose)
        }

        refreshLockState()
        grants.removeValue(forKey: purpose)

        return await authenticate(purpose, requiringUnlockedApp: false)
    }

    /// Runs one device-owner authentication attempt and, when it is still in
    /// the current lock generation, issues a purpose-bound grant.
    ///
    /// - Parameter requiringUnlockedApp: `true` for `authorize(_:)`, which
    ///   refuses content purposes while the app-lock state is locked;
    ///   `false` for `authorizeSensitiveAction(_:)`, whose device-owner prompt
    ///   is itself the authorization and leaves `isLocked` unchanged.
    private func authenticate(
        _ purpose: PrivacyPurpose,
        requiringUnlockedApp: Bool
    ) async -> PrivacyAuthorizationResult {
        // Lock generation this authentication attempt belongs to. `lock()`
        // (including the expiry-driven lock from `refreshLockState()`)
        // advances `generation`, making every in-flight attempt from an older
        // generation stale.
        let attemptGeneration = generation

        let outcome = await authenticator(purpose.authenticationReason)

        guard outcome == .authenticated else {
            switch outcome {
            case .cancelled:
                return .cancelled
            case .unavailable:
                return .unavailable
            case .failed:
                return .failed
            case .authenticated:
                // Unreachable because of the guard above; fail closed.
                return .failed
            }
        }

        // The app may have locked while the system prompt was up, and the
        // open-app grant may also have expired while it was up (which locks
        // and advances the generation too). Refresh first, then reject the
        // stale attempt before issuing anything, so an older prompt can never
        // unlock the app or mint a grant in the new generation.
        refreshLockState()
        guard generation == attemptGeneration else {
            return .locked
        }
        if requiringUnlockedApp && isLocked && !purpose.mayAuthenticateWhileLocked {
            return .locked
        }

        // Another authentication for this same purpose may have completed in
        // this generation while the prompt was up (for example two concurrent
        // `openApp` requests). Reuse that valid grant instead of replacing it
        // and invalidating the capability the other caller already holds.
        if let existing = grants[purpose], isGrantValid(existing, for: purpose) {
            return .granted(existing)
        }

        let issueTime = now()
        let grant = PrivacyGrant(
            purpose: purpose,
            issuedAt: issueTime,
            expiresAt: issueTime.addingTimeInterval(grantLifetime),
            generation: generation
        )
        grants[purpose] = grant

        if purpose == .openApp {
            isLocked = false
            scheduleRelock(after: grantLifetime, generation: generation)
        }

        return .granted(grant)
    }

    /// Convenience for the app-unlock flow.
    @discardableResult
    func unlock() async -> PrivacyAuthorizationResult {
        await authorize(.openApp)
    }

    /// Locks the app immediately, revokes all grants and advances the
    /// authorization generation so any grant copied elsewhere is invalid.
    /// Safe to call from scene-phase / background transitions; does not touch
    /// recording.
    func lock() {
        relockTask?.cancel()
        relockTask = nil
        generation &+= 1
        grants.removeAll()
        isLocked = true
    }

    /// Validates a grant for `purpose` right before a sensitive operation.
    /// Also refreshes expiry-based relocking.
    func isAuthorized(_ grant: PrivacyGrant, for purpose: PrivacyPurpose) -> Bool {
        refreshLockState()
        return isGrantValid(grant, for: purpose)
    }

    /// Purges expired grants and relocks when the open-app grant is no longer
    /// valid. UI can call this on foreground/activation; sensitive callers get
    /// it automatically through `isAuthorized` / `authorize`.
    func refreshLockState() {
        let current = now()
        var kept: [PrivacyPurpose: PrivacyGrant] = [:]
        for (purpose, grant) in grants {
            if !grant.isExpired(at: current), grant.generation == generation {
                kept[purpose] = grant
            }
        }
        grants = kept

        if !isLocked, grants[.openApp] == nil {
            lock()
        }
    }

    // MARK: - Private

    private func isGrantValid(_ grant: PrivacyGrant, for purpose: PrivacyPurpose) -> Bool {
        guard grant.purpose == purpose else { return false }
        guard grant.generation == generation else { return false }
        guard !grant.isExpired(at: now()) else { return false }
        guard let current = grants[purpose], current == grant else { return false }
        return true
    }

    private func scheduleRelock(after delay: TimeInterval, generation expectedGeneration: UInt64) {
        relockTask?.cancel()
        let seconds = max(0.05, delay)
        let nanoseconds = UInt64(seconds * 1_000_000_000)
        relockTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: nanoseconds)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            guard let self else { return }
            self.relockIfNeeded(for: expectedGeneration)
        }
    }

    private func relockIfNeeded(for expectedGeneration: UInt64) {
        guard !isLocked, generation == expectedGeneration else { return }
        refreshLockState()
        guard !isLocked, generation == expectedGeneration else { return }
        if let expiry = grants[.openApp]?.expiresAt {
            let remaining = expiry.timeIntervalSince(now())
            if remaining > 0 {
                scheduleRelock(after: remaining, generation: expectedGeneration)
            } else {
                lock()
            }
        } else {
            lock()
        }
    }

    /// Default LocalAuthentication implementation. Always evaluates
    /// `.deviceOwnerAuthentication`; if the device cannot evaluate it, the
    /// outcome is `.unavailable` and the gate fails closed.
    private static func deviceOwnerAuthenticator(_ reason: String) async -> PrivacyAuthOutcome {
        let context = LAContext()
        var evaluationError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &evaluationError) else {
            return .unavailable
        }

        do {
            let success = try await context.evaluatePolicy(
                .deviceOwnerAuthentication,
                localizedReason: reason
            )
            return success ? .authenticated : .failed
        } catch {
            let code = (error as NSError).code
            if let laCode = LAError.Code(rawValue: code) {
                switch laCode {
                case .userCancel, .systemCancel, .appCancel:
                    return .cancelled
                case .passcodeNotSet, .biometryNotAvailable, .biometryNotEnrolled, .notInteractive:
                    return .unavailable
                default:
                    break
                }
            }
            return .failed
        }
    }
}
