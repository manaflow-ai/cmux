#if os(iOS)
import CmuxMobileDesign
import CmuxMobileDiff
import CmuxMobileMarkdown
import CmuxSpinner
import SwiftUI

/// Opens the diff viewer (`fileID` nil = the file list).
public struct OpenDiffAction: Sendable {
    let handler: @MainActor @Sendable (DiffChangeSet, String?) -> Void

    public init(_ handler: @escaping @MainActor @Sendable (DiffChangeSet, String?) -> Void) {
        self.handler = handler
    }

    @MainActor public func callAsFunction(_ changes: DiffChangeSet, file: String? = nil) {
        handler(changes, file)
    }
}

extension EnvironmentValues {
    @Entry public var openDiff = OpenDiffAction { _, _ in }
}

/// SPEC 6.4 tool row: 32 pt, 15 pt symbol, verb + mono object, chevron that rotates.
struct ToolRowView: View {
    let call: ACPToolCall
    @State private var localExpanded = false
    @Environment(\.chatDisclosures) private var disclosures
    @Environment(\.transcriptFoldHold) private var holdFold
    @Environment(\.dynamicTypeSize) private var typeSize
    private let wording = ToolWording()

    /// Kept by the transcript when it has a store (its rows are reused cells), else here.
    private var expanded: Bool { opens && (disclosures?.isOpen("tool-\(call.id)") ?? localExpanded) }
    /// Nothing to open to: no chevron, no tap (`DisclosureContent`).
    private var opens: Bool { DisclosureContent.opens(call) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                guard opens else { return }
                toggleDisclosure(holdFold, key: "tool-\(call.id)", in: disclosures) {
                    if let disclosures { disclosures.set("tool-\(call.id)", !expanded) } else { localExpanded.toggle() }
                }
            } label: {
                header
            }
            .buttonStyle(.cmuxPressLine)
            .disabled(!opens)
            // The 44 pt target overlaps the gaps between rows (a 32 pt row in the layout).
            .padding(.vertical, -6)
            if expanded {
                // Grows down from under the row, never slides in over it.
                ToolOutputView(call: call)
                    .transition(.disclosureReveal)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var header: some View {
        let (verb, object) = wording.verb(call)
        // At accessibility sizes the object goes under the verb and wraps: on one line beside
        // the verb, "LinkDialer.swift" read "Li…ft" at AX5 (I35 audit).
        let stacked = typeSize.isAccessibilitySize
        let words = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2)) : AnyLayout(HStackLayout(spacing: 8))
        return HStack(alignment: stacked ? .firstTextBaseline : .center, spacing: 8) {
            Image(systemName: wording.symbol(call))
                .font(.system(size: 14))
                .foregroundStyle(call.isFailed ? Color.cmuxMobileDanger : .secondary)
                .frame(width: 18)
            words {
                Group {
                    if call.isRunning {
                        WorkingLabel(verb, font: .system(size: CmuxMobileChatPresentation.standard.activityFontSize, relativeTo: .body))
                    } else {
                        Text(verb).font(.system(size: CmuxMobileChatPresentation.standard.activityFontSize, relativeTo: .body)).foregroundStyle(.secondary)
                    }
                }
                .layoutPriority(1)
                if let object {
                    Text(object)
                        .font(.system(size: CmuxMobileChatPresentation.standard.activityFontSize, relativeTo: .body).monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(stacked ? 4 : 1)
                        // Commands cut at the tail (a token cut in the middle reads wrong);
                        // paths keep the middle cut so the file name stays.
                        .truncationMode(call.kind == .execute ? .tail : .middle)
                }
                if let code = call.exitCode, code != 0 {
                    Text("Exit \(code)").font(.footnote).foregroundStyle(Color.cmuxMobileDanger)
                }
            }
            Spacer(minLength: 4)
            // A call that returned images shows the first at its edge until the row opens to them.
            if !expanded, !call.isRunning, let image = call.images.first {
                ToolImageEdge(image: image)
            }
            if call.isRunning {
                CmuxSpinner(role: .thinking).controlSize(.mini)
            } else {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                    // Its place stays when the call has nothing to open to: the words do not move.
                    .opacity(opens ? 1 : 0)
                    .accessibilityHidden(!opens)
            }
        }
        // 44 pt hit target; the Button's container pulls the row back to 32 pt of layout.
        .frame(minHeight: 44)
        .contentShape(.rect)
    }
}

