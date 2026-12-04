#if os(iOS) && DEBUG
import CmuxSpinner
import SwiftUI

// Component pages, part 1: buttons, bars, rows, cards, tab-grid cards, chips and marks.

struct CatalogButtonsPage: View {
    let t: CatalogTokens

    var body: some View {
        ForEach(CatButton.Kind.allCases, id: \.self) { kind in
            CatalogGroup(id: kind.rawValue, title: "CapsuleButton, \(kind.rawValue)",
                         note: kind == .primary ? (t.isB ? "B: 8 pt rect; sizes 52, 48, 40, 34" : "A: capsule; sizes 52, 48, 40, 34") : nil, t: t) {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach([CatState.normal, .pressed, .disabled, .loading, .success], id: \.self) { state in
                        StateCell(state: state.rawValue, t: t) {
                            CatButton(kind: kind, height: 48, state: state, title: title(kind), t: t)
                        }
                    }
                    if kind == .primary {
                        StateRow(spacing: 10) {
                            ForEach([40.0, 34.0], id: \.self) { height in
                                StateCell(state: "\(Int(height)) pt", t: t) {
                                    CatButton(kind: .primary, height: height, state: .normal, title: "Approve", symbol: "checkmark", t: t)
                                }
                            }
                        }
                    }
                }
            }
        }
        CatalogGroup(id: "circle", title: "GlassCircleButton", note: "44 and 36 (36 keeps a 44 pt hit area)", t: t) {
            ZStack {
                CatalogBackdrop(t: t).opacity(0.5).clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                StateGrid(minimum: 64) {
                    ForEach([CatCircle.Look.normal, .pressed, .disabled, .badged, .working], id: \.rawValue) { look in
                        StateCell(state: look.rawValue, t: t, alignment: .center) { CatCircle(symbol: "square.and.pencil", look: look, t: t) }
                    }
                    StateCell(state: "36 pt", t: t, alignment: .center) { CatCircle(symbol: "xmark", size: 36, look: .normal, t: t) }
                }
                .padding(12)
            }
        }
        CatalogGroup(id: "fab", title: "FloatingActionButton and IconAction", t: t) {
            VStack(alignment: .leading, spacing: 16) {
                StateRow(spacing: 18) {
                    StateCell(state: "default", t: t, alignment: .center) { CatCircle(symbol: "plus", size: 56, look: .normal, t: t) }
                    StateCell(state: "pressed", t: t, alignment: .center) { CatCircle(symbol: "plus", size: 56, look: .pressed, t: t) }
                    StateCell(state: "hidden (scrolling)", t: t, alignment: .center) {
                        Circle().strokeBorder(t.label3, style: StrokeStyle(lineWidth: 1, dash: [3])).frame(width: 56, height: 56)
                    }
                }
                StateCell(state: "menu open (hold +)", t: t) {
                    CatMenuList(t: t, items: [("New chat", "bubble.left", false, false), ("New workspace", "square.grid.2x2", false, false),
                                              ("New terminal", "terminal", false, false)])
                        .frame(maxWidth: 240)
                }
                StateRow(spacing: 22) {
                    ForEach([("default", "doc.on.doc"), ("pressed", "doc.on.doc"), ("done", "checkmark")], id: \.0) { state, symbol in
                        StateCell(state: "IconAction \(state)", t: t, alignment: .center) {
                            Image(systemName: symbol)
                                .font(.system(.callout))
                                .foregroundStyle(state == "done" ? t.success : t.label2)
                                .frame(width: 44, height: 44)
                                .background(state == "pressed" ? t.fillPressed : .clear, in: RoundedRectangle(cornerRadius: t.radiusPress, style: .continuous))
                        }
                    }
                }
            }
        }
    }

    private func title(_ kind: CatButton.Kind) -> String {
        switch kind {
        case .primary: "Continue with GitHub"
        case .secondary: "Pair another Mac"
        case .text: "Not now"
        case .destructive: "Sign out"
        }
    }
}

