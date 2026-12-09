import AppKit
import CmuxAgentBrands
import CmuxHomeRender
import CmuxNextDesign
import CmuxNextHomeModel
import Observation
import SwiftUI

// MARK: - Observable View Model (Shared by Inline Meet Chief Pill & Unified Floating Chief Model Picker)

@MainActor
@Observable
final class HomeChiefOnboardingViewModel {
    struct SearchableModelRow: Identifiable, Equatable {
        let harnessID: String
        let model: HomeChiefOnboardingEngine.ModelOption
        let showHarnessMark: Bool

        var id: String { "\(harnessID)::\(model.id)" }
    }

    enum PickerFocusZone: Equatable {
        case rail
        case models
        case reasoning
        case footerAction
        case moreSettings
    }

    enum PickerKey {
        case up
        case down
        case left
        case right
        case tab
        case backtab
        case returnKey
        case escape
    }

    var state: HomeChiefOnboardingState?
    var isInlinePickerOpen = false
    var isFloatingPickerOpen = false
    var isPickerOpen: Bool { isInlinePickerOpen || isFloatingPickerOpen }
    var browsedHarnessID: String = ChiefBackend.claude.id
    var searchQuery = ""
    var highlightedRowID: String?
    var highlightedEffortValue: String?
    var focusZone: PickerFocusZone = .models
    var searchFocusTrigger = 0
    var pillFrameInCard: CGRect = .zero

    var scale: CGFloat = 1
    var isDark = true
    var bubbleFill = Color.clear
    var bubbleText = Color.primary
    var accent = Color.accentColor
    var onAccent = Color.white
    var danger = Color(nsColor: .systemRed)

    @ObservationIgnored private var lastPhase: HomeChiefOnboardingEngine.ProbePhase?
    @ObservationIgnored var onAction: (HomeChiefOnboardingAction) -> Void = { _ in }
    @ObservationIgnored var onToggleInlinePicker: () -> Void = {}
    @ObservationIgnored var onClosePicker: (_ returnFocus: Bool) -> Void = { _ in }
    @ObservationIgnored var onLayoutChanged: () -> Void = {}

    func apply(_ next: HomeChiefOnboardingState) {
        let phaseChanged = next.engine?.phase != lastPhase
        let simChanged = next.simulation != state?.simulation
        state = next
        if simChanged {
            searchQuery = ""
            if isInlinePickerOpen {
                onClosePicker(false)
            }
        }
        if let engine = next.engine {
            if phaseChanged || simChanged {
                lastPhase = engine.phase
                switch engine.phase {
                case .noAgentsConnected:
                    browsedHarnessID = HomeChiefOnboardingEngine.particle
                    if isInlinePickerOpen {
                        onClosePicker(false)
                    }
                case .ready:
                    browsedHarnessID = engine.harness ?? ChiefBackend.claude.id
                case .checking:
                    if isInlinePickerOpen {
                        onClosePicker(false)
                    }
                }
            } else if !isPickerOpen, let active = engine.harness {
                browsedHarnessID = active
            }
        }
        syncHighlight()
        onLayoutChanged()
    }

    func prepareForOpen() {
        searchQuery = ""
        focusZone = .models
        if let engine = state?.engine {
            if engine.isCleanMacFallback {
                browsedHarnessID = HomeChiefOnboardingEngine.particle
            } else if let active = engine.harness {
                browsedHarnessID = active
            }
        }
        syncHighlight()
        searchFocusTrigger &+= 1
    }

    func didCloseInlinePicker() {
        isInlinePickerOpen = false
        if !isFloatingPickerOpen {
            searchQuery = ""
            focusZone = .models
        }
    }

    func didCloseFloatingPicker() {
        isFloatingPickerOpen = false
        if !isInlinePickerOpen {
            searchQuery = ""
            focusZone = .models
        }
    }

    func browseHarness(_ id: String) {
        browsedHarnessID = id
        searchQuery = ""
        syncHighlight()
    }