/// Expanded output: a code card; bash shows `$ command` first; capped at 8 lines. An output
/// the Mac sent cut (a page's oversized one) shows its head and reads the rest as it opens.
struct ToolOutputView: View {
    let call: ACPToolCall
    @Environment(\.loadFullToolOutput) private var loadFull
    /// The whole output's read failed (link down, an older source): a tap asks again.
    @State private var loadFailed = false

    var body: some View {
        let images = call.images
        VStack(alignment: .leading, spacing: 4) {
            // The images it returned come first, as on the Mac (ToolRow.tsx `ToolImages`).
            if !images.isEmpty {
                ToolImageStrip(images: images).padding(.leading, 26).padding(.bottom, 4)
            }
            card(hasImages: !images.isEmpty)
            if call.outputCut != nil {
                if loadFailed {
                    Button("Couldn't load the full output. Try Again") {
                        loadFailed = false
                        Task { loadFailed = !(await loadFull(call)) }
                    }
                    .font(.footnote)
                    .padding(.leading, 26)
                } else {
                    Text("Loading the full output…")
                        .font(.footnote)
                        .foregroundStyle(.tertiary)
                        .padding(.leading, 26)
                }
            }
        }
        .task(id: call.outputCut) {
            guard call.outputCut != nil else { return }
            loadFailed = !(await loadFull(call))
        }
    }

    /// `hasImages`: the call returned images, so a call with no text shows them alone.
    @ViewBuilder
    private func card(hasImages: Bool) -> some View {
        let output = call.outputText
        if call.kind == .execute {
            let command = call.command.map { "$ \($0)\n" } ?? ""
            CodeCard(language: "bash", code: command + (output.isEmpty ? "(no output)" : output), title: "Bash", maxHeight: CGFloat(CmuxMobileChatPresentation.standard.toolOutputVisibleLines) * CmuxMobileChatPresentation.standard.toolOutputLineHeight + 60)
        } else if !output.isEmpty {
            CodeCard(language: call.locations.first.map { ($0.path as NSString).pathExtension } ?? nil, code: output,
                     title: call.locations.first?.path ?? call.title, maxHeight: CGFloat(CmuxMobileChatPresentation.standard.toolOutputVisibleLines) * CmuxMobileChatPresentation.standard.toolOutputLineHeight + 60)
        } else if hasImages {
            EmptyView()
        } else {
            Text(call.isRunning ? "Loading output…" : "No output.")
                .font(.footnote)
                .foregroundStyle(.tertiary)
                .padding(.leading, 26)
        }
    }
}

/// A run of tool calls as one row; expanded while running (latest visible), collapsed after.
struct ToolGroupView: View {
    let calls: [ACPToolCall]
    let turnRunning: Bool
    @State private var userExpanded: Bool?
    @Environment(\.chatDisclosures) private var disclosures
    @Environment(\.transcriptFoldHold) private var holdFold
    private let wording = ToolWording()