/// A menu's content as the system draws it: sections, checkmarks, destructive last.
struct CatMenuList: View {
    let t: CatalogTokens
    var header: String?
    let items: [(String, String, Bool, Bool)]  // title, symbol, checked, destructive

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let header {
                Text(verbatim: header).font(.footnote).foregroundStyle(t.label2).padding(.horizontal, 16).padding(.vertical, 8)
                Divider()
            }
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in // visible-only: a fixed catalog sample of at most 30 items
                if item.3 && index > 0 { Rectangle().fill(t.separator).frame(height: 6).opacity(0.4) }
                HStack(spacing: 10) {
                    Image(systemName: "checkmark").opacity(item.2 ? 1 : 0).frame(width: 16)
                    Text(verbatim: item.0)
                    Spacer()
                    Image(systemName: item.1)
                }
                .font(.body)
                .foregroundStyle(item.3 ? t.dangerText : t.label)
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
            }
        }
        .catalogGlass(AnyInsettable.rect(t.isB ? 12 : 22), t)
    }
}

/// The toolbar and the tab bar are the system's own, so they are shown as a root of their own
/// (``CatalogBarsDemo``): a `NavigationStack` inside a pushed page would be a nested stack.
struct CatalogBarsPage: View {
    let t: CatalogTokens
    @State private var shows: String?

    var body: some View {
        CatalogGroup(id: "toolbar", title: "Toolbar and tab bar", note: t.isB ? "B: opaque bars, solid ground" : "A: system glass; content scrolls under the soft edge", t: t) {
            VStack(alignment: .leading, spacing: 12) {
                CatButton(kind: .secondary, height: 44, state: .normal, title: "Open at rest", symbol: "menubar.rectangle", t: t)
                    .onTapGesture { shows = "toolbar" }
                CatButton(kind: .secondary, height: 44, state: .normal, title: "Open scrolled", symbol: "arrow.down.to.line", t: t)
                    .onTapGesture { shows = "scrolled" }
                Text(verbatim: "cmux-dev://design-catalog?section=bars&group=toolbar (or scrolled) opens it directly.")
                    .font(.caption).foregroundStyle(t.label2)
            }
        }
        .fullScreenCover(isPresented: Binding(get: { shows != nil }, set: { if !$0 { shows = nil } })) {
            CatalogBarsDemo(scrolled: shows == "scrolled")
        }
    }
}

/// A real system `TabView` (Chiefs, Workspaces, Settings; a badge on Chiefs) whose tabs each own a
/// `NavigationStack` with a large title and toolbar circles. `scrolled`: the list starts scrolled, so the
/// toolbar shows its scroll edge and the tab bar minimizes.
struct CatalogBarsDemo: View {
    let scrolled: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        CatalogTokensReader { t in
            TabView {
                Tab {
                    tab("Chiefs", t: t)
                } label: { Label { Text(verbatim: "Chiefs") } icon: { Image(systemName: "bubble.left.and.bubble.right") } }
                .badge(3)
                Tab {
                    tab("Workspaces", t: t)
                } label: { Label { Text(verbatim: "Workspaces") } icon: { Image(systemName: "square.grid.2x2") } }
                Tab {
                    tab("Settings", t: t)
                } label: { Label { Text(verbatim: "Settings") } icon: { Image(systemName: "gearshape") } }
            }
            .tabBarMinimizeBehavior(.onScrollDown)
        }
    }

    private func tab(_ title: String, t: CatalogTokens) -> some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(0..<24, id: \.self) { index in // visible-only: a fixed catalog sample of 24 rows
                            CatRow(title: "\(title.dropLast()) \(index + 1)", subtitle: index == 1 ? "Approve: push tag v0.94.0?" : "Second line of row \(index + 1)",
                                   meta: "\(index + 1)m", unread: index < 2, t: t) {
                                CatAvatar(initials: String(title.prefix(1)) + "\(index + 1)", size: 36, hue: CatalogColors.team[index % 13].1, t: t)
                            } trailing: {
                                if index == 1 { CatStatusMark(state: .needsInput, t: t) }
                                if index == 2 { CatStatusMark(state: .running, t: t) }
                            }
                            .id(index)
                            Rectangle().fill(t.separator).frame(height: t.hairline).padding(.leading, 64)
                        }
                    }
                }
                .background(t.bg)
                .task {
                    guard scrolled else { return }
                    try? await Task.sleep(for: .milliseconds(400))
                    withAnimation { proxy.scrollTo(7, anchor: .top) }
                }
            }
            .navigationTitle(Text(verbatim: title))
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel(Text(verbatim: "Close"))
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {} label: { Image(systemName: "magnifyingglass") }
                    Button {} label: { Image(systemName: "plus") }
                }
            }
            .toolbarBackground(t.bg, for: .navigationBar, .tabBar)
            .toolbarBackgroundVisibility(t.isB ? .visible : .automatic, for: .navigationBar, .tabBar)
        }
    }
}

