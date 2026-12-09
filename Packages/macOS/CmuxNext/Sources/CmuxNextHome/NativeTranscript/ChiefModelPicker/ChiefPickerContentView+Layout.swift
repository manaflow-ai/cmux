import AppKit
import CmuxNextDesign

/// The four designs' layouts, in points at the default text size. Every column header sits on one shared hairline
/// where a design has columns; wells and row pills take the card's radius less their inset.
extension ChiefPickerContentView {
    func layoutParts() {
        switch variant {
        case .lens: layoutLens()
        case .spotlight: layoutSpotlight()
        case .controlCenter: layoutControlCenter()
        case .inspector: layoutInspector()
        }
    }

    // MARK: Shared pieces

    /// The design's own height: the card less the More Settings… strip.
    var bodyHeight: CGFloat { max(0, bounds.height - ChiefPickerVariant.moreHeight) }

    /// The design's hairlines, then the More Settings… strip under it: the link at the leading edge, its key at the
    /// trailing edge, one hairline above.
    private func finish(_ lines: [CGRect]) {
        let top = bodyHeight, mid = top + ChiefPickerVariant.moreHeight / 2
        let pad: CGFloat = variant == .controlCenter ? 14 : 10
        moreSettings.frame = CGRect(x: pad, y: (mid - moreSettings.height / 2).rounded(), width: moreSettings.fittingWidth,
                                    height: moreSettings.height)
        let key = moreKey.naturalSize
        moreKey.frame = CGRect(x: bounds.width - pad - 6 - ceil(key.width), y: (mid - key.height / 2).rounded(), width: ceil(key.width),
                               height: ceil(key.height))
        syncLines(lines + [CGRect(x: 0, y: top, width: bounds.width, height: hairline)])
    }

    /// `label` at its natural height, its leading edge at `x`, vertically centred on `midY`.
    private func place(_ label: ChromeLabel, x: CGFloat, midY: CGFloat, width: CGFloat) {
        let size = label.naturalSize
        label.frame = CGRect(x: x, y: (midY - size.height / 2).rounded(), width: max(0, min(width, ceil(size.width))), height: ceil(size.height))
    }

    /// The search icon and field in a row `height` high from `y`, between `minX` and `maxX`.
    private func placeSearch(minX: CGFloat, maxX: CGFloat, y: CGFloat, height: CGFloat, iconSide: CGFloat) {
        let mid = y + height / 2
        searchIcon.frame = CGRect(x: minX, y: (mid - iconSide / 2).rounded(), width: iconSide, height: iconSide)
        let fieldX = minX + iconSide + 8
        let fieldHeight = ceil(searchField.intrinsicContentSize.height)
        searchField.frame = CGRect(x: fieldX, y: (mid - fieldHeight / 2).rounded(), width: max(0, maxX - fieldX), height: fieldHeight)
    }

    /// The permissions block (header, segments, one or two lines) from `y` in a column; returns its bottom.
    @discardableResult
    private func placePermissions(x: CGFloat, y: CGFloat, width: CGFloat) -> CGFloat {
        var y = y
        place(permissionsHeader, x: x, midY: y + 7, width: width)
        y += 14 + 7
        // The rows run the column's width; their text lines up with the header (a row's text is 8 in from its pill,
        // the pill `inset` in from the list).
        let lead = modes.inset + 8
        modes.frame = CGRect(x: x - lead, y: y, width: width + 2 * lead - 8, height: modesHeight)
        y += modesHeight + 4
        let detail = modeDetail.size(forWidth: width)
        modeDetail.frame = CGRect(x: x, y: y, width: width, height: ceil(detail.height))
        return y + ceil(detail.height)
    }

    /// The height the permissions block takes in a column `width` wide.
    private func permissionsHeight(width: CGFloat) -> CGFloat {
        14 + 7 + modesHeight + 4 + (modeDetail.isHidden ? 0 : ceil(modeDetail.size(forWidth: width).height))
    }

    /// The permission rows' height: Bypass, Auto and Manual, one row each.
    private var modesHeight: CGFloat { 3 * (ChiefPickerRow.height + 1) - 1 + 2 * modes.inset }

    /// The reasoning list's height for its rows, at most `limit`.
    private func effortsHeight(limit: CGFloat) -> CGFloat {
        let rows = CGFloat(efforts.rows.count)
        return min(limit, max(36, rows * (ChiefPickerRow.height + 1) - 1 + 2 * efforts.inset))
    }

    /// The receipt line and its Sign in link, centred on `midY`, from `x` up to `maxX`.
    private func placeReceipt(x: CGFloat, maxX: CGFloat, midY: CGFloat) {
        let linkWidth = signIn.isHidden ? 0 : signIn.fittingWidth
        place(footer, x: x, midY: midY, width: max(0, maxX - x - (linkWidth > 0 ? linkWidth + 6 : 0)))
        if !signIn.isHidden {
            signIn.frame = CGRect(x: min(footer.frame.maxX + 6, maxX - linkWidth), y: (midY - signIn.height / 2).rounded(), width: linkWidth,
                                  height: signIn.height)
        }
    }