    private var key: String { "group-\(calls.first?.id ?? "")" }
    private var expanded: Bool { opens && ((disclosures.map { $0.isOpen(key) } ?? userExpanded) ?? false) }
    private var opens: Bool { DisclosureContent.opens(group: calls) }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Button {
                guard opens else { return }
                toggleDisclosure(holdFold, key: key, in: disclosures) {
                    if let disclosures { disclosures.set(key, !expanded) } else { userExpanded = !expanded }
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: calls.contains(where: \.isFailed) ? "exclamationmark.triangle.fill" : "square.stack.3d.down.right")
                        .font(.system(size: 14))
                        .foregroundStyle(calls.contains(where: \.isFailed) ? Color.cmuxMobileDanger : .secondary)
                        .frame(width: 18)
                    // The summary changes as calls arrive and finish: swap the
                    // label in place, never crossfade old and new text.
                    if calls.contains(where: \.isRunning) {
                        WorkingLabel(MacToolRun.label(calls), font: .system(size: CmuxMobileChatPresentation.standard.activityFontSize, relativeTo: .body)).transition(.identity)
                    } else {
                        Text(MacToolRun.label(calls)).font(.system(size: CmuxMobileChatPresentation.standard.activityFontSize, relativeTo: .body)).foregroundStyle(.secondary).transition(.identity)
                    }
                    Spacer(minLength: 4)
                    if let duration = groupDuration {
                        Text(wording.duration(duration)).font(.footnote.monospacedDigit()).foregroundStyle(.tertiary)
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .opacity(opens ? 1 : 0)
                        .accessibilityHidden(!opens)
                }
                // 44 pt hit target on a 32 pt row (the extra overlaps the row gaps).
                .frame(minHeight: 44)
                .contentShape(.rect)
            }
            .buttonStyle(.cmuxPressLine)
            .disabled(!opens)
            .padding(.vertical, -6)
            // The header's 44 pt target overlaps the first call's: the header
            // wins, so a tap on it always closes the group.
            .zIndex(1)
            if expanded {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(calls) { call in
                        ToolRowView(call: call)
                    }
                }
                .padding(.leading, 12)
                .overlay(alignment: .leading) {
                    Rectangle().fill(Color(uiColor: .separator)).frame(width: 1).padding(.leading, 8).padding(.vertical, 6)
                }
                .transition(.disclosureReveal)
            } else if let live = calls.last(where: \.isRunning) {
                ToolRowView(call: live)
                    // Each running call is its own row: one call's expansion
                    // does not carry over to the next.
                    .id(live.id)
                    // On the summary's own leading edge: indented with no rail beside it, the
                    // live call read as out of line with every other row.
                    .transition(.opacity)
            }
        }
    }

    private var groupDuration: TimeInterval? {
        guard !calls.contains(where: \.isRunning),
              let start = calls.compactMap(\.startedAt).min(), let end = calls.compactMap(\.endedAt).max() else { return nil }
        return wording.shown(end.timeIntervalSince(start))
    }
}

/// Collapsed "Thought" row; expands to the reasoning text in label2. While
/// the agent thinks it shows the last three lines until the person closes it.
struct ThoughtRow: View {
    let text: String
    let isLive: Bool
    /// The transcript's key for the person's choice (its rows are reused cells).
    var id: String?
    @State private var localChoice = DisclosureChoice()
    @Environment(\.chatDisclosures) private var disclosures

    private var choice: DisclosureChoice {
        get {
            guard let id, let disclosures else { return localChoice }
            return DisclosureChoice(chosen: disclosures.isOpen("thought-\(id)"))
        }
        nonmutating set {
            guard let id, let disclosures else { localChoice = newValue; return }
            disclosures.set("thought-\(id)", newValue.chosen)
        }
    }
    @Environment(\.transcriptFoldHold) private var holdFold

