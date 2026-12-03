import CmuxDesignSystem
import CmuxDomain
import CmuxFeatureKit
import CmuxPagedList
import SwiftUI

/// The Chiefs tab's root: the account's Chiefs as a Messages-style list, newest activity first.
///
/// The list is paged and windowed (``PagedFeed``): an account with thousands of Chiefs opens as
/// fast as one with three.
public struct ChiefsScreen: View {
    let chiefs: any ChiefRepository
    let open: @MainActor (Chief) -> Void
    @State private var feed: PagedFeed<Chief>
    @State private var failure: UserFacingError?
    @State private var isCreating = false
    @State private var renaming: Chief?
    @State private var newName = ""

    public init(chiefs: any ChiefRepository, open: @escaping @MainActor (Chief) -> Void) {
        self.chiefs = chiefs
        self.open = open
        _feed = State(initialValue: PagedFeed<Chief>(chiefs))
    }

    public var body: some View {
        PagedList(feed.model) { chief in
            ChiefRow(chief: chief)
                .contextMenu { menu(for: chief) }
        } empty: {
            EmptyStateView(
                symbol: "message",
                title: "No Chiefs",
                message: "A Chief runs your work and reports back. Start one to hand it a task.",
                primary: StateAction("New Chief", isLoading: isCreating) { create() }
            )
        }
        .pagedOnSelect { open($0) }
        .pagedSwipeActions { chief in
            [
                PagedListAction("Delete", systemImage: "trash", tint: Palette.danger.color, removesRow: true) {
                    perform { try await chiefs.delete(chief.id) }
                },
                PagedListAction(
                    chief.isMuted ? "Unmute" : "Mute", systemImage: chief.isMuted ? "bell" : "bell.slash",
                    tint: Palette.offline.color
                ) {
                    perform { try await chiefs.setMuted(!chief.isMuted, for: chief.id) }
                },
            ]
        }
        .pagedLabels(loading: "Loading Chiefs…", failure: "Couldn't load Chiefs")
        .pagedRefresh { await feed.refresh() }
        .pagedIdentifier("chiefs.list")
        .background(Palette.bg)
        .navigationTitle("Chiefs")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    create()
                } label: {
                    Image(systemName: "square.and.pencil")
                }
                .disabled(isCreating)
                .accessibilityLabel("New Chief")
                .accessibilityIdentifier("chiefs.new")
            }
        }
        .task { await feed.run() }
        .alert("Rename Chief", isPresented: renameShown) {
            TextField("Name", text: $newName)
            Button("Cancel", role: .cancel) {}
            Button("Rename") {
                guard let chief = renaming else { return }
                let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { return }
                perform { try await chiefs.rename(chief.id, to: name) }
            }
        }
        .alert(failure?.title ?? "", isPresented: failureShown, presenting: failure) { _ in
            Button("OK", role: .cancel) {}
        } message: { failure in
            if let message = failure.message { Text(message) }
        }
    }

    @ViewBuilder
    private func menu(for chief: Chief) -> some View {
        Button("Rename", systemImage: "pencil") {
            newName = chief.name
            renaming = chief
        }
        Button(chief.isMuted ? "Unmute" : "Mute", systemImage: chief.isMuted ? "bell" : "bell.slash") {
            perform { try await chiefs.setMuted(!chief.isMuted, for: chief.id) }
        }
        if chief.isUnread || chief.needsYou {
            Button("Mark as Read", systemImage: "checkmark.circle") {
                Task { await chiefs.markRead(chief.id) }
            }
        }
        Button("Delete", systemImage: "trash", role: .destructive) {
            perform { try await chiefs.delete(chief.id) }
        }
    }

    private var renameShown: Binding<Bool> {
        Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })
    }

    private var failureShown: Binding<Bool> {
        Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })
    }

    /// Creating is instant: no form. The new Chief opens as soon as it exists.
    private func create() {
        guard !isCreating else { return }
        isCreating = true
        Task {
            defer { isCreating = false }
            do throws(UserFacingError) {
                let chief = try await chiefs.create()
                Haptics.send()
                open(chief)
            } catch {
                Haptics.error()
                failure = error
            }
        }
    }

    /// Runs one write and shows its failure. The closure's error is untyped (closures do not infer
    /// a typed throw), so anything that is not the port's own error gets plain words.
    private func perform(_ work: @escaping @MainActor () async throws -> Void) {
        Task {
            do {
                try await work()
            } catch {
                Haptics.error()
                failure = (error as? UserFacingError) ?? UserFacingError(title: "Something went wrong", message: "Try again.")
            }
        }
    }
}

/// One Chief in the list: a gutter mark (needs you, unread or muted), the avatar, then the name
/// with its time, where it lives, and two lines of the last message.
struct ChiefRow: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let chief: Chief

    var body: some View {
        HStack(alignment: .center, spacing: 0) {
            ZStack { gutter }.frame(width: 26)
            Avatar(.mark)
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                    Text(chief.name)
                        .font(chief.isUnread || chief.needsYou ? Typeface.rowTitleStrong : Typeface.rowTitle)
                        .foregroundStyle(Palette.label)
                        .lineLimit(1)
                    Spacer(minLength: Spacing.s)
                    if let lastActivity = chief.lastActivity {
                        Text(RelativeTime.text(for: lastActivity))
                            .font(Typeface.meta)
                            .foregroundStyle(Palette.label2)
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Palette.label3)
                        .accessibilityHidden(true)
                }
                Text(preview)
                    .font(Typeface.rowSubtitle)
                    .foregroundStyle(Palette.label2)
                    .lineLimit(2, reservesSpace: true)
                    .multilineTextAlignment(.leading)
            }
            .padding(.leading, Spacing.m)
        }
        .padding(.trailing, Spacing.l)
        .padding(.vertical, Spacing.s)
        .frame(minHeight: 76)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
        .accessibilityIdentifier("chiefs.row.\(chief.id)")
    }

    @ViewBuilder private var gutter: some View {
        if chief.needsYou {
            StatusDot(.needsYou, size: Sizing.unreadDot)
        } else if chief.isUnread {
            StatusDot(.unread, size: Sizing.unreadDot)
        } else if chief.isMuted {
            Image(systemName: "bell.slash.fill")
                .font(.system(size: 11))
                .foregroundStyle(Palette.label3)
                .accessibilityLabel("Muted")
        }
    }

    private var home: String {
        switch chief.home {
        case .cloud: "Cloud"
        case let .mac(_, name): name
        }
    }

    private var preview: String {
        if chief.isTyping { return "\(home) · Typing…" }
        guard let preview = chief.preview, !preview.isEmpty else { return "\(home) · No messages" }
        return "\(home) · \(preview)"
    }

    private var accessibilityText: String {
        var parts = [chief.name]
        if chief.needsYou { parts.append("Needs you") } else if chief.isUnread { parts.append("\(chief.unreadCount) unread") }
        parts.append(preview)
        return parts.joined(separator: ", ")
    }
}
