import AppKit
import CmuxNextDesign
import MessagesLabHome

/// Meet Chief's layout, in the lab's numbers (outputs/2026-12-07-chief-onboarding, inline variant): the answered
/// steps first (Chief's bubbles 3 points apart, then the person's answer on the trailing edge, 12 points between
/// groups: the column's 10 and the sent group's 2), then the step's bubbles, 5 points to the card (16 point radius,
/// 12 point side padding, a hairline between rows), 7 points to the pills (7 apart). The view is the chat's column:
/// Chief's side is no wider than ``maxWidth``. Every number is at the default text size and follows the interface
/// scale.
extension HomeChiefOnboardingCard {
    /// Gap between the last bubble's body and the attachment card: clears the hanging iMessage tail (~5.3 pt) with ~5 pt of air.
    static let cardGap: CGFloat = 10
    /// Between two bubbles of one group (measured 3 pt in `MessagesLabHome`), and between groups.
    static let bubbleGap: CGFloat = HomeBubbleStyle.groupBubbleGap
    static let groupGap: CGFloat = 12
    static let cardRadius: CGFloat = 16
    static let sidePad: CGFloat = 12
    /// A capability row's and a stacked setting row's top and bottom padding (`.cap-row`, `.setting-row-stack`).
    static let rowPad: CGFloat = 9
    /// A setting row's (`.setting-row`).
    static let settingPad: CGFloat = 8
    /// A card section's (`.imsg-card-section`) and the gap between the harness cards (`.harness-grid`).
    static let sectionPad: CGFloat = 10
    static let tileGap: CGFloat = 6
    /// The gap between a stacked row's line and its hint (`.setting-row-stack`).
    static let stackGap: CGFloat = 5
    /// The identity row (`.identity-row`): 11 by 12 points of padding, 11 between the photo and the name.
    static let identityPad: CGFloat = 11
    static let identityGap: CGFloat = 11
    /// The name field (`.mac-input`): 30 high, a 7 point radius, its text 10 in.
    static let fieldHeight: CGFloat = 30
    static let fieldRadius: CGFloat = 7
    static let fieldInset: CGFloat = 10
    static let actionsGap: CGFloat = 7
    static let pillGap: CGFloat = 7
    /// ChromeLabel's own text inset: a label's frame starts this far before its first letter.
    static let labelInset: CGFloat = 2

    /// One device pixel.
    var hairline: CGFloat { 1 / max(1, window?.backingScaleFactor ?? 2) }

