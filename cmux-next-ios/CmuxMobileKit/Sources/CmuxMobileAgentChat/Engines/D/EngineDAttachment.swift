#if os(iOS)
import SwiftUI
import UIKit

// Engine D's cards: every transcript row that is not plain answer text (a prompt bubble, a tool row,
// a code card, an approval, the action row) is one attachment character in the document, drawn by a
// view from its view provider. The attachment lives as long as its row, so a row that streams or opens
// keeps its view: the document replaces the row's characters, TextKit lays the paragraph out again
// and asks the attachment for its bounds, and the provider hands back the same view.

/// A row drawn as a view inside the TextKit 2 document.
final class EngineDAttachment: NSTextAttachment {
    /// The row this attachment draws (`ChatRow.id`), or `EngineDAttachment.tailID` for the
    /// document's last character (the space under the newest row).
    nonisolated(unsafe) let rowID: String
    nonisolated(unsafe) weak var document: EngineDDocument?
    /// The view drawing the row, kept while the row is on screen (and briefly after, so a layout
    /// pass that makes a new view provider for the same row gets the same view).
    nonisolated(unsafe) var rowView: EngineDRowView?
    /// The height laid out for the row at a width (nil: measured again on the next layout).
    nonisolated(unsafe) var measured: (width: CGFloat, height: CGFloat)?
    /// A fixed height (the tail), measured never.
    nonisolated(unsafe) var fixedHeight: CGFloat?

    static let tailID = "engine-d-tail"
    /// The attachment's font: 1 pt, so a card's line is the card's height (the attachment sits
    /// `descender` below the baseline, filling the font's descent).
    static let font = UIFont.systemFont(ofSize: 1)

    init(rowID: String, document: EngineDDocument?) {
        self.rowID = rowID
        self.document = document
        super.init(data: nil, ofType: nil)
        allowsTextAttachmentView = true
        // No image: nothing is drawn for the character itself.
        image = UIImage()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func attachmentBounds(for attributes: [NSAttributedString.Key: Any], location: any NSTextLocation,
                                   textContainer: NSTextContainer?, proposedLineFragment: CGRect, position: CGPoint) -> CGRect {
        let width = max(1, proposedLineFragment.width)
        nonisolated(unsafe) let attachment = self
        let height: CGFloat
        if let fixed = fixedHeight {
            height = fixed
        } else if let measured, abs(measured.width - width) < 0.5 {
            height = measured.height
        } else {
            height = MainActor.assumeIsolated { attachment.document?.height(of: attachment, width: width) ?? 1 }
        }
        return CGRect(x: 0, y: Self.font.descender, width: width, height: max(1, height))
    }

    override func viewProvider(for parentView: UIView?, location: any NSTextLocation, textContainer: NSTextContainer?) -> NSTextAttachmentViewProvider? {
        let provider = EngineDViewProvider(textAttachment: self, parentView: parentView,
                                           textLayoutManager: textContainer?.textLayoutManager, location: location)
        provider.tracksTextAttachmentViewBounds = false
        return provider
    }
}

/// Hands TextKit a slot for the row's view. TextKit makes a new provider (and asks for a new view)
/// each time it lays a card's paragraph out again, and removes the old provider's view after adding
/// the new one; so every provider gets its own slot, and the slot in the window holds the row's one
/// view (`EngineDSlot`). A shared view would be removed with the old provider's.
final class EngineDViewProvider: NSTextAttachmentViewProvider {
    override func loadView() {
        nonisolated(unsafe) let provider = self
        MainActor.assumeIsolated {
            provider.view = EngineDSlot(attachment: provider.textAttachment as? EngineDAttachment)
        }
    }
}

/// One provider's place for a card: when it is in the window it takes the row's view
/// (`EngineDDocument.view(for:)`), sized to the attachment's bounds.
@MainActor
final class EngineDSlot: UIView {
    private weak var attachment: EngineDAttachment?