    /// A streaming thought stays open under its `Thinking` label. Finished thoughts follow the
    /// Mac's folded-line disclosure choice.
    private var expanded: Bool { isLive || (opens && choice.isOpen(automatic: false)) }
    /// No words yet (the agent just began to think) or none at all: no chevron, no tap; the
    /// chevron shows in its reserved place when the first words arrive.
    private var opens: Bool { CmuxMobileChatPresentation.thoughtOpens(text) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                guard opens else { return }
                toggleDisclosure(holdFold, key: id.map { "thought-\($0)" }, in: disclosures) { choice.toggle(automatic: isLive) }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "brain").font(.system(size: 14)).foregroundStyle(.secondary).frame(width: 18)
                    if isLive {
                        WorkingLabel("Thinking", font: .system(size: CmuxMobileChatPresentation.standard.activityFontSize, relativeTo: .body))
                    } else {
                        // The Mac keeps the thought's first line on the folded row. This makes
                        // a long thought discoverable at a glance while retaining the same
                        // disclosure grammar as tool and message rows.
                        Text(Self.previewLine(text)).font(.system(size: CmuxMobileChatPresentation.standard.activityFontSize, relativeTo: .body)).foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .opacity(opens ? 1 : 0)
                        .accessibilityHidden(!opens)
                }
                // 44 pt hit target on a 32 pt row (the extra overlaps the row gaps).
                .frame(minHeight: 44)
                .contentShape(.rect)
            }
            .buttonStyle(.cmuxPressLine)
            .disabled(!opens)
            .padding(.vertical, -6)
            if expanded, isLive || !bodyText.isEmpty {
                // The folded line stays in place. Opened by the person, reveal the remainder of
                // the thought. While live, keep the newest lines (a line limit alone keeps the
                // first three, which stop changing).
                Text(isLive ? DisclosureChoice.liveTail(of: text) : (choice.chosen == true ? bodyText : DisclosureChoice.liveTail(of: bodyText)))
                    .font(.system(size: CmuxMobileChatPresentation.standard.proseFontSize, relativeTo: .body))
                    .foregroundStyle(.secondary)
                    .lineLimit(choice.chosen == true ? nil : 3)
                    // Wrapped, the tail can be more than three lines: cut its start, never its newest words.
                    .truncationMode(.head)
                    // A hold selects the thinking's text (no transcript row has a long-press menu).
                    .textSelection(.enabled)
                    .padding(.leading, 26)
                    .transition(.disclosureReveal)
            }
        }
    }

    private var bodyText: String { CmuxMobileChatPresentation.thoughtBody(text) }

    /// The first visible line of a folded thought, matching the Mac's `thoughtHead` preview.
    /// Markdown decoration is omitted so the row reads as prose rather than markup.
    static func previewLine(_ text: String) -> String {
        CmuxMobileChatPresentation.thoughtPreview(text)
    }
}

