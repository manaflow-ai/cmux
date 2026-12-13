#if DEBUG
import CmuxConversationCore
import Foundation

/// The demo scenes' Chief with no link to its Mac (`DemoDriver+ChiefNotConnected.swift`).
extension ChiefSession {
    /// Puts this Chief on Mac `mac` with its link down, as the link's coordinator does when the
    /// link drops: offline on that Mac, what is sent waiting for the link. `kept`: the phone keeps
    /// the conversation's newest messages from an earlier run (they show); otherwise it keeps none
    /// (the conversation's place says it is not connected, ``ChiefNotConnected``).
    public func showDemoWithoutMac(mac: String, macName: String?, kept: Bool) {
        if kept {
            let start = Date(timeIntervalSinceNow: -3600)
            let lines: [(mine: Bool, text: String)] = [
                (true, "Which branches still have open pull requests?"),
                (false, "Three: the website's footer, the api-server's rate limits and the notes sync."),
                (true, "Start an agent on the rate limits one and tell me when its tests pass."),
                (false, "Started. I will tell you when its tests pass."),
            ]
            let messages = lines.enumerated().map { index, line in
                ConversationMessage(id: "kept-\(index)", seq: index + 1, clientMessageID: nil,
                                    senderID: line.mine ? identity.meID : identity.chiefID,
                                    sentAt: start.addingTimeInterval(Double(index) * 60), text: line.text,
                                    delivery: line.mine ? .sent : nil)
            }
            transcriptCache?.save("mac:\(mac)", info: identity.info(id: "demo-kept"), meID: identity.meID, messages: messages)
        }
        use(ChiefOfflineBackend(waitsForLink: true))
        status = nil
        // Try Again: a dial that fails after a moment, as with the Mac still away.
        reconnect = { [weak self] in
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                self?.endReconnect()
            }
        }
        self.macName = macName
        // Naming the Mac shows what the phone keeps for it.
        macID = mac
    }
}
#endif