    /// The frames of everything the card shows, for a view `width` wide, from its top; `height` is the view's, and
    /// `lines` the card's hairlines.
    func frames(width: CGFloat) -> (height: CGFloat, place: [(NSView, CGRect)], lines: [CGRect]) {
        let s = scale, x0: CGFloat = 0
        let column = max(0, min(width, Self.maxWidth * s)), pad = Self.sidePad * s, inner = max(0, column - 2 * pad), x = x0 + pad
        var place: [(NSView, CGRect)] = []
        var lines: [CGRect] = []
        func line(_ y: CGFloat) { lines.append(CGRect(x: x0, y: y, width: column, height: hairline)) }
        func label(_ view: ChromeLabel, x: CGFloat, y: CGFloat, width: CGFloat) -> CGFloat {
            let height = ceil(view.size(forWidth: width + 2 * Self.labelInset * s).height)
            place.append((view, CGRect(x: x - Self.labelInset * s, y: y, width: width + 2 * Self.labelInset * s, height: height)))
            return height
        }

        var y: CGFloat = 0
        func chief(_ view: HomeChiefOnboardingBubble) {
            let size = view.size(maxWidth: column)
            place.append((view, CGRect(x: x0, y: y, width: size.width, height: size.height)))
            y += size.height
        }
        func sent(_ view: HomeChiefOnboardingBubble) {
            let size = view.size(maxWidth: min(column, width))
            place.append((view, CGRect(x: width - size.width, y: y, width: size.width, height: size.height)))
            y += size.height
        }
        for exchange in history {
            chief(exchange.message)
            y += Self.bubbleGap * s
            chief(exchange.ask)
            y += Self.groupGap * s
            sent(exchange.answer)
            y += Self.groupGap * s
        }
        chief(bubble)
        y += Self.bubbleGap * s
        chief(askBubble)
        if !noteBubble.isHidden {
            y += Self.bubbleGap * s
            chief(noteBubble)
        }
        for retry in retries {
            y += Self.groupGap * s
            sent(retry.sent)
            y += Self.groupGap * s
            chief(retry.reply)
        }
        y += Self.cardGap * s
        let cardTop = y

        // Meet: what Chief does, one row each, a hairline between them.
        for (index, row) in features.enumerated() {
            if index > 0 { line(y) }
            y += Self.rowPad * s
            let height = row.height(for: inner)
            place.append((row, CGRect(x: x, y: y, width: inner, height: height)))
            y += height + Self.rowPad * s
        }

        // Harness: the cards two by two in their section, then the setting rows.
        if !tiles.isEmpty {
            y += Self.sectionPad * s
            let gap = Self.tileGap * s, tileWidth = floor((inner - gap) / 2)
            for start in stride(from: 0, to: tiles.count, by: 2) {
                if start > 0 { y += gap }
                let pair = Array(tiles[start..<min(start + 2, tiles.count)])
                let rowHeight = pair.map { $0.height(for: tileWidth) }.max() ?? 0
                for (column, tile) in pair.enumerated() {
                    place.append((tile, CGRect(x: x + CGFloat(column) * (tileWidth + gap), y: y, width: tileWidth, height: rowHeight)))
                }
                y += rowHeight
            }
            y += Self.sectionPad * s
            if !setupView.isHidden {
                line(y)
                let height = setupView.height(for: inner)
                place.append((setupView, CGRect(x: x, y: y, width: inner, height: height)))
                line(y + setupView.split(for: inner))
                y += height
            }
            if !modelPopup.isHidden {
                line(y)
                let h = HomeChiefOnboardingPopup.height * s, w = min(modelPopup.fittingWidth, inner * 0.6)
                y = settingRow(&place, label: modelLabel, control: modelPopup, size: CGSize(width: w, height: h), x: x, y: y, width: inner)
            }
            if !effortSegments.isHidden {
                line(y)
                y = settingRow(&place, label: effortLabel, control: effortSegments,
                               size: CGSize(width: effortSegments.fittingWidth, height: effortSegments.height), x: x, y: y, width: inner)
            }
            if !autoRouteSwitch.isHidden {
            line(y)
            // Auto-route: its name and line, the switch at the end (`.setting-row-stack`).
            y += Self.rowPad * s
            let switchSize = autoRouteSwitch.intrinsicContentSize
            let copyWidth = max(0, inner - switchSize.width - 10 * s)
            let top = y
            y += label(autoRouteLabel, x: x, y: y, width: copyWidth)
            y += 1 * s
            y += label(autoRouteDetail, x: x, y: y, width: copyWidth)
            place.append((autoRouteSwitch, CGRect(x: x + inner - switchSize.width, y: top + (y - top - switchSize.height) / 2,
                                                  width: switchSize.width, height: switchSize.height)))
            y += Self.rowPad * s
            }
        }

        // Customize: the photo and the name, then Permissions with its line.
        if !avatar.isHidden {
            y += Self.identityPad * s
            let side = HomeChiefOnboardingAvatar.side * s, fieldHeight = Self.fieldHeight * s
            place.append((avatar, CGRect(x: x, y: y, width: side, height: side)))
            let fieldX = x + side + Self.identityGap * s, fieldWidth = max(0, inner - side - Self.identityGap * s)
            let box = CGRect(x: fieldX, y: y + (side - fieldHeight) / 2, width: fieldWidth, height: fieldHeight)
            place.append((nameFieldBox, box))
            let textHeight = ceil(nameField.intrinsicContentSize.height)
            place.append((nameField, CGRect(x: box.minX + Self.fieldInset * s - Self.labelInset * s, y: box.midY - textHeight / 2,
                                            width: max(0, box.width - 2 * Self.fieldInset * s + 2 * Self.labelInset * s), height: textHeight)))
            y += side + Self.identityPad * s
            line(y)
            y += Self.rowPad * s
            let segmentsSize = CGSize(width: modeSegments.fittingWidth, height: modeSegments.height)
            let labelHeight = ceil(permissionsLabel.intrinsicContentSize.height)
            place.append((permissionsLabel, CGRect(x: x - Self.labelInset * s, y: y + (segmentsSize.height - labelHeight) / 2,
                                                   width: max(0, inner - segmentsSize.width - 10 * s) + 2 * Self.labelInset * s,
                                                   height: labelHeight)))
            place.append((modeSegments, CGRect(x: x + inner - segmentsSize.width, y: y, width: segmentsSize.width, height: segmentsSize.height)))
            y += segmentsSize.height + Self.stackGap * s
            y += label(modeHint, x: x, y: y, width: inner)
            y += Self.rowPad * s
        }
        place.append((surface, CGRect(x: x0, y: cardTop, width: column, height: y - cardTop)))

        // The pills: the primary, Back, then Skip as quiet text, on one line.
        y += Self.actionsGap * s
        let rowHeight = primary.height
        var pillX = x0
        for button in [primary, back, skip] where !button.isHidden {
            let w = button.fittingWidth
            place.append((button, CGRect(x: pillX, y: y + (rowHeight - button.height) / 2, width: w, height: button.height)))
            pillX += w + Self.pillGap * s
        }
        y += rowHeight
        return (ceil(y), place, lines)
    }

    /// One setting row from `y` (`.setting-row`): its label, and `control` at `size` at the trailing edge; returns the
    /// y under it.
    private func settingRow(_ place: inout [(NSView, CGRect)], label: ChromeLabel, control: NSView, size: CGSize, x: CGFloat,
                            y: CGFloat, width: CGFloat) -> CGFloat {
        let s = scale, rowHeight = size.height + 2 * Self.settingPad * s
        let labelHeight = ceil(label.intrinsicContentSize.height)
        place.append((label, CGRect(x: x - Self.labelInset * s, y: y + (rowHeight - labelHeight) / 2,
                                    width: max(0, width - size.width - 10 * s) + 2 * Self.labelInset * s, height: labelHeight)))
        place.append((control, CGRect(x: x + width - size.width, y: y + Self.settingPad * s, width: size.width, height: size.height)))
        return y + rowHeight
    }

    /// Keeps one hairline view per line in `lines`, at its frame.
    func syncSeparators(_ lines: [CGRect]) {
        while separators.count < lines.count {
            let view = NSView()
            view.wantsLayer = true
            view.setAccessibilityElement(false)
            addSubview(view, positioned: .above, relativeTo: surface)
            separators.append(view)
            applyStoredColors()
        }
        for (index, view) in separators.enumerated() {
            view.isHidden = index >= lines.count
            if index < lines.count, view.frame != lines[index] { view.frame = lines[index] }
        }
    }
}
