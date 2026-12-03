import AppKit
import CmuxNextDesign

// Where a card sits in its overlay clip (split from PageFloatingOverlays.swift): the constraints that pin it, by
// placement. Pure layout: it reads no card state.
extension PageFloatingOverlays {
    /// The card's place in its overlay clip, as it was in the chrome; answers its bottom constraint.
    static func pin(_ view: NSView, in holder: NSView, lift: CGFloat, placement: Placement) -> NSLayoutConstraint {
        let inset = BrowserMetrics.overlayInset
        if case .anchored(let topLeft) = placement {
            // Under its field; the insets win when the field is near an edge.
            let top = view.topAnchor.constraint(equalTo: holder.topAnchor, constant: topLeft.y)
            NSLayoutConstraint.activate([
                top,
                view.leadingAnchor.constraint(equalTo: holder.leadingAnchor, constant: topLeft.x).prioritized(.defaultHigh),
                view.leadingAnchor.constraint(greaterThanOrEqualTo: holder.leadingAnchor, constant: inset),
                view.trailingAnchor.constraint(lessThanOrEqualTo: holder.trailingAnchor, constant: -inset),
            ])
            return top
        }
        if case .fill = placement {
            let top = view.topAnchor.constraint(equalTo: holder.topAnchor)
            NSLayoutConstraint.activate([
                top,
                view.bottomAnchor.constraint(equalTo: holder.bottomAnchor),
                view.leadingAnchor.constraint(equalTo: holder.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: holder.trailingAnchor),
            ])
            return top
        }
        if case .topCenter = placement {
            let top = view.topAnchor.constraint(equalTo: holder.topAnchor, constant: inset + lift)
            NSLayoutConstraint.activate([
                top,
                view.centerXAnchor.constraint(equalTo: holder.centerXAnchor),
                view.leadingAnchor.constraint(greaterThanOrEqualTo: holder.leadingAnchor, constant: inset),
                view.trailingAnchor.constraint(lessThanOrEqualTo: holder.trailingAnchor, constant: -inset),
            ])
            return top
        }
        let horizontal = switch placement {
        case .bottomCenter: view.centerXAnchor.constraint(equalTo: holder.centerXAnchor)
        case .bottomLeading, .anchored, .topCenter, .fill: view.leadingAnchor.constraint(equalTo: holder.leadingAnchor, constant: inset)
        }
        let bottom = view.bottomAnchor.constraint(equalTo: holder.bottomAnchor, constant: -inset - lift)
        NSLayoutConstraint.activate([
            horizontal,
            bottom,
            view.leadingAnchor.constraint(greaterThanOrEqualTo: holder.leadingAnchor, constant: inset),
            view.trailingAnchor.constraint(lessThanOrEqualTo: holder.trailingAnchor, constant: -inset),
        ])
        return bottom
    }
}