struct CatalogRowsPage: View {
    let t: CatalogTokens

    var body: some View {
        CatalogGroup(id: "gutter", title: "GutterRow", note: "48 one line, \(Int(t.listRow)) two lines; grows with text", t: t) {
            CatList(t: t) {
                labeled("default") { CatRow(title: "feat-cmux-next", subtitle: "3 agents · Mac mini", meta: "5m", t: t) { mark("folder") } }
                labeled("pressed") { CatRow(title: "feat-cmux-next", subtitle: "3 agents · Mac mini", meta: "5m", background: t.fillPressed, t: t) { mark("folder") } }
                labeled("selected") { CatRow(title: "feat-cmux-next", subtitle: "3 agents · Mac mini", meta: "5m", background: t.fillSelected, t: t) { mark("folder") } }
                labeled("unread") { CatRow(title: "feat-cmux-next", subtitle: "New output from Codex", meta: "now", unread: true, t: t) { CatBadge(dot: 10, t: t).frame(width: 32) } }
                labeled("editing (reorder)") {
                    CatRow(title: "feat-cmux-next", subtitle: "3 agents", t: t) {
                        Image(systemName: "minus.circle.fill").foregroundStyle(t.danger).frame(width: 32)
                    } trailing: { Image(systemName: "line.3.horizontal").foregroundStyle(t.label3) }
                }
                labeled("swiping") {
                    HStack(spacing: 0) {
                        CatRow(title: "feat-cmux-next", subtitle: "3 agents", t: t) { mark("folder") }.offset(x: -40)
                        HStack(spacing: 0) {
                            swipeAction("Pin", "pin.fill", t.fillSelected, t.label)
                            swipeAction("Delete", "trash.fill", t.danger, .white)
                        }
                    }
                    .clipped()
                }
                labeled("skeleton") { CatSkeletonRow(t: t) }
                labeled("failed (inline retry)") {
                    CatRow(title: "Couldn't load 12 workspaces", subtitle: "Mac mini didn't answer", t: t) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(t.danger).frame(width: 32)
                    } trailing: {
                        CatButton(kind: .secondary, height: 34, state: .normal, title: "Retry", t: t)
                    }
                }
            }
        }
        CatalogGroup(id: "chief", title: "ChiefRow", note: "Avatar 45 (64 max), unread dot in a 26 pt gutter", t: t) {
            CatList(t: t) {
                labeled("default") { chief("Flaky test triage", "Found the race in LinkRecoveryTests.", "1h", unread: false, state: nil) }
                labeled("unread") { chief("Design system", "Tokens are in; 3 questions for you.", "4m", unread: true, state: nil) }
                labeled("typing (shimmer)") { chief("Release notes", "Writing…", "now", unread: false, state: .running, italic: true) }
                labeled("needs you") { chief("Release checklist", "Approve: push tag v0.94.0?", "2m", unread: true, state: .needsInput) }
                labeled("error") { chief("Billing webhook", "Stripe returned 500 three times.", "3h", unread: false, state: .error) }
            }
        }
        CatalogGroup(id: "workspace", title: "WorkspaceRow", t: t) {
            CatList(t: t) {
                labeled("running") {
                    CatRow(title: "cmux", subtitle: "feat-cmux-next · 2 running", meta: "Mac mini", t: t) {
                        RoundedRectangle(cornerRadius: 6, style: .continuous).fill(t.color(CatalogColors.team[7].1)).frame(width: 22, height: 22).frame(width: 32)
                    } trailing: { CatStatusMark(state: .running, t: t) }
                }
                labeled("offline Mac") {
                    CatRow(title: "manaflow-web", subtitle: "Mac Studio is offline", meta: "Studio", t: t) {
                        RoundedRectangle(cornerRadius: 6, style: .continuous).fill(t.offline).frame(width: 22, height: 22).frame(width: 32)
                    } trailing: { Image(systemName: "wifi.slash").foregroundStyle(t.label3) }
                }
            }
        }
        CatalogGroup(id: "settings", title: "Settings row", note: "22 pt icon column, 52 tall", t: t) {
            CatList(t: t, grouped: true) {
                settingsRow("default", "Appearance", "paintbrush", value: "System", background: nil)
                settingsRow("pressed", "Appearance", "paintbrush", value: "System", background: t.fillPressed)
                settingsRow("disabled", "Key clicks", "keyboard", value: "Off", background: nil, disabled: true)
                settingsRow("value loading", "Devices", "desktopcomputer", value: nil, background: nil)
                HStack {
                    Spacer()
                    Text(verbatim: "Sign Out").font(.body).foregroundStyle(t.dangerText)
                    Spacer()
                }
                .frame(minHeight: 52)
                .stateCaption("destructive (alone)", t)
            }
        }
        CatalogGroup(id: "toggle", title: "Switch", note: "System Toggle, green when on", t: t) {
            CatList(t: t, grouped: true) {
                toggleRow("on", true, disabled: false, pending: false)
                toggleRow("off", false, disabled: false, pending: false)
                toggleRow("disabled", true, disabled: true, pending: false)
                toggleRow("pending", true, disabled: true, pending: true)
            }
        }
    }

    private func mark(_ symbol: String) -> some View {
        Image(systemName: symbol).foregroundStyle(t.label2).frame(width: 32)
    }

    private func labeled<V: View>(_ state: String, @ViewBuilder _ row: () -> V) -> some View {
        row().stateCaption(state, t, trailing: true)
    }

    private func swipeAction(_ title: String, _ symbol: String, _ fill: Color, _ ink: Color) -> some View {
        VStack(spacing: 2) {
            Image(systemName: symbol)
            Text(verbatim: title).font(.caption2)
        }
        .foregroundStyle(ink)
        .frame(width: 64)
        .frame(maxHeight: .infinity)
        .background(fill)
    }

    private func chief(_ name: String, _ line: String, _ time: String, unread: Bool, state: CatAgentState?, italic: Bool = false) -> some View {
        HStack(spacing: 0) {
            ZStack {
                if unread { CatBadge(dot: 10, t: t) }
            }
            .frame(width: 26)
            CatRow(title: name, subtitle: line, meta: time, unread: unread, subtitleItalic: italic, t: t) {
                CatAvatar(initials: String(name.split(separator: " ").compactMap(\.first).prefix(2)), hue: CatalogColors.team[name.count % 13].1, t: t)
            } trailing: {
                if let state { CatStatusMark(state: state, t: t, showsWord: state != .running) }
            }
            .padding(.leading, -16)
        }
    }

    private func settingsRow(_ state: String, _ title: String, _ symbol: String, value: String?, background: Color?, disabled: Bool = false) -> some View {
        StateRow(alignment: .center, spacing: 14) {
            HStack(spacing: 14) {
                Image(systemName: symbol).foregroundStyle(disabled ? t.label3 : t.label).frame(width: 22)
                Text(verbatim: title).foregroundStyle(disabled ? t.label3 : t.label)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 8) {
                if let value {
                    Text(verbatim: value).foregroundStyle(t.label2)
                } else {
                    CmuxSpinner(size: 14, tint: t.label2)
                }
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(t.label3)
            }
        }
        .font(.body)
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .frame(minHeight: 52)
        .background(background ?? .clear)
        .stateCaption(state, t, inset: 52)
    }

    private func toggleRow(_ state: String, _ on: Bool, disabled: Bool, pending: Bool) -> some View {
        StateRow(alignment: .center, spacing: 14) {
            HStack(spacing: 14) {
                Image(systemName: "bell").foregroundStyle(disabled ? t.label3 : t.label).frame(width: 22)
                Text(verbatim: "Notifications").foregroundStyle(disabled ? t.label3 : t.label)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 8) {
                if pending { CmuxSpinner(size: 14, tint: t.label2) }
                Toggle(isOn: .constant(on)) { EmptyView() }.labelsHidden().disabled(disabled)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .frame(minHeight: 52)
        .stateCaption(state, t, inset: 52)
    }
}

struct CatalogCardsPage: View {
    let t: CatalogTokens

    var body: some View {
        CatalogGroup(id: "collapsed", title: "Card: collapsed and expanded", note: "card ground, \(Int(t.radiusCard)) pt radius; the header is a button", t: t) {
            VStack(spacing: 12) {
                StateCell(state: "collapsed", t: t) { card(symbol: "doc.text.magnifyingglass", title: "Read 4 files", status: nil, expanded: false) }
                StateCell(state: "expanded", t: t) { card(symbol: "doc.text.magnifyingglass", title: "Read 4 files", status: nil, expanded: true) }
            }
        }
        CatalogGroup(id: "running", title: "Card: running and done", t: t) {
            VStack(spacing: 12) {
                StateCell(state: "running", t: t) { card(symbol: "terminal", title: "swift test --filter LinkRecovery", status: .running, expanded: false) }
                StateCell(state: "done", t: t) { card(symbol: "terminal", title: "swift test --filter LinkRecovery", status: .done, expanded: false) }
            }
        }
        CatalogGroup(id: "needs", title: "Card: needs you (permission)", t: t) {
            StateCell(state: "needs-you", t: t) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 8) {
                        CatStatusMark(state: .needsInput, t: t)
                        Spacer()
                    }
                    Text(verbatim: "Run git push origin v0.94.0?").catalogType(.screenTitle, t.direction).foregroundStyle(t.label)
                    Text(verbatim: "git push origin v0.94.0").catalogType(.code, t.direction).foregroundStyle(t.label)
                        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                        .background(t.codeBg, in: RoundedRectangle(cornerRadius: t.radiusCodeBox, style: .continuous))
                    HStack(spacing: 10) {
                        CatButton(kind: .secondary, height: 40, state: .normal, title: "Deny", t: t)
                        CatButton(kind: .primary, height: 40, state: .normal, title: "Allow", t: t)
                    }
                }
                .padding(14)
                .catalogCard(t)
                .overlay(RoundedRectangle(cornerRadius: t.radiusCard, style: .continuous).strokeBorder(t.needsYou.opacity(0.6), lineWidth: 1))
            }
        }
        CatalogGroup(id: "failed", title: "Card: failed", t: t) {
            StateCell(state: "failed", t: t) { card(symbol: "hammer", title: "xcodebuild test", status: .error, expanded: true, failure: true) }
        }
    }

    private func card(symbol: String, title: String, status: CatAgentState?, expanded: Bool, failure: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: symbol).foregroundStyle(t.label2)
                Text(verbatim: title).catalogType(.toolRow, t.direction).foregroundStyle(t.label).lineLimit(1)
                Spacer()
                if let status { CatStatusMark(state: status, t: t, showsWord: status == .error) }
                Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.footnote.weight(.semibold)).foregroundStyle(t.label3)
            }
            if expanded {
                Text(verbatim: failure ? "error: LinkRecoveryTests.swift:88: XCTAssertEqual failed (\"linked\") is not equal to (\"offline\")" : "DESIGN-SYSTEM.md\ntokens.json\nColors.swift\nTheme.swift")
                    .catalogType(.code, t.direction)
                    .foregroundStyle(failure ? t.dangerText : t.label2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if failure { CatButton(kind: .secondary, height: 34, state: .normal, title: "Retry", symbol: "arrow.clockwise", t: t) }
            }
        }
        .padding(14)
        .catalogCard(t)
    }
}