    // MARK: 1 · 3-Column Glass Lens

    /// A 46 pt rail (the account, then the harnesses), the models with their search as the header and the receipt
    /// under them, then reasoning over permissions. The search, Reasoning and the rail's top share the header
    /// hairline at 44 pt.
    private func layoutLens() {
        let w = bounds.width, h = bodyHeight, line = hairline
        let rail: CGFloat = 46, right: CGFloat = 200, header: CGFloat = 44, foot: CGFloat = 34
        let midX = w - right
        avatar.frame = CGRect(x: 8, y: 7, width: 30, height: 30)
        var y = header + 8
        for button in harnessButtons {
            button.radius = 8
            button.frame = CGRect(x: 7, y: y, width: 32, height: 32)
            y += 36
        }
        placeSearch(minX: rail + 14, maxX: midX - 12, y: 0, height: header, iconSide: 14)
        models.frame = CGRect(x: rail, y: header, width: midX - rail, height: h - header - foot)
        placeReceipt(x: rail + 14, maxX: midX - 12, midY: h - foot / 2)
        place(reasoningHeader, x: midX + 14, midY: header / 2, width: right - 28)
        let permissions = permissionsHeight(width: right - 28) + 24
        let listHeight = h - header - permissions
        efforts.frame = CGRect(x: midX, y: header, width: right, height: listHeight)
        place(noReasoning, x: midX + 14, midY: header + 22, width: right - 28)
        placePermissions(x: midX + 14, y: h - permissions + 12, width: right - 28)
        finish([
            CGRect(x: rail, y: 0, width: line, height: h),
            CGRect(x: midX, y: 0, width: line, height: h),
            // The one header hairline, across the models and the reasoning.
            CGRect(x: rail, y: header, width: w - rail, height: line),
            CGRect(x: rail, y: h - foot, width: midX - rail, height: line),
            CGRect(x: midX, y: h - permissions, width: right, height: line),
        ])
    }

    // MARK: 2 · Spotlight Command Lens

    /// One tall search bar, the harnesses as capsules under it, then models left of reasoning over permissions, and
    /// a receipt bar with the keys.
    private func layoutSpotlight() {
        let w = bounds.width, h = bodyHeight, line = hairline
        let search: CGFloat = 54, pills: CGFloat = 46, receipt: CGFloat = 34, right: CGFloat = 228
        placeSearch(minX: 20, maxX: w - 20, y: 0, height: search, iconSide: 18)
        var x: CGFloat = 14
        for button in harnessButtons {
            let width = button.fittingWidth
            button.radius = 14
            button.frame = CGRect(x: x, y: search + (pills - 28) / 2, width: width, height: 28)
            x += width + 6
        }
        let bodyTop = search + pills, bodyBottom = h - receipt, midX = w - right
        models.frame = CGRect(x: 0, y: bodyTop, width: midX, height: bodyBottom - bodyTop)
        place(reasoningHeader, x: midX + 16, midY: bodyTop + 16, width: right - 32)
        let permissions = permissionsHeight(width: right - 32) + 24
        let listTop = bodyTop + 28
        efforts.frame = CGRect(x: midX, y: listTop, width: right, height: effortsHeight(limit: bodyBottom - permissions - listTop))
        place(noReasoning, x: midX + 16, midY: listTop + 14, width: right - 32)
        placePermissions(x: midX + 16, y: bodyBottom - permissions + 12, width: right - 32)
        let hints = keyHints.naturalSize
        keyHints.frame = CGRect(x: w - 16 - ceil(hints.width), y: (h - receipt / 2 - hints.height / 2).rounded(), width: ceil(hints.width),
                                height: ceil(hints.height))
        placeReceipt(x: 16, maxX: keyHints.frame.minX - 16, midY: h - receipt / 2)
        finish([
            CGRect(x: 0, y: search, width: w, height: line),
            CGRect(x: 0, y: bodyTop, width: w, height: line),
            CGRect(x: midX, y: bodyTop, width: line, height: bodyBottom - bodyTop),
            CGRect(x: midX, y: bodyBottom - permissions, width: right, height: line),
            CGRect(x: 0, y: bodyBottom, width: w, height: line),
        ])
    }

    // MARK: 3 · Control Center Module

