#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI
import UIKit

/// Engine C: the agent chat's transcript in SwiftUI alone. A `ScrollView` over a `LazyVStack` of
/// the shared transcript rows (`ChatRowView`), positioned with `ScrollPosition` and
/// `defaultScrollAnchor(.bottom)`, measured with `onScrollGeometryChange` (following, the jump
/// button, reading older history ahead) and docked to the keyboard through the bottom safe area.
struct EngineCTranscript: View {
    let context: ChatEngineContext
    @State private var model: EngineCModel
    /// The page's frame in the window (a workspace tab's composer is placed by window y).
    @State private var pageFrame: CGRect = .zero
    /// A workspace tab's space under the rows (its composer's top, from the page's bottom).
    @State private var externalInset: CGFloat?

    init(context: ChatEngineContext) {
        self.context = context
        let model = EngineCModel.model(store: context.store, surface: context.surface)
        context.configureRows(model.rowContext)
        _model = State(initialValue: model)
    }

    var body: some View {
        @Bindable var model = model
        let surface = context.surface
        let store = context.store
        let display = ChatDisplayPreferences.shared.settings(for: store.summary)
        ScrollView {
            EngineCRows(model: model, display: display)
        }
        .scrollPosition($model.position)
        // The newest row on open, and rows shorter than the screen sit on the composer.
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(.bottom, for: .alignment)
        // Following: a growing answer, a new row and the keyboard keep the newest line on the
        // composer. Scrolled up (or a tapped disclosure settling): the reader's rows stay put.
        .defaultScrollAnchor(surface.following && model.foldHolds == 0 ? .bottom : nil, for: .sizeChanges)
        .onScrollGeometryChange(for: EngineCGeometry.self, of: { EngineCGeometry($0) }) { old, new in
            model.geometryChanged(from: old, to: new, onUserScroll: context.onUserScroll)
        }
        .onScrollPhaseChange { _, new in model.phaseChanged(new) }
        .scrollDismissesKeyboard(.interactively)
        .scrollEdgeEffectStyle(.soft, for: .top)
        .contentMargins(.top, context.topInset ?? 0, for: .scrollContent)
        .contentMargins(.top, context.topInset ?? 0, for: .scrollIndicators)
        // Safari's bottom bar: a tap on the page while the field is being edited lowers the keyboard
        // (CMUX-34); the tap still reaches the row under it.
        .simultaneousGesture(TapGesture().onEnded {
            if surface.composerFocused { surface.composerFocused = false }
        })
        .overlay {
            if !store.hasTurns {
                context.empty
                    .padding(.horizontal, 20)
                    .padding(.top, context.topInset ?? 0)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
            }
        }
        // 8 pt above the composer's top, at a fixed size (the circle shows by `surface.showJump`).
        .overlay(alignment: .bottom) {
            context.jump
                .frame(width: ChatTranscriptController.jumpHostSize, height: ChatTranscriptController.jumpHostSize)
        }
        .safeAreaInset(edge: .bottom, spacing: ChatTranscriptController.contentGap) {
            bottom
        }
        .background { Color.cmuxMobileBackground.ignoresSafeArea() }
        .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { frame in
            pageFrame = frame
        }
        .onGeometryChange(for: CGFloat.self, of: { $0.frame(in: .global).minY + $0.safeAreaInsets.top }) { top in
            // The composer's slash-command list rises no higher than under the header.
            let ceiling = max(top, pageFrame.minY + (context.topInset ?? 0)) + ChatTranscriptController.contentGap
            if surface.stackCeiling.map({ abs($0 - ceiling) > 0.5 }) ?? true { surface.stackCeiling = ceiling }
        }
        .onChange(of: externalTarget, initial: true) { _, target in
            guard context.placement == .external else { return }
            placeExternal(target)
        }
        .onAppear { model.appeared() }
        .onDisappear { model.disappeared() }
    }

