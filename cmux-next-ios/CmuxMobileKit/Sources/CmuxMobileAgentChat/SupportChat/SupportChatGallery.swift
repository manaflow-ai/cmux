// DEBUG and Demo builds only: the fixtures are never compiled into Production.
#if DEBUG && os(iOS)
import CmuxMobileDesign
import SwiftUI
import UIKit

/// Every state of the support chat on the real ``SupportChatScreen``, each from a fixed store that
/// never polls or sends (``SupportChatStore/fixed(messages:outbox:offline:phase:attachmentData:client:)``),
/// so each can be captured light and dark without a backend.
///
/// `-cmux-mobile-support-chat-gallery STATE` opens one state as the whole screen (no STATE: the
/// index); `-cmux-mobile-gallery-appearance light|dark` pins the scheme. States: empty, sending,
/// sent, replied, offline, error, attachments.
public struct SupportChatGalleryRoot: View {
    public static let argument = "-cmux-mobile-support-chat-gallery"

    public static var isRequested: Bool { ProcessInfo.processInfo.arguments.contains(argument) }

    let initial: SupportChatFixture?
    let scheme: ColorScheme?

    public init(arguments: [String] = ProcessInfo.processInfo.arguments) {
        func value(after flag: String) -> String? {
            arguments.firstIndex(of: flag).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
        }
        initial = value(after: Self.argument).flatMap(SupportChatFixture.init(rawValue:))
        let look = value(after: "-cmux-mobile-gallery-appearance")
        scheme = look == "dark" ? .dark : look == "light" ? .light : nil
    }

    public var body: some View {
        NavigationStack {
            if let initial {
                SupportChatFixtureHost(fixture: initial)
            } else {
                List(SupportChatFixture.allCases, id: \.self) { fixture in
                    NavigationLink(value: fixture) { Text(verbatim: fixture.rawValue) }
                        .accessibilityIdentifier("supportGallery.row.\(fixture.rawValue)")
                }
                .navigationTitle(Text(verbatim: "Support Chat Gallery"))
                .navigationDestination(for: SupportChatFixture.self) { SupportChatFixtureHost(fixture: $0) }
            }
        }
        .preferredColorScheme(scheme)
    }
}

struct SupportChatFixtureHost: View {
    let fixture: SupportChatFixture
    @State private var store: SupportChatStore

    init(fixture: SupportChatFixture) {
        self.fixture = fixture
        _store = State(initialValue: fixture.store())
    }

    var body: some View {
        SupportChatScreen(store: store)
            .overlay(alignment: .topLeading) {
                Color.clear.frame(width: 1, height: 1)
                    .accessibilityElement()
                    .accessibilityLabel(Text(verbatim: "ready"))
                    .accessibilityIdentifier("supportGallery.ready.\(fixture.rawValue)")
            }
    }
}

/// The support chat's states for screenshots.
public enum SupportChatFixture: String, CaseIterable, Hashable, Sendable {
    case empty, sending, sent, replied, offline, error, attachments

    @MainActor public func store() -> SupportChatStore {
        let client = SupportChatFixtureClient()
        let ask = SupportMessage(id: "m1", clientId: "c1", role: .user,
                                 body: "Hi! The terminal on my iPhone stops scrolling after I rotate the phone. Is that a known issue?",
                                 createdAt: "2026-12-19T09:12:00Z")
        let answer = SupportMessage(id: "m2", role: .support,
                                    body: "Thanks for the report! It's a known one, and a fix ships in the next update. Until then, closing and reopening the tab brings scrolling back.",
                                    createdAt: "2026-12-19T10:40:00Z")
        let thanks = SupportMessage(id: "m3", clientId: "c3", role: .user, body: "That worked, thank you!",
                                    createdAt: "2026-12-19T10:44:00Z")
        let followUp = SupportOutgoing(clientId: "c4", body: "One more: can I pin a workspace to the top of the list?",
                                       createdAt: Date(), state: .sending)
        switch self {
        case .empty:
            return .fixed(messages: [], outbox: [], client: client)
        case .sending:
            return .fixed(messages: [ask, answer], outbox: [followUp], client: client)
        case .sent:
            return .fixed(messages: [ask], outbox: [], client: client)
        case .replied:
            return .fixed(messages: [ask, answer, thanks,
                                     SupportMessage(id: "m4", role: .support, body: "Glad to hear it. Anything else, just write here.",
                                                    createdAt: "2026-12-19T10:46:00Z")],
                          outbox: [], client: client)
        case .offline:
            var queued = followUp
            queued.state = .queued
            return .fixed(messages: [ask, answer], outbox: [queued], offline: true, client: client)
        case .error:
            var failed = followUp
            failed.state = .failed("The message was refused.")
            return .fixed(messages: [ask, answer], outbox: [failed], client: client)
        case .attachments:
            let shot = Self.image(hue: .systemTeal)
            let reply = Self.image(hue: .systemOrange)
            let withFiles = SupportMessage(id: "m5", clientId: "c5", role: .user, body: "Here's a screenshot and the crash report.",
                                           attachments: [SupportAttachment(id: "a1", name: "Screenshot.png", mime: "image/png", size: shot.count),
                                                         SupportAttachment(id: "a2", name: "crash-report.pdf", mime: "application/pdf", size: 184_320)],
                                           createdAt: "2026-12-19T11:02:00Z")
            let annotated = SupportMessage(id: "m6", role: .support, body: "Thanks! Is this the button you mean?",
                                           attachments: [SupportAttachment(id: "a3", name: "annotated.png", mime: "image/png", size: reply.count)],
                                           createdAt: "2026-12-19T11:30:00Z")
            return .fixed(messages: [withFiles, annotated], outbox: [], attachmentData: ["a1": shot, "a3": reply], client: client)
        }
    }

    /// A flat stand-in picture (no real person's screen in a fixture).
    static func image(hue: UIColor) -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: 400, height: 300)).image { context in
            hue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
            UIColor.white.withAlphaComponent(0.35).setFill()
            context.cgContext.fillEllipse(in: CGRect(x: 140, y: 90, width: 120, height: 120))
        }.pngData() ?? Data()
    }
}

/// The fixtures' client: a fixed store never calls it; were it asked, it would answer offline.
struct SupportChatFixtureClient: SupportChatClient {
    func thread(after: String?) async throws -> SupportThreadPage { throw SupportChatFailure.offline }
    func send(_ message: SupportOutgoing) async throws -> SupportMessage { throw SupportChatFailure.offline }
    func attachment(id: String) async throws -> Data { throw SupportChatFailure.offline }
}
#endif