    func filteredModelRows(for engine: HomeChiefOnboardingEngine) -> [SearchableModelRow] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !q.isEmpty {
            var matches: [SearchableModelRow] = []
            for row in engine.railRows {
                let harnessMatches = row.title.lowercased().contains(q) || row.id.lowercased().contains(q)
                for option in row.models {
                    let modelMatches = option.title.lowercased().contains(q)
                        || (option.value?.lowercased().contains(q) ?? false)
                    if harnessMatches || modelMatches {
                        matches.append(SearchableModelRow(harnessID: row.id, model: option, showHarnessMark: true))
                    }
                }
            }
            return matches
        }
        guard let browsed = engine.row(for: browsedHarnessID) else { return [] }
        return browsed.models.map { SearchableModelRow(harnessID: browsed.id, model: $0, showHarnessMark: false) }
    }

    func focusedModelRow(for engine: HomeChiefOnboardingEngine, in rows: [SearchableModelRow]) -> SearchableModelRow? {
        rows.first(where: { $0.id == highlightedRowID })
            ?? rows.first(where: { $0.harnessID == engine.harness && $0.model.value == engine.model })
            ?? rows.first
    }

    func browsedRow(for engine: HomeChiefOnboardingEngine, focusedModel: SearchableModelRow?) -> HomeChiefOnboardingEngine.HarnessRow {
        engine.row(for: focusedModel?.harnessID ?? browsedHarnessID)
            ?? engine.row(for: browsedHarnessID)
            ?? engine.harnesses.first
            ?? engine.particleFallback
    }

    func defaultEffort(for row: SearchableModelRow, engine: HomeChiefOnboardingEngine) -> String? {
        let efforts = row.model.efforts
        guard !efforts.isEmpty else { return nil }
        if row.harnessID == engine.harness, row.model.value == engine.model,
           let active = engine.effort, efforts.contains(where: { $0.value == active }) {
            return active
        }
        if let modelDefault = row.model.defaultEffort, efforts.contains(where: { $0.value == modelDefault }) {
            return modelDefault
        }
        if let preferred = HomeChiefOnboardingEngine.autoPickPriority.first(where: { $0.harnessID == row.harnessID })?.preferredEffort,
           efforts.contains(where: { $0.value == preferred }) {
            return preferred
        }
        if efforts.contains(where: { $0.value == "medium" }) { return "medium" }
        if efforts.contains(where: { $0.value == "high" }) { return "high" }
        return efforts.first?.value
    }

    func syncHighlight() {
        guard let engine = state?.engine else {
            highlightedRowID = nil
            highlightedEffortValue = nil
            return
        }
        let rows = filteredModelRows(for: engine)
        if let current = highlightedRowID, rows.contains(where: { $0.id == current }) {
            // Keep current row highlight.
        } else if let activeHarness = engine.harness,
                  let activeMatch = rows.first(where: { $0.harnessID == activeHarness && $0.model.value == engine.model }) {
            highlightedRowID = activeMatch.id
        } else {
            highlightedRowID = rows.first?.id
        }
        syncEffortHighlight(for: engine, rows: rows)
    }

    func syncEffortHighlight(for engine: HomeChiefOnboardingEngine, rows: [SearchableModelRow]? = nil) {
        let modelRows = rows ?? filteredModelRows(for: engine)
        guard let focused = focusedModelRow(for: engine, in: modelRows) else {
            highlightedEffortValue = nil
            return
        }
        let values = focused.model.efforts.compactMap(\.value)
        guard !values.isEmpty else {
            highlightedEffortValue = nil
            return
        }
        if let current = highlightedEffortValue, values.contains(current) {
            return
        }
        highlightedEffortValue = defaultEffort(for: focused, engine: engine) ?? values.first
    }

    func setHighlightedModelRow(_ row: SearchableModelRow, engine: HomeChiefOnboardingEngine) {
        highlightedRowID = row.id
        highlightedEffortValue = defaultEffort(for: row, engine: engine)
    }

    // MARK: - Full Keyboard Navigation

    func handleKey(_ key: PickerKey) {
        guard let engine = state?.engine else {
            if key == .escape { onClosePicker(true) }
            return
        }
        let rows = filteredModelRows(for: engine)
        let focusedModel = focusedModelRow(for: engine, in: rows)
        let currentBrowsed = browsedRow(for: engine, focusedModel: focusedModel)
        let isSearching = !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasReasoning = currentBrowsed.availability.isReady && !(focusedModel?.model.efforts.isEmpty ?? true)
        let hasFooterAction = currentBrowsed.availability.needsSignIn || currentBrowsed.availability.needsInstall
        let hasModelsList = isSearching ? !rows.isEmpty : (currentBrowsed.availability.isReady || currentBrowsed.isFreeFallback) && !rows.isEmpty

        switch key {
        case .escape:
            onClosePicker(true)

        case .up:
            switch focusZone {
            case .rail:
                moveRail(delta: -1, engine: engine)
            case .models:
                if hasModelsList {
                    moveModelHighlight(delta: -1, engine: engine, rows: rows)
                } else if hasFooterAction {
                    focusZone = .footerAction
                }
            case .reasoning:
                moveEffortHighlight(delta: -1, engine: engine, focused: focusedModel)
            case .footerAction:
                focusZone = hasModelsList ? .models : .rail
            case .moreSettings:
                focusZone = hasReasoning ? .reasoning : (hasModelsList ? .models : .rail)
            }

        case .down:
            switch focusZone {
            case .rail:
                moveRail(delta: 1, engine: engine)
            case .models:
                if hasModelsList {
                    moveModelHighlight(delta: 1, engine: engine, rows: rows)
                } else if hasFooterAction {
                    focusZone = .footerAction
                }
            case .reasoning:
                moveEffortHighlight(delta: 1, engine: engine, focused: focusedModel)
            case .footerAction:
                focusZone = .moreSettings
            case .moreSettings:
                focusZone = hasReasoning ? .reasoning : (hasModelsList ? .models : .rail)
            }

        case .left:
            switch focusZone {
            case .rail:
                break
            case .models:
                focusZone = .rail
            case .reasoning:
                focusZone = hasModelsList ? .models : (hasFooterAction ? .footerAction : .rail)
            case .footerAction:
                focusZone = .rail
            case .moreSettings:
                focusZone = hasFooterAction ? .footerAction : (hasModelsList ? .models : .rail)
            }

        case .right:
            switch focusZone {
            case .rail:
                focusZone = hasModelsList ? .models : (hasFooterAction ? .footerAction : .moreSettings)
            case .models:
                if hasReasoning {
                    focusZone = .reasoning
                    syncEffortHighlight(for: engine, rows: rows)
                } else {
                    focusZone = .moreSettings
                }
            case .reasoning:
                break
            case .footerAction:
                focusZone = .moreSettings
            case .moreSettings:
                break
            }

        case .tab, .backtab:
            var order: [PickerFocusZone] = [.rail]
            if hasModelsList { order.append(.models) }
            if hasReasoning { order.append(.reasoning) }
            if hasFooterAction { order.append(.footerAction) }
            order.append(.moreSettings)
            let delta = key == .tab ? 1 : -1
            if let idx = order.firstIndex(of: focusZone) {
                focusZone = order[(idx + delta + order.count) % order.count]
            } else {
                focusZone = order.first ?? .models
            }
            if focusZone == .reasoning {
                syncEffortHighlight(for: engine, rows: rows)
            }

        case .returnKey:
            switch focusZone {
            case .rail:
                if !currentBrowsed.availability.isReady && !currentBrowsed.isFreeFallback {
                    onClosePicker(false)
                    onAction(.signIn(currentBrowsed.id))
                } else {
                    focusZone = .models
                }
            case .models:
                if !isSearching && !currentBrowsed.availability.isReady && !currentBrowsed.isFreeFallback {
                    onClosePicker(false)
                    onAction(.signIn(currentBrowsed.id))
                } else if let chosen = focusedModel {
                    pickModelRow(chosen, engine: engine, closeAfter: true)
                }
            case .reasoning:
                if let chosen = focusedModel,
                   let value = highlightedEffortValue ?? defaultEffort(for: chosen, engine: engine) {
                    pickReasoningEffort(value, for: chosen, engine: engine, closeAfter: true)
                }
            case .footerAction:
                onClosePicker(false)
                onAction(.signIn(currentBrowsed.id))
            case .moreSettings:
                onClosePicker(false)
                onAction(.openMoreSettings)
            }
        }
    }

    private func moveRail(delta: Int, engine: HomeChiefOnboardingEngine) {
        let rail = engine.railRows
        guard !rail.isEmpty else { return }
        if let idx = rail.firstIndex(where: { $0.id == browsedHarnessID }) {
            let nextIdx = (idx + delta + rail.count) % rail.count
            browseHarness(rail[nextIdx].id)
        } else {
            browseHarness(rail[0].id)
        }
    }

    private func moveModelHighlight(delta: Int, engine: HomeChiefOnboardingEngine, rows: [SearchableModelRow]) {
        guard !rows.isEmpty else {
            highlightedRowID = nil
            return
        }
        let chosen: SearchableModelRow
        if let current = highlightedRowID, let idx = rows.firstIndex(where: { $0.id == current }) {
            chosen = rows[(idx + delta + rows.count) % rows.count]
        } else {
            chosen = delta >= 0 ? rows[0] : rows[rows.count - 1]
        }
        setHighlightedModelRow(chosen, engine: engine)
    }

    private func moveEffortHighlight(delta: Int, engine: HomeChiefOnboardingEngine, focused: SearchableModelRow?) {
        guard let focused else { return }
        let values = focused.model.efforts.compactMap(\.value)
        guard !values.isEmpty else { return }
        if let current = highlightedEffortValue, let idx = values.firstIndex(of: current) {
            highlightedEffortValue = values[(idx + delta + values.count) % values.count]
        } else {
            highlightedEffortValue = defaultEffort(for: focused, engine: engine) ?? values[0]
        }
    }

    func pickModelRow(_ row: SearchableModelRow, engine: HomeChiefOnboardingEngine, closeAfter: Bool) {
        guard let harnessRow = engine.row(for: row.harnessID) else { return }
        if !harnessRow.availability.isReady {
            onClosePicker(false)
            onAction(.signIn(row.harnessID))
            return
        }
        let chosenEffort = defaultEffort(for: row, engine: engine)
        browsedHarnessID = row.harnessID
        highlightedRowID = row.id
        highlightedEffortValue = chosenEffort
        onAction(.select(harness: row.harnessID, model: row.model.value, effort: chosenEffort))
        if closeAfter {
            onClosePicker(true)
        }
    }

    func pickReasoningEffort(_ effortValue: String, for modelRow: SearchableModelRow,
                             engine: HomeChiefOnboardingEngine, closeAfter: Bool = true) {
        guard let harnessRow = engine.row(for: modelRow.harnessID) else { return }
        if !harnessRow.availability.isReady {
            onClosePicker(false)
            onAction(.signIn(modelRow.harnessID))
            return
        }
        browsedHarnessID = modelRow.harnessID
        highlightedRowID = modelRow.id
        highlightedEffortValue = effortValue
        onAction(.select(harness: modelRow.harnessID, model: modelRow.model.value, effort: effortValue))
        if closeAfter {
            onClosePicker(true)
        }
    }

    func applyTheme(bubbles: HomePalette, danger: NSColor) {
        let bubbleNS = NSColor(cgColor: bubbles.incomingBubble.cgColor) ?? .clear
        let textNS = NSColor(cgColor: bubbles.incomingText.cgColor) ?? .labelColor
        let sent = bubbles.outgoingGradient.first?.color ?? HomeColor(red: 0, green: 0.48, blue: 1)
        let accentNS = NSColor(cgColor: sent.cgColor) ?? .controlAccentColor
        let onAccentNS = NSColor(cgColor: bubbles.outgoingText.cgColor) ?? .white

        if let srgb = bubbleNS.usingColorSpace(.sRGB) {
            isDark = (0.2126 * srgb.redComponent + 0.7152 * srgb.greenComponent + 0.0722 * srgb.blueComponent) < 0.5
        }
        bubbleFill = Color(nsColor: bubbleNS)
        bubbleText = Color(nsColor: textNS)
        accent = Color(nsColor: accentNS)
        onAccent = Color(nsColor: onAccentNS)
        self.danger = Color(nsColor: danger)
    }

    /// Renders a harness brand mark using `AgentBrandCatalog` (Claude & Antigravity in brand ink,
    /// Codex & Particle-1 as template images that follow the current text ink).
    static func brandImage(for id: String, dark: Bool, size: CGFloat) -> NSImage {
        let brandID: AgentBrandID? = id == HomeChiefOnboardingEngine.particle ? .particle : AgentBrandCatalog.brand(for: id)
        guard let brandID, let spec = AgentBrandCatalog.spec(for: brandID)?.variant(forPointSize: Double(size)) else {
            let fallback = NSImage(systemSymbolName: "sparkle", accessibilityDescription: nil) ?? NSImage()
            fallback.isTemplate = true
            return fallback
        }
        let colored = brandID.rawValue == "claude" || brandID.rawValue == "gemini"
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            AgentBrandRenderer.draw(spec, in: context, rect: rect, style: colored ? .brand : .mono, dark: dark,
                                    monoColor: CGColor(gray: 0, alpha: 1), flipped: false) // colour-allow: mono template ink
            return true
        }
        image.isTemplate = !colored
        image.accessibilityDescription = spec.name
        return image
    }
}

