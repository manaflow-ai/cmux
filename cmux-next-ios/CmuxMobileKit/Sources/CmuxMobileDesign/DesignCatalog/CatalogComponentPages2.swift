#if os(iOS) && DEBUG
import CmuxSpinner
import SwiftUI

// Component pages, part 2: composer, transcript, terminal, notices, states, onboarding, inputs, sheet and menu,
// the Switches page.

struct CatalogComposerPage: View {
    let t: CatalogTokens

    var body: some View {
        let groups: [(String, String, [CatComposer.Look])] = [
            ("empty", "Composer: empty and collapsed", [.empty, .collapsed]),
            ("typing", "Composer: typing and multi-line", [.typing, .multiline]),
            ("attachments", "Composer: attachments", [.attachments]),
            ("sending", "Composer: sending (primary is Stop)", [.sending]),
            ("offline", "Composer: disabled and offline", [.disabled, .offline]),
        ]
        ForEach(groups, id: \.0) { id, title, looks in
            CatalogGroup(id: id, title: title, note: id == "empty" ? "glass.composer, \(Int(t.radiusComposer)) pt, min 96; collapsed capsule 48" : nil, t: t) {
                ZStack {
                    CatalogBackdrop(t: t).opacity(0.35).clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    VStack(spacing: 14) {
                        ForEach(looks, id: \.rawValue) { look in
                            StateCell(state: look.rawValue, t: t) { CatComposer(look: look, t: t) }
                        }
                    }
                    .padding(10)
                }
            }
        }
    }
}

struct CatalogTranscriptPage: View {
    let t: CatalogTokens

