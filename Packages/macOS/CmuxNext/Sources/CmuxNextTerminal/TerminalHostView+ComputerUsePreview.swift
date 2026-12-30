public import CmuxNextDesignTokens

@MainActor
extension TerminalHostView: ComputerUsePreviewTerminalHost {
    public func showComputerUsePreview(
        _ card: ComputerUseTerminalCard?,
        movable: Bool,
        onClose: @escaping @MainActor (String) -> Void,
        onMove: @escaping @MainActor (String, ComputerUseTerminalCard.Move) -> Void
    ) {
        let view: TerminalComputerUsePreview
        if let existing = computerUsePreview {
            view = existing
            view.onClose = onClose
            view.onMove = { session, move in
                onMove(session, .init(x: move.x, y: move.y, size: move.size.flatMap { .init(rawValue: $0.rawValue) }))
            }
        } else {
            guard card != nil else { return }
            view = TerminalComputerUsePreview()
            view.onClose = onClose
            view.onMove = { session, move in
                onMove(session, .init(x: move.x, y: move.y, size: move.size.flatMap { .init(rawValue: $0.rawValue) }))
            }
            computerUsePreview = view
        }
        view.movable = movable
        view.show(card.map { c in
            TerminalComputerUsePreview.Card(
                session: c.session, app: c.app, done: c.done, frame: c.frame,
                pointer: c.pointer, clicks: c.clicks,
                place: c.place.map { .init(x: $0.x, y: $0.y, size: .init(rawValue: $0.size.rawValue) ?? .small) },
                hidden: c.hidden
            )
        })
    }
}
