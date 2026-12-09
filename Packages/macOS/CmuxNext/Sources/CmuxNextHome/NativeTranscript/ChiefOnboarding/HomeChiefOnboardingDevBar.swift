import AppKit
import CmuxNextCompat
import CmuxNextDesign

/// Meet Chief's DEV controls, only in a Debug or tagged dev build: which picker design the pill opens (1 to 4, also
/// Control-Option-1 to 4), a Simulate menu that previews each startup check outcome without writing settings, and a
/// System, Light or Dark stage to judge the glass in both appearances. Native small controls; it is a tool, not
/// part of the design.
final class HomeChiefOnboardingDevBar: NSView {
    /// Whether this build shows the bar.
    static let isAvailable: Bool = {
        #if DEBUG
        return true
        #else
        return BuildIdentity(bundle: .main).devTag != nil
        #endif
    }()

    enum Stage: Int, CaseIterable {
        case system, light, dark

        var appearance: NSAppearance? {
            switch self {
            case .system: nil
            case .light: NSAppearance(named: .aqua)
            case .dark: NSAppearance(named: .darkAqua)
            }
        }
    }

    private let badge = ChromeLabel(labelWithString: "DEV")
    private let variants = NSSegmentedControl(labels: ChiefPickerVariant.allCases.map { "\($0.rawValue)" }, trackingMode: .selectOne,
                                              target: nil, action: nil)
    private let variantName = ChromeLabel(labelWithString: "")
    private let simulate = NSPopUpButton(frame: .zero, pullsDown: false)
    private let stage = NSSegmentedControl(labels: ["System", "Light", "Dark"], trackingMode: .selectOne, target: nil, action: nil)
    var onVariant: (ChiefPickerVariant) -> Void = { _ in }
    var onSimulate: (HomeChiefOnboardingSimulation) -> Void = { _ in }
    var onStage: (Stage) -> Void = { _ in }

    override init(frame: NSRect) {
        super.init(frame: frame)
        badge.font = .systemFont(ofSize: TypeScale.Base.caption, weight: TypeScale.emphasis)
        variantName.font = .systemFont(ofSize: TypeScale.Base.caption)
        for label in [badge, variantName] { label.isSelectable = false }
        for (segment, variant) in zip(0..., ChiefPickerVariant.allCases) {
            variants.setToolTip(variant.title + " (⌃⌥\(variant.rawValue))", forSegment: segment)
        }
        for control in [variants, stage] {
            control.controlSize = .small
            control.segmentStyle = .rounded
            control.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            control.focusRingType = .none
            control.target = self
        }
        variants.action = #selector(variantPicked)
        stage.action = #selector(stagePicked)
        stage.selectedSegment = 0
        simulate.controlSize = .small
        simulate.focusRingType = .none
        simulate.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        for simulation in HomeChiefOnboardingSimulation.allCases {
            simulate.addItem(withTitle: "Simulate: " + simulation.title)
            simulate.lastItem?.representedObject = simulation.rawValue
        }
        simulate.target = self
        simulate.action = #selector(simulationPicked)
        for view in [badge, variants, variantName, simulate, stage] as [NSView] { addSubview(view) }
        setAccessibilityElement(true)
        setAccessibilityRole(.toolbar)
        setAccessibilityLabel("Meet Chief developer controls")
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }

    /// Shows the picked design and simulation.
    func show(variant: ChiefPickerVariant, simulation: HomeChiefOnboardingSimulation) {
        variants.selectedSegment = variant.rawValue - 1
        variantName.stringValue = variant.title
        if let item = simulate.itemArray.first(where: { $0.representedObject as? String == simulation.rawValue }) { simulate.select(item) }
        needsLayout = true
    }

    func applyInk(_ ink: HomeChiefOnboardingInk) { // theme-scoped
        badge.textColor = ink.tertiary
        variantName.textColor = ink.secondary
    }

    @objc private func variantPicked() {
        guard let variant = ChiefPickerVariant(rawValue: variants.selectedSegment + 1) else { return }
        variantName.stringValue = variant.title
        onVariant(variant)
        needsLayout = true
    }

    @objc private func simulationPicked() {
        guard let raw = simulate.selectedItem?.representedObject as? String, let simulation = HomeChiefOnboardingSimulation(rawValue: raw) else { return }
        onSimulate(simulation)
    }

    @objc private func stagePicked() {
        onStage(Stage(rawValue: stage.selectedSegment) ?? .system)
    }

    /// The bar's height for `width`: one row, or two when the controls do not fit on one.
    func height(for width: CGFloat) -> CGFloat {
        rows(width: width).count > 1 ? 52 : 24
    }

    private func rows(width: CGFloat) -> [[NSView]] {
        let items: [NSView] = [badge, variants, variantName, simulate, stage]
        var rows: [[NSView]] = [[]]
        var x: CGFloat = 0
        for item in items {
            let w = size(of: item).width
            if x > 0, x + w > width {
                rows.append([])
                x = 0
            }
            rows[rows.count - 1].append(item)
            x += w + 8
        }
        return rows
    }

    private func size(of view: NSView) -> CGSize {
        if let label = view as? ChromeLabel { return CGSize(width: ceil(label.naturalSize.width), height: ceil(label.naturalSize.height)) }
        return view.fittingSize
    }

    override func layout() {
        super.layout()
        var y: CGFloat = 0
        for row in rows(width: bounds.width) {
            var x: CGFloat = 0
            for item in row {
                let size = size(of: item)
                item.frame = CGRect(x: x, y: y + (24 - size.height) / 2, width: size.width, height: size.height)
                x += size.width + 8
            }
            y += 28
        }
    }
}
