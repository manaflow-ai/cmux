import SwiftUI

/// Buttons: every capsule kind in every size, at rest, disabled and loading; then the glass
/// circles, chips, icon actions, Retry, the spinner and the pressed looks.
struct CatalogButtons: View {
    @State private var chip = "All"
    @State private var taps = 0

    var body: some View {
        CatalogSection("Buttons", note: "A held button changes only its fill. Loading keeps the width and the colors. Tap any of them.") {
            ForEach(CapsuleButton.Kind.allCases, id: \.self) { kind in
                CatalogGroup("Capsule: \(Self.name(kind))", source: Self.note(kind)) {
                    ForEach(CapsuleButton.Size.allCases, id: \.self) { size in
                        CatalogCapsuleStates(kind: kind, size: size)
                    }
                }
            }
            CatalogGroup("Glass circles") { glassCircles }
            CatalogGroup("Chips") { chips }
            CatalogGroup("Icon actions") { iconActions }
            CatalogGroup("Retry") { retries }
            CatalogGroup("Spinner", source: "one turn per \(CatalogFormat.points(Motion.spinnerPeriod)) s") { spinners }
            CatalogGroup("Pressed looks", source: "PressFillStyle") { pressStyles }
        }
    }

    static func name(_ kind: CapsuleButton.Kind) -> String {
        switch kind {
        case .primary: "primary"
        case .secondary: "secondary"
        case .text: "text"
        case .tonal: "tonal"
        case .destructive: "destructive"
        }
    }

    static func note(_ kind: CapsuleButton.Kind) -> String {
        switch kind {
        case .primary: "accent fill, onAccent text"
        case .secondary: "Liquid Glass"
        case .text: "plain label, 44 pt target"
        case .tonal: "fillSelected, label text"
        case .destructive: "fillSelected, danger text"
        }
    }

    static func name(_ size: CapsuleButton.Size) -> String {
        switch size {
        case .large: "large"
        case .inline: "inline"
        case .bar: "bar"
        case .compact: "compact"
        }
    }

    private var glassCircles: some View {
        HStack(alignment: .bottom, spacing: Spacing.xl) {
            CatalogSpecimen("GlassCircleButton 44", alignment: .center) {
                GlassCircleButton(symbol: "line.3.horizontal", label: "Teams") { taps += 1 }
            }
            CatalogSpecimen("size 36", alignment: .center) {
                GlassCircleButton(symbol: "arrow.down", label: "Jump to bottom", size: Sizing.smallCircle) { taps += 1 }
            }
            CatalogSpecimen("FloatingActionButton 56", alignment: .center) {
                FloatingActionButton(label: "New Task") { taps += 1 }
            }
        }
    }

    private var chips: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            HStack(spacing: Spacing.s) {
                ForEach(["All", "Needs you", "Finished", "Errors"], id: \.self) { title in
                    Chip(title, isSelected: chip == title) { chip = title }
                }
            }
            CatalogCaption("height \(CatalogFormat.points(Sizing.chip)), padding \(CatalogFormat.points(Sizing.chipPadding)); idle: no fill; selected: fillSelected")
        }
    }

    private var iconActions: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack(spacing: 0) {
                IconAction(symbol: "doc.on.doc", label: "Copy") { taps += 1 }
                IconAction(symbol: "square.and.arrow.up", label: "Share") { taps += 1 }
                IconAction(symbol: "ellipsis", label: "More") { taps += 1 }
            }
            CatalogCaption("16 pt label2 symbol in a 44 pt target")
        }
    }

    private var retries: some View {
        HStack(alignment: .bottom, spacing: Spacing.xl) {
            CatalogSpecimen("capsule") {
                RetryButton { try? await Task.sleep(for: .seconds(1)) }
            }
            CatalogSpecimen("capsule, own title") {
                RetryButton("Try Again") { try? await Task.sleep(for: .seconds(1)) }
            }
            CatalogSpecimen("inline") {
                RetryButton(style: .inline) { try? await Task.sleep(for: .seconds(1)) }
            }
        }
    }

    private var spinners: some View {
        HStack(alignment: .bottom, spacing: Spacing.xl) {
            CatalogSpecimen("mini 10", alignment: .center) { Spinner(.mini) }
            CatalogSpecimen("small 14", alignment: .center) { Spinner(.small) }
            CatalogSpecimen("regular 20", alignment: .center) { Spinner() }
            CatalogSpecimen("large 28", alignment: .center) { Spinner(.large) }
            CatalogSpecimen("label", alignment: .center) { Spinner(tint: Palette.label) }
            CatalogSpecimen("onAccent", alignment: .center) {
                Spinner(tint: Palette.onAccent)
                    .padding(Spacing.s)
                    .background(Palette.accent, in: .circle)
            }
        }
    }

    private var pressStyles: some View {
        LazyVGrid(columns: CatalogFormat.columns(minimum: 150), alignment: .leading, spacing: Spacing.l) {
            CatalogSpecimen(".pressFill") {
                Button("Hold me") { taps += 1 }.buttonStyle(.pressFill).padding(.vertical, Spacing.s)
            }
            CatalogSpecimen(".pressFillCapsule") {
                Button { taps += 1 } label: {
                    Text("Hold me").padding(.horizontal, Spacing.m).frame(minHeight: Sizing.chip)
                }
                .buttonStyle(.pressFillCapsule)
            }
            CatalogSpecimen(".pressFillCircle") {
                Button { taps += 1 } label: {
                    Image(systemName: "plus").frame(width: Sizing.touch, height: Sizing.touch)
                }
                .buttonStyle(.pressFillCircle)
                .accessibilityLabel("Add")
            }
            CatalogSpecimen(".pressFillInLabel") {
                Button { taps += 1 } label: {
                    Text("Hold me")
                        .padding(.horizontal, Spacing.m)
                        .frame(minHeight: Sizing.chip)
                        .pressBackground(Palette.fill, in: Capsule())
                }
                .buttonStyle(.pressFillInLabel)
            }
            CatalogSpecimen(".pressLine: no wash") {
                Button("Thought for 4 s") { taps += 1 }.buttonStyle(.pressLine).padding(.vertical, Spacing.s)
            }
            CatalogSpecimen(".pressGlass") {
                Button { taps += 1 } label: {
                    Image(systemName: "mic").frame(width: Sizing.touch, height: Sizing.touch)
                }
                .buttonStyle(.pressGlass)
                .glassCircle()
                .accessibilityLabel("Dictate")
            }
        }
        .font(Typeface.body)
        .foregroundStyle(Palette.label)
    }
}

