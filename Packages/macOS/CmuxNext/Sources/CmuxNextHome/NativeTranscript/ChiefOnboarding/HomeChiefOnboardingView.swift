import AppKit
import CmuxAgentBrands
import CmuxHomeRender
import CmuxNextDesign
import CmuxNextHomeModel
import Observation
import SwiftUI

// MARK: - Observable View Model (NSView <-> SwiftUI Bridge)

@MainActor
@Observable
final class HomeChiefOnboardingViewModel {
    struct SearchableModelRow: Identifiable, Equatable {
        let harnessID: String
        let model: HomeChiefOnboardingEngine.ModelOption
        let showHarnessMark: Bool

        var id: String { "\(harnessID)::\(model.id)" }
    }

    var state: HomeChiefOnboardingState?
    var isExpanded = false
    var browsedHarnessID: String = ChiefBackend.claude.id
    var searchQuery = ""
    var highlightedRowID: String?
    var scale: CGFloat = 1
    var isDark = true
    var bubbleFill = Color(nsColor: .controlBackgroundColor)
    var bubbleText = Color.primary
    var accent = Color.accentColor
    var onAccent = Color.white
    var danger = Color(nsColor: .systemRed)

    @ObservationIgnored private var userToggledPicker = false
    @ObservationIgnored private var lastPhase: HomeChiefOnboardingEngine.ProbePhase?
    @ObservationIgnored var onAction: (HomeChiefOnboardingAction) -> Void = { _ in }
    @ObservationIgnored var onLayoutChanged: () -> Void = {}
    @ObservationIgnored var onReturnFocusToComposer: () -> Void = {}

    func apply(_ next: HomeChiefOnboardingState) {
        let phaseChanged = next.engine?.phase != lastPhase
        let simChanged = next.simulation != state?.simulation
        state = next
        if simChanged {
            userToggledPicker = false
            searchQuery = ""
        }
        if let engine = next.engine {
            if phaseChanged || simChanged {
                lastPhase = engine.phase
                switch engine.phase {
                case .noAgentsConnected:
                    browsedHarnessID = HomeChiefOnboardingEngine.particle
                    isExpanded = true
                case .ready:
                    browsedHarnessID = engine.harness ?? ChiefBackend.claude.id
                    if !userToggledPicker {
                        isExpanded = false
                    }
                case .checking:
                    if !userToggledPicker {
                        isExpanded = false
                    }
                }
            } else if !isExpanded, let active = engine.harness {
                browsedHarnessID = active
            }
        }
        syncHighlight()
        onLayoutChanged()
    }

    func toggleExpanded() {
        userToggledPicker = true
        isExpanded.toggle()
        if isExpanded {
            searchQuery = ""
            if let engine = state?.engine {
                if engine.isCleanMacFallback {
                    browsedHarnessID = HomeChiefOnboardingEngine.particle
                } else if let active = engine.harness {
                    browsedHarnessID = active
                }
            }
            syncHighlight()
        } else {
            onReturnFocusToComposer()
        }
        onLayoutChanged()
    }

    func collapsePicker(returnFocus: Bool = true) {
        guard isExpanded else { return }
        userToggledPicker = true
        isExpanded = false
        searchQuery = ""
        onLayoutChanged()
        if returnFocus {
            onReturnFocusToComposer()
        }
    }