struct CatalogTabGridPage: View {
    let t: CatalogTokens

    var body: some View {
        CatalogGroup(id: "default", title: "Tab-grid card", note: "Concentric corners: display corner minus inset", t: t) {
            StateRow(spacing: 12) {
                StateCell(state: "default", t: t) { tabCard("zsh", look: .normal) }
                StateCell(state: "pressed (0.97)", t: t) { tabCard("zsh", look: .pressed) }
            }
        }
        CatalogGroup(id: "states", title: "Selected, dragging, closing, stacked", t: t) {
            StateGrid(minimum: 140) {
                StateCell(state: "selected (2 pt ring)", t: t) { tabCard("Codex", look: .selected) }
                StateCell(state: "dragging (lift)", t: t) { tabCard("Claude", look: .dragging) }
                StateCell(state: "closing", t: t) { tabCard("vim", look: .closing) }
                StateCell(state: "stacked (3 panes)", t: t) { tabCard("server", look: .stacked) }
            }
        }
        CatalogGroup(id: "loading", title: "Snapshot loading and failed", t: t) {
            StateRow(spacing: 12) {
                StateCell(state: "snapshot loading", t: t) { tabCard("htop", look: .loading) }
                StateCell(state: "snapshot failed", t: t) { tabCard("logs", look: .failed) }
            }
        }
    }

