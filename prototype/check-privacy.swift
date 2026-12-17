import Foundation

// xcrun swiftc -parse-as-library prototype/PrivacyGate.swift \
//   prototype/check-privacy.swift -o /tmp/hootz-check-privacy
// /tmp/hootz-check-privacy
@main
struct CheckPrivacy {
    @MainActor
    static func main() async {
        let prompt = ControlledPrompt()
        var now = Date(timeIntervalSince1970: 100)
        let gate = PrivacyGate(grantLifetime: 10, now: { now }) { _ in
            await prompt.authenticate()
        }

        // A security-sensitive request which suspends before a lock must
        // never succeed in the newer authorization generation.
        let opening = Task { await gate.unlock() }
        await prompt.waitUntilPresented()
        gate.lock()
        prompt.finish()
        let cancelledOpen = await opening.value
        precondition(cancelledOpen == .locked && gate.isLocked)

        let siri = Task { await gate.authorize(.siriRoute) }
        await prompt.waitUntilPresented()
        gate.lock()
        prompt.finish()
        let cancelledSiri = await siri.value
        precondition(cancelledSiri == .locked && gate.isLocked)

        let fresh = Task { await gate.unlock() }
        await prompt.waitUntilPresented()
        prompt.finish()
        guard case .granted(let grant) = await fresh.value else {
            preconditionFailure("A fresh open request should unlock the app.")
        }
        precondition(!gate.isLocked && gate.isAuthorized(grant, for: .openApp))
        precondition(!gate.isAuthorized(grant, for: .export))

        let export = Task { await gate.authorize(.export) }
        await prompt.waitUntilPresented()
        now.addTimeInterval(11)
        prompt.finish()
        let expiredExport = await export.value
        precondition(expiredExport == .locked && gate.isLocked)
        precondition(!gate.isAuthorized(grant, for: .openApp))
        print("Privacy checks passed: stale open/Siri prompts, purpose binding, and expiry during export.")
    }
}

@MainActor
private final class ControlledPrompt {
    private var request: CheckedContinuation<PrivacyAuthOutcome, Never>?
    private var presentation: CheckedContinuation<Void, Never>?

    func authenticate() async -> PrivacyAuthOutcome {
        await withCheckedContinuation { request in
            precondition(self.request == nil)
            self.request = request
            presentation?.resume()
            presentation = nil
        }
    }

    func waitUntilPresented() async {
        guard request == nil else { return }
        await withCheckedContinuation { presentation = $0 }
    }

    func finish() {
        guard let request else { preconditionFailure("No authentication in progress.") }
        self.request = nil
        request.resume(returning: .authenticated)
    }
}
