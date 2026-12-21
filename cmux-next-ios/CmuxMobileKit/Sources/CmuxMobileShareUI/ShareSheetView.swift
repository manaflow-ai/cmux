#if canImport(UIKit)
import CmuxMobileShare
import CmuxSpinner
import SwiftUI

/// The Share extension's sheet: what was shared, an optional message, and where it goes (Chief,
/// an agent's chat or a terminal), in the system's own type and colors (light and dark).
public struct ShareSheetView: View {
    @Bindable var model: ShareSheetModel
    @FocusState private var messageFocused: Bool

    public init(model: ShareSheetModel) {
        self.model = model
    }

    public var body: some View {
        NavigationStack {
            content
                .background(Color(.systemGroupedBackground))
                .navigationTitle(ShareStrings.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(ShareStrings.cancel) { model.cancel() }
                            .accessibilityIdentifier("share.cancel")
                    }
                    ToolbarItem(placement: .confirmationAction) { sendButton }
                }
        }
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .handedOff(opened: false):
            ShareEmptyState(symbol: "tray.and.arrow.down", title: ShareStrings.handedOffTitle, message: ShareStrings.handedOffMessage,
                            action: ShareStrings.done) { model.cancel() }
        default:
            if model.availability == .ready {
                form
            } else {
                unavailable
            }
        }
    }

    @ViewBuilder private var unavailable: some View {
        switch model.availability {
        case .signedOut:
            ShareEmptyState(symbol: "person.crop.circle", title: ShareStrings.signedOutTitle, message: ShareStrings.signedOutMessage,
                            action: ShareStrings.openCmux) { Task { await model.openCmux() } }
        case .noMac:
            ShareEmptyState(symbol: "laptopcomputer", title: ShareStrings.noMacTitle, message: ShareStrings.noMacMessage,
                            action: ShareStrings.openCmux) { Task { await model.openCmux() } }
        case .notOpenedYet:
            ShareEmptyState(symbol: "arrow.up.forward.app", title: ShareStrings.notOpenedTitle, message: ShareStrings.notOpenedMessage,
                            action: ShareStrings.openCmux) { Task { await model.openCmux() } }
        case .unsupportedBuild:
            ShareEmptyState(symbol: "exclamationmark.triangle", title: ShareStrings.unsupportedTitle,
                            message: ShareStrings.unsupportedMessage, action: ShareStrings.done) { model.cancel() }
        case .ready:
            EmptyView()
        }
    }

    private var sendButton: some View {
        Button {
            messageFocused = false
            Task { await model.send() }
        } label: {
            if model.phase == .sending {
                CmuxSpinner(.inline)
            } else {
                Text(ShareStrings.send).fontWeight(.semibold)
            }
        }
        .disabled(!model.canSend)
        .accessibilityIdentifier("share.send")
    }

    private var form: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if !model.items.isEmpty {
                    ShareAttachmentStrip(model: model)
                }
                messageField
                // visible-only: at most three notices, one per kind.
                ForEach(model.notices, id: \.self) { notice in
                    ShareNoticeRow(notice: notice)
                }
                if case .failed(let message) = model.phase {
                    ShareNoticeRow(text: message, symbol: "exclamationmark.circle.fill", tint: .red)
                }
                ShareDestinationPicker(model: model)
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private var messageField: some View {
        TextField(ShareStrings.messagePlaceholder, text: $model.text, axis: .vertical)
            .lineLimit(1...6)
            .font(.body)
            .focused($messageFocused)
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .accessibilityIdentifier("share.message")
    }
}

/// The shared items, as thumbnails in a row, each removable, with a count and size under them.
struct ShareAttachmentStrip: View {
    let model: ShareSheetModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    // visible-only: the extension takes at most ShareLimits.maxItems (20) items.
                    ForEach(model.items) { item in
                        ShareThumbnail(item: item) { withAnimation(.snappy) { model.remove(item) } }
                    }
                }
                .padding(.vertical, 4)
            }
            Text(model.summary)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("share.summary")
        }
    }
}

struct ShareThumbnail: View {
    let item: ShareSheetItem
    let remove: () -> Void
    static let side: CGFloat = 76