    var body: some View {
        CatalogGroup(id: "turn", title: "A turn: bubble, prose, tool rows", note: "Reader bubble 80% max width; agent prose has no bubble", t: t) {
            VStack(alignment: .leading, spacing: 14) {
                StateCell(state: "reader bubble (sendPop arrival)", t: t, alignment: .trailing) {
                    HStack {
                        Spacer(minLength: 60)
                        Text(verbatim: "Can you check why the iOS kit tests are red?")
                            .catalogType(.body, t.direction).foregroundStyle(t.label)
                            .padding(.horizontal, 14).padding(.vertical, 10)
                            .background(t.bubble, in: RoundedRectangle(cornerRadius: t.radiusCard, style: .continuous))
                    }
                }
                toolRow("magnifyingglass", "Searched for LinkRecoveryTests", done: true)
                toolRow("doc.text", "Read LinkRecoveryTests.swift", done: true)
                StateCell(state: "agent prose, done", t: t) {
                    Text(verbatim: "The test waits on a link state that the cold-launch fix now reaches one frame later. I moved the wait onto the state change.")
                        .catalogType(.body, t.direction).foregroundStyle(t.label).lineSpacing(6)
                }
                StateCell(state: "streaming", t: t) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(verbatim: "Running the suite again on a fleet sim").catalogType(.body, t.direction).foregroundStyle(t.label)
                        CmuxSpinner(size: 12, tint: t.label2)
                    }
                }
            }
        }
        CatalogGroup(id: "code", title: "Code card", t: t) {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(verbatim: "swift").catalogType(.codeLabel, t.direction).foregroundStyle(t.label2)
                    Spacer()
                    Image(systemName: "doc.on.doc").foregroundStyle(t.label2)
                }
                .padding(.horizontal, 12).frame(height: 36)
                Text(codeSample)
                    .catalogType(.code, t.direction)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(t.codeBg, in: RoundedRectangle(cornerRadius: t.radiusCard, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: t.radiusCard, style: .continuous).strokeBorder(t.cardStroke, lineWidth: t.highContrast ? 1 : 0.5))
        }
        CatalogGroup(id: "diff", title: "Diff block", t: t) {
            VStack(alignment: .leading, spacing: 0) {
                diffLine(" ", "@@ -84,6 +84,7 @@", nil, gutter: "")
                diffLine(" ", "  let link = await live.link()", nil, gutter: "84")
                diffLine("-", "  XCTAssertEqual(link.state, .linked)", false, gutter: "85")
                diffLine("+", "  await link.waitFor(.linked)", true, gutter: "85")
                diffLine("+", "  XCTAssertEqual(link.state, .linked)", true, gutter: "86")
            }
            .clipShape(RoundedRectangle(cornerRadius: t.radiusCodeBox, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: t.radiusCodeBox, style: .continuous).strokeBorder(t.cardStroke, lineWidth: 0.5))
        }
        CatalogGroup(id: "failed", title: "Failed send and selected", t: t) {
            VStack(alignment: .trailing, spacing: 14) {
                StateCell(state: "failed (retry)", t: t, alignment: .trailing) {
                    HStack(spacing: 8) {
                        Spacer(minLength: 40)
                        Image(systemName: "exclamationmark.circle.fill").foregroundStyle(t.danger)
                        Text(verbatim: "Ship it").catalogType(.body, t.direction).foregroundStyle(t.label)
                            .padding(.horizontal, 14).padding(.vertical, 10)
                            .background(t.bubble, in: RoundedRectangle(cornerRadius: t.radiusCard, style: .continuous))
                    }
                }
                Text(verbatim: "Not sent. Tap to retry.").font(.footnote).foregroundStyle(t.dangerText)
                StateCell(state: "selected (context menu lift)", t: t, alignment: .trailing) {
                    Text(verbatim: "Can you check why the iOS kit tests are red?")
                        .catalogType(.body, t.direction).foregroundStyle(t.label)
                        .padding(.horizontal, 14).padding(.vertical, 10)
                        .background(t.bubble, in: RoundedRectangle(cornerRadius: t.radiusCard, style: .continuous))
                        .scaleEffect(1.03)
                        .shadow(color: .black.opacity(0.3), radius: 12, y: 8)
                }
            }
        }
    }

    /// A Swift snippet in the fallback syntax colours.
    private var codeSample: AttributedString {
        let parts: [(String, Color)] = [
            ("func ", t.color(CatalogColors.keyword)), ("retry", t.color(CatalogColors.function)),
            ("(after delay: ", t.label), ("Duration", t.color(CatalogColors.type)), (" = .seconds(", t.label),
            ("2", t.color(CatalogColors.number)), (")) {\n  log(", t.label), ("\"retrying\"", t.color(CatalogColors.string)),
            (") ", t.label), ("// once", t.color(CatalogColors.comment)), ("\n}", t.label),
        ]
        var result = AttributedString()
        for (text, color) in parts {
            var piece = AttributedString(text)
            piece.foregroundColor = color
            result += piece
        }
        return result
    }

    private func toolRow(_ symbol: String, _ text: String, done: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).foregroundStyle(t.label2).frame(width: 20)
            Text(verbatim: text).catalogType(.toolRow, t.direction).foregroundStyle(t.label2)
            Spacer()
            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(t.label3)
        }
    }

    private func diffLine(_ sign: String, _ text: String, _ added: Bool?, gutter: String) -> some View {
        let fill: Color = added == true ? t.color(CatalogColors.addRow) : added == false ? t.color(CatalogColors.delRow) : (gutter.isEmpty ? t.color(CatalogColors.hunk) : .clear)
        let ink: Color = added == true ? t.color(CatalogColors.addText) : added == false ? t.color(CatalogColors.delText) : (gutter.isEmpty ? t.label2 : t.label)
        return HStack(spacing: 8) {
            Text(verbatim: gutter).catalogType(.diffGutter, t.direction).foregroundStyle(t.label3)
                .fixedSize().frame(minWidth: 28, alignment: .trailing)
            Text(verbatim: sign + text).catalogType(.code, t.direction).foregroundStyle(ink).lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 3)
        .background(fill)
    }
}

struct CatalogTerminalPage: View {
    let t: CatalogTokens

