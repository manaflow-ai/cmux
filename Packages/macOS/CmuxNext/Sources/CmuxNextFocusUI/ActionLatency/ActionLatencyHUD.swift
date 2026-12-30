package import AppKit
package import CmuxNextActions
import CmuxNextDesign

/// The action latency HUD (Debug menu > Toggle Action Latency HUD, DEV and NIGHTLY): a small
/// floating panel with the newest action runs, each with its perform-to-commit time, entrypoint and
/// id, the ones over the 10 ms budget in the danger color. Everyone who dogfoods sees a slow action
/// the moment it happens.
///
/// It reads ``ActionBudgetMonitor/samples(everyRun:)`` only while shown; hidden, it holds no reader,
/// so the monitor's always-on path stays a ring write. The panel never takes the keys or activates
/// the app.
@MainActor
package final class ActionLatencyHUD {
    private struct ColorKey: Equatable {
        let r: CGFloat
        let g: CGFloat
        let b: CGFloat
        let a: CGFloat

        init(_ color: NSColor) {
            let srgb = color.usingColorSpace(.sRGB) ?? color
            r = srgb.redComponent
            g = srgb.greenComponent
            b = srgb.blueComponent
            a = srgb.alphaComponent
        }
    }

    private struct TextPalette {
        let secondary: NSColor
        let tertiary: NSColor
        let primary: NSColor
        let danger: NSColor
        let key: Key

        struct Key: Equatable {
            let secondary: ColorKey
            let tertiary: ColorKey
            let primary: ColorKey
            let danger: ColorKey
        }
    }

    private struct TextCacheKey: Equatable {
        let rows: [ActionTimingSample]
        let budgetNanos: UInt64
        let font: NSFont
        let palette: TextPalette.Key
    }

    /// Rows shown, newest first.
    package static let rowCount = 16

    private let monitor: ActionBudgetMonitor
    private var panel: NSPanel?
    private var label: NSTextField?
    private var watch: Task<Void, Never>?
    private var cachedText: (key: TextCacheKey, value: NSAttributedString)?
    private var renderedKey: TextCacheKey?
    package var textBuildCount = 0
    package var renderApplyCount = 0
    /// The runs shown, newest first (at most ``rowCount``).
    package private(set) var rows: [ActionTimingSample] = []

    /// - Parameter monitor: The app's per-action budget.
    package init(monitor: ActionBudgetMonitor) {
        self.monitor = monitor
    }

    /// Whether the panel is on screen.
    package var isShown: Bool { panel?.isVisible == true }

    /// Shows the panel over `window`'s top-right corner, or hides it.
    package func toggle(over window: NSWindow?) {
        isShown ? hide() : show(over: window)
    }

    /// Shows the panel, filled with the ring's newest runs, and follows every new run.
    package func show(over window: NSWindow?) {
        rows = monitor.recent(Self.rowCount)
        let panel = self.panel ?? makePanel()
        self.panel = panel
        render()
        if let frame = window?.frame {
            panel.setFrameTopLeftPoint(NSPoint(x: frame.maxX - panel.frame.width - 16, y: frame.maxY - 48))
        }
        panel.orderFront(nil)
        guard watch == nil else { return }
        let runs = monitor.samples(everyRun: true)
        // task-owner: this HUD (cancelled in hide); event-driven (the monitor's stream).
        watch = Task { [weak self] in
            for await run in runs { self?.add(run) }
        }
    }

    /// Hides the panel and stops reading runs.
    package func hide() {
        watch?.cancel()
        watch = nil
        panel?.orderOut(nil)
    }

    /// Hides the panel and closes it (a test's teardown); the next show makes a new one.
    package func close() {
        hide()
        panel?.close()
        panel = nil
        label = nil
        renderedKey = nil
    }

    /// Puts `run` first (the stream, or a test).
    package func add(_ run: ActionTimingSample) {
        rows.insert(run, at: 0)
        if rows.count > Self.rowCount { rows.removeLast(rows.count - Self.rowCount) }
        render()
    }

    private func readPalette() -> TextPalette { // theme-scoped
        let secondary = Palette.textSecondary
        let tertiary = Palette.textTertiary
        let primary = Palette.textPrimary
        let danger = Palette.danger
        return TextPalette(
            secondary: secondary,
            tertiary: tertiary,
            primary: primary,
            danger: danger,
            key: TextPalette.Key(
                secondary: ColorKey(secondary),
                tertiary: ColorKey(tertiary),
                primary: ColorKey(primary),
                danger: ColorKey(danger)
            )
        )
    }

    private func resolvePalette() -> TextPalette {
        if let label { return label.performWithTheme { readPalette() } }
        return ThemeScope.app.perform { readPalette() }
    }

    private func resolvedText() -> (key: TextCacheKey, value: NSAttributedString) {
        let font = Typography.system(.monospacedDigit, size: TypeScale.caption)
        let palette = resolvePalette()
        let key = TextCacheKey(rows: rows, budgetNanos: monitor.budgetNanos, font: font, palette: palette.key)
        if let cached = cachedText, cached.key == key { return cached }
        textBuildCount += 1
        let budget = Int(monitor.budgetNanos / 1_000_000)
        let out = NSMutableAttributedString(string: Self.header(budget) + "\n",
                                            attributes: [.font: font, .foregroundColor: palette.secondary])
        if rows.isEmpty {
            out.append(NSAttributedString(string: Self.empty, attributes: [.font: font, .foregroundColor: palette.tertiary]))
        }
        for run in rows {
            let over = run.isOver(budgetNanos: monitor.budgetNanos)
            let color: NSColor = over ? palette.danger : run.outcome == .committed ? palette.primary : palette.tertiary
            let line = Self.row(String(format: "%6.1f", run.milliseconds), run.entrypoint.rawValue, run.id.rawValue)
            out.append(NSAttributedString(string: line + "\n", attributes: [.font: font, .foregroundColor: color]))
        }
        let result = (key: key, value: out as NSAttributedString)
        cachedText = result
        return result
    }

    /// The panel's text: the header, then one line per run.
    package var text: NSAttributedString { resolvedText().value }

    private func render() {
        guard let panel, let label else { return }
        let resolved = resolvedText()
        guard renderedKey != resolved.key else { return }
        renderedKey = resolved.key
        renderApplyCount += 1
        label.attributedStringValue = resolved.value
        label.sizeToFit()
        let nextSize = NSSize(width: max(label.frame.width + 24, 320), height: label.frame.height + 16)
        if panel.contentLayoutRect.size != nextSize { panel.setContentSize(nextSize) }
        let nextOrigin = NSPoint(x: 12, y: 8)
        if label.frame.origin != nextOrigin { label.setFrameOrigin(nextOrigin) }
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
                            styleMask: [.titled, .closable, .utilityWindow, .hudWindow, .nonactivatingPanel],
                            backing: .buffered, defer: true)
        panel.title = Self.title
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        let label = NSTextField(labelWithAttributedString: NSAttributedString())
        label.maximumNumberOfLines = 0
        panel.contentView?.addSubview(label)
        self.label = label
        return panel
    }

    // MARK: Strings (ActionLatencyHUD.xcstrings)

    private static var title: String {
        String(localized: "actionLatencyHUD.title", defaultValue: "Action Latency", table: "ActionLatencyHUD", bundle: .localizedModule)
    }

    private static func header(_ budget: Int) -> String {
        String(format: String(localized: "actionLatencyHUD.header", defaultValue: "Newest first, budget %d ms to commit",
                              table: "ActionLatencyHUD", bundle: .localizedModule), budget)
    }

    private static var empty: String {
        String(localized: "actionLatencyHUD.empty", defaultValue: "No actions yet", table: "ActionLatencyHUD", bundle: .localizedModule)
    }

    private static func row(_ milliseconds: String, _ entrypoint: String, _ id: String) -> String {
        String(format: String(localized: "actionLatencyHUD.row", defaultValue: "%1$@ ms  %2$@  %3$@",
                              table: "ActionLatencyHUD", bundle: .localizedModule), milliseconds, entrypoint, id)
    }
}