// MARK: - Hosting Factories (Keeps SwiftUI Inside This File, Pure AppKit in Panel & Card Hosts)

@MainActor
final class ChiefOnboardingHostingBox {
    let view: NSView
    private let controller: NSHostingController<HomeChiefOnboardingView>

    init(model: HomeChiefOnboardingViewModel) {
        let controller = NSHostingController(rootView: HomeChiefOnboardingView(model: model))
        controller.sizingOptions = []
        self.controller = controller
        self.view = controller.view
    }

    func height(for width: CGFloat) -> CGFloat {
        let clampedWidth = max(260, width)
        let size = controller.sizeThatFits(in: CGSize(width: clampedWidth, height: 1600))
        return ceil(max(120, size.height))
    }
}

@MainActor
func makeChiefModelPickerHostingView(model: HomeChiefOnboardingViewModel) -> NSView {
    ThemedHostingView(rootView: HomeChiefModelPickerView(model: model), actsOnFirstClick: true)
}

// MARK: - Inline Meet Chief View (Strictly Top-Pinned Resting State + Clean Mac Setup Block)

struct HomeChiefOnboardingView: View {
    @Bindable var model: HomeChiefOnboardingViewModel
    @State private var hoveredParticleCard = false
    @State private var hoveredCleanAgentID: String?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var s: CGFloat { model.scale }
    private var maxBubbleWidth: CGFloat { 468 * s }
    private var bubbleRadius: CGFloat { 16 * s }
    private var hairlineColor: Color { Color.primary.opacity(model.isDark ? 0.14 : 0.10) }

    var body: some View {
        if let state = model.state {
            VStack(alignment: .leading, spacing: 6 * s) {
                introBubble
                statusBubble(state: state)

                if let queued = state.queuedPrompt, !queued.isEmpty {
                    queuedPromptRow(queued)
                }

                if let engine = state.engine, engine.isCleanMacFallback {
                    cleanMacSetupBlock(engine: engine)
                        .padding(.top, 4 * s)

                    if state.isDevBuild || state.reopened {
                        devUtilityRow(state: state)
                            .padding(.top, 2 * s)
                    }
                } else {
                    pillRow(state: state)
                        .padding(.top, 4 * s)
                }
            }
            .coordinateSpace(name: "chiefOnboardingCard")
            .frame(maxWidth: maxBubbleWidth, alignment: .topLeading)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(HomeChiefOnboardingStrings.accessibilityTitle)
        }
    }

    // MARK: - Chief Opening Message (Plain Chat Text, Zero Card)

