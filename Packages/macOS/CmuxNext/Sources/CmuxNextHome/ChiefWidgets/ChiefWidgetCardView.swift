#if DEBUG
import AppKit
import CmuxHomeCore
import CmuxNextDesign

/// DEBUG ONLY (Chief Widgets Gallery): draws one ``ChiefWidget`` as a Liquid Glass card in the app's
/// own glass (``GlassPanelView`` at the popover level, tinted with the look's theme glass tint).
/// Header, blocks, one button bar, one footnote; a tap sends the action's reply through `send`.
@MainActor
struct ChiefWidgetCardBuilder {
    let ink: ChiefWidgetInk
    /// The app's one scope when it has one; nil follows the window's key state.
    var activeLook: ActiveLookScope?
    let send: @MainActor (String) -> Void

    func make(_ widget: ChiefWidget, width: CGFloat = ChiefWidgetMetrics.width) -> NSView {
        var parts: [NSView] = [header(widget)]
        let blocks = ChiefWidgetBlockViews(ink: ink)
        parts += widget.blocks.map { blocks.make($0) }
        if !widget.actions.isEmpty { parts.append(buttonBar(widget.actions)) }
        if let footnote = widget.footnote { parts.append(cwLabel(footnote, ink.detail, ink.tertiary, lines: 2)) }
        let column = cwColumn(parts, spacing: 12)
        let pad = ChiefWidgetMetrics.padding
        let padded = NSView()
        padded.translatesAutoresizingMaskIntoConstraints = false
        padded.addSubview(column)
        NSLayoutConstraint.activate([
            column.topAnchor.constraint(equalTo: padded.topAnchor, constant: pad),
            column.leadingAnchor.constraint(equalTo: padded.leadingAnchor, constant: pad),
            column.trailingAnchor.constraint(equalTo: padded.trailingAnchor, constant: -pad),
            column.bottomAnchor.constraint(equalTo: padded.bottomAnchor, constant: -pad),
        ])
        let glass = GlassPanelView(style: .regular, cornerRadius: ChiefWidgetMetrics.cardRadius, activeLook: activeLook)
        glass.translatesAutoresizingMaskIntoConstraints = false
        glass.tintColor = GlassLevel.popover.tint(ink.glassTint)
        glass.contentView = padded
        glass.appearance = ink.appearance
        glass.widthAnchor.constraint(equalToConstant: width).isActive = true
        glass.setAccessibilityElement(true)
        glass.setAccessibilityRole(.group)
        glass.setAccessibilityLabel(widget.title)
        glass.setAccessibilityIdentifier("chiefWidget.\(widget.id)")
        return glass
    }

    private func header(_ widget: ChiefWidget) -> NSView {
        var text: [NSView] = [cwLabel(widget.title, ink.title, ink.text, lines: 2)]
        if let subtitle = widget.subtitle {
            // Phrases joined by " · " break only between phrases, as the big button's detail does.
            text.append(subtitle.contains(ChiefWidgetPhrases.separator)
                ? CWPhraseLines(subtitle, font: ink.detail, color: ink.secondary) as NSView
                : cwLabel(ChiefWidgetPhrases.phrases(subtitle).first ?? subtitle, ink.detail, ink.secondary, lines: 2))
        }
        let words = cwColumn(text, spacing: 2)
        guard let symbol = widget.symbol else { return words }
        let glyph = cwSymbol(symbol, widget.tone == .neutral ? ink.secondary : ink.tone(widget.tone), size: 15, weight: .semibold)
        let row = cwStack([glyph, words], .horizontal, spacing: 9, alignment: .top)
        return row
    }

    /// One main button and the quiet ones. A big main button (it has a detail line) spans the card with the
    /// quiet ones under it, leading; otherwise quiet buttons first and the main one last, all trailing.
    private func buttonBar(_ actions: [ChiefWidgetAction]) -> NSView {
        let quiet = actions.filter { $0.role == .secondary }.map { cwButton($0, ink: ink, send: send) }
        guard let main = actions.first(where: { $0.role != .secondary }) else {
            return cwRowStack([cwSpacer()] + quiet, spacing: 8)
        }
        guard main.isBig else { return cwRowStack([cwSpacer()] + quiet + [cwButton(main, ink: ink, send: send)], spacing: 8) }
        var rows: [NSView] = [cwButton(main, ink: ink, send: send)]
        if !quiet.isEmpty { rows.append(cwRowStack(quiet + [cwSpacer()], spacing: 8)) }
        return cwColumn(rows, spacing: 8)
    }
}

/// DEBUG ONLY: Chief's one line above a card, as a quiet bubble on the same glass.
@MainActor
func cwLeadBubble(_ text: String, ink: ChiefWidgetInk, activeLook: ActiveLookScope?) -> NSView {
    let label = cwLabel(text, ink.body, ink.text, lines: 3)
    let pad = NSView()
    pad.translatesAutoresizingMaskIntoConstraints = false
    pad.addSubview(label)
    NSLayoutConstraint.activate([
        label.topAnchor.constraint(equalTo: pad.topAnchor, constant: 7), label.bottomAnchor.constraint(equalTo: pad.bottomAnchor, constant: -7),
        label.leadingAnchor.constraint(equalTo: pad.leadingAnchor, constant: 12),
        label.trailingAnchor.constraint(equalTo: pad.trailingAnchor, constant: -12),
    ])
    let glass = GlassPanelView(style: .regular, cornerRadius: 16, activeLook: activeLook)
    glass.translatesAutoresizingMaskIntoConstraints = false
    glass.tintColor = GlassLevel.chrome.tint(ink.glassTint)
    glass.contentView = pad
    glass.appearance = ink.appearance
    glass.widthAnchor.constraint(lessThanOrEqualToConstant: ChiefWidgetMetrics.width).isActive = true
    return glass
}
#endif
