import AppKit
import CmuxNextDesign

/// The pane's list, whose machines a person drags into their own order. Pinned machines stay first, as Move Up and Move Down
/// keep them.
final class ClassicCloudMachineColumn: NSStackView {
    static let dragType = NSPasteboard.PasteboardType("com.cmuxterm.next.classic-cloud.machine")

    /// A machine was dropped in the gap before `index` of the machines.
    var onPlace: ((_ id: String, _ index: Int) -> Void)?
    private let line = NSView()

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        line.wantsLayer = true
        line.layer?.cornerRadius = 1
        registerForDraggedTypes([Self.dragType])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private var machines: [ClassicCloudMachineRow] { arrangedSubviews.compactMap { $0 as? ClassicCloudMachineRow } }

    /// The gap nearest `y`: before the first machine whose middle is below it.
    static func gap(at y: CGFloat, middles: [CGFloat]) -> Int { middles.firstIndex { y < $0 } ?? middles.count }

    private func gap(of info: any NSDraggingInfo) -> Int {
        Self.gap(at: convert(info.draggingLocation, from: nil).y, middles: machines.map(\.frame.midY))
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard sender.draggingSource is ClassicCloudMachineRow, sender.draggingPasteboard.string(forType: Self.dragType) != nil,
              let first = machines.first, let last = machines.last else { return [] }
        let index = gap(of: sender), y = machines.indices.contains(index) ? machines[index].frame.minY : last.frame.maxY
        if line.superview == nil { addSubview(line) }
        line.frame = NSRect(x: Metrics.space3, y: y - 1, width: max(0, first.frame.width - 2 * Metrics.space3), height: 2)
        performWithTheme { line.layer?.backgroundColor = NSColor.controlAccentColor.cgColor }
        return .move
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) { line.removeFromSuperview() }
    override func draggingEnded(_ sender: any NSDraggingInfo) { line.removeFromSuperview() }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        line.removeFromSuperview()
        guard let id = sender.draggingPasteboard.string(forType: Self.dragType) else { return false }
        onPlace?(id, gap(of: sender))
        return true
    }
}

/// A machine or a row of it being dragged: a machine into another place of the list, a terminal into a pane.
extension ClassicCloudMachineRow: NSDraggingSource {
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    /// Lifts a picture of `view` under the pointer, carrying `value` as `type` alone.
    func drag(_ value: String, as type: NSPasteboard.PasteboardType, picture view: NSView, event: NSEvent) {
        guard let picture = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: picture)
        let image = NSImage(size: view.bounds.size)
        image.addRepresentation(picture)
        let board = NSPasteboardItem()
        board.setString(value, forType: type)
        let item = NSDraggingItem(pasteboardWriter: board)
        item.setDraggingFrame(convert(view.bounds, from: view), contents: image)
        beginDraggingSession(with: [item], event: event, source: self).animatesToStartingPositionsOnCancelOrFail = true
    }
}