    var body: some View {
        CatalogGroup(id: "connected", title: "Terminal: connected", note: "Ground from the Mac's theme; key bar on glass", t: t) {
            terminal(banner: nil, alt: false, readOnly: false)
        }
        CatalogGroup(id: "reconnecting", title: "Terminal: reconnecting and read-only", t: t) {
            VStack(spacing: 14) {
                StateCell(state: "reconnecting", t: t) { terminal(banner: .warning, alt: false, readOnly: false) }
                StateCell(state: "read-only", t: t) { terminal(banner: nil, alt: false, readOnly: true) }
            }
        }
        CatalogGroup(id: "altscreen", title: "Terminal: alternate screen (hard edge)", t: t) {
            terminal(banner: nil, alt: true, readOnly: false)
        }
    }

    private func terminal(banner: CatNotice.Kind?, alt: Bool, readOnly: Bool) -> some View {
        let palette = t.dark ? CatalogColors.terminalDark : CatalogColors.terminalLight
        let text = alt ? "  PID USER   %CPU COMMAND\n 4121 aziz   38.2 cmux-tui\n 3310 aziz   12.0 swift-frontend\n  921 root    4.1 kernel_task"
                       : "~/cmux $ swift test --filter Link\nBuilding for debugging...\n[42/42] Linking\nTest Suite 'LinkRecoveryTests' passed\n~/cmux $ █"
        return VStack(spacing: 0) {
            ZStack(alignment: .top) {
                Text(verbatim: text)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(Color(catalogRGBA: alt ? palette.ansi[10] : palette.fg))
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(12)
                    .padding(.top, banner == nil ? 0 : 40)
                if let banner { CatNotice(kind: banner, t: t).padding(.top, 6) }
            }
            .frame(height: 150, alignment: .top)
            .background(Color(catalogRGBA: palette.bg))
            if alt { Rectangle().fill(t.separator).frame(height: 1) }
            // The key bar scrolls sideways when its keys outgrow the width (large text), as the app's does.
            HStack(spacing: 6) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(["esc", "ctrl", "tab", "↑", "↓", "←", "→"], id: \.self) { key in // visible-only: a fixed catalog sample of at most 30 items
                            Text(verbatim: key)
                                .font(.system(.footnote, weight: .medium))
                                .foregroundStyle(readOnly ? t.label3 : t.label)
                                .fixedSize()
                                .padding(.horizontal, 8)
                                .frame(minWidth: 34, minHeight: 34)
                                .background(t.fillRest, in: RoundedRectangle(cornerRadius: t.radiusPress, style: .continuous))
                        }
                    }
                }
                Image(systemName: readOnly ? "lock.fill" : "keyboard").foregroundStyle(t.label2)
            }
            .padding(8)
            .catalogGlass(AnyInsettable.rect(0), t)
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

struct CatalogNoticesPage: View {
    let t: CatalogTokens

    var body: some View {
        CatalogGroup(id: "toasts", title: "Toast", note: "glass.notice, 36 one line; announced to VoiceOver", t: t) {
            ZStack {
                CatalogBackdrop(t: t).opacity(0.4).clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                VStack(alignment: .leading, spacing: 12) {
                    ForEach([CatNotice.Kind.info, .success, .error], id: \.rawValue) { kind in
                        StateCell(state: kind.rawValue, t: t) { CatNotice(kind: kind, action: kind == .error ? "Retry" : nil, t: t) }
                    }
                }
                .padding(12)
            }
        }
        CatalogGroup(id: "banners", title: "Connection banner", note: "One at a time under the toolbar; never a modal", t: t) {
            VStack(alignment: .leading, spacing: 12) {
                StateCell(state: "warning (reconnecting)", t: t) { CatNotice(kind: .warning, t: t) }
                StateCell(state: "offline (persistent)", t: t) { CatNotice(kind: .offline, t: t) }
            }
        }
    }
}

struct CatalogStatesPage: View {
    let t: CatalogTokens

