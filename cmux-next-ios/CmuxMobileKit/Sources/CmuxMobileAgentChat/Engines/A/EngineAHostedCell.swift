#if os(iOS)
import SwiftUI
import UIKit

/// Engine A's SwiftUI row (a question, a permission, a working line, any row drawn in SwiftUI at an
/// accessibility text size): the same `ChatRowView` the current engine hosts, in a cell that never
/// sizes itself. Its height is the geometry's, measured once per (revision, disclosures, width, text
/// size) by an offscreen copy of this cell (`EngineAHostedSizer`). The row's own SwiftUI state can
/// still change its height (a question's "Other..." field, an image that loaded): the content reports
/// its ideal height as SwiftUI lays it out, and the list takes that as the row's height.
@MainActor
final class EngineAHostedCell: UICollectionViewCell {
    /// A row is never inset by the window's top or bottom safe area (`ChatRowCell` has the reason).
    override var safeAreaInsets: UIEdgeInsets {
        let insets = super.safeAreaInsets
        return UIEdgeInsets(top: 0, left: insets.left, bottom: 0, right: insets.right)
    }

    /// The geometry is the only size this cell takes.
    override func preferredLayoutAttributesFitting(_ attributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
        attributes
    }

    /// Draws `row`. `report` hears the content's ideal height whenever SwiftUI lays it out at a new
    /// one (nil for the sizer, which measures instead).
    func show(row: ChatRow, context: ChatRowContext, marked: Bool, report: ((CGFloat) -> Void)?) {
        let keepsState = row.keepsViewState
        contentConfiguration = UIHostingConfiguration {
            ChatRowTop {
                ChatRowView(row: row, context: context)
                    // VoiceOver hears which row holds Find in Chat's current match.
                    .accessibilityAddTraits(marked ? .isSelected : [])
                    // Rows whose views keep their own state start fresh in a reused cell.
                    .id(keepsState ? row.id : "reused")
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in report?(height) }
            }
        }
        .margins(.horizontal, 20)
        .margins(.vertical, 0)
    }
}

/// Measures SwiftUI rows: one offscreen `EngineAHostedCell` per row kind, inside the transcript (so
/// it takes the transcript's traits: its text size override, the light or dark style), configured
/// exactly as the cell on screen will be and fitted at the column's width.
@MainActor
final class EngineAHostedSizer {
    private let container = UIView()
    private var cells: [String: EngineAHostedCell] = [:]
    /// Rows measured (tests and the rig's log).
    private(set) var measured = 0

    init(in collectionView: UICollectionView) {
        container.isUserInteractionEnabled = false
        container.accessibilityElementsHidden = true
        container.alpha = 0
        container.frame = CGRect(x: -20_000, y: 0, width: 1, height: 1)
        collectionView.addSubview(container)
    }

    func height(of row: ChatRow, context: ChatRowContext, width: CGFloat) -> CGFloat {
        let key = row.hostedReuseKey
        let cell = cells[key] ?? {
            let made = EngineAHostedCell(frame: CGRect(x: 0, y: 0, width: width, height: 100))
            container.addSubview(made)
            cells[key] = made
            return made
        }()
        if cell.frame.width != width { cell.frame = CGRect(x: 0, y: 0, width: width, height: max(cell.frame.height, 44)) }
        cell.show(row: row, context: context, marked: false, report: nil)
        cell.contentView.setNeedsLayout()
        cell.contentView.layoutIfNeeded()
        let size = cell.contentView.systemLayoutSizeFitting(
            CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel)
        measured += 1
        return max(1, ceil(size.height))
    }

    /// The sizers drop what they drew (a memory warning).
    func reset() {
        for cell in cells.values { cell.removeFromSuperview() }
        cells = [:]
    }
}
#endif