    /// The pushed chat: the composer, 8 pt above the keyboard or the home indicator (the bottom
    /// safe area moves in the keyboard's own animation). A workspace tab: the room its composer
    /// (the tab's accessory) takes.
    @ViewBuilder
    private var bottom: some View {
        if context.placement == .owned, let dock = context.dock {
            dock
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, ChatTranscriptController.dockGap)
        } else {
            Color.clear
                .frame(height: externalInset ?? externalTarget)
                .allowsHitTesting(false)
        }
    }

    /// A workspace tab's composer top, from the page's bottom: its measured frame (window space),
    /// else the last resting stack measured (`AgentChatSurface.placementStack`).
    private var externalTarget: CGFloat {
        let surface = context.surface
        if let maxY = surface.stackMaxY, let height = surface.stackHeight, pageFrame.height > 0 {
            return max(0, pageFrame.maxY - (maxY - height))
        }
        let stack = surface.placementStack
        return max(0, stack.height + stack.bottomGap)
    }

    /// Follows the tab's composer. Its frame changes once per move (the keyboard, its growth),
    /// so the inset rides the keyboard's spring from that frame on, as the composer does.
    private func placeExternal(_ target: CGFloat) {
        let surface = context.surface
        if let maxY = surface.stackMaxY, let height = surface.stackHeight, height > 0, !surface.composerFocused, pageFrame.height > 0 {
            let resting = ChatRestingStack(height: height, bottomGap: pageFrame.maxY - maxY)
            if surface.restingStack != resting { surface.restingStack = resting }
            AgentChatSurface.lastRestingStack = resting
        }
        guard let shown = externalInset, abs(shown - target) > 0.5 else {
            if externalInset == nil { externalInset = target }
            return
        }
        if let spring = EngineCMotion.keyboard.unlessReduceMotion {
            withAnimation(spring) { externalInset = target }
        } else {
            externalInset = target
        }
    }
}

/// The rows. Its own view, so a new scroll position (the top row SwiftUI tracks as the reader
/// scrolls) never walks the row list again: only `rows` (a row came or went) and `trailingGap`
/// draw it again.
private struct EngineCRows: View {
    let model: EngineCModel
    let display: ChatDisplaySettings

    var body: some View {
        LazyVStack(spacing: 0) {
            ForEach(model.rows) { row in
                EngineCRowView(model: row, context: model.rowContext, frames: model.frames)
            }
        }
        .scrollTargetLayout()
        .coordinateSpace(.named(EngineCSpace.name))
        .background(alignment: .topLeading) {
            EngineCAnchor(model: model).frame(width: 1, height: 1)
        }
        .padding(.bottom, model.trailingGap)
        // Text and Width: the chat's column and its own text size.
        .frame(maxWidth: display.fullWidth ? .infinity : ChatDisplaySettings.standardColumn + 40)
        .frame(maxWidth: .infinity)
        .modifier(ChatTextSize(display: display))
    }
}

/// One row: the shared row view with its gap above and the transcript's 20 pt margins. Reads only
/// its own model, so a streamed token draws this row and no other.
private struct EngineCRowView: View {
    let model: EngineCRow
    let context: ChatRowContext
    let frames: EngineCFrames

    var body: some View {
        let row = model.row
        let id = model.id
        ChatRowView(row: row, context: context)
            // Find in Chat's mark: a tinted rounded background 6 pt past the row.
            .background {
                if model.marked {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.yellow.opacity(0.28))
                        .padding(-6)
                }
            }
            .accessibilityAddTraits(model.marked ? .isSelected : [])
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(EngineCSpace.name)) }) { frame in
                frames.set(id, frame)
            }
            .padding(.top, CGFloat(row.gap))
            .padding(.horizontal, 20)
            // A row that arrived live fades in as it first shows (Reduce Motion: none are marked).
            .opacity(model.fadesIn ? 0 : 1)
            .onAppear {
                guard model.fadesIn else { return }
                // motion: allow a 0.15 s fade of a newly arrived row; Reduce Motion skips it.
                withAnimation(.easeOut(duration: 0.15)) { model.fadesIn = false }
            }
            .onDisappear { frames.remove(id) }
    }
}

/// A 1 pt view at the row stack's origin: the bench reads the stack's drawn place from it, and the
/// scroll view SwiftUI made (`ChatBenchProbe`). Draws nothing and takes no touch.
private struct EngineCAnchor: UIViewRepresentable {
    let model: EngineCModel

    func makeUIView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        view.model = model
        return view
    }

    func updateUIView(_ view: AnchorView, context: Context) {
        view.model = model
    }

    final class AnchorView: UIView {
        weak var model: EngineCModel?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil, let model else { return }
            model.stackView = self
            var view = superview
            while let next = view {
                if let scroll = next as? UIScrollView {
                    model.scrollView = scroll
                    break
                }
                view = next.superview
            }
        }
    }
}

/// Engine C's motion.
enum EngineCMotion {
    /// The system keyboard's spring on iOS 26/27 (CASpringAnimation mass 1, stiffness 555.027,
    /// damping 47.118: response 0.267 s, critically damped), for what follows a workspace tab's
    /// composer, which moves on it.
    static let keyboard = Animation.interpolatingSpring(mass: 1, stiffness: 555.027, damping: 47.118)
}
#endif
