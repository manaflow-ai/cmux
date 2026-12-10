import AppKit
import CmuxNextDesign

/// Meet Chief's DEV bar, in a Debug or tagged dev build only (``HomeChiefOnboardingDev``): the picker layout
/// (1 to 4, also Control-Option-1 to 4), a startup state to preview without changing the Chief's engine, and a fixed
/// light or dark stage. Its controls wrap onto another line in a narrow chat. Not translated.
final class HomeChiefOnboardingDevBar: NSView {
    var onStyle: (HomeChiefPickerStyle) -> Void = { _ in }
    var onSimulate: (HomeChiefOnboardingSimulation) -> Void = { _ in }
    var onStage: (HomeChiefOnboardingStage) -> Void = { _ in }

    private let badge = ChromeLabel(labelWithString: HomeChiefOnboardingStrings.devTag)
    private let pickerLabel = ChromeLabel(labelWithString: HomeChiefOnboardingStrings.devPicker)
    private let styles = HomeChiefOnboardingSegments()
    private let styleName = ChromeLabel(labelWithString: "")
    private let simulate = HomeChiefPickerMenuButton(caption: HomeChiefOnboardingStrings.devSimulate)
    private let stages = HomeChiefOnboardingSegments()
    private let line = NSView()
    private var simulation = HomeChiefOnboardingSimulation.live
    private var scale: CGFloat = 1

    private static let row: CGFloat = 27
    private static let below: CGFloat = 10

    override init(frame: NSRect) {
        super.init(frame: frame)
        for label in [badge, pickerLabel, styleName] {
            label.isSelectable = false
            label.lineBreakMode = .byTruncatingTail
            addSubview(label)
        }
        styles.setItems(HomeChiefPickerStyle.allCases.map { (value: String($0.rawValue), title: String($0.rawValue)) })
        for (button, style) in zip(styles.buttons, HomeChiefPickerStyle.allCases) {
            button.toolTip = "\(style.rawValue) · \(HomeChiefOnboardingStrings.devStyle(style))"
        }
        styles.onPick = { [weak self] value in
            guard let style = Int(value).flatMap(HomeChiefPickerStyle.init(rawValue:)) else { return }
            self?.onStyle(style)
        }
        styles.setAccessibilityLabel(HomeChiefOnboardingStrings.devPicker)
        stages.setItems(HomeChiefOnboardingStage.allCases.map { (value: $0.rawValue, title: HomeChiefOnboardingStrings.devStage($0)) })
        stages.onPick = { [weak self] value in
            guard let stage = HomeChiefOnboardingStage(rawValue: value) else { return }
            self?.onStage(stage)
        }
        simulate.prefix = HomeChiefOnboardingStrings.devSimulate + ": "
        simulate.onPick = { [weak self] row in
            guard let self, let picked = HomeChiefOnboardingSimulation.allCases.first(where: { $0.rawValue == row.id }) else { return }
            simulation = picked
            showSimulation()
            onSimulate(picked)
        }
        line.wantsLayer = true
        for view in [styles, simulate, stages, line] as [NSView] { addSubview(view) }
        showSimulation()
        applyScale(1)
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }

    /// The picked layout and stage, and whether the state on screen is a preview (false: this Mac's own, Live).
    func show(style: HomeChiefPickerStyle, stage: HomeChiefOnboardingStage, simulated: Bool) {
        styles.selected = String(style.rawValue)
        styleName.stringValue = HomeChiefOnboardingStrings.devStyle(style)
        stages.selected = stage.rawValue
        if !simulated, simulation != .live {
            simulation = .live
            showSimulation()
        }
        needsLayout = true
    }

    private func showSimulation() {
        let rows = HomeChiefOnboardingSimulation.allCases.map { state in
            HomeChiefPickerRow(id: state.rawValue, title: HomeChiefOnboardingStrings.devSimulation(state), isOn: state == simulation)
        }
        simulate.show(rows, placeholder: HomeChiefOnboardingStrings.devSimulation(.live))
        needsLayout = true
        superview?.needsLayout = true
    }

    func applyScale(_ scale: CGFloat) {
        self.scale = scale
        badge.font = .systemFont(ofSize: TypeScale.Base.caption * scale, weight: TypeScale.emphasis)
        pickerLabel.font = .systemFont(ofSize: TypeScale.Base.caption * scale)
        styleName.font = .systemFont(ofSize: TypeScale.Base.caption * scale)
        styles.applyScale(scale)
        stages.applyScale(scale)
        needsLayout = true
    }

    func applyInk(_ ink: HomeChiefOnboardingInk) { // theme-scoped
        for label in [badge, pickerLabel, styleName] { label.textColor = ink.secondary }
        styles.applyInk(ink, hover: ink.hover)
        stages.applyInk(ink, hover: ink.hover)
        simulate.applyInk(ink)
        line.layer?.backgroundColor = ink.separator.cgColor
    }

    /// Where each control goes when the bar is `width` wide, and the bar's height: one line where they fit, more
    /// where they do not.
    private func frames(width total: CGFloat) -> (place: [(NSView, CGRect)], height: CGFloat) {
        let row = Self.row * scale
        var place: [(NSView, CGRect)] = []
        var x: CGFloat = 0, y: CGFloat = 0
        func put(_ view: NSView, _ size: CGSize, gap: CGFloat, wraps: Bool = true) {
            if wraps, x > 0, x + ceil(size.width) > total {
                x = 0
                y += row + 4 * scale
            }
            let width = min(ceil(size.width), max(0, total - x))
            place.append((view, CGRect(x: x, y: y + ((row - size.height) / 2).rounded(), width: width, height: size.height)))
            x += width + gap * scale
        }
        put(badge, badge.naturalSize, gap: 10)
        put(pickerLabel, pickerLabel.naturalSize, gap: 6)
        put(styles, CGSize(width: styles.fittingWidth, height: styles.height), gap: 8, wraps: false)
        put(styleName, styleName.naturalSize, gap: 14, wraps: false)
        put(simulate, CGSize(width: simulate.fittingWidth, height: 24), gap: 10)
        put(stages, CGSize(width: stages.fittingWidth, height: stages.height), gap: 0)
        return (place, y + row + Self.below * scale)
    }

    func height(for width: CGFloat) -> CGFloat { frames(width: width).height }

    override func layout() {
        super.layout()
        let frames = frames(width: bounds.width)
        for (view, frame) in frames.place where view.frame != frame { view.frame = frame }
        let hairline = 1 / max(1, window?.backingScaleFactor ?? 2)
        line.frame = CGRect(x: 0, y: bounds.height - hairline, width: bounds.width, height: hairline)
    }
}