/// SPEC 6.8 `DiffSnippet`: header "Edited `File.swift` +12 −4 Open", text-colored unified lines, max 8 in the collapsed preview.
struct DiffSnippet: View {
    let call: ACPToolCall
    /// One file per diff of the call with its preview lines, computed once off the main
    /// thread (`ChatDiffCache`); nil while it computes (the header shows, the lines follow).
    let previews: [ChatDiffCache.EditPreview]?
    /// The turn's changes, built when the diff opens (not per body), off the main thread.
    let changeSet: () async -> DiffChangeSet
    @Environment(\.openDiff) private var openDiff
    @Environment(\.chatDisclosures) private var disclosures
    @State private var localShowAll = false
    private var showAll: Bool { disclosures?.isOpen("diff-\(call.id)") ?? localShowAll }
    @ScaledMetric(relativeTo: .body) private var codeSize: CGFloat = CmuxMobileChatPresentation.standard.codeFontSize
    /// Settings → Terminal → Wrap code and diff lines.
    @AppStorage(CmuxMobilePreferences.Key.wrapCode) private var wrapCode = CmuxMobilePreferences.defaultWrapCode

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let previews {
                ForEach(previews, id: \.file.id) { preview in
                    card(preview)
                }
            } else {
                ForEach(Array(call.diffs.enumerated()), id: \.offset) { _, diff in
                    pendingCard(path: diff.path, added: diff.oldText == nil)
                }
            }
        }
    }

    /// The card's header while the diff computes (a large rewrite takes a moment).
    private func pendingCard(path: String, added: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: added ? "doc.badge.plus" : "pencil").font(.system(size: 13))
            Text(added ? "Created" : "Edited").font(.footnote.weight(.medium))
            Text((path as NSString).lastPathComponent).font(.footnote.monospaced().weight(.medium)).foregroundStyle(.primary).lineLimit(1)
            Spacer(minLength: 4)
            CmuxSpinner(role: .thinking).controlSize(.mini)
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .frame(height: 44)
        .background(Color.cmuxMobileCodeBackground, in: .rect(cornerRadius: CmuxMobileChatPresentation.standard.cardRadius, style: .continuous))
    }

    /// Opens the diff once the turn's changes are ready (the cache has them, or computes
    /// them off the main thread).
    private func open(_ fileID: String) {
        let changeSet = changeSet
        let openDiff = openDiff
        Task { @MainActor in openDiff(await changeSet(), file: fileID) }
    }

    private func card(_ edit: ChatDiffCache.EditPreview) -> some View {
        let file = edit.file
        let preview = showAll ? edit.long : edit.short
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                open(file.id)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: call.isRunning ? "pencil" : (file.status == .added ? "doc.badge.plus" : "pencil"))
                        .font(.system(size: 13))
                    Text(file.status == .added ? "Created" : "Edited").font(.footnote.weight(.medium))
                    Text(file.fileName).font(.footnote.monospaced().weight(.medium)).foregroundStyle(.primary).lineLimit(1)
                    DiffCounts(additions: file.additions, deletions: file.deletions)
                    Spacer(minLength: 4)
                    Image(systemName: "arrow.up.right").font(.system(size: 12, weight: .semibold))
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
                .frame(height: 44)
                .contentShape(.rect)
            }
            .buttonStyle(.cmuxPressFill)
            .accessibilityLabel(Text("Edited \(file.fileName), \(file.additions) additions, \(file.deletions) deletions. Open diff"))
            HorizontalScroll(fillsWidth: wrapCode) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(preview.lines.enumerated()), id: \.offset) { _, line in
                        HStack(alignment: .firstTextBaseline, spacing: 0) {
                            Text(line.kind == .added ? "+" : (line.kind == .removed ? "−" : " "))
                                .frame(width: 14, alignment: .leading)
                            Text(line.text.isEmpty ? " " : line.text)
                        }
                        .foregroundStyle(color(line))
                    }
                }
                .font(.system(size: codeSize, design: .monospaced))
                .lineSpacing(4)
                // A hold selects the diff's text; the card's Open Diff is its header.
                .textSelection(.enabled)
                .fixedSize(horizontal: !wrapCode, vertical: true)
                .padding(.horizontal, 16)
                .padding(.bottom, preview.remaining > 0 ? 4 : 16)
                // Wrapping: as wide as the card, so lines break instead of scrolling.
                .scrollContentFrame(fills: wrapCode, alignment: .leading)
            }
            .scrollIndicators(.hidden)
            .trailingOverflowFade()
            if preview.remaining > 0 {
                Button(preview.remaining == 1 ? "Show 1 more line" : "Show \(preview.remaining) more lines") {
                    withAnimation(.cmuxMobileSmooth.unlessReduceMotion) {
                        if let disclosures { disclosures.set("diff-\(call.id)", true) } else { localShowAll = true }
                    }
                }
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.primary)
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                .contentShape(.rect)
                .padding(.bottom, 2)
            }
        }
        .background(Color.cmuxMobileCodeBackground, in: .rect(cornerRadius: CmuxMobileChatPresentation.standard.cardRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: CmuxMobileChatPresentation.standard.cardRadius, style: .continuous).strokeBorder(Color(uiColor: .separator).opacity(0.5), lineWidth: 0.5)
        }
    }

    private func color(_ line: DiffLine) -> Color {
        switch line.kind {
        case .added: .cmuxMobileDiffAddText
        case .removed: .cmuxMobileDiffDelText
        case .context: .secondary
        }
    }
}