    private var introBubble: some View {
        VStack(alignment: .leading, spacing: 8 * s) {
            Text(HomeChiefOnboardingStrings.introMessage)
                .font(.system(size: 13 * s, weight: .regular))
                .lineSpacing(3 * s)
                .foregroundStyle(model.bubbleText)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 5 * s) {
                Text(HomeChiefOnboardingStrings.capabilitiesHeading)
                    .font(.system(size: 12.5 * s, weight: .medium))
                    .foregroundStyle(model.bubbleText)

                ForEach(HomeChiefOnboardingStrings.capabilities, id: \.self) { item in
                    HStack(alignment: .firstTextBaseline, spacing: 8 * s) {
                        Circle()
                            .fill(model.bubbleText.opacity(0.45))
                            .frame(width: 4 * s, height: 4 * s)
                            .alignmentGuide(.firstTextBaseline) { d in d[VerticalAlignment.center] + 3 * s }
                            .accessibilityHidden(true)

                        Text(item)
                            .font(.system(size: 13 * s, weight: .regular))
                            .lineSpacing(2.5 * s)
                            .foregroundStyle(model.bubbleText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .textSelection(.enabled)
        .padding(.horizontal, 13 * s)
        .padding(.vertical, 10 * s)
        .frame(maxWidth: maxBubbleWidth, alignment: .leading)
        .background(model.bubbleFill, in: RoundedRectangle(cornerRadius: bubbleRadius, style: .continuous))
    }

    // MARK: - Transparent Auto-Pick Status Line

    @ViewBuilder
    private func statusBubble(state: HomeChiefOnboardingState) -> some View {
        let engine = state.engine
        Group {
            if let engine, !engine.isChecking {
                Text(engine.isCleanMacFallback
                     ? HomeChiefOnboardingStrings.cleanMacStatement
                     : HomeChiefOnboardingStrings.readyStatement(engine: engine))
                    .font(.system(size: 13 * s, weight: .regular))
                    .lineSpacing(3 * s)
                    .foregroundStyle(model.bubbleText)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            } else {
                HStack(spacing: 8 * s) {
                    ProgressView()
                        .controlSize(.mini)
                    Text(HomeChiefOnboardingStrings.checkingModels)
                        .font(.system(size: 13 * s, weight: .regular))
                        .foregroundStyle(model.bubbleText.opacity(0.85))
                }
            }
        }
        .padding(.horizontal, 13 * s)
        .padding(.vertical, 9 * s)
        .frame(maxWidth: maxBubbleWidth, alignment: .leading)
        .background(model.bubbleFill, in: RoundedRectangle(cornerRadius: bubbleRadius, style: .continuous))
    }

    // MARK: - Queued Prompt Indicator (Sent While Startup Probe Runs)

    private func queuedPromptRow(_ prompt: String) -> some View {
        HStack(spacing: 7 * s) {
            ProgressView()
                .controlSize(.mini)
            Text(HomeChiefOnboardingStrings.finishingModelCheck)
                .font(.system(size: 12 * s, weight: .medium))
                .foregroundStyle(.cmuxSecondary)
            Text("“\(prompt)”")
                .font(.system(size: 12 * s, weight: .regular))
                .foregroundStyle(.cmuxSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(prompt)
        }
        .padding(.horizontal, 4 * s)
        .padding(.top, 2 * s)
    }

    // MARK: - Clean Mac Setup Block (0 Agents Signed In)

    private func cleanMacSetupBlock(engine: HomeChiefOnboardingEngine) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            // Primary zero-setup option: Start free with Particle-1
            Button {
                model.onAction(.harness(HomeChiefOnboardingEngine.particle))
            } label: {
                HStack(alignment: .center, spacing: 10 * s) {
                    ChiefOnboardingBrandIcon(id: HomeChiefOnboardingEngine.particle, isDark: model.isDark, size: 18 * s)
                        .frame(width: 28 * s, height: 28 * s)
                        .background(
                            RoundedRectangle(cornerRadius: 8 * s, style: .continuous)
                                .fill(Color.primary.opacity(model.isDark ? 0.10 : 0.06))
                        )

                    VStack(alignment: .leading, spacing: 2 * s) {
                        HStack(spacing: 6 * s) {
                            Text(HomeChiefOnboardingStrings.cleanMacParticleTitle)
                                .font(.system(size: 13.5 * s, weight: .semibold))
                                .foregroundStyle(.primary)

                            Text(HomeChiefOnboardingStrings.particleFreeBadge)
                                .font(.system(size: 10.5 * s, weight: .medium))
                                .foregroundStyle(Color(nsColor: .systemGreen))
                                .padding(.horizontal, 6 * s)
                                .padding(.vertical, 1.5 * s)
                                .background(
                                    Capsule(style: .continuous)
                                        .fill(Color(nsColor: .systemGreen).opacity(model.isDark ? 0.18 : 0.12))
                                )
                        }

                        Text(HomeChiefOnboardingStrings.cleanMacParticleSubtitle)
                            .font(.system(size: 11.5 * s, weight: .regular))
                            .foregroundStyle(.cmuxSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }

                    Spacer(minLength: 8 * s)

                    Image(systemName: "arrow.right")
                        .font(.system(size: 12 * s, weight: .medium))
                        .foregroundStyle(.cmuxSecondary)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 12 * s)
                .padding(.vertical, 11 * s)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 10 * s, style: .continuous)
                        .fill(hoveredParticleCard
                              ? Color.primary.opacity(model.isDark ? 0.11 : 0.07)
                              : Color.primary.opacity(model.isDark ? 0.05 : 0.03))
                )
                .animation(Motion.feedback.animation(.hover), value: hoveredParticleCard)
                .contentShape(RoundedRectangle(cornerRadius: 10 * s, style: .continuous))
            }
            .buttonStyle(.cmuxPressFill)
            .focusEffectDisabled()
            .onHover { inside in
                hoveredParticleCard = inside
            }
            .padding(6 * s)

            Rectangle()
                .fill(hairlineColor)
                .frame(height: 0.5)

            // Secondary local-agent section: Claude Code, Antigravity, Codex in priority order.
            VStack(alignment: .leading, spacing: 2 * s) {
                Text(HomeChiefOnboardingStrings.cleanMacConnectHeading)
                    .font(.system(size: 11.5 * s, weight: .medium))
                    .foregroundStyle(.cmuxSecondary)
                    .padding(.horizontal, 10 * s)
                    .padding(.top, 8 * s)
                    .padding(.bottom, 4 * s)

                ForEach(engine.harnesses) { row in
                    cleanMacAgentRow(row: row)
                }
            }
            .padding(.horizontal, 6 * s)
            .padding(.bottom, 6 * s)
        }
        .frame(maxWidth: maxBubbleWidth, alignment: .leading)
        .chiefGlassPanel(cornerRadius: 14 * s, reduceTransparency: reduceTransparency)
    }

    private func cleanMacAgentRow(row: HomeChiefOnboardingEngine.HarnessRow) -> some View {
        let isHovered = hoveredCleanAgentID == row.id
        let title = HomeChiefOnboardingStrings.cleanMacAgentTitle(row.id)
        let modelNote = HomeChiefOnboardingStrings.cleanMacAgentModelNote(row.id)
        let subtitle = HomeChiefOnboardingStrings.cleanMacAgentSubtitle(row.id)
        let actionTitle = HomeChiefOnboardingStrings.cleanMacActionTitle(for: row)

        return HStack(alignment: .center, spacing: 10 * s) {
            ChiefOnboardingBrandIcon(id: row.id, isDark: model.isDark, size: 16 * s)
                .frame(width: 24 * s, height: 24 * s)

            VStack(alignment: .leading, spacing: 1.5 * s) {
                HStack(spacing: 6 * s) {
                    Text(title)
                        .font(.system(size: 13 * s, weight: .medium))
                        .foregroundStyle(.primary)

                    if !modelNote.isEmpty {
                        Text(modelNote)
                            .font(.system(size: 11.5 * s, weight: .regular))
                            .foregroundStyle(.cmuxSecondary)
                            .lineLimit(1)
                    }
                }

                Text(subtitle)
                    .font(.system(size: 11.5 * s, weight: .regular))
                    .foregroundStyle(.cmuxSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 8 * s)

            Button {
                model.onAction(.signIn(row.id))
            } label: {
                Text(actionTitle)
                    .font(.system(size: 12 * s, weight: .medium))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 10 * s)
                    .padding(.vertical, 4.5 * s)
                    .background(
                        RoundedRectangle(cornerRadius: 7 * s, style: .continuous)
                            .fill(Color.primary.opacity(model.isDark ? 0.12 : 0.08))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7 * s, style: .continuous)
                            .strokeBorder(hairlineColor, lineWidth: 0.5)
                    )
            }
            .buttonStyle(.cmuxPressFill)
            .focusEffectDisabled()
        }
        .padding(.horizontal, 10 * s)
        .padding(.vertical, 7 * s)
        .background(
            RoundedRectangle(cornerRadius: 8 * s, style: .continuous)
                .fill(isHovered ? Color.primary.opacity(model.isDark ? 0.07 : 0.04) : Color.clear)
        )
        .animation(Motion.feedback.animation(.hover), value: isHovered)
        .onHover { inside in
            hoveredCleanAgentID = inside ? row.id : (hoveredCleanAgentID == row.id ? nil : hoveredCleanAgentID)
        }
    }

    private func devUtilityRow(state: HomeChiefOnboardingState) -> some View {
        ChiefGlassContainer(spacing: 8 * s) {
            HStack(alignment: .center, spacing: 8 * s) {
                if state.isDevBuild {
                    devSimulatorMenu(selected: state.simulation)
                }
                if state.reopened {
                    dismissReopenedButton
                }
            }
        }
    }

    // MARK: - Compact Resting Liquid Glass Pill Row (Expands Smooth Inline 3-Column Picker)

    private func pillRow(state: HomeChiefOnboardingState) -> some View {
        ChiefGlassContainer(spacing: 8 * s) {
            HStack(alignment: .center, spacing: 8 * s) {
                if let engine = state.engine {
                    modelTriggerPill(engine: engine)
                }

                if state.isDevBuild {
                    devSimulatorMenu(selected: state.simulation)
                }

                if state.reopened {
                    dismissReopenedButton
                }
            }
        }
    }

    /// Compact resting Liquid Glass pill modeled after the composer model pill:
    /// `[Harness Mark]  Claude Opus 5.5   High  ⌄`
    /// Clicking it smoothly expands the inline 3-column Liquid Glass model picker directly beneath it
    /// with 0 px upward layout shift.
    private func modelTriggerPill(engine: HomeChiefOnboardingEngine) -> some View {
        let parts = HomeChiefOnboardingStrings.pillParts(engine: engine)
        return Button {
            model.onToggleInlinePicker()
        } label: {
            HStack(spacing: 6.5 * s) {
                if let harnessID = engine.harness {
                    ChiefOnboardingBrandIcon(id: harnessID, isDark: model.isDark, size: 15 * s)
                } else if engine.isChecking {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: "exclamationmark.circle")
                        .font(.system(size: 13 * s, weight: .medium))
                        .foregroundStyle(Color(nsColor: .systemOrange))
                        .accessibilityHidden(true)
                }

                Text(parts.primary)
                    .font(.system(size: 13 * s, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                if let detail = parts.detail {
                    Text(detail)
                        .font(.system(size: 13 * s, weight: .regular))
                        .foregroundStyle(.cmuxSecondary)
                        .lineLimit(1)
                }

                if !engine.isChecking {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9 * s, weight: .semibold))
                        .foregroundStyle(.cmuxSecondary)
                        .rotationEffect(.degrees(model.isPickerOpen ? 180 : 0))
                        .animation(Motion.overlays.animation(.fadeIn), value: model.isPickerOpen)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 12 * s)
            .padding(.vertical, 6.5 * s)
            .chiefGlassCapsule(interactive: !engine.isChecking, reduceTransparency: reduceTransparency)
        }
        .buttonStyle(.cmuxPressGlass)
        .focusEffectDisabled()
        .disabled(engine.isChecking)
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear {
                        model.pillFrameInCard = geo.frame(in: .named("chiefOnboardingCard"))
                    }
                    .onChange(of: geo.frame(in: .named("chiefOnboardingCard"))) { _, rect in
                        model.pillFrameInCard = rect
                    }
            }
        )
        .accessibilityLabel(parts.detail.map { "\(parts.primary), \($0)" } ?? parts.primary)
        .accessibilityHint(model.isPickerOpen ? "Close Chief model picker" : "Open Chief model picker")
    }

    // MARK: - DEV-Only Scenario Simulator Menu

    private func devSimulatorMenu(selected: HomeChiefOnboardingEngine.SimulationScenario) -> some View {
        Menu {
            ForEach(HomeChiefOnboardingEngine.SimulationScenario.allCases) { scenario in
                Button {
                    model.onAction(.simulate(scenario))
                } label: {
                    if scenario == selected {
                        Label(scenario.title, systemImage: "checkmark")
                    } else {
                        Text(scenario.title)
                    }
                }
            }
        } label: {
            HStack(spacing: 4 * s) {
                Text("Simulate: \(shortSimulationTitle(selected))")
                    .font(.system(size: 11.5 * s, weight: .medium))
                    .foregroundStyle(selected == .live ? AnyShapeStyle(.cmuxSecondary) : AnyShapeStyle(model.accent))
                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5 * s, weight: .semibold))
                    .foregroundStyle(.cmuxSecondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 9 * s)
            .padding(.vertical, 6 * s)
            .chiefGlassCapsule(interactive: true, reduceTransparency: reduceTransparency)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .focusEffectDisabled()
        .fixedSize()
        .accessibilityLabel("Simulate onboarding scenario")
    }

    private func shortSimulationTitle(_ scenario: HomeChiefOnboardingEngine.SimulationScenario) -> String {
        switch scenario {
        case .live: "Live"
        case .checking: "Checking…"
        case .claudeReady: "Claude"
        case .antigravityOnly: "Antigravity"
        case .codexOnly: "Codex"
        case .cleanMacNothingInstalled: "Clean (none)"
        case .cleanMacSignedOut: "Clean (signed out)"
        }
    }

    private var dismissReopenedButton: some View {
        Button {
            model.onAction(.dismiss)
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 10.5 * s, weight: .semibold))
                .foregroundStyle(.cmuxSecondary)
                .frame(width: 26 * s, height: 26 * s)
                .chiefGlassCircle(interactive: true, reduceTransparency: reduceTransparency)
        }
        .buttonStyle(.cmuxPressGlass)
        .focusEffectDisabled()
        .accessibilityLabel("Dismiss Meet Chief")
    }
}