    private enum Look { case normal, pressed, selected, dragging, closing, stacked, loading, failed }

    private func tabCard(_ title: String, look: Look) -> some View {
        let radius: CGFloat = t.isB ? 12 : 26
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let palette = t.dark ? CatalogColors.terminalDark : CatalogColors.terminalLight
        return VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "terminal").font(.caption)
                Text(verbatim: title).font(.caption.weight(.semibold)).lineLimit(1)
                Spacer()
                Image(systemName: "xmark").font(.caption2.weight(.bold)).foregroundStyle(t.label2)
            }
            .foregroundStyle(t.label)
            .padding(.horizontal, 10)
            .frame(height: 30)
            ZStack {
                Color(catalogRGBA: palette.bg)
                switch look {
                case .loading: CmuxSpinner(size: 16, tint: t.label2)
                case .failed:
                    VStack(spacing: 4) {
                        Image(systemName: "photo.badge.exclamationmark").foregroundStyle(t.label2)
                        Text(verbatim: "No preview").font(.caption2).foregroundStyle(t.label2)
                    }
                default:
                    Text(verbatim: "$ cargo test\n   Compiling cmux\n    Finished\ntest result: ok")
                        .font(.system(size: 8, design: .monospaced)) // design-literal: a thumbnail's grid
                        .foregroundStyle(Color(catalogRGBA: palette.fg))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .padding(6)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: radius - 6, style: .continuous))
            .padding([.horizontal, .bottom], 6)
        }
        .frame(width: 150, height: 200)
        .background(t.card, in: shape)
        .overlay {
            if look == .selected { shape.strokeBorder(t.accent, lineWidth: 2) }
            else { shape.strokeBorder(t.cardStroke, lineWidth: t.highContrast ? 1 : 0.5) }
        }
        .background {
            if look == .stacked {
                shape.fill(t.surfaceRaised).offset(x: 6, y: -6)
                shape.fill(t.surfaceRaised.opacity(0.6)).offset(x: 12, y: -12)
            }
        }
        .scaleEffect(look == .pressed ? 0.97 : look == .dragging ? 1.04 : look == .closing ? 0.9 : 1)
        .opacity(look == .closing ? 0.5 : 1)
        .shadow(color: look == .dragging ? .black.opacity(0.3) : .clear, radius: 12, y: 8)
    }
}

