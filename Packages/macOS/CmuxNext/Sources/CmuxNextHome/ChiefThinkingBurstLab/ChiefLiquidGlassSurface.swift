import AppKit
import CmuxNextDesign
import SwiftUI

/// Native macOS 26 Liquid Glass surface (`GlassPanelView` -> `NSGlassEffectView`),
/// automatically falling back to `NSVisualEffectView` on macOS 14/15 and an opaque
/// high-contrast surface under Reduce Transparency.
struct ChiefLiquidGlassBackdrop: NSViewRepresentable {
    var cornerRadius: CGFloat
    var style: CmuxNextDesign.Glass.Style = .regular
    var interactive: Bool = true
    var reduceTransparency: Bool = false

    func makeNSView(context: Context) -> NSView {
        if reduceTransparency {
            let opaque = NSView()
            opaque.wantsLayer = true
            opaque.layer?.cornerRadius = cornerRadius
            opaque.layer?.cornerCurve = .continuous
            opaque.layer?.masksToBounds = true
            opaque.layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
            opaque.layer?.borderWidth = 0.5
            opaque.layer?.borderColor = NSColor.separatorColor.cgColor
            return opaque
        }
        let panel = GlassPanelView(style: style, cornerRadius: cornerRadius, interactive: interactive)
        panel.tintColor = nil
        return panel
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let glass = nsView as? GlassPanelView {
            glass.cornerRadius = cornerRadius // concentric-allow: lab glass capsule radius controlled by caller
            glass.style = style
        } else if let layer = nsView.layer {
            layer.cornerRadius = cornerRadius
            layer.backgroundColor = NSColor.controlBackgroundColor.cgColor
            layer.borderColor = NSColor.separatorColor.cgColor
        }
    }
}

extension View {
    /// Applies a native macOS 26 Liquid Glass capsule/rounded backdrop with macOS 14/15
    /// and Reduce Transparency fallbacks, plus a crisp neutral hairline on dark/fallback surfaces.
    func chiefLiquidGlass(cornerRadius: CGFloat, interactive: Bool = true) -> some View {
        modifier(ChiefLiquidGlassModifier(cornerRadius: cornerRadius, interactive: interactive))
    }
}

private struct ChiefLiquidGlassModifier: ViewModifier {
    let cornerRadius: CGFloat
    let interactive: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content
            .background(
                ChiefLiquidGlassBackdrop(
                    cornerRadius: cornerRadius,
                    style: .regular,
                    interactive: interactive,
                    reduceTransparency: reduceTransparency
                )
                .id(reduceTransparency)
            )
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        colorScheme == .dark ? Color.white.opacity(0.11) : Color.black.opacity(0.08),
                        lineWidth: 0.5
                    )
                    .allowsHitTesting(false)
            )
    }
}

/// Real floating `NSPanel` Liquid Glass trace inspector (`OverlaySurfaceView`, macOS 26
/// `NSGlassEffectView` with automatic macOS 14/15 blur and Reduce Transparency fallback).
/// Never steals keyboard focus from the lab composer unless clicked inside.
final class ChiefTraceFloatingPanel: NSObject, NSWindowDelegate {
    private let panel: NSPanel
    private let surface: OverlaySurfaceView
    private let hosting: NSHostingView<ChiefTraceInspectorRootView>
    private weak var store: ChiefThinkingBurstLabStore?

    init(store: ChiefThinkingBurstLabStore) {
        self.store = store
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 390, height: 470),
            styleMask: [.borderless, .nonactivatingPanel, .resizable],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.minSize = NSSize(width: 340, height: 300)

        let root = ChiefTraceInspectorRootView(store: store, onClose: {})
        hosting = NSHostingView(rootView: root)
        hosting.translatesAutoresizingMaskIntoConstraints = false

        surface = CmuxNextDesign.Glass.makeOverlayPanel(content: nil, cornerRadius: 16, interactive: true, tone: .neutral) // concentric-allow: floating trace inspector NSPanel
        surface.samplesBehindWindow = true
        surface.contentView.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: surface.contentView.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: surface.contentView.trailingAnchor),
            hosting.topAnchor.constraint(equalTo: surface.contentView.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: surface.contentView.bottomAnchor),
        ])

        super.init()
        hosting.rootView = ChiefTraceInspectorRootView(store: store, onClose: { [weak self] in
            self?.close()
        })
        panel.delegate = self
        panel.contentView = surface
    }

    var isVisible: Bool { panel.isVisible }

    func show(relativeTo parentWindow: NSWindow, appearance: NSAppearance?) {
        panel.appearance = appearance
        if !panel.isVisible {
            let parentFrame = parentWindow.frame
            let width: CGFloat = 390
            let height: CGFloat = min(500, max(380, parentFrame.height - 140))
            let screen = parentWindow.screen ?? NSScreen.main
            let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

            var originX = parentFrame.maxX + 12
            if originX + width > visible.maxX - 12 {
                originX = max(visible.minX + 12, parentFrame.maxX - width - 20)
            }
            let originY = max(visible.minY + 20, parentFrame.maxY - height - 88)
            panel.setFrame(NSRect(x: originX, y: originY, width: width, height: height), display: true)
            parentWindow.addChildWindow(panel, ordered: .above)
        }
        panel.orderFront(nil)
    }

    func updateAppearance(_ appearance: NSAppearance?) {
        panel.appearance = appearance
    }

    func close() {
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }
}