    func browseHarness(_ id: String) {
        browsedHarnessID = id
        searchQuery = ""
        syncHighlight()
        onLayoutChanged()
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

    func syncHighlight() {
        guard let engine = state?.engine else {
            highlightedRowID = nil
            return
        }
        let rows = filteredModelRows(for: engine)
        if let current = highlightedRowID, rows.contains(where: { $0.id == current }) {
            return
        }
        if let activeHarness = engine.harness,
           let activeMatch = rows.first(where: { $0.harnessID == activeHarness && $0.model.value == engine.model }) {
            highlightedRowID = activeMatch.id
            return
        }
        highlightedRowID = rows.first?.id
    }

    func moveHighlight(delta: Int) {
        guard let engine = state?.engine else { return }
        let rows = filteredModelRows(for: engine)
        guard !rows.isEmpty else {
            highlightedRowID = nil
            return
        }
        if let current = highlightedRowID, let idx = rows.firstIndex(where: { $0.id == current }) {
            let nextIdx = (idx + delta + rows.count) % rows.count
            highlightedRowID = rows[nextIdx].id
        } else {
            highlightedRowID = delta >= 0 ? rows.first?.id : rows.last?.id
        }
    }

    func commitHighlightedModel() {
        guard let engine = state?.engine else { return }
        let rows = filteredModelRows(for: engine)
        guard let chosen = rows.first(where: { $0.id == highlightedRowID }) ?? rows.first else { return }
        pickModelRow(chosen, engine: engine, closeAfter: true)
    }

    func pickModelRow(_ row: SearchableModelRow, engine: HomeChiefOnboardingEngine, closeAfter: Bool) {
        guard let harnessRow = engine.row(for: row.harnessID) else { return }
        if !harnessRow.availability.isReady {
            onAction(.signIn(row.harnessID))
            return
        }
        let chosenEffort: String?
        if row.harnessID == engine.harness, let currentEffort = engine.effort,
           row.model.efforts.contains(where: { $0.value == currentEffort }) {
            chosenEffort = currentEffort
        } else {
            chosenEffort = row.model.defaultEffort ?? row.model.efforts.first?.value
        }
        browsedHarnessID = row.harnessID
        onAction(.select(harness: row.harnessID, model: row.model.value, effort: chosenEffort))
        if closeAfter {
            collapsePicker(returnFocus: true)
        }
    }

    func pickReasoningEffort(_ effortValue: String, for modelRow: SearchableModelRow, engine: HomeChiefOnboardingEngine) {
        guard let harnessRow = engine.row(for: modelRow.harnessID) else { return }
        if !harnessRow.availability.isReady {
            onAction(.signIn(modelRow.harnessID))
            return
        }
        browsedHarnessID = modelRow.harnessID
        onAction(.select(harness: modelRow.harnessID, model: modelRow.model.value, effort: effortValue))
    }

    func applyTheme(bubbles: HomePalette, danger: NSColor) {
        let bubbleNS = NSColor(cgColor: bubbles.incomingBubble.cgColor) ?? .controlBackgroundColor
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

// MARK: - Root Onboarding View

struct HomeChiefOnboardingView: View {
    @Bindable var model: HomeChiefOnboardingViewModel
    @FocusState private var searchFocused: Bool
    @State private var hoveredRailID: String?
    @State private var hoveredEffortID: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var s: CGFloat { model.scale }
    private var maxBubbleWidth: CGFloat { 468 * s }
    private var maxPickerWidth: CGFloat { 550 * s }
    private var bubbleRadius: CGFloat { 16 * s }
    private var headerHeight: CGFloat { 40 * s }
    private var railWidth: CGFloat { 46 * s }
    private var reasoningWidth: CGFloat { 152 * s }
    private var pickerHeight: CGFloat { 276 * s }
    private var hairlineColor: Color { Color.primary.opacity(model.isDark ? 0.14 : 0.10) }

    var body: some View {
        if let state = model.state {
            VStack(alignment: .leading, spacing: 6 * s) {
                introBubble
                statusBubble(state: state)

                if let queued = state.queuedPrompt, !queued.isEmpty {
                    queuedPromptRow(queued)
                }

                glassControlsSection(state: state)
                    .padding(.top, 4 * s)
            }
            .frame(maxWidth: maxPickerWidth, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(HomeChiefOnboardingStrings.accessibilityTitle)
            .onChange(of: model.isExpanded) { _, expanded in
                searchFocused = expanded
            }
            .onChange(of: model.searchQuery) { _, _ in
                model.syncHighlight()
            }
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
                .foregroundStyle(.secondary)
            Text("“\(prompt)”")
                .font(.system(size: 12 * s, weight: .regular))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(prompt)
        }
        .padding(.horizontal, 4 * s)
        .padding(.top, 2 * s)
    }

    // MARK: - Resting Liquid Glass Pill + Expanded 3-Column Liquid Glass Model Picker

    private func glassControlsSection(state: HomeChiefOnboardingState) -> some View {
        ChiefGlassContainer(spacing: 8 * s) {
            VStack(alignment: .leading, spacing: 8 * s) {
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

                if model.isExpanded, let engine = state.engine, !engine.isChecking {
                    threeColumnModelPicker(state: state, engine: engine)
                        .transition(reduceMotion
                                    ? .identity
                                    : .opacity.combined(with: .scale(scale: 0.98, anchor: .topLeading)))
                }
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: model.isExpanded)
    }

    /// Compact resting Liquid Glass pill modeled after the screenshot's top pill:
    /// `[Harness Mark]  Claude Opus 5.5   High  ⌄`
    private func modelTriggerPill(engine: HomeChiefOnboardingEngine) -> some View {
        let parts = HomeChiefOnboardingStrings.pillParts(engine: engine)
        return Button {
            model.toggleExpanded()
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
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                if !engine.isChecking {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9 * s, weight: .semibold))
                        .foregroundStyle(.secondary.opacity(0.85))
                        .rotationEffect(.degrees(model.isExpanded ? 180 : 0))
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: model.isExpanded)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 12 * s)
            .padding(.vertical, 6.5 * s)
            .chiefGlassCapsule(interactive: !engine.isChecking, reduceTransparency: reduceTransparency)
        }
        .buttonStyle(.cmuxPressGlass)
        .disabled(engine.isChecking)
        .accessibilityLabel(parts.detail.map { "\(parts.primary), \($0)" } ?? parts.primary)
        .accessibilityHint(model.isExpanded ? "Close model picker" : "Open Chief model picker")
    }

    // MARK: - 3-Column Native Swift + Liquid Glass Model Picker

    private func threeColumnModelPicker(state: HomeChiefOnboardingState, engine: HomeChiefOnboardingEngine) -> some View {
        let filteredRows = model.filteredModelRows(for: engine)
        let focusedModelRow = filteredRows.first(where: { $0.id == model.highlightedRowID })
            ?? filteredRows.first(where: { $0.harnessID == engine.harness && $0.model.value == engine.model })
            ?? filteredRows.first
        let browsedRow = engine.row(for: focusedModelRow?.harnessID ?? model.browsedHarnessID)
            ?? engine.row(for: model.browsedHarnessID)
            ?? engine.harnesses.first
            ?? engine.particleFallback

        return HStack(spacing: 0) {
            leftIconRail(state: state, engine: engine)
                .frame(width: railWidth)

            verticalHairline

            middleModelColumn(engine: engine, browsedRow: browsedRow, filteredRows: filteredRows)
                .frame(maxWidth: .infinity)

            verticalHairline

            rightReasoningColumn(engine: engine, browsedRow: browsedRow, focusedModelRow: focusedModelRow)
                .frame(width: reasoningWidth)
        }
        .frame(maxWidth: maxPickerWidth, alignment: .leading)
        .frame(height: pickerHeight)
        .chiefGlassPanel(cornerRadius: 16 * s, reduceTransparency: reduceTransparency)
        .onKeyPress(.upArrow) {
            model.moveHighlight(delta: -1)
            return .handled
        }
        .onKeyPress(.downArrow) {
            model.moveHighlight(delta: 1)
            return .handled
        }
        .onKeyPress(.return) {
            model.commitHighlightedModel()
            return .handled
        }
        .onKeyPress(.escape) {
            model.collapsePicker(returnFocus: true)
            return .handled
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
                        .frame(width: 26 * s, height: 26 * s)
                        .overlay {
                            Text(state.accountInitial)
                                .font(.system(size: 11.5 * s, weight: .semibold))
                                .foregroundStyle(.primary)
                        }

                    ZStack {
                        Circle()
                            .fill(model.isDark ? Color(nsColor: .windowBackgroundColor) : Color.white)
                            .frame(width: 13 * s, height: 13 * s)
                        ChiefOnboardingBrandIcon(id: activeBadgeHarness, isDark: model.isDark, size: 8.5 * s)
                    }
                    .offset(x: 2.5 * s, y: 2.5 * s)
                }
            }
            .frame(height: headerHeight)
            .frame(maxWidth: .infinity)
            .help(activeTooltip)
            .accessibilityLabel("Account: \(state.accountLabel)")

            horizontalHairline

            // Vertical stack of 32×32pt harness icon buttons.
            VStack(spacing: 4 * s) {
                ForEach(engine.harnesses) { row in
                    railIconButton(row: row, isBrowsed: model.browsedHarnessID == row.id)
                }

                Rectangle()
                    .fill(hairlineColor)
                    .frame(width: 20 * s, height: 0.5)
                    .padding(.vertical, 2 * s)

                railIconButton(row: engine.particleFallback,
                               isBrowsed: model.browsedHarnessID == engine.particleFallback.id)

                Spacer(minLength: 0)
            }
            .padding(.vertical, 6 * s)
            .frame(maxWidth: .infinity)
        }
    }

