public import AppKit
import CmuxNextCompat
import CmuxNextDesign
import Observation
import SwiftUI

/// Presents the update sheet: a compact Liquid Glass panel attached as a
/// window sheet (or a standalone floating panel with no window). It resizes
/// to its content and closes itself when the source's content becomes nil
/// after having shown something (Sparkle returned to idle).
@MainActor
public final class UpdateSheetController {
    private enum ProgressLayoutKind: Equatable {
        case none
        case indeterminate
        case fraction

        init(_ progress: UpdateSheetContent.Progress) {
            switch progress {
            case .none: self = .none
            case .indeterminate: self = .indeterminate
            case .fraction: self = .fraction
            }
        }
    }

    private struct FitKey: Equatable {
        let symbol: String
        let title: String
        let detail: String?
        let progressKind: ProgressLayoutKind
        let link: UpdateSheetButton?
        let buttons: [UpdateSheetButton]
        let userScale: CGFloat
        let space2: CGFloat
        let space4: CGFloat
        let space5: CGFloat
        let space6: CGFloat
        let iconSize: CGFloat
        let paletteWidth: CGFloat
    }

    private let source: any UpdateSheetSource
    private var panel: UpdateSheetPanel?
    private var hosting: NSHostingView<UpdateSheetView>?
    private var watch: Task<Void, Never>?
    private var appliedFitKey: FitKey?
    private var appliedFitSize: NSSize = .zero
    private(set) var fitMeasurementCount = 0

    public init(source: any UpdateSheetSource) {
        self.source = source
    }

    public var isPresented: Bool { panel != nil }
    /// Runs after the sheet closes (set by the App).
    public var onDismiss: (() -> Void)?

    /// Shows the sheet on `window` (no-op when already shown). Never
    /// activates the app; a standalone panel orders front without focus.
    public func present(in window: NSWindow?) {
        guard panel == nil else { return }
        let panel = UpdateSheetPanel(contentRect: NSRect(x: 0, y: 0, width: 1, height: 1), styleMask: [.borderless],
                                     backing: .buffered, defer: true)
        ThemeScope.app.store.adopt(panel)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.onCancel = { [weak self] in self?.cancel() }
        let hosting = NSHostingView(rootView: UpdateSheetView(source: source, dismiss: { [weak self] in self?.dismiss() }))
        hosting.translatesAutoresizingMaskIntoConstraints = false
        // The solid popup surface, never glass: the update notes are text. The hosting view keeps
        // its constraints, so its fitting size still sizes the sheet.
        // Concentric with its buttons (UpdateSheetView pads them `Metrics.space6` in; Lawrence 2026-11-15).
        let glass = Glass.makeOverlayPanel(cornerRadius: Metrics.buttonContainer(padding: Metrics.space6).outerRadius,
                                           tone: .neutralGlass(.transient))
        glass.contentView.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor),
            hosting.topAnchor.constraint(equalTo: glass.contentView.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: glass.contentView.bottomAnchor),
        ])
        let root = NSView()
        root.addSubview(glass)
        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            glass.topAnchor.constraint(equalTo: root.topAnchor),
            glass.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        panel.contentView = root
        self.panel = panel
        self.hosting = hosting
        fit()
        if let window {
            window.beginSheet(panel)
        } else {
            panel.level = .floating
            panel.center()
            panel.orderFrontRegardless()
        }
        observe()
    }

    public func dismiss() {
        watch?.cancel()
        watch = nil
        appliedFitKey = nil
        appliedFitSize = .zero
        guard let panel else { return }
        self.panel = nil
        hosting = nil
        if let parent = panel.sheetParent { parent.endSheet(panel) } else { panel.orderOut(nil) }
        onDismiss?()
    }

    private func cancel() {
        guard let content = source.content else { return dismiss() }
        let button = content.buttons.first(where: \.dismisses) ?? .done
        source.perform(button)
        dismiss()
    }

    func fit() {
        guard let panel, let hosting else { return }
        let key = source.content.map {
            FitKey(symbol: $0.symbol, title: $0.title, detail: $0.detail,
                   progressKind: ProgressLayoutKind($0.progress), link: $0.link, buttons: $0.buttons,
                   userScale: Typography.userScale, space2: Metrics.space2, space4: Metrics.space4,
                   space5: Metrics.space5, space6: Metrics.space6, iconSize: Metrics.iconSize,
                   paletteWidth: Metrics.paletteWidth)
        }
        if let key, appliedFitKey == key, appliedFitSize.width > 0, appliedFitSize.height > 0, panel.frame.size == appliedFitSize {
            return
        }
        let size = hosting.fittingSize
        fitMeasurementCount += 1
        guard size.width > 0, size.height > 0 else { return }
        if size != panel.frame.size { panel.setContentSize(size) }
        appliedFitKey = key
        appliedFitSize = panel.frame.size
    }

    /// Follows the source: resize on change, close on nil after content.
    private func observe() {
        let source = source
        watch = Task { [weak self] in
            var shown = false
            for await content in ObservationStream({ source.content }) {
                guard let self, !Task.isCancelled else { return }
                if content == nil {
                    if shown { self.dismiss() }
                    continue
                }
                shown = true
                self.fit()
            }
        }
    }
}

/// Borderless sheet panel that can take key (Escape, Return) when shown.
final class UpdateSheetPanel: NSPanel {
    var onCancel: (() -> Void)?

    override var canBecomeKey: Bool { true }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}