struct CatalogChipsPage: View {
    let t: CatalogTokens

    var body: some View {
        CatalogGroup(id: "chips", title: "Chip / filter", note: "36 tall; selected takes the accent fill", t: t) {
            StateGrid(minimum: 120) {
                StateCell(state: "default", t: t) { CatChip(title: "All", count: 24, state: .normal, t: t) }
                StateCell(state: "selected", t: t) { CatChip(title: "Running", symbol: "bolt.fill", count: 3, state: .normal, selected: true, t: t) }
                StateCell(state: "pressed", t: t) { CatChip(title: "Needs you", count: 1, state: .pressed, t: t) }
                StateCell(state: "disabled", t: t) { CatChip(title: "Archived", state: .disabled, t: t) }
            }
        }
        CatalogGroup(id: "badges", title: "Badge", t: t) {
            StateRow(spacing: 24) {
                StateCell(state: "count", t: t, alignment: .center) { CatBadge(count: 7, t: t) }
                StateCell(state: "99+", t: t, alignment: .center) { CatBadge(count: 128, t: t) }
                StateCell(state: "dot 10", t: t, alignment: .center) { CatBadge(dot: 10, t: t) }
                StateCell(state: "dot 8", t: t, alignment: .center) { CatBadge(dot: 8, t: t) }
            }
        }
        CatalogGroup(id: "dots", title: "StatusDot (agent states)", note: "Never alone: the row's label carries the word", t: t) {
            StateGrid(minimum: 100) {
                ForEach(CatAgentState.allCases, id: \.self) { state in
                    StateCell(state: state.rawValue, t: t) { CatStatusMark(state: state, t: t) }
                }
            }
        }
        CatalogGroup(id: "spinner", title: "Spinner", note: "One 2 s turn; Reduce Motion holds a still frame", t: t) {
            StateRow(spacing: 28) {
                ForEach([12.0, 16.0, 20.0], id: \.self) { size in
                    StateCell(state: "\(Int(size)) pt", t: t, alignment: .center) { CmuxSpinner(size: size, tint: t.label2) }
                }
                StateCell(state: "static", t: t, alignment: .center) {
                    CmuxSpinner(size: 20, tint: t.label2).environment(\.cmuxSpinnerDrawsStill, true)
                }
            }
        }
        CatalogGroup(id: "avatars", title: "Avatar, TeamAvatar, CmuxMark", t: t) {
            StateRow(spacing: 18) {
                StateCell(state: "avatar 45", t: t, alignment: .center) { CatAvatar(initials: "AA", t: t) }
                StateCell(state: "team 36", t: t, alignment: .center) {
                    Text(verbatim: "🛠").font(.title3).frame(width: 36, height: 36)
                        .background(t.color(CatalogColors.team[1].1), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
                StateCell(state: "mark 28", t: t, alignment: .center) {
                    CmuxMark().fill(t.label).frame(width: 28, height: 28)
                }
                StateCell(state: "presence", t: t, alignment: .center) {
                    HStack(spacing: -10) {
                        ForEach(0..<5, id: \.self) { index in
                            CatAvatar(initials: ["L", "A", "S", "J", "M"][index], size: 28, hue: CatalogColors.team[index * 2].1, t: t)
                                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(t.bg, lineWidth: 2))
                        }
                    }
                }
            }
        }
    }
}
#endif
