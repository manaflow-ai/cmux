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

    /// Where it goes above; what is sent below, in the Workspaces list's composer card
    /// (``ShareComposerCard``), riding the keyboard as that one does.
    private var form: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // visible-only: at most three notices, one per kind.
                ForEach(model.notices, id: \.self) { notice in
                    ShareNoticeRow(notice: notice)
                }
                ShareDestinationPicker(model: model)
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 16)
        }
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            ShareComposerCard(model: model, focused: $messageFocused)
        }
    }
}

/// The Workspaces list's inline composer, open (`InlineTaskComposer`, Aziz 2026-12-21: "the exact
/// same UX used as the inline composer"): a glass card with the shared items on top, the message
/// under them growing a line at a time, why a send failed under it, and the destination and the
/// round send button in its bottom row. Its measures are the composer's
/// (``ShareComposerMetrics``, pinned to `InlineTaskComposer`'s by `ShareComposerParityTests`).
struct ShareComposerCard: View {
    @Bindable var model: ShareSheetModel
    var focused: FocusState<Bool>.Binding
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private typealias M = ShareComposerMetrics

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: M.cardRadius, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            if !model.items.isEmpty {
                ShareAttachmentStrip(model: model, disabled: model.phase == .sending)
                    .padding(.top, 8)
            }
            TextField(placeholder, text: $model.text, axis: .vertical)
                .font(.body)
                .foregroundStyle(Color(.label))
                .lineLimit(1...M.maxLines)
                .focused(focused)
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .accessibilityIdentifier("share.message")
            if case .failed(let message) = model.phase {
                failureLine(message)
            }
            bottomRow
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipShape(shape)
        .shareGlass(in: shape)
        .contentShape(shape)
        .shadow(color: .black.opacity(0.16), radius: 20, y: 6)
        .frame(maxWidth: M.maxOpenWidth)
        .padding(.horizontal, M.openSideMargin)
        .padding(.bottom, 8)
        .animation(reduceMotion ? nil : .snappy, value: model.items.map(\.id))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("share.composer")
    }

    private var placeholder: String {
        model.selected.map { ShareStrings.messageTo($0.title) } ?? ShareStrings.messagePlaceholder
    }

    private func failureLine(_ text: String) -> some View {
        Label { Text(text) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
            .font(.footnote)
            .foregroundStyle(Color(uiColor: UIColor { $0.userInterfaceStyle == .dark
                    ? UIColor(red: 1, green: 0.27, blue: 0.23, alpha: 1) : UIColor(red: 1, green: 0.23, blue: 0.19, alpha: 1) }))
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .accessibilityIdentifier("share.failure")
    }

    /// Where it goes (a tap puts the keyboard away so the list shows) and send.
    private var bottomRow: some View {
        HStack(spacing: 2) {
            Button { focused.wrappedValue = false } label: {
                HStack(spacing: 6) {
                    if let selected = model.selected {
                        ShareDestinationIcon(destination: selected, side: 20)
                        Text(selected.title).lineLimit(1)
                    }
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Color(.secondaryLabel))
                .padding(.horizontal, 6)
                .frame(minHeight: M.target)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(ShareStrings.sendTo), \(model.selected?.title ?? "")")
            .accessibilityIdentifier("share.destinationChip")
            Spacer(minLength: 0)
            sendButton
        }
        .padding(.leading, 8)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
    }

    private var sendButton: some View {
        let sending = model.phase == .sending
        let ready = model.canSend
        let look = ShareLook(model.snapshot.look)
        return Button {
            focused.wrappedValue = false
            Task { await model.send() }
        } label: {
            ZStack {
                if sending {
                    CmuxSpinner(.inline, tint: look.onAccent)
                } else {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(ready ? look.onAccent : Color(.tertiaryLabel))
                }
            }
            .frame(width: M.sendCircle, height: M.sendCircle)
            .background(ready || sending ? look.accent : ShareLook.fill, in: Circle())
            .padding((M.target - M.sendCircle) / 2)
            .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .disabled(!ready)
        .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: ready)
        .accessibilityLabel(ShareStrings.send)
        .accessibilityIdentifier("share.send")
    }
}

/// The Workspaces composer's measures (`InlineTaskComposer`, `InlineComposerAttachmentStrip`,
/// `ComposerFileChip`), so the two cards are one drawing.
public enum ShareComposerMetrics {
    public static let cardRadius: CGFloat = 22
    public static let openSideMargin: CGFloat = 12
    public static let maxOpenWidth: CGFloat = 640
    public static let maxLines = 8
    public static let sendCircle: CGFloat = 32
    public static let target: CGFloat = 44
    public static let photoSide: CGFloat = 100
    public static let attachmentCorner: CGFloat = 16
    public static let fileChipHeight: CGFloat = 60
}

/// The app's accent (written into the snapshot by the app), else the system's; and the
/// composer's quiet fill (`cmuxMobileFill`).
struct ShareLook {
    let accent: Color
    let onAccent: Color

    init(_ look: ShareSnapshot.Look?) {
        guard let look else {
            accent = .accentColor
            onAccent = .white
            return
        }
        accent = Self.dynamic(light: look.accentLight, dark: look.accentDark) ?? .accentColor
        onAccent = Self.dynamic(light: look.onAccentLight, dark: look.onAccentDark) ?? .white
    }

    static let fill = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark
            ? UIColor(white: 1, alpha: 0.08) : UIColor(white: 0, alpha: 0.05) })

    static func dynamic(light: String, dark: String) -> Color? {
        guard let light = uiColor(light), let dark = uiColor(dark) else { return nil }
        return Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? dark : light })
    }

    static func uiColor(_ hex: String) -> UIColor? {
        let digits = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard digits.count == 6, let value = UInt32(digits, radix: 16) else { return nil }
        return UIColor(red: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255,
                       blue: CGFloat(value & 0xFF) / 255, alpha: 1)
    }
}

