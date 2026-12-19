#if os(iOS)
import CmuxMobileDesign
import CmuxSpinner
import SwiftUI
import UIKit

/// The in-app support chat (developer switch `support.chat`): a conversation with the cmux team.
/// The person's messages on the right, "cmux Support" on the left; replies arrive by polling while
/// the screen shows and at once on a `support_reply` push. Messages sent offline wait in the outbox
/// and go when the service answers again.
public struct SupportChatScreen: View {
    let store: SupportChatStore
    @State private var draft = ""
    @State private var attachments: [SupportOutgoingAttachment] = []
    @State private var focused = false
    @State private var notice: String?
    @Environment(\.scenePhase) private var scenePhase

    public init(store: SupportChatStore) {
        self.store = store
    }

    public var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 4) {
                    let rows = store.rows
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                        SupportBubbleRow(store: store, row: row,
                                         startsRun: index == 0 || rows[index - 1].isUser != row.isUser,
                                         isLast: index == rows.count - 1)
                            .id(row.id)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .defaultScrollAnchor(.bottom)
            // The empty chat's intro (or the first load), centred in the room the composer leaves.
            .overlay {
                if store.phase == .disabled {
                    SupportChatIntro(disabled: true)
                } else if store.isEmpty, store.phase == .ready {
                    SupportChatIntro(disabled: false)
                } else if store.isEmpty {
                    CmuxSpinner(role: .page)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: store.rows.last?.id) { _, last in
                guard let last else { return }
                withAnimation(.cmuxMobileSmooth.unlessReduceMotion) { proxy.scrollTo(last, anchor: .bottom) }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if store.isOffline { SupportOfflineBanner().transition(.move(edge: .top).combined(with: .opacity)) }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 6) {
                if let notice {
                    Text(notice)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                        .accessibilityIdentifier("supportChat.notice")
                }
                SupportChatComposer(text: $draft, attachments: $attachments, focused: $focused,
                                    enabled: store.phase != .disabled, send: send, refuse: { notice = $0 })
            }
            .padding(.bottom, 8)
        }
        .animation(.cmuxMobileSmooth.unlessReduceMotion, value: store.isOffline)
        .background(Color.cmuxMobileBackground.ignoresSafeArea())
        .navigationTitle(SupportChatCopy.title)
        .navigationBarTitleDisplayMode(.inline)
        .task { await store.run() }
        .onReceive(NotificationCenter.default.publisher(for: SupportChatStore.replyNotification)) { _ in
            Task { await store.refresh() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await store.refresh() } }
        }
        .accessibilityIdentifier("supportChat.screen")
    }

    private func send() {
        let body = draft
        let files = attachments
        draft = ""
        attachments = []
        notice = nil
        Task { await store.send(body: body, attachments: files) }
    }
}

/// The empty chat: who answers and when; no phone number or address.
struct SupportChatIntro: View {
    let disabled: Bool

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: disabled ? "bubble.left.and.exclamationmark.bubble.right" : "bubble.left.and.text.bubble.right")
                .font(.system(size: 40, weight: .regular))
                .foregroundStyle(Color.cmuxMobileAccent)
                .accessibilityHidden(true)
            if disabled {
                Text(SupportChatCopy.disabled)
                    .font(.body)
                    .foregroundStyle(.secondary)
            } else {
                Text(SupportChatCopy.introTitle)
                    .font(.title3.weight(.semibold))
                Text(SupportChatCopy.introBody)
                    .font(.body)
                    .foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: 320)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(disabled ? "supportChat.disabled" : "supportChat.intro")
    }
}

/// Under the navigation bar while the service can't be reached.
struct SupportOfflineBanner: View {
    var body: some View {
        Label(SupportChatCopy.offline, systemImage: "wifi.slash")
            .font(.footnote.weight(.medium))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .padding(.horizontal, 16)
            .background(Color.cmuxMobileSurfaceRaised)
            .accessibilityIdentifier("supportChat.offline")
    }
}

/// One message: its attachments, its text bubble, and for the person's own, how it is doing.
struct SupportBubbleRow: View {
    let store: SupportChatStore
    let row: SupportChatStore.Row
    /// The first of a run from the same side: support's run is named.
    let startsRun: Bool
    let isLast: Bool