// MARK: - Unified Floating 3-Column Native Swift + Liquid Glass Model Picker
// Hosted inside `HomeChiefModelPickerPanel` (`Glass.makeMenuPanel` provides the single Liquid Glass
// surface — ZERO nested glass-on-glass inside!).

struct HomeChiefModelPickerView: View {
    static let panelWidth: CGFloat = 556
    static let panelHeight: CGFloat = 282

    @Bindable var model: HomeChiefOnboardingViewModel
    @State private var hoveredRailID: String?
    @State private var hoveredEffortValue: String?
    @State private var hoveredMoreSettings = false

    private var headerHeight: CGFloat { 40 }
    private var footerHeight: CGFloat { 32 }
    private var railWidth: CGFloat { 46 }
    private var reasoningWidth: CGFloat { 156 }
    private var hairlineColor: Color { Color.primary.opacity(model.isDark ? 0.14 : 0.10) }

    var body: some View {
        if let state = model.state, let engine = state.engine {
            let filteredRows = model.filteredModelRows(for: engine)
            let focusedModelRow = model.focusedModelRow(for: engine, in: filteredRows)
            let browsedRow = model.browsedRow(for: engine, focusedModel: focusedModelRow)

            HStack(spacing: 0) {
                leftIconRail(state: state, engine: engine)
                    .frame(width: railWidth)

                verticalHairline

                middleModelColumn(engine: engine, browsedRow: browsedRow, filteredRows: filteredRows)
                    .frame(maxWidth: .infinity)

                verticalHairline

                rightReasoningColumn(engine: engine, browsedRow: browsedRow, focusedModelRow: focusedModelRow)
                    .frame(width: reasoningWidth)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .focusEffectDisabled()
            .onChange(of: model.searchQuery) { _, _ in
                model.syncHighlight()
            }
            .onKeyPress(.upArrow) {
                model.handleKey(.up)
                return .handled
            }
            .onKeyPress(.downArrow) {
                model.handleKey(.down)
                return .handled
            }
            .onKeyPress(.leftArrow) {
                guard model.searchQuery.isEmpty else { return .ignored }
                model.handleKey(.left)
                return .handled
            }
            .onKeyPress(.rightArrow) {
                guard model.searchQuery.isEmpty else { return .ignored }
                model.handleKey(.right)
                return .handled
            }
            .onKeyPress(keys: [.tab]) { press in
                model.handleKey(press.modifiers.contains(.shift) ? .backtab : .tab)
                return .handled
            }
            .onKeyPress(.return) {
                model.handleKey(.returnKey)
                return .handled
            }
            .onKeyPress(.escape) {
                model.handleKey(.escape)
                return .handled
            }
        }
    }

    // MARK: Column 1 — Left Icon Rail (46 pt)

    private func leftIconRail(state: HomeChiefOnboardingState, engine: HomeChiefOnboardingEngine) -> some View {
        let activeBadgeHarness = engine.harness ?? model.browsedHarnessID
        let activeTooltip: String = {
            if let active = engine.activeRow {
                return "\(state.accountLabel) · \(active.authSource) · \(active.endpoint)"
            }
            return state.accountLabel
        }()

        return VStack(spacing: 0) {
            // Top 40pt slot aligned with search & Reasoning hairline: 26pt account avatar + tiny active harness badge.
            ZStack {
                ZStack(alignment: .bottomTrailing) {
                    Circle()
                        .fill(Color.primary.opacity(model.isDark ? 0.14 : 0.10))
                        .frame(width: 26, height: 26)
                        .overlay {
                            Text(state.accountInitial)
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.primary)
                        }

                    ZStack {
                        Circle()
                            .fill(.regularMaterial)
                            .frame(width: 13, height: 13)
                        ChiefOnboardingBrandIcon(id: activeBadgeHarness, isDark: model.isDark, size: 8.5)
                    }
                    .offset(x: 2.5, y: 2.5)
                }
            }
            .frame(height: headerHeight)
            .frame(maxWidth: .infinity)
            .help(activeTooltip)
            .accessibilityLabel("Account: \(state.accountLabel)")

            horizontalHairline

            // Vertical stack of 32×32pt harness icon buttons.
            VStack(spacing: 4) {
                ForEach(engine.harnesses) { row in
                    railIconButton(row: row, isBrowsed: model.browsedHarnessID == row.id)
                }

                Rectangle()
                    .fill(hairlineColor)
                    .frame(width: 20, height: 0.5)
                    .padding(.vertical, 2)

                railIconButton(row: engine.particleFallback,
                               isBrowsed: model.browsedHarnessID == engine.particleFallback.id)

                Spacer(minLength: 0)
            }
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity)
        }
    }

    private func railIconButton(row: HomeChiefOnboardingEngine.HarnessRow, isBrowsed: Bool) -> some View {
        let isHovered = hoveredRailID == row.id
        let isKeyboardFocused = isBrowsed && model.focusZone == .rail
        let isReady = row.availability.isReady
        let markOpacity: Double = isReady ? 0.99 : 0.45
        let statusDotColor: Color? = switch row.availability {
        case .notSignedIn, .expired: Color(nsColor: .systemOrange)
        case .notInstalled: Color.secondary.opacity(0.65)
        case .ready, .checking: nil
        }

        return Button {
            model.focusZone = .models
            model.browseHarness(row.id)
        } label: {
            ZStack(alignment: .bottomTrailing) {
                ChiefOnboardingBrandIcon(id: row.id, isDark: model.isDark, size: 16)
                    .opacity(markOpacity)

                if let statusDotColor {
                    Circle()
                        .fill(statusDotColor)
                        .frame(width: 5.5, height: 5.5)
                        .offset(x: 3, y: 3)
                }
            }
            .frame(width: 32, height: 32)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isBrowsed
                          ? Color.primary.opacity(model.isDark ? 0.15 : 0.11)
                          : isHovered ? Color.primary.opacity(model.isDark ? 0.08 : 0.05) : Color.clear)
            )
            .animation(Motion.feedback.animation(.hover), value: isHovered)
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(isKeyboardFocused ? Color.primary.opacity(model.isDark ? 0.28 : 0.22) : Color.clear, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.cmuxPressFill)
        .focusEffectDisabled()
        .onHover { inside in
            hoveredRailID = inside ? row.id : (hoveredRailID == row.id ? nil : hoveredRailID)
        }
        .help("\(row.title) · \(HomeChiefOnboardingStrings.availabilityLabel(row.availability))")
        .accessibilityLabel("\(row.title), \(HomeChiefOnboardingStrings.availabilityLabel(row.availability))")
        .accessibilityAddTraits(isBrowsed ? .isSelected : [])
    }

    // MARK: Column 2 — Middle Search + Model List + Connection Transparency Footer

    private func middleModelColumn(engine: HomeChiefOnboardingEngine,
                                   browsedRow: HomeChiefOnboardingEngine.HarnessRow,
                                   filteredRows: [HomeChiefOnboardingViewModel.SearchableModelRow]) -> some View {
        let isSearching = !model.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return VStack(spacing: 0) {
            // Top 40pt search bar header (spotless: magnifyingglass + borderless search field + clear only when typing; NO reload icon).
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12.5, weight: .regular))
                    .foregroundStyle(.cmuxSecondary)
                    .accessibilityHidden(true)

                BorderlessSearchTextField(
                    text: $model.searchQuery,
                    placeholder: HomeChiefOnboardingStrings.searchPlaceholder,
                    focusTrigger: model.searchFocusTrigger,
                    onTypingBegan: {
                        model.focusZone = .models
                    },
                    onCommand: { key in
                        model.handleKey(key)
                    }
                )
                .frame(maxWidth: .infinity)
                .frame(height: 20)

                if isSearching {
                    Button {
                        model.searchQuery = ""
                        model.searchFocusTrigger &+= 1
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.cmuxSecondary)
                    }
                    .buttonStyle(.cmuxPressFillCircle)
                    .focusEffectDisabled()
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 10)
            .frame(height: headerHeight)

            horizontalHairline

            // Scrollable model list (30pt rows, 8pt concentric corner radius, trailing checkmark).
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        if !isSearching && !browsedRow.availability.isReady && !browsedRow.isFreeFallback {
                            unauthenticatedHarnessBody(row: browsedRow)
                        } else if filteredRows.isEmpty {
                            Text(HomeChiefOnboardingStrings.noMatchingModels)
                                .font(.system(size: 12.5, weight: .regular))
                                .foregroundStyle(.cmuxSecondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 10)
                        } else {
                            ForEach(filteredRows) { row in
                                modelListRow(row: row, engine: engine)
                                    .id(row.id)
                            }

                            if !isSearching && browsedRow.isFreeFallback {
                                Text(HomeChiefOnboardingStrings.particleOfferBody)
                                    .font(.system(size: 11.5, weight: .regular))
                                    .lineSpacing(2)
                                    .foregroundStyle(.cmuxSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .padding(.horizontal, 10)
                                    .padding(.top, 4)
                                    .padding(.bottom, 6)
                            }
                        }
                    }
                    .padding(6)
                }
                .onChange(of: model.highlightedRowID) { _, nextID in
                    if let nextID {
                        proxy.scrollTo(nextID)
                    }
                }
            }
            .frame(maxHeight: .infinity)

            horizontalHairline

            // Compact 1-line Connection Transparency Footer (aligned with Right Column's More Settings… footer).
            connectionTransparencyFooter(row: browsedRow)
                .frame(height: footerHeight)
        }
    }

    private func modelListRow(row: HomeChiefOnboardingViewModel.SearchableModelRow,
                              engine: HomeChiefOnboardingEngine) -> some View {
        let harnessRow = engine.row(for: row.harnessID)
        let isReady = harnessRow?.availability.isReady ?? false
        let isActive = engine.harness == row.harnessID
            && (row.model.value == engine.model || row.harnessID == HomeChiefOnboardingEngine.particle)
        let isHighlighted = model.highlightedRowID == row.id
        let isKeyboardFocused = isHighlighted && model.focusZone == .models
        let markOpacity: Double = isReady ? 0.99 : 0.45

        return Button {
            model.pickModelRow(row, engine: engine, closeAfter: true)
        } label: {
            HStack(spacing: 7) {
                if row.showHarnessMark {
                    ChiefOnboardingBrandIcon(id: row.harnessID, isDark: model.isDark, size: 13.5)
                        .opacity(markOpacity)
                }

                Text(row.model.title)
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(isReady ? AnyShapeStyle(.primary) : AnyShapeStyle(.cmuxSecondary))
                    .lineLimit(1)
                    .truncationMode(.tail)

                if row.harnessID == HomeChiefOnboardingEngine.particle {
                    Text(HomeChiefOnboardingStrings.particleFreeBadge)
                        .font(.system(size: 11.5, weight: .regular))
                        .foregroundStyle(Color(nsColor: .systemGreen))
                }

                Spacer(minLength: 6)

                if !isReady, let availability = harnessRow?.availability {
                    Text(HomeChiefOnboardingStrings.availabilityLabel(availability))
                        .font(.system(size: 11, weight: .regular))
                        .foregroundStyle(.cmuxSecondary)
                } else if isActive {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(model.accent)
                        .accessibilityLabel("Selected")
                }
            }
            .padding(.horizontal, 9)
            .frame(height: 30)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isHighlighted
                          ? Color.primary.opacity(model.isDark ? 0.13 : 0.09)
                          : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(isKeyboardFocused ? Color.primary.opacity(model.isDark ? 0.22 : 0.16) : Color.clear, lineWidth: 0.5)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.cmuxPressFill)
        .focusEffectDisabled()
        .onHover { inside in
            if inside {
                model.focusZone = .models
                model.setHighlightedModelRow(row, engine: engine)
            }
        }
    }

    private func unauthenticatedHarnessBody(row: HomeChiefOnboardingEngine.HarnessRow) -> some View {
        let message: String = switch row.availability {
        case .notInstalled:
            "\(row.title) isn’t installed on this Mac yet."
        case .expired:
            "\(row.title) sign-in expired. Sign in again to use its models."
        default:
            "Sign in to \(row.title) to use its models."
        }
        let buttonTitle = row.availability.needsInstall
            ? "\(HomeChiefOnboardingStrings.install) \(row.title)"
            : "\(HomeChiefOnboardingStrings.signIn) to \(row.title)"
        let isKeyboardFocused = model.focusZone == .footerAction

        return VStack(alignment: .leading, spacing: 8) {
            Text(message)
                .font(.system(size: 12.5, weight: .regular))
                .lineSpacing(2)
                .foregroundStyle(.cmuxSecondary)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                model.onClosePicker(false)
                model.onAction(.signIn(row.id))
            } label: {
                Text(buttonTitle)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(model.onAccent)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5.5)
                    .background(model.accent, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(isKeyboardFocused ? Color.primary.opacity(0.35) : Color.clear, lineWidth: 1)
                    )
            }
            .buttonStyle(.cmuxPressFill)
            .focusEffectDisabled()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
    }

    private func connectionTransparencyFooter(row: HomeChiefOnboardingEngine.HarnessRow) -> some View {
        let dotColor: Color = switch row.availability {
        case .ready: Color(nsColor: .systemGreen)
        case .notSignedIn, .expired: Color(nsColor: .systemOrange)
        case .notInstalled, .checking: Color.secondary.opacity(0.55)
        }

        let summary: String = if row.isFreeFallback {
            row.availability.isReady
                ? HomeChiefOnboardingStrings.particleFooterNote
                : "\(row.authSource) · \(row.endpoint)"
        } else if row.availability.isReady {
            "\(row.authSource) · \(row.endpoint)"
        } else {
            "\(HomeChiefOnboardingStrings.availabilityLabel(row.availability)) · \(row.endpoint)"
        }
        let isActionFocused = model.focusZone == .footerAction

        return HStack(spacing: 6) {
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)

            Text(summary)
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(.cmuxSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(summary)

            Spacer(minLength: 4)

            if row.availability.needsSignIn || row.availability.needsInstall {
                Button {
                    model.onClosePicker(false)
                    model.onAction(.signIn(row.id))
                } label: {
                    Text(row.availability.needsInstall ? HomeChiefOnboardingStrings.install : HomeChiefOnboardingStrings.signIn)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color.primary.opacity(isActionFocused ? 0.16 : 0.08))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(isActionFocused ? Color.primary.opacity(0.28) : Color.clear, lineWidth: 0.5)
                        )
                }
                .buttonStyle(.cmuxPressFill)
                .focusEffectDisabled()
            }
        }
        .padding(.horizontal, 10)
    }

    // MARK: Column 3 — Right Reasoning Column (156 pt) + Subtle "More Settings…" Footer

    private func rightReasoningColumn(engine: HomeChiefOnboardingEngine,
                                      browsedRow: HomeChiefOnboardingEngine.HarnessRow,
                                      focusedModelRow: HomeChiefOnboardingViewModel.SearchableModelRow?) -> some View {
        let efforts = focusedModelRow?.model.efforts ?? []
        let activeEffortValue: String? = focusedModelRow.flatMap { model.defaultEffort(for: $0, engine: engine) }

        return VStack(alignment: .leading, spacing: 0) {
            // Top 40pt header aligned pixel-for-pixel with left rail & search bar hairline.
            HStack {
                Text(HomeChiefOnboardingStrings.reasoningHeading)
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(.cmuxSecondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .frame(height: headerHeight)

            horizontalHairline

            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    if let focused = focusedModelRow, !efforts.isEmpty, browsedRow.availability.isReady {
                        ForEach(efforts) { item in
                            if let value = item.value {
                                reasoningRow(item: item, value: value,
                                             isSelected: value == activeEffortValue,
                                             focused: focused, engine: engine)
                            }
                        }
                    } else {
                        Text(browsedRow.availability.isReady
                             ? HomeChiefOnboardingStrings.reasoningUnavailable
                             : HomeChiefOnboardingStrings.availabilityLabel(browsedRow.availability))
                            .font(.system(size: 12, weight: .regular))
                            .foregroundStyle(.cmuxSecondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 8)
                    }
                }
                .padding(6)
            }
            .frame(maxHeight: .infinity)

            horizontalHairline

            moreSettingsFooter
                .frame(height: footerHeight)
        }
    }

    private func reasoningRow(item: HomeChiefOnboardingEngine.Item, value: String, isSelected: Bool,
                              focused: HomeChiefOnboardingViewModel.SearchableModelRow,
                              engine: HomeChiefOnboardingEngine) -> some View {
        let isHovered = hoveredEffortValue == value
        let isKeyboardFocused = model.focusZone == .reasoning && model.highlightedEffortValue == value

        return Button {
            model.pickReasoningEffort(value, for: focused, engine: engine, closeAfter: true)
        } label: {
            HStack(spacing: 6) {
                Text(item.title)
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(model.accent)
                        .accessibilityLabel("Selected")
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 30)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isKeyboardFocused
                          ? Color.primary.opacity(model.isDark ? 0.14 : 0.09)
                          : isHovered ? Color.primary.opacity(model.isDark ? 0.10 : 0.06) : Color.clear)
            )
            .animation(Motion.feedback.animation(.hover), value: isHovered)
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(isKeyboardFocused ? Color.primary.opacity(model.isDark ? 0.24 : 0.16) : Color.clear, lineWidth: 0.5)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.cmuxPressFill)
        .focusEffectDisabled()
        .onHover { inside in
            hoveredEffortValue = inside ? value : (hoveredEffortValue == value ? nil : hoveredEffortValue)
            if inside {
                model.highlightedEffortValue = value
            }
        }
    }

    private var moreSettingsFooter: some View {
        let isKeyboardFocused = model.focusZone == .moreSettings
        return Button {
            model.onClosePicker(false)
            model.onAction(.openMoreSettings)
        } label: {
            HStack(spacing: 5) {
                Text(HomeChiefOnboardingStrings.moreSettings)
                    .font(.system(size: 11.5, weight: .regular))
                    .foregroundStyle(isKeyboardFocused || hoveredMoreSettings ? AnyShapeStyle(.primary) : AnyShapeStyle(.cmuxSecondary))
                    .lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.cmuxSecondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isKeyboardFocused
                          ? Color.primary.opacity(model.isDark ? 0.13 : 0.09)
                          : hoveredMoreSettings ? Color.primary.opacity(model.isDark ? 0.08 : 0.05) : Color.clear)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 3)
            )
            .animation(Motion.feedback.animation(.hover), value: hoveredMoreSettings)
            .contentShape(Rectangle())
        }
        .buttonStyle(.cmuxPressFill)
        .focusEffectDisabled()
        .onHover { inside in
            hoveredMoreSettings = inside
        }
        .accessibilityLabel(HomeChiefOnboardingStrings.moreSettings)
    }

    // MARK: - Hairlines

    private var horizontalHairline: some View {
        Rectangle()
            .fill(hairlineColor)
            .frame(height: 0.5)
    }

    private var verticalHairline: some View {
        Rectangle()
            .fill(hairlineColor)
            .frame(width: 0.5)
    }
}