/// One capsule kind and size at rest, disabled and loading.
struct CatalogCapsuleStates: View {
    let kind: CapsuleButton.Kind
    let size: CapsuleButton.Size
    @State private var taps = 0

    var body: some View {
        let layout = size == .inline
            ? AnyLayout(HStackLayout(alignment: .center, spacing: Spacing.m))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: Spacing.s))
        VStack(alignment: .leading, spacing: Spacing.s) {
            CatalogCaption("\(CatalogButtons.name(size)) · \(CatalogFormat.points(CapsuleButtonStyle.height(size))) pt · rest, disabled, loading")
            layout {
                CapsuleButton(title, symbol: size == .large ? "arrow.right" : nil, kind: kind, size: size) { taps += 1 }
                CapsuleButton("Disabled", kind: kind, size: size) {}
                    .disabled(true)
                CapsuleButton("Loading", kind: kind, size: size, isLoading: true) {}
            }
        }
    }

    private var title: String {
        switch kind {
        case .destructive: "Delete"
        case .text: "Not Now"
        default: "Continue"
        }
    }
}

/// Marks: the cmux mark and wordmark, status dots, avatars and team avatars.
struct CatalogMarks: View {
    var body: some View {
        CatalogSection("Marks", note: "A mark hangs in a row's gutter or stands for someone. Avatars are never a brand color.") {
            CatalogGroup("cmux") { brand }
            CatalogGroup("Status dots") { dots }
            CatalogGroup("Avatars") { avatars }
            CatalogGroup("Team avatars") { teamAvatars }
            CatalogGroup("Team colors") { teamColors }
            CatalogGroup("Mac presence") { presence }
        }
    }

    private var brand: some View {
        VStack(alignment: .leading, spacing: Spacing.l) {
            HStack(alignment: .bottom, spacing: Spacing.xl) {
                CatalogSpecimen("CmuxMark 18 x 24", alignment: .center) {
                    CmuxMark().fill(Palette.label).frame(width: 18, height: 24)
                }
                CatalogSpecimen("50 x 72", alignment: .center) {
                    CmuxMark().fill(Palette.label).frame(width: 50, height: 72)
                }
                CatalogSpecimen("label2", alignment: .center) {
                    CmuxMark().fill(Palette.label2).frame(width: 28, height: 40)
                }
                CatalogSpecimen("BrandChevron 72", alignment: .center) {
                    BrandChevron(height: 72)
                }
            }
            CatalogSpecimen("Wordmark") { Wordmark() }
            CatalogSpecimen("Wordmark(size: 56)") { Wordmark(size: 56) }
        }
    }