    /// A segmented harness bar in a recessed track, a search well, a short model list, then Reasoning and
    /// Permissions as two inline rows, and the account line.
    private func layoutControlCenter() {
        let w = bounds.width, h = bodyHeight, line = hairline
        let pad: CGFloat = 12, trackHeight: CGFloat = 38, trackInset: CGFloat = 3
        // Concentric: the track sits 12 in from a 24 pt card (radius 12), a segment 3 in from the track (radius 9).
        harnessTrack.frame = CGRect(x: pad, y: pad, width: w - 2 * pad, height: trackHeight)
        harnessTrack.layer?.cornerRadius = variant.cornerRadius - pad
        let count = CGFloat(max(1, harnessButtons.count))
        let segmentWidth = ((harnessTrack.frame.width - 2 * trackInset - (count - 1) * 2) / count).rounded(.down)
        var x = harnessTrack.frame.minX + trackInset
        for button in harnessButtons {
            button.radius = variant.cornerRadius - pad - trackInset
            button.frame = CGRect(x: x, y: harnessTrack.frame.minY + trackInset, width: segmentWidth, height: trackHeight - 2 * trackInset)
            x += segmentWidth + 2
        }
        let wellY = harnessTrack.frame.maxY + 10
        searchWell.frame = CGRect(x: pad, y: wellY, width: w - 2 * pad, height: 32)
        searchWell.layer?.cornerRadius = variant.cornerRadius - pad
        placeSearch(minX: pad + 11, maxX: w - pad - 10, y: wellY, height: 32, iconSide: 13)
        let rowHeight: CGFloat = 44, receipt: CGFloat = 36
        let permissions = permissionsHeight(width: w - 2 * pad - 16) + 20
        let bottom = h - receipt - rowHeight - permissions
        models.frame = CGRect(x: 4, y: searchWell.frame.maxY + 6, width: w - 8, height: bottom - searchWell.frame.maxY - 6)
        // Reasoning: its name, the levels at the trailing edge (or that the model has one).
        let reasoningMid = bottom + rowHeight / 2
        place(reasoningHeader, x: pad + 8, midY: reasoningMid, width: 90)
        let effortSize = CGSize(width: min(effortSegments.fittingWidth, w - 2 * pad - 110), height: effortSegments.height)
        effortSegments.frame = CGRect(x: w - pad - 4 - effortSize.width, y: (reasoningMid - effortSize.height / 2).rounded(),
                                      width: effortSize.width, height: effortSize.height)
        let one = noReasoning.naturalSize
        noReasoning.frame = CGRect(x: w - pad - 8 - ceil(one.width), y: (reasoningMid - one.height / 2).rounded(), width: ceil(one.width),
                                   height: ceil(one.height))
        reasoningHeader.font = .systemFont(ofSize: TypeScale.Base.body, weight: TypeScale.emphasis)
        // Permissions: the three modes as checked rows and what the picked one does, as in the other designs.
        placePermissions(x: pad + 8, y: bottom + rowHeight + 10, width: w - 2 * pad - 16)
        placeReceipt(x: pad + 8, maxX: w - pad - 8, midY: h - receipt / 2)
        finish([
            CGRect(x: pad + 8, y: bottom, width: w - 2 * pad - 16, height: line),
            CGRect(x: pad + 8, y: bottom + rowHeight, width: w - 2 * pad - 16, height: line),
            CGRect(x: 0, y: h - receipt, width: w, height: line),
        ])
    }

    // MARK: 4 · Inspector Glass Drawer

    /// Three low columns: the harnesses and the picked one's account card; the models under a search well; then
    /// reasoning over permissions.
    private func layoutInspector() {
        let w = bounds.width, h = bodyHeight, line = hairline
        let left: CGFloat = 208, right: CGFloat = 208, pad: CGFloat = 12
        let midX = w - right
        place(harnessHeader, x: pad + 4, midY: 18, width: left - 2 * pad)
        var y: CGFloat = 32
        for button in harnessButtons {
            button.radius = 8
            button.frame = CGRect(x: pad, y: y, width: left - 2 * pad, height: 28)
            y += 31
        }
        y += 8
        place(accountHeader, x: pad + 4, midY: y + 7, width: left - 2 * pad)
        y += 20
        let textWidth = left - 2 * pad - 20
        let textHeight = ceil(accountText.size(forWidth: textWidth).height)
        accountWell.frame = CGRect(x: pad, y: y, width: left - 2 * pad, height: textHeight + 16)
        accountWell.layer?.cornerRadius = 8
        accountText.frame = CGRect(x: pad + 10, y: y + 8, width: textWidth, height: textHeight)
        if !signIn.isHidden {
            signIn.frame = CGRect(x: pad + 4, y: accountWell.frame.maxY + 6, width: signIn.fittingWidth, height: signIn.height)
        }
        searchWell.frame = CGRect(x: left + 10, y: 10, width: midX - left - 20, height: 30)
        searchWell.layer?.cornerRadius = 8
        placeSearch(minX: left + 20, maxX: midX - 18, y: 10, height: 30, iconSide: 12)
        models.frame = CGRect(x: left, y: 46, width: midX - left, height: h - 46)
        place(reasoningHeader, x: midX + 16, midY: 18, width: right - 32)
        let permissions = permissionsHeight(width: right - 32) + 24
        efforts.frame = CGRect(x: midX, y: 30, width: right, height: effortsHeight(limit: h - permissions - 30))
        place(noReasoning, x: midX + 16, midY: 44, width: right - 32)
        placePermissions(x: midX + 16, y: h - permissions + 12, width: right - 32)
        finish([
            CGRect(x: left, y: 0, width: line, height: h),
            CGRect(x: midX, y: 0, width: line, height: h),
            CGRect(x: midX, y: h - permissions, width: right, height: line),
        ])
    }
}
