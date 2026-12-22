import CmuxNextWakeups
import Foundation
import os

extension ChromiumPageHostBridge {
    /// How many times the sender check is tried before its message is dropped.
    nonisolated static let senderTries = 3

    /// The sender of the messages of execution context `context`: kept from its first answer, else
    /// asked of the context (one ask at a time per context). Nil when no try answered.
    func sender(of context: Int) async -> ChromiumPageHostWire.Sender? {
        if case .resolved(let found) = await lookupSender(of: context, arrivalEpoch: senderEpoch) { return found }
        return nil
    }

    /// The sender of a message the page sends once and never again (`cmuxPagePainted`, input readiness):
    /// asked again for ``fireAndForgetRounds`` more rounds unless the sender's context was replaced by a navigation.
    func sender(of context: Int, keepsAsking: Bool) async -> ChromiumPageHostWire.Sender? {
        if case .resolved(let found) = await lookupSender(of: context, keepsAsking: keepsAsking, arrivalEpoch: senderEpoch) { return found }
        return nil
    }

    func lookupSender(of context: Int, keepsAsking: Bool, arrivalEpoch: Int) async -> SenderLookup {
        let first = await lookupSender(of: context, arrivalEpoch: arrivalEpoch)
        if case .resolved = first { return first }
        if case .contextReplaced = first { return .contextReplaced }
        guard keepsAsking else { return .failed }
        var backoff = fireAndForgetBackoff
        for _ in 0..<fireAndForgetRounds {
            do { try await backoff.wait(owner: "page-host.sender-check") } catch { return .failed }
            guard page != nil else { return .failed }
            let next = await lookupSender(of: context, arrivalEpoch: arrivalEpoch)
            if case .resolved = next { return next }
            if case .contextReplaced = next { return .contextReplaced }
        }
        return .failed
    }

    func lookupSender(of context: Int, arrivalEpoch: Int) async -> SenderLookup {
        if let known = senders[context] { return .resolved(known) }
        if let out = senderAsks[context] { return await out.value }
        let epoch = senderEpoch
        // task-owner: one context's sender ask; bounded by senderTries DevTools calls, each bounded
        // by the DevTools call deadline, and dropped with the context's document (forgetSenders)
        let ask = Task { [weak self] in await self?.askSender(of: context, arrivalEpoch: arrivalEpoch) ?? .failed }
        senderAsks[context] = ask
        let result = await ask.value
        guard epoch == senderEpoch else { return result }
        senderAsks[context] = nil
        if case .resolved(let sender) = result { senders[context] = sender }
        return result
    }

    nonisolated private static func isMissingContext(_ text: String) -> Bool {
        text.contains("Cannot find context with specified id")
    }

    /// The sender check of `context`, ``senderTries`` times at most (20 then 80 ms apart). When a frame navigated
    /// or committed since the call arrived and V8 reports `Cannot find context with specified id`, the message
    /// belonged to the replaced document (such as initial `about:blank` before the first load) and stops at once.
    private func askSender(of context: Int, arrivalEpoch: Int) async -> SenderLookup {
        var backoff = Backoff(initial: .milliseconds(20), maximum: .milliseconds(80), multiplier: 4, jitter: 0)
        var failure = "the page is gone"
        for attempt in 0..<Self.senderTries {
            if attempt > 0 {
                // concurrency-allow: Backoff.wait is an async sleep after a failed sender check, not a blocking wait.
                do { try await backoff.wait(owner: "page-host.sender-check") } catch { return .failed }
                if self.senderEpoch != arrivalEpoch, Self.isMissingContext(failure) { return .contextReplaced }
            }
            guard let page else { break }
            do {
                let json = try await page.devTools("Runtime.evaluate", params: [
                    "expression": ChromiumPageHostWire.senderExpression,
                    "contextId": context, "returnByValue": true, "silent": true,
                ])
                if let sender = ChromiumPageHostWire.Sender(evaluation: json) { return .resolved(sender) }
                if Self.isMissingContext(json), self.senderEpoch != arrivalEpoch { return .contextReplaced }
                failure = Self.isMissingContext(json) ? "Cannot find context with specified id" : "an unreadable answer (\(json.utf8.count) bytes)"
            } catch {
                failure = String(describing: error)
                if Self.isMissingContext(failure), self.senderEpoch != arrivalEpoch { return .contextReplaced }
            }
        }
        if Self.isMissingContext(failure), self.senderEpoch != arrivalEpoch { return .contextReplaced }
        logger.error("page host sender check of context \(context) failed \(Self.senderTries) times: \(failure, privacy: .public)")
        return .failed
    }
}