    private func railIconButton(row: HomeChiefOnboardingEngine.HarnessRow, isBrowsed: Bool) -> some View {
        let isHovered = hoveredRailID == row.id
        let isReady = row.availability.isReady
        let statusDotColor: Color? = switch row.availability {
        case .notSignedIn, .expired: Color(nsColor: .systemOrange)
        case .notInstalled: Color.secondary.opacity(0.65)
        case .ready, .checking: nil
        }

        return Button {
            model.browseHarness(row.id)
        } label: {
            ZStack(alignment: .bottomTrailing) {
                ChiefOnboardingBrandIcon(id: row.id, isDark: model.isDark, size: 16 * s)
                    .opacity(isReady ? 1 : 0.45)

                if let statusDotColor {
                    Circle()
                        .fill(statusDotColor)
                        .frame(width: 5.5 * s, height: 5.5 * s)
                        .offset(x: 3 * s, y: 3 * s)
                }
            }
            .frame(width: 32 * s, height: 32 * s)
            .background(
                RoundedRectangle(cornerRadius: 8 * s, style: .continuous)
                    .fill(isBrowsed
                          ? Color.primary.opacity(model.isDark ? 0.14 : 0.10)
                          : isHovered ? Color.primary.opacity(model.isDark ? 0.08 : 0.05) : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8 * s, style: .continuous))
        }
        .buttonStyle(.cmuxPressFill)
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
            // Top 40pt search bar header aligned pixel-for-pixel with left rail & Reasoning hairline.
            HStack(spacing: 7 * s) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12.5 * s, weight: .regular))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)

                TextField(HomeChiefOnboardingStrings.searchPlaceholder, text: $model.searchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13 * s, weight: .regular))
                    .foregroundStyle(.primary)
                    .focused($searchFocused)
                    .onSubmit {
                        model.commitHighlightedModel()
                    }
                    .onKeyPress(.upArrow) {
                        model.moveHighlight(delta: -1)
                        return .handled
                    }
                    .onKeyPress(.downArrow) {
                        model.moveHighlight(delta: 1)
                        return .handled
                    }
                    .onKeyPress(.escape) {
                        model.collapsePicker(returnFocus: true)
                        return .handled
                    }

                if isSearching {
                    Button {
                        model.searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11.5 * s))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.cmuxPressFillCircle)
                    .accessibilityLabel("Clear search")
                }

                Button {
                    model.onAction(.refreshHealth)
                } label: {
                    Group {
                        if engine.isRefreshing {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 11.5 * s, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 22 * s, height: 22 * s)
                }
                .buttonStyle(.cmuxPressFill)
                .disabled(engine.isRefreshing)
                .help("Refresh model and sign-in status")
                .accessibilityLabel(HomeChiefOnboardingStrings.refresh)
            }
            .padding(.horizontal, 10 * s)
            .frame(height: headerHeight)

            horizontalHairline

            // Scrollable model list (30pt rows, 8pt concentric corner radius, trailing checkmark).
            ScrollView {
                VStack(alignment: .leading, spacing: 2 * s) {
                    if !isSearching && !browsedRow.availability.isReady && !browsedRow.isFreeFallback {
                        unauthenticatedHarnessBody(row: browsedRow)
                    } else if filteredRows.isEmpty {
                        Text(HomeChiefOnboardingStrings.noMatchingModels)
                            .font(.system(size: 12.5 * s, weight: .regular))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10 * s)
                            .padding(.vertical, 10 * s)
                    } else {
                        ForEach(filteredRows) { row in
                            modelListRow(row: row, engine: engine)
                        }

                        if !isSearching && browsedRow.isFreeFallback {
                            Text(HomeChiefOnboardingStrings.particleOfferBody)
                                .font(.system(size: 11.5 * s, weight: .regular))
                                .lineSpacing(2 * s)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, 10 * s)
                                .padding(.top, 4 * s)
                                .padding(.bottom, 6 * s)
                        }
                    }
                }
                .padding(6 * s)
            }
            .frame(maxHeight: .infinity)

            horizontalHairline

            // Compact 1-line Connection Transparency Footer.
            connectionTransparencyFooter(row: browsedRow)
        }
    }

    private func modelListRow(row: HomeChiefOnboardingViewModel.SearchableModelRow,
                              engine: HomeChiefOnboardingEngine) -> some View {
        let harnessRow = engine.row(for: row.harnessID)
        let isReady = harnessRow?.availability.isReady ?? false
        let isActive = engine.harness == row.harnessID
            && (row.model.value == engine.model || (row.harnessID == HomeChiefOnboardingEngine.particle))
        let isHighlighted = model.highlightedRowID == row.id

        return Button {
            model.pickModelRow(row, engine: engine, closeAfter: true)
        } label: {
            HStack(spacing: 7 * s) {
                if row.showHarnessMark {
                    ChiefOnboardingBrandIcon(id: row.harnessID, isDark: model.isDark, size: 13.5 * s)
                        .opacity(isReady ? 1 : 0.45)
                }

                Text(row.model.title)
                    .font(.system(size: 13 * s, weight: .regular))
                    .foregroundStyle(isReady ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if row.harnessID == HomeChiefOnboardingEngine.particle {
                    Text(HomeChiefOnboardingStrings.particleFreeBadge)
                        .font(.system(size: 11.5 * s, weight: .regular))
                        .foregroundStyle(Color(nsColor: .systemGreen))
                }

                Spacer(minLength: 6 * s)

                if !isReady, let availability = harnessRow?.availability {
                    Text(HomeChiefOnboardingStrings.availabilityLabel(availability))
                        .font(.system(size: 11 * s, weight: .regular))
                        .foregroundStyle(.secondary)
                } else if isActive {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11.5 * s, weight: .semibold))
                        .foregroundStyle(model.accent)
                        .accessibilityLabel("Selected")
                }
            }
            .padding(.horizontal, 9 * s)
            .frame(height: 30 * s)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8 * s, style: .continuous)
                    .fill(isHighlighted
                          ? Color.primary.opacity(model.isDark ? 0.12 : 0.08)
                          : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8 * s, style: .continuous))
        }
        .buttonStyle(.cmuxPressFill)
        .onHover { inside in
            if inside {
                model.highlightedRowID = row.id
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

        return VStack(alignment: .leading, spacing: 8 * s) {
            Text(message)
                .font(.system(size: 12.5 * s, weight: .regular))
                .lineSpacing(2 * s)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Button(buttonTitle) {
                model.onAction(.signIn(row.id))
            }
            .chiefProminentButton()
            .controlSize(.small)
        }
        .padding(.horizontal, 10 * s)
        .padding(.vertical, 10 * s)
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

        return HStack(spacing: 6 * s) {
            Circle()
                .fill(dotColor)
                .frame(width: 6 * s, height: 6 * s)
                .accessibilityHidden(true)

            Text(summary)
                .font(.system(size: 11 * s, weight: .regular))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(summary)

            Spacer(minLength: 4 * s)

            if row.availability.needsSignIn {
                Button(HomeChiefOnboardingStrings.signIn) {
                    model.onAction(.signIn(row.id))
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            } else if row.availability.needsInstall {
                Button(HomeChiefOnboardingStrings.install) {
                    model.onAction(.signIn(row.id))
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
        }
        .padding(.horizontal, 10 * s)
        .padding(.vertical, 7 * s)
    }

    // MARK: Column 3 — Right Reasoning Column (155 pt)

    private func rightReasoningColumn(engine: HomeChiefOnboardingEngine,
                                      browsedRow: HomeChiefOnboardingEngine.HarnessRow,
                                      focusedModelRow: HomeChiefOnboardingViewModel.SearchableModelRow?) -> some View {
        let efforts = focusedModelRow?.model.efforts ?? []
        let activeEffortValue: String? = {
            guard let focused = focusedModelRow else { return nil }
            if focused.harnessID == engine.harness, focused.model.value == engine.model {
                return engine.effort ?? focused.model.defaultEffort
            }
            return focused.model.defaultEffort
        }()

        return VStack(alignment: .leading, spacing: 0) {
            // Top 40pt header aligned pixel-for-pixel with left rail & search bar hairline.
            HStack {
                Text(HomeChiefOnboardingStrings.reasoningHeading)
                    .font(.system(size: 13 * s, weight: .regular))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12 * s)
            .frame(height: headerHeight)

            horizontalHairline

            ScrollView {
                VStack(alignment: .leading, spacing: 2 * s) {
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
                            .font(.system(size: 12 * s, weight: .regular))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8 * s)
                            .padding(.vertical, 8 * s)
                    }
                }
                .padding(6 * s)
            }
            .frame(maxHeight: .infinity)
        }
    }

    private func reasoningRow(item: HomeChiefOnboardingEngine.Item, value: String, isSelected: Bool,
                              focused: HomeChiefOnboardingViewModel.SearchableModelRow,
                              engine: HomeChiefOnboardingEngine) -> some View {
        let isHovered = hoveredEffortID == item.id
        return Button {
            model.pickReasoningEffort(value, for: focused, engine: engine)
        } label: {
            HStack(spacing: 6 * s) {
                Text(item.title)
                    .font(.system(size: 13 * s, weight: .regular))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Spacer(minLength: 4 * s)

                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11.5 * s, weight: .semibold))
                        .foregroundStyle(model.accent)
                        .accessibilityLabel("Selected")
                }
            }
            .padding(.horizontal, 8 * s)
            .frame(height: 30 * s)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8 * s, style: .continuous)
                    .fill(isHovered
                          ? Color.primary.opacity(model.isDark ? 0.10 : 0.06)
                          : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8 * s, style: .continuous))
        }
        .buttonStyle(.cmuxPressFill)
        .onHover { inside in
            hoveredEffortID = inside ? item.id : (hoveredEffortID == item.id ? nil : hoveredEffortID)
        }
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
                    .foregroundStyle(selected == .live ? .secondary : model.accent)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5 * s, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 9 * s)
            .padding(.vertical, 6 * s)
            .chiefGlassCapsule(interactive: true, reduceTransparency: reduceTransparency)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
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
        case .cleanMac: "Clean Mac"
        }
    }

    private var dismissReopenedButton: some View {
        Button {
            model.onAction(.dismiss)
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 10.5 * s, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 26 * s, height: 26 * s)
                .chiefGlassCircle(interactive: true, reduceTransparency: reduceTransparency)
        }
        .buttonStyle(.cmuxPressGlass)
        .accessibilityLabel("Dismiss Meet Chief")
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

// MARK: - macOS 26 Liquid Glass with macOS 14/15 & Reduce Transparency Fallbacks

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

    @ViewBuilder
    func chiefProminentButton() -> some View {
        if #available(macOS 26.0, *) {
            self.buttonStyle(.glassProminent)
        } else {
            self.buttonStyle(.borderedProminent)
        }
    }
}