    var body: some View {
        ZStack(alignment: .topTrailing) {
            tile
                .frame(width: Self.side, height: Self.side)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
            Button(action: remove) {
                Image(systemName: "xmark.circle.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, Color.black.opacity(0.55))
                    .font(.system(size: 20))
            }
            .buttonStyle(.plain)
            .padding(3)
            .accessibilityLabel(ShareStrings.removeItem)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(item.name)
    }

    @ViewBuilder private var tile: some View {
        ZStack(alignment: .bottomLeading) {
            if let thumbnail = item.thumbnail {
                // In an overlay, so a wide picture (a 16:9 video's frame) fills the square without widening
                // the stack: the duration badge stays at the tile's corner instead of past its clip.
                Color.clear.overlay { Image(uiImage: thumbnail).resizable().scaledToFill() }
            } else {
                Color(.tertiarySystemFill)
                if item.kind == .file {
                    VStack(spacing: 4) {
                        Image(systemName: "doc.fill").font(.system(size: 24)).foregroundStyle(.secondary)
                        Text((item.name as NSString).pathExtension.uppercased())
                            .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            switch item.state {
            case .loading:
                Color.black.opacity(0.2)
                CmuxSpinner(.small, tint: .white).frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed:
                Color.black.opacity(0.45)
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .ready:
                if item.kind == .video {
                    HStack(spacing: 3) {
                        Image(systemName: "play.fill").font(.system(size: 8, weight: .bold))
                        if let duration = item.duration { Text(duration).font(.caption2.weight(.semibold)).monospacedDigit() }
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(.black.opacity(0.5), in: Capsule())
                    .padding(5)
                } else if item.kind == .file, item.thumbnail != nil {
                    Text(item.name)
                        .font(.caption2.weight(.medium)).lineLimit(1)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(.black.opacity(0.5), in: Capsule())
                        .padding(4)
                }
            }
        }
    }
}

struct ShareNoticeRow: View {
    var text: String
    var symbol: String
    var tint: Color

    init(text: String, symbol: String, tint: Color) {
        self.text = text
        self.symbol = symbol
        self.tint = tint
    }

    init(notice: ShareSheetModel.Notice) {
        switch notice {
        case .itemsFailed(let count): self.init(text: ShareStrings.itemsFailed(count), symbol: "exclamationmark.triangle.fill", tint: .orange)
        case .macOffline(let name): self.init(text: ShareStrings.macOffline(name), symbol: "moon.zzz.fill", tint: .secondary)
        case .stale: self.init(text: ShareStrings.stale, symbol: "clock.arrow.circlepath", tint: .secondary)
        }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(tint).font(.footnote)
            Text(text).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("share.notice")
    }
}

/// Search, then Recents, Chief, Agents and Terminals, one selected.
struct ShareDestinationPicker: View {
    @Bindable var model: ShareSheetModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(ShareStrings.sendTo)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.leading, 4)
                .padding(.top, 4)
            searchField
            let directory = model.directory
            if directory.isEmpty {
                Text(ShareStrings.noMatches)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
            }
            ForEach(directory.sections) { entry in
                VStack(alignment: .leading, spacing: 6) {
                    Text(title(entry.section))
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.secondary)
                        .textCase(nil)
                        .padding(.leading, 4)
                    VStack(spacing: 0) {
                        ForEach(Array(entry.destinations.enumerated()), id: \.element.id) { index, destination in
                            if index > 0 { Divider().padding(.leading, 58) }
                            ShareDestinationRow(destination: destination, selected: model.selectedID == destination.id,
                                                online: model.snapshot.isOnline(destination)) {
                                model.select(destination)
                            }
                        }
                    }
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(ShareStrings.search, text: $model.query)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .accessibilityIdentifier("share.search")
            if !model.query.isEmpty {
                Button { model.query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }
                    .buttonStyle(.plain)
            }
        }
        .font(.body)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
    }

    private func title(_ section: ShareDirectory.Section) -> String {
        switch section {
        case .recents: ShareStrings.recents
        case .chief: ShareStrings.chief
        case .agents: ShareStrings.agents
        case .terminals: ShareStrings.terminals
        }
    }
}

struct ShareDestinationRow: View {
    let destination: ShareDestination
    let selected: Bool
    let online: Bool
    let pick: () -> Void

    var body: some View {
        Button(action: pick) {
            HStack(spacing: 12) {
                ShareDestinationIcon(destination: destination)
                VStack(alignment: .leading, spacing: 1) {
                    Text(destination.title)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    let detail = destination.kind == .chief && destination.detail.isEmpty ? ShareStrings.chiefDetail : destination.detail
                    if !detail.isEmpty {
                        Text(detail).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if !online {
                    Text(ShareStrings.offline).font(.caption).foregroundStyle(.secondary)
                }
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 21))
                    .foregroundStyle(selected ? Color.accentColor : Color(.tertiaryLabel))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(ShareRowButtonStyle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("share.destination.\(destination.id)")
    }
}

struct ShareRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.background(configuration.isPressed ? Color(.systemFill) : .clear)
    }
}

/// A destination's mark: Chief's, the agent's harness, or a terminal prompt, on a tinted circle.
struct ShareDestinationIcon: View {
    let destination: ShareDestination

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 34, height: 34)
            .background(tint.gradient, in: Circle())
            .accessibilityHidden(true)
    }

    private var symbol: String {
        switch destination.kind {
        case .chief: "sparkles"
        case .agent: "bubble.left.and.text.bubble.right.fill"
        case .terminal: "apple.terminal.fill"
        }
    }

    private var tint: Color {
        switch destination.kind {
        case .chief: .accentColor
        case .agent:
            switch destination.harness?.lowercased() {
            case "claude": Color(red: 0.85, green: 0.47, blue: 0.34)
            case "codex": Color(white: 0.2)
            default: .indigo
            }
        case .terminal: Color(white: 0.38)
        }
    }
}

struct ShareEmptyState: View {
    let symbol: String
    let title: String
    let message: String
    let action: String
    let perform: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: symbol).font(.system(size: 40, weight: .regular)).foregroundStyle(.secondary)
            Text(title).font(.title3.weight(.semibold)).multilineTextAlignment(.center)
            Text(message).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button(action: perform) {
                Text(action).font(.body.weight(.semibold)).padding(.horizontal, 18).padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .padding(.top, 6)
            .accessibilityIdentifier("share.emptyAction")
            Spacer()
            Spacer()
        }
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("share.emptyState")
    }
}
#endif
