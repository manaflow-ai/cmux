public import CmuxHomeCore
public import CmuxNextDaemon
public import CmuxNextHomeModel
import Foundation

extension ChiefWelcome {
    /// Meet Chief's greeting becomes the chat's first messages, and the welcome it stands for counts as shown.
    /// - Parameters:
    ///   - texts: Chief's messages, in order.
    ///   - conversation: The Chief conversation.
    ///   - source: Home's local source.
    ///   - connection: The local Chief owner's connection; nil (not connected, or a cloud Chief) keeps nothing.
    ///   - intro: The intro flags; the welcome is marked shown.
    @MainActor
    public static func keepOnboarding(_ texts: [String], in conversation: ConversationID, source: DaemonHomeSource,
                                      connection: DaemonConnection?, intro: ChiefIntroStore) async {
        guard let connection else { return }
        intro.markShown(.welcome, for: conversation)
        await keepOnboarding(texts, in: conversation, source: source, connection: connection)
    }

    /// Stores Meet Chief's greeting as Chief's first messages in `conversation`, so the chat keeps what Chief said
    /// once the person sends their first message (it stands where the old welcome stood, and that welcome never
    /// plays after it). Each message has a fixed client id, so the owner keeps one copy however often this runs.
    /// - Parameters:
    ///   - texts: Chief's messages, in order.
    ///   - conversation: The Chief conversation.
    ///   - source: Home's local source (the fresh page goes to the store through it).
    ///   - connection: The local Chief owner's connection.
    public static func keepOnboarding(_ texts: [String], in conversation: ConversationID, source: DaemonHomeSource,
                                      connection: DaemonConnection) async {
        guard !texts.isEmpty else { return }
        let owner = HomeChiefWelcomeOwner(conversation: conversation, source: source, connection: connection)
        let welcome = ChiefWelcome(conversation: conversation.rawValue, owner: owner, showsTyping: false)
        var beats: [Beat] = []
        for text in texts {
            beats.append(Beat(clientID: "chief-onboarding-\(beats.count)", text: text, quiet: .zero, typing: .zero))
        }
        // A failed import leaves the chat as it was: the person's message still goes.
        try? await owner.importWelcome(welcome.request(beats, now: Date()))
    }
}