extension View {
    /// The composer card's glass (iOS 26), else a thin material with a hairline, as
    /// `cmuxMobileGlassEffect` draws it.
    @ViewBuilder func shareGlass<S: Shape>(in shape: S) -> some View {
        if #available(iOS 26, *) {
            glassEffect(.regular, in: shape)
        } else {
            background(.thinMaterial, in: shape)
                .overlay(shape.stroke(Color.white.opacity(0.12), lineWidth: 0.5))
        }
    }
}

/// The shared items as the composer's strip draws a draft's: photos and videos as 100 pt
/// tiles, files as the chat's file chip, each with its remove button inside it. Scrolls sideways.
struct ShareAttachmentStrip: View {
    let model: ShareSheetModel
    let disabled: Bool

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                // visible-only: the extension takes at most ShareLimits.maxItems (20) items.
                ForEach(model.items) { item in
                    let remove = { withAnimation(.snappy) { model.remove(item) } }
                    if item.kind == .file, item.thumbnail == nil, item.state == .ready {
                        ShareFileChip(item: item, disabled: disabled, remove: remove)
                    } else {
                        ShareThumbnail(item: item, disabled: disabled, remove: remove)
                    }
                }
            }
            .padding(.horizontal, 12)
        }
        .scrollClipDisabled()
        .accessibilityLabel(model.summary)
        .accessibilityIdentifier("share.attachments")
    }
}

/// The composer's remove glyph (`ComposerAttachmentRemove`): drawn inside its attachment, a
/// 44 pt target around it, on a dark disc over a photo.
struct ShareRemoveButton: View {
    let onPhoto: Bool
    let disabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(onPhoto ? Color.white : Color(.secondaryLabel))
                .frame(width: 22, height: 22)
                .background(onPhoto ? AnyShapeStyle(.black.opacity(0.55)) : AnyShapeStyle(Color(.tertiaryLabel).opacity(0.35)),
                            in: Circle())
                .frame(width: 44, height: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityLabel(ShareStrings.removeItem)
    }
}