    private var dots: some View {
        LazyVGrid(columns: CatalogFormat.columns(minimum: 150), alignment: .leading, spacing: Spacing.m) {
            ForEach(StatusDot.Kind.allCases, id: \.self) { kind in
                HStack(spacing: Spacing.m) {
                    StatusDot(kind)
                    StatusDot(kind, size: Sizing.unreadDot)
                    Text(verbatim: Self.name(kind)).font(Typeface.meta.weight(.medium)).foregroundStyle(Palette.label)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(Self.name(kind))
            }
        }
    }

    static func name(_ kind: StatusDot.Kind) -> String {
        switch kind {
        case .online: "online"
        case .offline: "offline"
        case .working: "working"
        case .needsYou: "needsYou"
        case .failed: "failed"
        case .unread: "unread"
        case .waiting: "waiting"
        }
    }

    private var avatars: some View {
        VStack(alignment: .leading, spacing: Spacing.l) {
            HStack(alignment: .bottom, spacing: Spacing.l) {
                CatalogSpecimen("monogram 45", alignment: .center) { Avatar(.monogram("C")) }
                CatalogSpecimen("two letters", alignment: .center) { Avatar(.monogram("MB")) }
                CatalogSpecimen("72", alignment: .center) { Avatar(.monogram("C"), size: 72) }
            }
            HStack(alignment: .bottom, spacing: Spacing.l) {
                CatalogSpecimen("initial 40", alignment: .center) {
                    Avatar(.initial(of: "Aziz Albahar"), size: Sizing.accountAvatar)
                }
                CatalogSpecimen("one word", alignment: .center) {
                    Avatar(.initial(of: "Lawrence"), size: Sizing.accountAvatar)
                }
                CatalogSpecimen("no name", alignment: .center) {
                    Avatar(.initial(of: ""), size: Sizing.accountAvatar)
                }
                CatalogSpecimen("symbol", alignment: .center) {
                    Avatar(.symbol("desktopcomputer"), size: Sizing.accountAvatar)
                }
                CatalogSpecimen("mark", alignment: .center) {
                    Avatar(.mark, size: Sizing.accountAvatar)
                }
            }
            CatalogSpecimen("avatarOnGrouped: on the grouped ground, with no row behind it") {
                CatalogPanel(ground: Palette.bgGrouped, padding: Spacing.l) {
                    Avatar(.initial(of: "Aziz Albahar"), size: 72, background: Palette.avatarOnGrouped)
                }
            }
        }
    }

    private var teamAvatars: some View {
        LazyVGrid(columns: CatalogFormat.columns(minimum: 96), alignment: .leading, spacing: Spacing.l) {
            CatalogSpecimen("letter 36") { TeamAvatar(name: "Manaflow", colorHex: "#BF5AF2") }
            CatalogSpecimen("small 28") {
                TeamAvatar(name: "Manaflow", colorHex: "#BF5AF2", size: Sizing.teamAvatarSmall)
            }
            CatalogSpecimen("emoji") { TeamAvatar(name: "Rocket", colorHex: "#0A84FF", glyph: "🚀") }
            CatalogSpecimen("typed digit") { TeamAvatar(name: "Seven", colorHex: "#30D158", glyph: "7") }
            CatalogSpecimen("color alone") { TeamAvatar(name: "Quiet", colorHex: "#FF9F0A", glyph: "") }
            CatalogSpecimen("no color") { TeamAvatar(name: "Personal", colorHex: nil) }
            CatalogSpecimen("custom hex") { TeamAvatar(name: "Custom", colorHex: "#123456") }
            CatalogSpecimen("transparent emoji") {
                TeamAvatar(name: "Rocket", colorHex: "#0A84FF", glyph: "🚀", transparent: true)
            }
            CatalogSpecimen("transparent letter") {
                TeamAvatar(name: "Seven", colorHex: "#30D158", glyph: "7", transparent: true)
            }
            CatalogSpecimen("large 64") { TeamAvatar(name: "Manaflow", colorHex: "#BF5AF2", size: 64) }
        }
    }

    private var teamColors: some View {
        LazyVGrid(columns: CatalogFormat.columns(minimum: 64), alignment: .leading, spacing: Spacing.m) {
            ForEach(Palette.teamChoices, id: \.name) { choice in
                CatalogSpecimen(choice.name, alignment: .center) {
                    TeamAvatar(name: choice.name, colorHex: choice.stored)
                }
            }
        }
    }

    private var presence: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            CatalogSpecimen("no Macs") { MacPresenceDots(dots: []) }
            CatalogSpecimen("two online, one offline") { MacPresenceDots(dots: [true, true, false]) }
            CatalogSpecimen("eight Macs: five dots, then +3") {
                MacPresenceDots(online: [true, true, true, false, false, true, false, false])
            }
            CatalogSpecimen("MacNameTag") {
                HStack(spacing: Spacing.s) {
                    Text("MacBook Pro").font(Typeface.rowTitle).foregroundStyle(Palette.label)
                    MacNameTag("3F2A")
                }
            }
        }
    }
}