// MARK: - Native AppKit Borderless Search Field (Zero Focus Ring + Full Keyboard Routing)

private struct BorderlessSearchTextField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let focusTrigger: Int
    let onTypingBegan: () -> Void
    let onCommand: (HomeChiefOnboardingViewModel.PickerKey) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(frame: .zero)
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13, weight: .regular)
        field.textColor = .labelColor
        field.placeholderString = placeholder
        field.lineBreakMode = .byTruncatingTail
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = context.coordinator
        field.stringValue = text
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text {
            field.stringValue = text
        }
        if field.placeholderString != placeholder {
            field.placeholderString = placeholder
        }
        if context.coordinator.lastFocusTrigger != focusTrigger {
            context.coordinator.lastFocusTrigger = focusTrigger
            // task-owner: one next-runloop focus pass once the visible picker's window is key
            DispatchQueue.main.async { [weak field] in
                guard let field, !field.isHiddenOrHasHiddenAncestor,
                      let window = field.window, window.isVisible, window.isKeyWindow else { return }
                window.makeFirstResponder(field)
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: BorderlessSearchTextField
        var lastFocusTrigger = -1

        init(parent: BorderlessSearchTextField) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            parent.onTypingBegan()
            if parent.text != field.stringValue {
                parent.text = field.stringValue
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            switch commandSelector {
            case #selector(NSResponder.moveUp(_:)):
                parent.onCommand(.up)
                return true
            case #selector(NSResponder.moveDown(_:)):
                parent.onCommand(.down)
                return true
            case #selector(NSResponder.moveLeft(_:)):
                guard parent.text.isEmpty else { return false }
                parent.onCommand(.left)
                return true
            case #selector(NSResponder.moveRight(_:)):
                guard parent.text.isEmpty else { return false }
                parent.onCommand(.right)
                return true
            case #selector(NSResponder.insertTab(_:)):
                parent.onCommand(.tab)
                return true
            case #selector(NSResponder.insertBacktab(_:)):
                parent.onCommand(.backtab)
                return true
            case #selector(NSResponder.insertNewline(_:)):
                parent.onCommand(.returnKey)
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onCommand(.escape)
                return true
            default:
                return false
            }
        }
    }
}