/// A photo or video (or a file with a preview), as the composer's photo tile.
struct ShareThumbnail: View {
    let item: ShareSheetItem
    let disabled: Bool
    let remove: () -> Void
    static let side = ShareComposerMetrics.photoSide

    var body: some View {
        tile
            .frame(width: Self.side, height: Self.side)
            .clipShape(RoundedRectangle(cornerRadius: ShareComposerMetrics.attachmentCorner, style: .continuous))
            .overlay(alignment: .topTrailing) {
                ShareRemoveButton(onPhoto: true, disabled: disabled, action: remove).padding(-5)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(item.name)
            .accessibilityIdentifier("share.item")
    }

    @ViewBuilder private var tile: some View {
        ZStack(alignment: .bottomLeading) {
            if let thumbnail = item.thumbnail {
                // In an overlay, so a wide picture (a 16:9 video's frame) fills the square without widening
                // the stack: the duration badge stays at the tile's corner instead of past its clip.
                Color.clear.overlay { Image(uiImage: thumbnail).resizable().scaledToFill() }
            } else {
                ShareLook.fill
                if item.kind == .file {
                    ShareFileTile(name: item.name).frame(maxWidth: .infinity, maxHeight: .infinity)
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
                    .padding(6)
                } else if item.kind == .file, item.thumbnail != nil {
                    Text(item.name)
                        .font(.caption2.weight(.medium)).lineLimit(1)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(.black.opacity(0.5), in: Capsule())
                        .padding(6)
                }
            }
        }
    }
}

/// A file with no preview, as the chat composer's file chip (`ComposerFileChip`): its kind's
/// tile, its name over its kind and size, its remove button inside the trailing edge.
struct ShareFileChip: View {
    let item: ShareSheetItem
    let disabled: Bool
    let remove: () -> Void

    var body: some View {
        let kind = ShareFileKind(name: item.name)
        HStack(spacing: 10) {
            ShareFileTile(name: item.name)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: item.name)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Color(.label))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(verbatim: item.byteCount > 0
                     ? "\(kind.label) · \(ByteCountFormatter.string(fromByteCount: item.byteCount, countStyle: .file))" : kind.label)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(Color(.secondaryLabel))
                    .lineLimit(1)
            }
            .frame(maxWidth: 140, alignment: .leading)
            ShareRemoveButton(onPhoto: false, disabled: disabled, action: remove).padding(.horizontal, -8)
        }
        .padding(.leading, 10)
        .padding(.trailing, 12)
        .frame(height: ShareComposerMetrics.fileChipHeight)
        .background(ShareLook.fill, in: RoundedRectangle(cornerRadius: ShareComposerMetrics.attachmentCorner, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(item.name)
        .accessibilityIdentifier("share.item")
    }
}

/// A file kind as the chat composer draws it (`ComposerFileKind`): a color, a glyph and a short
/// label ("PDF", "ZIP").
public struct ShareFileKind: Equatable {
    public let symbol: String
    public let label: String
    let red: Double, green: Double, blue: Double