    init(attachment: EngineDAttachment?) {
        self.attachment = attachment
        super.init(frame: .zero)
        clipsToBounds = false
        backgroundColor = .clear
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil, let attachment, let document = attachment.document else { return }
        let row = document.view(for: attachment)
        if row.superview !== self { addSubview(row) }
        row.frame = bounds
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        for view in subviews where view.frame != bounds { view.frame = bounds }
    }
}

/// The observable row a hosted (SwiftUI) card draws: updated in place as the row changes, so the
/// card's view keeps its state and animates its own changes.
@MainActor
@Observable
final class EngineDHostedModel {
    var row: ChatRow
    init(row: ChatRow) { self.row = row }
}

/// A SwiftUI card: the current engine's `ChatRowView`, pinned to its top (`ChatRowTop`), reporting
/// its own height whenever it changes (a running tool's output, a question's answers, images).
struct EngineDHostedRow: View {
    let model: EngineDHostedModel
    let context: ChatRowContext
    let report: @MainActor (CGFloat) -> Void

    var body: some View {
        let row = model.row
        ChatRowTop {
            ChatRowView(row: row, context: context)
                .id(row.keepsViewState ? row.id : "reused")
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in report(height) }
        }
    }
}

/// One card's view: the row's native drawing (`ChatNativeRowCell`, laid out off the main thread) or
/// its SwiftUI view. The cell draws with its own 20 pt margins, so it reaches past this view's edges
/// to the text column's.
@MainActor
final class EngineDRowView: UIView {
    weak var attachment: EngineDAttachment?
    /// The SwiftUI card reported a height it was not laid out at.
    var onResize: ((CGFloat) -> Void)?
    private(set) var nativeCell: ChatNativeRowCell?
    private var host: UIHostingController<AnyView>?
    private var hostModel: EngineDHostedModel?
    private(set) var isNative = false
    /// The column margin the native cell draws inside.
    static let margin: CGFloat = 20

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = false
        backgroundColor = .clear
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func showNative(_ layout: ChatNativeLayout, actions: ChatNativeActions, width: CGFloat) {
        host?.view.isHidden = true
        let cell = nativeCell ?? ChatNativeRowCell(frame: .zero)
        if nativeCell == nil {
            nativeCell = cell
            addSubview(cell)
        }
        cell.isHidden = false
        cell.layoutWidth = width + Self.margin * 2
        cell.frame = CGRect(x: -Self.margin, y: 0, width: width + Self.margin * 2, height: layout.height)
        cell.apply(layout, actions: actions)
        isNative = true
        setNeedsLayout()
    }

    func showHosted(_ row: ChatRow, context: ChatRowContext) {
        nativeCell?.isHidden = true
        if let hostModel, let host {
            if hostModel.row != row { hostModel.row = row }
            host.view.isHidden = false
        } else {
            let model = EngineDHostedModel(row: row)
            let host = UIHostingController(rootView: AnyView(EngineDHostedRow(model: model, context: context) { [weak self] height in
                self?.hostedHeight(height)
            }))
            host.safeAreaRegions = []
            host.sizingOptions = []
            host.view.backgroundColor = .clear
            host.view.clipsToBounds = false
            addSubview(host.view)
            self.host = host
            hostModel = model
        }
        isNative = false
        setNeedsLayout()
    }

    private func hostedHeight(_ height: CGFloat) {
        guard !isNative, height > 0, abs(height - bounds.height) > 0.5 else { return }
        onResize?(height)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if isNative, let cell = nativeCell {
            cell.frame = CGRect(x: -Self.margin, y: 0, width: bounds.width + Self.margin * 2, height: bounds.height)
        } else if let host {
            host.view.frame = CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height)
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // Off screen: the attachment lets go of this view unless a new layout pass takes it again
        // before the next turn of the main queue (a fragment laid out again keeps its row's view).
        guard window == nil else { return }
        Task { @MainActor [weak self] in
            guard let self, self.window == nil, let attachment = self.attachment, attachment.rowView === self else { return }
            attachment.rowView = nil
        }
    }

    /// The card's accessibility elements (its buttons and text), for the transcript's own list.
    var cardElements: [Any] {
        if isNative, let cell = nativeCell { return [cell.contentView] }
        if let view = host?.view { return [view] }
        return []
    }
}
#endif
