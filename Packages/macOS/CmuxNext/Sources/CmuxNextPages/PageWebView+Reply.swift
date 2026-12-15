import CmuxNextSettings
import Foundation
import os

@MainActor
extension PageWebView {
    func receive(_ message: PageHostMessage, engine: PageHostEngine = .webKit) async -> Any? {
        guard PageHostTrust.isTrusted(message, page: descriptor) else {
            logger.error("page \(self.descriptor.id, privacy: .public) message from an untrusted frame refused: main=\(message.isMainFrame, privacy: .public)")
            return nil
        }
        // A Chromium envelope arrives converted off the main actor. A WebKit one is converted here: `handle` must
        // start in the order the page posted, and `message.body` is a non-Sendable WebKit object graph.
        guard let body = message.json ?? JSONValue(foundation: message.body) else { return nil }
        overlayStartSpoke()
        let started = ProcessInfo.processInfo.systemUptime
        let reply = await router.handle(body)
        let handled = ProcessInfo.processInfo.systemUptime
        defer { Self.noteSlowReply(body, page: descriptor.id, started: started, handled: handled, logger: logger) }
        // The reply reaches the page after the events sent before it and before the events sent
        // after it (a subscribe's reply names the sub its first events use). A gate holds the
        // script FIFO here while those earlier events drain and a large reply converts off main.
        let large = !reply.isNull && !reply.fits(PageScriptPipeline.inlineBudget)
        let gate = scripts.gate(always: large)
        await gate?.reached()
        if large, engine == .cef {
            // Chromium holds the FIFO through the last piece so a push cannot overtake the reply.
            return ChromiumPageReply(value: reply, gate: gate)
        }
        defer { gate?.open() }
        if reply.isNull { return nil }
        guard large else { return reply.foundationObject }
        return await PageReplyObject.convert(reply).object
    }

    /// A page message whose reply took over a second: its op, the router's time and the time the
    /// reply then waited for the page's script FIFO (a reply the page never gets looks the same
    /// from the page as a call the host never answered).
    private static func noteSlowReply(_ body: JSONValue, page: String, started: TimeInterval, handled: TimeInterval, logger: Logger) {
        let done = ProcessInfo.processInfo.systemUptime
        guard done - started > 1 else { return }
        let op = body["op"]?.stringValue ?? body["t"]?.stringValue ?? "?"
        logger.info("page \(page, privacy: .public) \(op, privacy: .public): handled in \(Int((handled - started) * 1000)) ms, replied after \(Int((done - started) * 1000)) ms")
    }
}