/// SPEC 6.8 turn summary + acpmux edited-files card: "3 files changed +40 −12", one row per file.
struct EditedFilesCard: View {
    let changeSet: DiffChangeSet
    @Environment(\.openDiff) private var openDiff
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                openDiff(changeSet)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "plus.forwardslash.minus").font(.system(size: 14))
                    // Accessibility sizes stack the counts under the title instead of truncating both.
                    let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2)) : AnyLayout(HStackLayout(spacing: 8))
                    layout {
                        Text("\(changeSet.files.count) \(changeSet.files.count == 1 ? "file" : "files") changed").font(.system(size: CmuxMobileChatPresentation.standard.activityFontSize, relativeTo: .body).weight(.semibold))
                        DiffCounts(additions: changeSet.additions, deletions: changeSet.deletions).fixedSize()
                    }
                    Spacer(minLength: 4)
                    if !typeSize.isAccessibilitySize {
                        Text("Review").font(.system(size: CmuxMobileChatPresentation.standard.activityFontSize, relativeTo: .body).weight(.semibold))
                    }
                    Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .frame(minHeight: 48)
                .contentShape(.rect)
            }
            .buttonStyle(.cmuxPressFill)
            Divider().padding(.leading, 16)
            ForEach(changeSet.files) { file in
                Button {
                    openDiff(changeSet, file: file.id)
                } label: {
                    HStack(spacing: 10) {
                        // Viewed (the shared `DiffViewedStore`): marked in Changes, Review or the file screen.
                        let viewed = DiffViewedStore.shared.isViewed(file)
                        Image(systemName: viewed ? "checkmark.circle.fill" : (file.status == .added ? "doc.badge.plus" : "doc.text"))
                            .font(.system(size: 13)).foregroundStyle(viewed ? Color.cmuxMobileSuccess : .secondary).frame(width: 18)
                            .accessibilityLabel(viewed ? Text("Viewed") : Text(""))
                        if typeSize.isAccessibilitySize {
                            VStack(alignment: .leading, spacing: 2) {
                                // The whole name at full size, wrapping when it must (every name
                                // the same size); the smaller folder goes under it and truncates first.
                                Text(file.fileName).font(.system(size: CmuxMobileChatPresentation.standard.activityFontSize, relativeTo: .body).monospaced()).lineLimit(3)
                                    .truncationMode(.middle)
                                if !file.directory.isEmpty {
                                    Text(file.directory).font(.footnote).foregroundStyle(.tertiary)
                                        .lineLimit(1).truncationMode(.head)
                                }
                                DiffCounts(additions: file.additions, deletions: file.deletions).fixedSize()
                            }
                            Spacer(minLength: 0)
                        } else {
                            // The folder gets only what the whole name leaves, or nothing (no sliver).
                            FolderNameLayout(folderFirst: false, spacing: 10) {
                                Text(file.fileName).font(.system(size: CmuxMobileChatPresentation.standard.activityFontSize, relativeTo: .body).monospaced()).lineLimit(1).truncationMode(.middle)
                                Text(file.directory).font(.footnote).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.head)
                                    .frame(minWidth: 0, alignment: .leading)
                                    .clipped()
                            }
                            .layoutPriority(1)
                            Spacer(minLength: 4)
                            DiffCounts(additions: file.additions, deletions: file.deletions)
                                .fixedSize()
                                .layoutPriority(2)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 4)
                    .frame(minHeight: 44)
                    .contentShape(.rect)
                }
                .buttonStyle(.cmuxPressFill)
            }
        }
        .background(Color.cmuxMobileCard, in: .rect(cornerRadius: 20, style: .continuous))
    }
}