// MARK: - Harness Brand Mark

private struct ChiefOnboardingBrandIcon: View {
    let id: String
    let isDark: Bool
    let size: CGFloat

    var body: some View {
        let image = HomeChiefOnboardingViewModel.brandImage(for: id, dark: isDark, size: size)
        Image(nsImage: image)
            .renderingMode(image.isTemplate ? .template : .original)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

// MARK: - macOS 26 Liquid Glass Capsule & Circle Helpers (Resting Inline Pill Only)

private struct ChiefGlassContainer<Content: View>: View {
    let spacing: CGFloat
    @ViewBuilder let content: () -> Content

    var body: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
    }
}

private extension View {
    @ViewBuilder
    func chiefGlassCapsule(interactive: Bool, reduceTransparency: Bool) -> some View {
        if reduceTransparency {
            self
                .background(.background, in: Capsule(style: .continuous))
                .overlay(Capsule(style: .continuous).strokeBorder(Color.primary.opacity(0.22), lineWidth: 1))
        } else if #available(macOS 26.0, *) {
            if interactive {
                self.glassEffect(.regular.interactive(), in: .capsule)
            } else {
                self.glassEffect(.regular, in: .capsule)
            }
        } else {
            self
                .background(.regularMaterial, in: Capsule(style: .continuous))
                .overlay(Capsule(style: .continuous).strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5))
        }
    }

    @ViewBuilder
    func chiefGlassCircle(interactive: Bool, reduceTransparency: Bool) -> some View {
        if reduceTransparency {
            self
                .background(.background, in: Circle())
                .overlay(Circle().strokeBorder(Color.primary.opacity(0.22), lineWidth: 1))
        } else if #available(macOS 26.0, *) {
            if interactive {
                self.glassEffect(.regular.interactive(), in: .circle)
            } else {
                self.glassEffect(.regular, in: .circle)
            }
        } else {
            self
                .background(.regularMaterial, in: Circle())
                .overlay(Circle().strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5))
        }
    }

    @ViewBuilder
    func chiefGlassPanel(cornerRadius: CGFloat, reduceTransparency: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if reduceTransparency {
            self
                .background(.background, in: shape)
                .overlay(shape.strokeBorder(Color.primary.opacity(0.22), lineWidth: 1))
        } else if #available(macOS 26.0, *) {
            self.glassEffect(.regular, in: shape)
        } else {
            self
                .background(.regularMaterial, in: shape)
                .overlay(shape.strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5))
        }
    }
}
