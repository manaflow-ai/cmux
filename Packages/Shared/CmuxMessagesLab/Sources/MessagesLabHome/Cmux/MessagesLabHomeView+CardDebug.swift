#if DEBUG || CMUX_BENCH_HOOKS
import AppKit

extension MessagesLabHomeView {
    /// Read-only chat cards on screen (HomeCardRowProvider): kind, question state and each button's box,
    /// in window points (bottom-left origin). Capture automation clicks them with real pointer input
    /// (`debug.mouse`); there is no action entrypoint here.
    public func debugChatCards() -> [[String: Any]] {
        guard let demo = controller.demo, controller.host.window != nil, let hostLayer = controller.host.layer else { return [] }
        return demo.collection.visibleCells.compactMap { cell in
            guard let cell = cell as? RowCell, !cell.isHidden, let spec = cell.spec,
                  case .part(let row) = spec.kind, case .custom(let custom) = row.part,
                  let payload = HomeCardRowProvider.payload(custom), let card = payload.card else { return nil }
            let body = RowDraw.bodyRect(spec)
            let layout = HomeCardLayout(payload, width: body.width)
            func inWindow(_ rect: CGRect) -> [String: Double] {
                let box = controller.host.convert(cell.contentView.layer.convert(rect.offsetBy(dx: body.minX, dy: body.minY), to: hostLayer), to: nil)
                return ["x": Double(box.minX), "y": Double(box.minY), "width": Double(box.width), "height": Double(box.height)]
            }
            var state = "-"
            switch payload.live.question {
            case .open: state = "open"
            case .answered(let choice): state = "answered:\(choice ?? "")"
            case .replaced: state = "replaced"
            case .sending(let choice): state = "sending:\(choice)"
            case nil: break
            }
            return ["kind": card.kind, "question": state, "online": payload.live.online.map { $0 as Any } ?? NSNull(),
                    "thumbnail": payload.live.thumbnail ?? NSNull(), "expanded": payload.live.expanded,
                    "card": inWindow(CGRect(origin: .zero, size: layout.size)),
                    "picture": inWindow(layout.picture),
                    "buttons": layout.buttons.map { ["title": $0.title, "enabled": $0.enabled, "box": inWindow($0.frame)] as [String: Any] }]
        }
    }
}
#endif