/// A finished turn's "Worked for 5s ›" line, as the Mac's pane draws it (TurnRows.tsx `WorkedLine`):
/// one muted line, a chevron that turns down when open, and a hairline under it that sets the work
/// off from the reply. A turn that said nothing after it draws no hairline while closed; a line with
/// nothing to open ("Failed after 6s") draws no chevron and opens nothing.
struct WorkedLine: View {
    let line: MacTurnFold.Line
    @Environment(\.chatDisclosures) private var disclosures
    @Environment(\.transcriptFoldHold) private var holdFold
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                guard !line.empty else { return }
                toggleDisclosure(holdFold, key: line.id, in: disclosures) { disclosures?.set(line.id, !line.open) }
            } label: {
                HStack(spacing: 4) {
                    Text(line.label)
                        .font(.system(size: CmuxMobileChatPresentation.standard.activityFontSize, relativeTo: .body))
                        .foregroundStyle(.secondary)
                    if !line.empty {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(line.open ? 90 : 0))
                    }
                    Spacer(minLength: 0)
                }
                // 44 pt hit target on a 32 pt row (the extra overlaps the row gaps).
                .frame(minHeight: 44)
                .contentShape(.rect)
            }
            .buttonStyle(.cmuxPressFill)
            .disabled(line.empty)
            .padding(.vertical, -6)
            .accessibilityLabel(line.label)
            .accessibilityValue(line.empty ? "" : (line.open ? "Expanded" : "Collapsed"))
            .accessibilityIdentifier("chat.worked")
            if !(line.empty || (line.alone && !line.open)) {
                Rectangle()
                    .fill(Color(uiColor: .separator))
                    .frame(height: 1 / displayScale)
                    .padding(.top, 4)
            }
        }
    }
}

/// A note acpmux wrote into the chat (``AgentNotice``), drawn as the Mac's `CompactionNote`,
/// `FailoverNote`, `PolicyUnenforcedNote` and `NoticeRow` draw it: one quiet tool-row line, the
/// note's icon and its words in the secondary color, nothing to tap.
struct NoticeLine: View {
    let notice: AgentNotice
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(alignment: typeSize.isAccessibilitySize ? .firstTextBaseline : .center, spacing: 8) {
            if let symbol = notice.symbol {
                Image(systemName: symbol)
                    .font(.system(size: 14))
                    .foregroundStyle(notice.isFailure ? AnyShapeStyle(Color.cmuxMobileDanger) : AnyShapeStyle(.secondary))
                    .frame(width: 18)
            }
            Text(notice.text)
                .font(.system(size: CmuxMobileChatPresentation.standard.activityFontSize, relativeTo: .body))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .frame(minHeight: 32)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("chat.notice")
    }
}

/// A turn the agent ran for a background command's end, as the Mac's `BackgroundTurnLine` draws
/// it: the clock and one quiet line, "Background task finished: <task>" (a failure's clock in
/// red). While the turn runs its words shimmer, as a running tool row's do; one that holds the
/// turn's rows (an acknowledgement) opens them under it with a tap, as "Worked for" does.
struct BackgroundTaskLine: View {
    let line: ChatRow.BackgroundLine
    @Environment(\.chatDisclosures) private var disclosures
    @Environment(\.transcriptFoldHold) private var holdFold
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.cmuxMobileDrawsStill) private var still

    var body: some View {
        if line.opens {
            Button {
                toggleDisclosure(holdFold, key: line.id, in: disclosures) { disclosures?.set(line.id, !line.open) }
            } label: {
                words
                    // 44 pt hit target on a 32 pt row (the extra overlaps the row gaps).
                    .frame(minHeight: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.cmuxPressFill)
            .padding(.vertical, -6)
            .accessibilityLabel(line.end.text)
            .accessibilityValue(line.open ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("chat.backgroundTask")
        } else {
            // Nothing to open (a failure, a report, which draw under it): a line, no button.
            words
                .frame(minHeight: 32)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(line.end.text)
                .accessibilityIdentifier("chat.backgroundTask")
        }
    }

    private var words: some View {
        HStack(alignment: typeSize.isAccessibilitySize ? .firstTextBaseline : .center, spacing: 8) {
            Image(systemName: "clock")
                .font(.system(size: 14))
                .foregroundStyle(line.end.failed ? AnyShapeStyle(Color.cmuxMobileDanger) : AnyShapeStyle(.secondary))
                .frame(width: 18)
            Shimmer(active: line.running && !reduceMotion && !still) {
                Text(line.end.text)
                    .font(.system(size: CmuxMobileChatPresentation.standard.activityFontSize, relativeTo: .body))
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if line.opens {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(line.open ? 90 : 0))
            }
            Spacer(minLength: 0)
        }
    }
}
#endif