    var body: some View {
        CatalogGroup(id: "empty", title: "Empty", t: t) {
            state(symbol: "bubble.left.and.bubble.right", title: "No chats yet", line: "Start one and it shows up here.", cta: "New Chat")
        }
        CatalogGroup(id: "loading", title: "Loading (skeleton after 250 ms)", t: t) {
            CatList(t: t) {
                CatSkeletonRow(t: t)
                CatSkeletonRow(t: t)
                CatSkeletonRow(t: t)
            }
        }
        CatalogGroup(id: "failed", title: "Failed (retry spins at least 450 ms)", t: t) {
            VStack(spacing: 16) {
                StateCell(state: "failed", t: t) {
                    state(symbol: "exclamationmark.triangle", title: "Couldn't load chats", line: "The Mac didn't answer in time.", cta: "Retry")
                }
                StateCell(state: "retrying", t: t) {
                    state(symbol: "exclamationmark.triangle", title: "Couldn't load chats", line: "The Mac didn't answer in time.", cta: "Retry", loading: true)
                }
            }
        }
        CatalogGroup(id: "offline", title: "Offline", t: t) {
            state(symbol: "wifi.slash", title: "Mac mini is offline", line: "Saved chats stay readable. Sending waits for the Mac.", cta: nil)
        }
    }

    private func state(symbol: String, title: String, line: String, cta: String?, loading: Bool = false) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 28)).foregroundStyle(t.label2) // design-literal: the state symbol, 28 pt by the spec
            Text(verbatim: title).catalogType(.screenTitle, t.direction).foregroundStyle(t.label).accessibilityAddTraits(.isHeader)
            Text(verbatim: line).font(.subheadline).foregroundStyle(t.label2).multilineTextAlignment(.center)
            if let cta {
                CatButton(kind: .secondary, height: 40, state: loading ? .loading : .normal, title: cta, t: t).padding(.top, 4)
            }
        }
        .frame(maxWidth: 300)
        .padding(.vertical, 24)
        .frame(maxWidth: .infinity)
        .catalogCard(t, fill: t.bg)
    }
}

struct CatalogOnboardingPage: View {
    let t: CatalogTokens

    var body: some View {
        CatalogGroup(id: "page", title: "Onboarding page", note: "Mark, welcomeTitle, rows, docked CTA", t: t) {
            page(loading: false)
        }
        CatalogGroup(id: "loading", title: "Onboarding: loading CTA", t: t) {
            page(loading: true)
        }
    }

    private func page(loading: Bool) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            CmuxMark().fill(t.label).frame(width: 44, height: 44)
            Text(verbatim: "Your Mac's agents, in your pocket").catalogType(.welcomeTitle, t.direction).foregroundStyle(t.label)
            VStack(alignment: .leading, spacing: 14) {
                row("bubble.left.and.bubble.right", "Chat with every agent on your Mac")
                row("terminal", "Open any terminal, full screen")
                row("bell.badge", "Get asked only when it matters")
            }
            Spacer(minLength: 12)
            CatButton(kind: .primary, height: 52, state: loading ? .loading : .normal, title: "Continue with GitHub", t: t)
            Text(verbatim: "By continuing you agree to the Terms and Privacy Policy.")
                .catalogType(.legal, t.direction).foregroundStyle(t.legal)
                .frame(maxWidth: .infinity)
        }
        .padding(20)
        .frame(minHeight: 460)
        .catalogCard(t, fill: t.bg)
    }

    private func row(_ symbol: String, _ text: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: symbol).font(.title3).foregroundStyle(t.label).frame(width: 30)
            Text(verbatim: text).catalogType(.body, t.direction).foregroundStyle(t.label)
        }
    }
}

struct CatalogInputsPage: View {
    let t: CatalogTokens

