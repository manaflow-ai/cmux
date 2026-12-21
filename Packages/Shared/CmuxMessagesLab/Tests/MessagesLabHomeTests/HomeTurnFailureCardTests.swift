import AppKit
@testable import CmuxHomeCore
import CmuxHomeRender
import Foundation
import Testing
@testable import MessagesLabHome

/// A Chief turn that failed posts `(turn failed on claude: fetch failed)` to the conversation (every
/// bridge reads that text). Home draws it as an error card in plain words, not the raw line
/// (Lawrence 2026-11-07: "we need better error messages in the chat ui itself"): what happened,
/// and the raw words one click away.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1))) struct HomeTurnFailureCardTests {
    static let kind = "cmux.turnFailure"

    /// The shown message the Chief posted under `key`.
    func shown(_ key: IdempotencyKey, in rig: HomeChatRig) throws -> MessagesLabHome.Message {
        let item = try #require(rig.store.transcript(for: HomeChatRig.conversation).first { $0.key == key })
        let id = HomeMapping.id(item, aliases: rig.view.projection.aliases)
        return try #require(rig.view.controller.store?.state.conversation.messages.first { $0.id == id })
    }

    func texts(_ message: MessagesLabHome.Message) -> [String] {
        message.parts.compactMap { if case let .text(t, _) = $0 { t } else { nil } }
    }

    /// What the card says, as its provider reads it out (copy, accessibility).
    func card(_ message: MessagesLabHome.Message) -> String? {
        for part in message.parts {
            if case .custom(let custom) = part, custom.kind == Self.kind {
                return CustomRows.provider(Self.kind)?.plainText(custom)
            }
        }
        return nil
    }

    @Test(arguments: [
        ("(turn failed on claude: fetch failed)", "The Chief couldn't reach its model."),
        ("(turn failed: You've hit your weekly limit · resets Oct 25 at 9pm)", "The Chief reached its usage limit."),
        ("(turn failed on codex (fallback for claude): Internal error)", "The model service had a problem."),
        ("(turn failed: acp handshake: unexpected frame 0x1f)", "The Chief's reply failed."),
        // A fresh Mac with no Claude sign-in: acpmux's words, cut before Claude's "Not logged in" (persona walk, 2026-11-25).
        ("(turn failed on claude: Claude is not signed in here. This agent found no sign-in (Claude home ~/.claude). Your terminal has no Claude sign-in either. Click Sign in (or run `claude auth login` in a terminal), or set ANTHROPIC_API_KEY (or ANTHR)", "The Chief's agent is signed out."),
    ])
    func aFailedTurnIsAPlainWordsCardNotTheRawLine(text: String, title: String) async throws {
        let rig = try await HomeChatRig(history: 1)
        defer { rig.stop() }
        let key = IdempotencyKey("turn-failure-\(UUID().uuidString)")
        #expect(await rig.post(text, key: key))
        rig.frame()
        let message = try shown(key, in: rig)
        #expect(!texts(message).joined().contains("(turn failed"), "the raw line is not the bubble")
        let words = try #require(card(message))
        #expect(words.hasPrefix(title))
        #expect(words.contains(String(text.dropFirst().dropLast())), "the raw words stay with the card")
    }

    @Test func whatTheChiefSaidBeforeItFailedStaysItsBubble() async throws {
        let rig = try await HomeChatRig(history: 1)
        defer { rig.stop() }
        let key = IdempotencyKey("turn-failure-\(UUID().uuidString)")
        #expect(await rig.post("Let me check the build.\n\n(turn failed on claude: fetch failed)", key: key))
        rig.frame()
        let message = try shown(key, in: rig)
        #expect(texts(message) == ["Let me check the build."])
        #expect(card(message)?.hasPrefix("The Chief couldn't reach its model.") == true)
    }

    @Test func aPersonsMessageThatQuotesAFailureStaysText() async throws {
        let rig = try await HomeChatRig(history: 1)
        defer { rig.stop() }
        #expect(await rig.send("\(HomeChatRig.tag) why did it say (turn failed: fetch failed)") == nil)
        rig.frame()
        #expect(rig.bubbles().last?.contains("(turn failed: fetch failed)") == true)
    }

    func payload(_ message: MessagesLabHome.Message) -> (HomeTurnFailureRowProvider.Payload, MessagesLabHome.PartRef)? {
        for (index, part) in message.parts.enumerated() {
            if case .custom(let custom) = part, let card = HomeTurnFailureRowProvider.payload(custom) {
                return (card, MessagesLabHome.PartRef(messageId: message.id, partIndex: index))
            }
        }
        return nil
    }

    @Test func retryAnswersThePersonsMessageAgainAndDetailsAndCopyShowTheRawLine() async throws {
        let rig = try await HomeChatRig(history: 1)
        defer { rig.stop() }
        var retried: [MessageID] = []
        rig.view.onChiefRetry = { retried.append($0) }
        var copied: [String] = []
        rig.view.projection.copyText = { copied.append($0) }
        let asked = "\(HomeChatRig.tag) is the build green?"
        #expect(await rig.send(asked) == nil)
        let key = IdempotencyKey("turn-failure-\(UUID().uuidString)")
        #expect(await rig.post("(turn failed on claude: fetch failed)", key: key))
        rig.view.projection.refresh()
        rig.frame()
        let (card, ref) = try #require(payload(try shown(key, in: rig)))
        #expect(card.local == .init(open: false, copied: false, retry: true, signIn: false))
        #expect(HomeTurnFailureRowProvider.titles(card).map(\.1) == ["Retry", "Copy error", "Details"])
        let closed = HomeTurnFailureRowProvider.layout(card, width: 400).size.height

        rig.view.projection.turnFailureAction(ref, .details)
        let (opened, _) = try #require(payload(try shown(key, in: rig)))
        #expect(opened.local.open)
        #expect(HomeTurnFailureRowProvider.layout(opened, width: 400).size.height > closed, "Details adds the raw line")
        #expect(HomeTurnFailureRowProvider.layout(opened, width: 400).detail?.text == "turn failed on claude: fetch failed")

        rig.view.projection.turnFailureAction(ref, .copy)
        #expect(copied == ["turn failed on claude: fetch failed"])
        #expect(try #require(payload(try shown(key, in: rig))).0.local.copied)

        rig.view.projection.turnFailureAction(ref, .retry)
        let person = try #require(rig.store.transcript(for: HomeChatRig.conversation).last { $0.plainText == asked })
        #expect(retried == [try #require(person.messageID)])
    }

    @Test func retryFollowsTheExplicitQuestionAcrossAnAgentReport() async throws {
        let rig = try await HomeChatRig(history: 1)
        defer { rig.stop() }
        var retried: [MessageID] = []
        rig.view.onChiefRetry = { retried.append($0) }
        let conversation = HomeChatRig.conversation
        let asked = "\(HomeChatRig.tag) did the tests pass?"
        #expect(await rig.send(asked) == nil)
        await HomeChatRig.until { rig.store.transcript(for: conversation).contains { $0.plainText == asked && $0.messageID != nil } }
        let question = try #require(rig.store.transcript(for: conversation).first { $0.plainText == asked }?.messageID)
        let reportKey = IdempotencyKey("agent~basil~result~~n1")
        let posted = await rig.source.post("[from Basil] finished", from: rig.me, in: conversation, key: reportKey)
        #expect(posted != nil)
        await HomeChatRig.until { rig.store.transcript(for: conversation).contains { $0.key == reportKey && $0.messageID != nil } }
        let report = try #require(rig.store.transcript(for: conversation).first { $0.key == reportKey }?.messageID)
        let failure = [MessagePart.text("(turn failed on claude: fetch failed)")]
        let key = IdempotencyKey("failed-question")
        #expect(await rig.post(failure, key: key, threadRoot: question))
        rig.view.projection.refresh()
        rig.frame()
        let (card, ref) = try #require(payload(try shown(key, in: rig)))
        #expect(card.local.retry)
        rig.view.projection.turnFailureAction(ref, .retry)
        #expect(retried == [question])

        // A failure answering the report must not retry the person's newer message.
        let later = "\(HomeChatRig.tag) check again"
        #expect(await rig.send(later) == nil)
        await HomeChatRig.until { rig.store.transcript(for: conversation).contains { $0.plainText == later && $0.messageID != nil } }
        let other = IdempotencyKey("failed-report")
        #expect(await rig.post(failure, key: other, threadRoot: report))
        rig.view.projection.refresh()
        rig.frame()
        let (otherCard, otherRef) = try #require(payload(try shown(other, in: rig)))
        #expect(!otherCard.local.retry)
        rig.view.projection.turnFailureAction(otherRef, .retry)
        #expect(retried == [question])
    }

    @Test func withNoRetryWiredTheCardOffersNoRetry() async throws {
        let rig = try await HomeChatRig(history: 1)
        defer { rig.stop() }
        let key = IdempotencyKey("turn-failure-\(UUID().uuidString)")
        #expect(await rig.post("(turn failed: fetch failed)", key: key))
        rig.view.projection.refresh()
        rig.frame()
        let (card, _) = try #require(payload(try shown(key, in: rig)))
        #expect(!card.local.retry)
        #expect(HomeTurnFailureRowProvider.titles(card).map(\.1) == ["Copy error", "Details"])
    }

    /// A signed-out Chief's card offers Sign in, which runs the agent's own login in a terminal tab
    /// (the host's `accounts.reauthenticate`), so a person never has to type `claude auth login`
    /// themselves (P0 walk 2026-11-26, defect 2). Other failures, and a host with no sign-in, offer none.
    @Test func aSignedOutChiefsCardOffersSignInThatSignsInItsAgent() async throws {
        let rig = try await HomeChatRig(history: 1)
        defer { rig.stop() }
        var signedIn: [String] = []
        rig.view.onChiefSignIn = { signedIn.append($0) }
        let signedOut = IdempotencyKey("turn-failure-\(UUID().uuidString)")
        #expect(await rig.post("(turn failed on claude: Claude is not signed in here. This agent found no sign-in.)", key: signedOut))
        let network = IdempotencyKey("turn-failure-\(UUID().uuidString)")
        #expect(await rig.post("(turn failed on claude: fetch failed)", key: network))
        rig.view.projection.refresh()
        rig.frame()
        let (card, ref) = try #require(payload(try shown(signedOut, in: rig)))
        #expect(card.local.signIn)
        #expect(HomeTurnFailureRowProvider.titles(card).map(\.1).first == "Sign in")
        let (other, _) = try #require(payload(try shown(network, in: rig)))
        #expect(!other.local.signIn, "only a sign-in failure offers Sign in")
        rig.view.projection.turnFailureAction(ref, .signIn)
        #expect(signedIn == ["claude"])
        #expect(HomeTurnFailure.agent("turn failed on codex (fallback for claude): unauthorized") == "codex")
        #expect(HomeTurnFailure.agent("turn failed: unauthorized") == "claude")

        rig.view.onChiefSignIn = nil
        rig.frame()
        #expect(try #require(payload(try shown(signedOut, in: rig))).0.local.signIn == false, "no host sign-in, no button")
    }

    /// Sign in keys on the failure's signed-out flag, not the card's title: the title is a localized
    /// sentence, so comparing it would drop Sign in in any language whose wording differs, or after
    /// any copy edit. A limit that mentions sign-in is still a limit.
    @Test func signInKeysOnTheSignedOutFlagNotTheLocalizedTitle() throws {
        let out = try #require(HomeTurnFailure(text: "(turn failed on claude: Claude is not signed in here.)"))
        #expect(out.signedOut)
        #expect(try #require(HomeTurnFailure(text: "(turn failed on claude: fetch failed)")).signedOut == false)
        #expect(try #require(HomeTurnFailure(text: "(turn failed: You've hit your weekly limit, log in again after it resets)")).signedOut == false)

        let renamed = HomeTurnFailureRowProvider.Payload(title: "Der Agent ist abgemeldet.", detail: out.detail, local: .init(), signedOut: true)
        let part = try #require(HomeTurnFailureRowProvider.custom(renamed))
        #expect(try #require(HomeTurnFailureRowProvider.payload(part)).signedOut, "the flag round-trips whatever the title says")

        let stored = #"{"detail":"turn failed: x","local":{"copied":false,"open":false,"retry":false,"signIn":false},"title":"t"}"#
        let old = try JSONDecoder().decode(HomeTurnFailureRowProvider.Payload.self, from: Data(stored.utf8))
        #expect(old.signedOut == false, "a card stored before the flag still decodes")
    }

    /// Claude Code's expired OAuth session ("Failed to authenticate: OAuth session expired and
    /// could not be refreshed") must show an expired sign-in card with a Sign in action, never
    /// the generic "The Chief's reply failed." card without one.
    @Test func anExpiredOAuthSessionShowsASignInPromptNotAGenericFailure() async throws {
        let rig = try await HomeChatRig(history: 1)
        defer { rig.stop() }
        var signedIn: [String] = []
        rig.view.onChiefSignIn = { signedIn.append($0) }
        let key = IdempotencyKey("turn-failure-\(UUID().uuidString)")
        #expect(await rig.post(
            "(turn failed on claude: Failed to authenticate: OAuth session expired and could not be refreshed)",
            key: key
        ))
        rig.view.projection.refresh()
        rig.frame()
        let (card, ref) = try #require(payload(try shown(key, in: rig)))
        #expect(card.signedOut)
        #expect(card.expired)
        #expect(card.local.signIn)
        #expect(card.title == "The Chief's agent sign-in expired.")
        #expect(HomeTurnFailureRowProvider.titles(card).first?.0 == .signIn)
        #expect(HomeTurnFailureRowProvider.titles(card).first?.1 == "Sign in again")
        rig.view.projection.turnFailureAction(ref, .signIn)
        #expect(signedIn == ["claude"])
        #expect(HomeTurnFailure.agent("turn failed on claude-sr: Failed to authenticate: OAuth session expired") == "claude")
        #expect(try #require(HomeTurnFailure(text: "(turn failed on claude: HTTP 503: Failed to authenticate: OAuth session expired)")).signedOut == false)
        // MCP tool OAuth failures must not be misclassified as Chief's agent being signed out.
        let mcpOAuth = try #require(HomeTurnFailure(text: "(turn failed on claude: MCP server linear requires OAuth consent)"))
        #expect(!mcpOAuth.signedOut)
        #expect(!mcpOAuth.expired)

        let narrow = HomeTurnFailureRowProvider.layout(card, width: 180)
        #expect(narrow.buttons.allSatisfy { $0.2.maxX <= narrow.size.width }, "buttons wrap instead of clipping on narrow cards")
    }
}