    public init(name: String) {
        let ext = (name as NSString).pathExtension.lowercased()
        let label = ext.isEmpty ? "FILE" : String(ext.uppercased().prefix(4))
        switch ext {
        case "pdf": (symbol, self.label, red, green, blue) = ("doc.richtext.fill", "PDF", 0.86, 0.24, 0.22)
        case "mov", "mp4", "m4v": (symbol, self.label, red, green, blue) = ("play.fill", label, 0.42, 0.36, 0.90)
        case "png", "jpg", "jpeg", "heic", "gif", "webp", "tiff", "svg":
            (symbol, self.label, red, green, blue) = ("photo.fill", label, 0.16, 0.62, 0.48)
        case "csv", "xls", "xlsx", "numbers", "tsv": (symbol, self.label, red, green, blue) = ("tablecells.fill", label, 0.18, 0.58, 0.30)
        case "zip", "gz", "tar", "tgz", "7z", "rar", "xz": (symbol, self.label, red, green, blue) = ("archivebox.fill", label, 0.55, 0.47, 0.38)
        case "swift", "rs", "ts", "tsx", "js", "jsx", "py", "go", "rb", "c", "h", "cpp", "m", "java", "kt",
             "sh", "zsh", "json", "yaml", "yml", "toml", "html", "css", "sql", "zig":
            (symbol, self.label, red, green, blue) = ("chevron.left.forwardslash.chevron.right", label, 0.20, 0.45, 0.92)
        case "md", "txt", "rtf", "doc", "docx", "pages", "log": (symbol, self.label, red, green, blue) = ("doc.text.fill", label, 0.30, 0.52, 0.86)
        default: (symbol, self.label, red, green, blue) = ("doc.fill", label, 0.47, 0.49, 0.54)
        }
    }

    var color: Color { Color(red: red, green: green, blue: blue) }
}

/// The file kind's tile: a rounded square in its color, a white glyph over its label.
struct ShareFileTile: View {
    let name: String

    var body: some View {
        let kind = ShareFileKind(name: name)
        VStack(spacing: 1) {
            Image(systemName: kind.symbol).font(.system(size: 14, weight: .semibold))
            Text(verbatim: kind.label)
                .font(.system(size: 8, weight: .heavy, design: .rounded))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .foregroundStyle(.white)
        .frame(width: 40, height: 40)
        .background(kind.color.gradient, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityHidden(true)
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

/// A destination's mark: Chief as the app draws Chief (its avatar on the contacts' monogram
/// gradient, `ChiefAvatar`), the agent's harness, or a terminal prompt, on a tinted circle.
struct ShareDestinationIcon: View {
    let destination: ShareDestination
    var side: CGFloat = 34

    var body: some View {
        Group {
            if destination.kind == .chief {
                ShareChiefMonogram(text: destination.avatar ?? "", side: side)
            } else {
                Image(systemName: symbol)
                    .font(.system(size: side * 0.44, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: side, height: side)
                    .background(tint.gradient, in: Circle())
            }
        }
        .accessibilityHidden(true)
    }

    private var symbol: String {
        switch destination.kind {
        case .chief, .agent: "bubble.left.and.text.bubble.right.fill"
        case .terminal: "apple.terminal.fill"
        }
    }

    private var tint: Color {
        switch destination.harness?.lowercased() {
        case "claude" where destination.kind == .agent: Color(red: 0.85, green: 0.47, blue: 0.34)
        case "codex" where destination.kind == .agent: Color(white: 0.2)
        case _ where destination.kind == .terminal: Color(white: 0.38)
        default: .indigo
        }
    }
}

/// Chief's monogram (`ChiefAvatar`, `Monogram`): its avatar text, white, on the muted slate
/// gradient Messages draws a contact's initials on; "C" when Chief has none.
public struct ShareChiefMonogram: View {
    let text: String
    let side: CGFloat

    public init(text: String, side: CGFloat) {
        self.text = text
        self.side = side
    }

    public static let gradient = LinearGradient(
        colors: [Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.33, green: 0.32, blue: 0.45, alpha: 1)
                                                                        : UIColor(red: 0.66, green: 0.68, blue: 0.75, alpha: 1) }),
                 Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.19, green: 0.18, blue: 0.27, alpha: 1)
                                                                        : UIColor(red: 0.53, green: 0.55, blue: 0.62, alpha: 1) })],
        startPoint: .top, endPoint: .bottom
    )

    public var body: some View {
        let shown = text.trimmingCharacters(in: .whitespacesAndNewlines)
        Circle()
            .fill(Self.gradient)
            .overlay {
                Text(verbatim: shown.isEmpty ? "C" : shown)
                    .font(.system(size: side * 0.4, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .minimumScaleFactor(0.6)
                    .lineLimit(1)
            }
            .frame(width: side, height: side)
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