    var body: some View {
        HStack(alignment: .bottom, spacing: 0) {
            if row.isUser { Spacer(minLength: 56) }
            VStack(alignment: row.isUser ? .trailing : .leading, spacing: 4) {
                if !row.isUser, startsRun {
                    Text(SupportChatCopy.supportName)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.leading, 12)
                }
                attachmentViews
                if !text.isEmpty { bubble }
                status
            }
            .opacity(pendingState == .sending ? 0.7 : 1)
            if !row.isUser { Spacer(minLength: 56) }
        }
        .padding(.top, startsRun ? 10 : 0)
        .accessibilityElement(children: .contain)
    }

    private var text: String {
        switch row {
        case .delivered(let message): message.body
        case .pending(let item): item.body
        }
    }

    private var pendingState: SupportOutgoing.State? {
        if case .pending(let item) = row { return item.state }
        return nil
    }

    private var bubble: some View {
        Text(text)
            .font(.body)
            .textSelection(.enabled)
            .foregroundStyle(row.isUser ? Color.cmuxMobileOnAccent : Color.primary)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(row.isUser ? Color.cmuxMobileAccent : Color.cmuxMobileBubble,
                        in: .rect(cornerRadius: 20, style: .continuous))
            .accessibilityIdentifier(row.isUser ? "supportChat.bubble.user" : "supportChat.bubble.support")
    }

    @ViewBuilder private var attachmentViews: some View {
        switch row {
        case .delivered(let message):
            ForEach(message.attachments) { attachment in
                SupportAttachmentView(name: attachment.name, size: attachment.size, isImage: attachment.isImage,
                                      data: store.attachmentData[attachment.id], isUser: row.isUser)
                    .task { if attachment.isImage { await store.loadAttachment(attachment.id) } }
            }
        case .pending(let item):
            ForEach(item.attachments) { attachment in
                SupportAttachmentView(name: attachment.name, size: attachment.data.count, isImage: attachment.isImage,
                                      data: attachment.data, isUser: true)
            }
        }
    }

    @ViewBuilder private var status: some View {
        switch row {
        case .pending(let item):
            switch item.state {
            case .sending:
                HStack(spacing: 6) {
                    CmuxSpinner(role: .button).controlSize(.mini)
                    Text(SupportChatCopy.sending)
                }
                .statusLine()
                .accessibilityIdentifier("supportChat.status.sending")
            case .queued:
                Label(SupportChatCopy.queued, systemImage: "clock")
                    .statusLine()
                    .accessibilityIdentifier("supportChat.status.queued")
            case .failed(let reason):
                HStack(spacing: 8) {
                    Label(SupportChatCopy.notDelivered, systemImage: "exclamationmark.circle.fill")
                        .foregroundStyle(Color.cmuxMobileDanger)
                        .accessibilityHint(Text(verbatim: reason))
                    Button(SupportChatCopy.retry) { Task { await store.retry(item.clientId) } }
                        .font(.caption.weight(.semibold))
                        .accessibilityIdentifier("supportChat.retry")
                }
                .statusLine()
                .contextMenu {
                    Button(SupportChatCopy.retry, systemImage: "arrow.clockwise") { Task { await store.retry(item.clientId) } }
                    Button(SupportChatCopy.delete, systemImage: "trash", role: .destructive) { store.discard(item.clientId) }
                }
                .accessibilityIdentifier("supportChat.status.failed")
            }
        case .delivered(let message):
            if isLast, message.role == .user {
                Text(SupportChatCopy.sent).statusLine().accessibilityIdentifier("supportChat.status.sent")
            }
        }
    }
}

private extension View {
    func statusLine() -> some View {
        font(.caption).foregroundStyle(.secondary).padding(.horizontal, 6)
    }
}

/// A photo as a thumbnail, any other file (a PDF) as a chip with its name and size.
struct SupportAttachmentView: View {
    let name: String
    let size: Int
    let isImage: Bool
    let data: Data?
    let isUser: Bool

    var body: some View {
        if isImage {
            Group {
                if let data, let image = UIImage(data: data) {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    Color.cmuxMobileFill.overlay { CmuxSpinner(role: .page) }
                }
            }
            .frame(width: 200, height: 150)
            .clipShape(.rect(cornerRadius: 16, style: .continuous))
            .accessibilityLabel(Text(verbatim: name))
            .accessibilityIdentifier("supportChat.attachment.image")
        } else {
            HStack(spacing: 10) {
                Image(systemName: name.lowercased().hasSuffix(".pdf") ? "doc.richtext" : "doc")
                    .font(.title3)
                    .foregroundStyle(Color.cmuxMobileAccent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: name).font(.subheadline.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    Text(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: 240, alignment: .leading)
            .background(Color.cmuxMobileCard, in: .rect(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.cmuxMobileFillSelected, lineWidth: 0.5))
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("supportChat.attachment.file")
        }
    }
}
#endif