/// Content rendered inside the floating Liquid Glass `NSPanel`.
struct ChiefTraceInspectorRootView: View {
    let store: ChiefThinkingBurstLabStore
    let onClose: () -> Void
    @State private var expandedStepIDs: Set<UUID> = []
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
                .overlay(LabPalette.hairlineBorder(for: colorScheme))
            if let trace = store.currentInspectedTrace {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            thoughtBanner(trace)
                            ForEach(trace.steps) { step in
                                stepCard(step)
                                    .id(step.id)
                            }
                        }
                        .padding(14)
                    }
                    .onChange(of: store.focusedStepID) { _, stepID in
                        guard let stepID else { return }
                        expandedStepIDs.insert(stepID)
                        if reduceMotion {
                            proxy.scrollTo(stepID, anchor: .center)
                        } else {
                            withAnimation(.easeOut(duration: 0.16)) {
                                proxy.scrollTo(stepID, anchor: .center)
                            }
                        }
                    }
                    .onAppear {
                        if let stepID = store.focusedStepID {
                            expandedStepIDs.insert(stepID)
                            proxy.scrollTo(stepID, anchor: .center)
                        }
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("No turn trace selected")
                        .font(.system(size: 13, weight: .medium))
                    Text("Run a turn or click any completed receipt to inspect every thinking state and tool call.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .padding(16)
                Spacer()
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(store.currentInspectedTrace?.isCompleted == true ? "Completed Turn Trace" : "Live Turn Trace")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                    if let trace = store.currentInspectedTrace {
                        Text(trace.formattedDuration(at: store.now))
                            .font(.system(size: 11, weight: .medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                if let trace = store.currentInspectedTrace {
                    let tools = trace.toolSteps.count
                    Text("\(trace.steps.count) events · \(tools) \(tools == 1 ? "tool" : "tools")")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .accessibilityLabel("Close trace inspector")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func thoughtBanner(_ trace: LabTurnTrace) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(trace.isCompleted ? "FINAL THOUGHT" : "CURRENT THOUGHT")
                .font(.system(size: 10, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(.secondary)
            Text(trace.currentThought)
                .font(.system(size: 12))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(LabPalette.subtleSurface(for: colorScheme))
        )
    }

    private func stepCard(_ step: LabTraceStep) -> some View {
        let isExpanded = expandedStepIDs.contains(step.id) || store.focusedStepID == step.id
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                if reduceMotion {
                    toggle(step.id)
                } else {
                    withAnimation(.easeOut(duration: 0.14)) { toggle(step.id) }
                }
            } label: {
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: step.kind.sfSymbol)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(step.status == .running ? .primary : .secondary)
                        .frame(width: 16)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(step.title)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text("\(step.toolName) · \(step.target)")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 6)
                    Text(formatStepDuration(step))
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.secondary)
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()

            if isExpanded {
                Divider()
                    .overlay(LabPalette.hairlineBorder(for: colorScheme))
                    .padding(.horizontal, 10)
                VStack(alignment: .leading, spacing: 6) {
                    if let thought = step.thoughtDetail {
                        Text(thought)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    detailCodeBlock(label: "INPUT", text: step.inputPreview)
                    detailCodeBlock(label: "OUTPUT", text: step.outputPreview)
                }
                .padding(10)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(LabPalette.subtleSurface(for: colorScheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(LabPalette.hairlineBorder(for: colorScheme), lineWidth: 0.5)
        )
    }

    private func detailCodeBlock(label: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 9.5, weight: .semibold))
                .tracking(0.5)
                .foregroundStyle(.tertiary)
            Text(text)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.primary.opacity(0.9))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func toggle(_ id: UUID) {
        if expandedStepIDs.contains(id) {
            expandedStepIDs.remove(id)
            if store.focusedStepID == id { store.focusedStepID = nil }
        } else {
            expandedStepIDs.insert(id)
        }
    }

    private func formatStepDuration(_ step: LabTraceStep) -> String {
        if step.status == .running {
            return String(format: "%.1fs · now", step.duration)
        }
        return String(format: "%.1fs", max(0.1, step.duration))
    }
}