    var body: some View {
        CatalogGroup(id: "search", title: "Search field", note: "System search field; pull-down reveal", t: t) {
            VStack(alignment: .leading, spacing: 12) {
                StateCell(state: "idle", t: t) { field(text: nil, focused: false) }
                StateCell(state: "focused", t: t) { field(text: "", focused: true) }
                StateCell(state: "typing, results", t: t) {
                    VStack(alignment: .leading, spacing: 0) {
                        field(text: "release", focused: true)
                        CatList(t: t) {
                            CatRow(title: "Release checklist", subtitle: "Chief · 2m", t: t) { Image(systemName: "bubble.left").foregroundStyle(t.label2).frame(width: 32) }
                            CatRow(title: "release-notes.md", subtitle: "cmux · docs", t: t) { Image(systemName: "doc").foregroundStyle(t.label2).frame(width: 32) }
                        }
                        .padding(.top, 8)
                    }
                }
                StateCell(state: "no results", t: t) {
                    VStack(spacing: 8) {
                        field(text: "zzz", focused: true)
                        Text(verbatim: "No Results for \u{201C}zzz\u{201D}").catalogType(.screenTitle, t.direction).foregroundStyle(t.label).padding(.top, 8)
                        Text(verbatim: "Check the spelling or try a new search.").font(.subheadline).foregroundStyle(t.label2)
                    }
                }
            }
        }
        CatalogGroup(id: "code", title: "Code entry", note: "6 boxes 48×56, 12 radius, 8 gap", t: t) {
            VStack(alignment: .leading, spacing: 14) {
                StateCell(state: "empty", t: t) { boxes("", focus: 0, invalid: false) }
                StateCell(state: "typing", t: t) { boxes("482", focus: 3, invalid: false) }
                StateCell(state: "filled", t: t) { boxes("482913", focus: nil, invalid: false) }
                StateCell(state: "invalid (shake + error)", t: t) {
                    VStack(alignment: .leading, spacing: 6) {
                        boxes("482914", focus: nil, invalid: true)
                        Text(verbatim: "That code didn't match.").font(.footnote).foregroundStyle(t.dangerText)
                    }
                }
                StateCell(state: "verifying", t: t) {
                    HStack(spacing: 10) {
                        boxes("482913", focus: nil, invalid: false).opacity(0.5)
                        CmuxSpinner(size: 16, tint: t.label2)
                    }
                }
            }
        }
    }

    private func field(text: String?, focused: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(t.label2)
            if let text, !text.isEmpty {
                Text(verbatim: text).foregroundStyle(t.label)
            } else {
                Text(verbatim: "Search").foregroundStyle(t.label3)
            }
            if focused { Rectangle().fill(t.accent).frame(width: 2, height: 20) }
            Spacer()
            if let text, !text.isEmpty { Image(systemName: "xmark.circle.fill").foregroundStyle(t.label3) }
            if !focused { Image(systemName: "mic.fill").foregroundStyle(t.label2) }
        }
        .font(.body)
        .padding(.horizontal, 12)
        .frame(height: 44)
        .catalogGlass(t.isB ? AnyInsettable.rect(t.radiusInput) : AnyInsettable.capsule, t)
    }

    private func boxes(_ digits: String, focus: Int?, invalid: Bool) -> some View {
        let chars = Array(digits)
        return HStack(spacing: 8) {
            ForEach(0..<6, id: \.self) { index in
                let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
                Text(verbatim: index < chars.count ? String(chars[index]) : "")
                    .catalogType(.codeDigit, t.direction)
                    .foregroundStyle(t.label)
                    .frame(width: 40, height: 52)
                    .background(t.surfaceRaised, in: shape)
                    .overlay {
                        if invalid { shape.strokeBorder(t.danger, lineWidth: 1.5) }
                        else if focus == index { shape.strokeBorder(t.accent, lineWidth: 1.5) }
                    }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "code, \(chars.count) of 6"))
    }
}

/// A real sheet (presented over the page with medium and large detents) and a menu's content.
struct CatalogSheetsPage: View {
    let t: CatalogTokens
    /// `group=presented`: the system sheet is up when the page appears.
    var presentsAtOnce = false
    @State private var showsSheet = false

    var body: some View {
        CatalogGroup(id: "sheet", title: "Sheet", note: "System sheet with grabber, title and docked CTA. Tap to present.", t: t) {
            VStack(alignment: .leading, spacing: 12) {
                CatButton(kind: .secondary, height: 44, state: .normal, title: "Present sheet", symbol: "rectangle.bottomhalf.inset.filled", t: t)
                    .onTapGesture { showsSheet = true }
                    .accessibilityIdentifier("designCatalog.presentSheet")
                StateCell(state: "sheet content (as presented)", t: t) { sheetBody(dirty: false).frame(height: 300).catalogCard(t, fill: t.sheet) }
                StateCell(state: "dirty (confirm on swipe)", t: t) { sheetBody(dirty: true).frame(height: 300).catalogCard(t, fill: t.sheet) }
            }
        }
        .task {
            guard presentsAtOnce else { return }
            try? await Task.sleep(for: .milliseconds(300))
            showsSheet = true
        }
        .sheet(isPresented: $showsSheet) {
            sheetBody(dirty: false)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        CatalogGroup(id: "menu", title: "Menu", note: "System Menu: sections, checkmarks, destructive last", t: t) {
            VStack(alignment: .leading, spacing: 12) {
                Menu {
                    Button {} label: { Label { Text(verbatim: "Pin") } icon: { Image(systemName: "pin") } }
                    Button {} label: { Label { Text(verbatim: "Rename") } icon: { Image(systemName: "pencil") } }
                    Divider()
                    Button(role: .destructive) {} label: { Label { Text(verbatim: "Delete") } icon: { Image(systemName: "trash") } }
                } label: {
                    CatButton(kind: .secondary, height: 44, state: .normal, title: "Open menu", symbol: "ellipsis", t: t)
                }
                StateCell(state: "open, with header (timestamp)", t: t) {
                    CatMenuList(t: t, header: "Today at 14:02",
                                items: [("Copy", "doc.on.doc", false, false), ("Show Thinking", "brain", true, false),
                                        ("Share", "square.and.arrow.up", false, false), ("Delete", "trash", false, true)])
                        .frame(maxWidth: 280)
                }
            }
        }
    }

    private func sheetBody(dirty: Bool) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Capsule().fill(t.label3).frame(width: 36, height: 5).frame(maxWidth: .infinity)
            Text(verbatim: "New workspace").catalogType(.sheetTitle, t.direction).foregroundStyle(t.label).accessibilityAddTraits(.isHeader)
            HStack {
                Text(verbatim: dirty ? "release-train" : "Name").foregroundStyle(dirty ? t.label : t.label3)
                Spacer()
            }
            .padding(.horizontal, 16)
            .frame(height: 52)
            .background(t.surfaceRaised, in: RoundedRectangle(cornerRadius: t.radiusInput, style: .continuous))
            if dirty {
                Text(verbatim: "Discard changes? Swipe down asks first.").font(.footnote).foregroundStyle(t.label2)
            }
            Spacer(minLength: 0)
            CatButton(kind: .primary, height: 52, state: dirty ? .normal : .disabled, title: "Create", t: t)
        }
        .padding(20)
    }
}

/// Settings › Developer › Switches as it looks: a picker row per switch, the changed dot, an unknown value.
struct CatalogSwitchesPage: View {
    let t: CatalogTokens

    var body: some View {
        CatalogGroup(id: "page", title: "Switches page rows", note: "DEV builds only", t: t) {
            CatList(t: t, grouped: true) {
                row("Design Direction", value: t.direction.title, changed: t.isB, state: t.isB ? "changed (dot)" : "default")
                row("Tab History", value: "Thumb Dock", changed: false, state: "default")
                row("tabs.oldSwitch", value: "experiment-3", changed: true, state: "unknown stored value", mono: true)
                HStack {
                    Image(systemName: "arrow.uturn.backward").foregroundStyle(t.dangerText).frame(width: 22)
                    Text(verbatim: "Reset All to Defaults").foregroundStyle(t.dangerText)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 52)
            }
        }
    }

    private func row(_ title: String, value: String, changed: Bool, state: String, mono: Bool = false) -> some View {
        StateRow(alignment: .center, spacing: 10) {
            HStack(spacing: 10) {
                Circle().fill(changed ? t.needsYou : .clear).frame(width: 8, height: 8).frame(width: 22)
                Text(verbatim: title).font(mono ? .body.monospaced() : .body).foregroundStyle(t.label)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 6) {
                Text(verbatim: value).foregroundStyle(t.label2)
                Image(systemName: "chevron.up.chevron.down").font(.footnote).foregroundStyle(t.label3)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .frame(minHeight: 52)
        .stateCaption(state, t, inset: 48)
    }
}
#endif
