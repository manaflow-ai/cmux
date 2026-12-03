import SwiftUI

/// Rows: gutter rows on each list column, section headers, settings rows, team rows, banners,
/// toasts and inputs.
struct CatalogRows: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Binding var toast: Toast?
    @State private var hapticsOn = true
    @State private var compactOn = false
    @State private var email = ""
    @State private var code = "4F7"
    @State private var pairing = "1234"

    var body: some View {
        CatalogSection("Rows", note: "One text column per list: marks hang in a gutter, and every title, header and separator starts at one x.") {
            CatalogGroup("Plain column", source: "Workspaces") { plainRows }
            CatalogGroup("Conversation column", source: "Chiefs") { conversationRows }
            CatalogGroup("Grouped column", source: "Settings") { settingsRows }
            CatalogGroup("Team rows") { teamRows }
            CatalogGroup("Status banner") { banners }
            CatalogGroup("Toast") {
                CapsuleButton("Show Toast", kind: .tonal, size: .inline) {
                    toast = Toast("Copied", symbol: "checkmark")
                }
            }
            CatalogGroup("Inputs") { inputs }
        }
    }

    private var plainRows: some View {
        let column = ListColumn.plain(dynamicTypeSize)
        return CatalogPanel {
            VStack(spacing: 0) {
                ListSectionHeader("Needs You", column: column)
                GutterRow(column: column, minHeight: ListRowMetrics.minHeight) {
                    StatusDot(.waiting, size: Sizing.unreadDot)
                } content: {
                    RowText(
                        title: "cmux", detail: "1m",
                        styledSubtitle: Text("Claude is waiting").fontWeight(.semibold).foregroundStyle(Palette.label)
                            + Text(verbatim: " · Refactor transport layer"),
                        detailIsStrong: true
                    )
                }
                .padding(ListRowMetrics.insets)
                ListSeparator(leading: column.text, trailing: ListRowMetrics.separatorTrailing)
                ListSectionHeader("Recent", column: column)
                plainRow(column, title: "cmux.com", detail: "3m", subtitle: "Codex is working · Fix pricing page layout") {
                    Spinner(.mini)
                }
                ListSeparator(leading: column.text, trailing: ListRowMetrics.separatorTrailing)
                plainRow(column, title: "fleet", detail: "12m", subtitle: "Done · Claude: Audit runner labels") {
                    StatusDot(.unread)
                }
                ListSeparator(leading: column.text, trailing: ListRowMetrics.separatorTrailing)
                // No mark: the gutter keeps its width, so the title starts at the same x.
                plainRow(column, title: "design system", detail: "2h", subtitle: "tokens-v2") {}
                ListSeparator(leading: column.text, trailing: ListRowMetrics.separatorTrailing)
                GutterRow(column: column, minHeight: ListRowMetrics.minHeight) {} content: {
                    RowText(title: "blog", detail: "1d", subtitle: "main", isDimmed: true)
                }
                .padding(ListRowMetrics.insets)
                ListSeparator(leading: column.text, trailing: ListRowMetrics.separatorTrailing)
                GutterRow(column: column, minHeight: ListRowMetrics.compactMinHeight) {
                    StatusDot(.online)
                } content: {
                    RowText(title: "One line: compactMinHeight", detail: "3d")
                }
                .padding(ListRowMetrics.insets)
            }
        }
    }

    private func plainRow<Mark: View>(
        _ column: ListColumn,
        title: String,
        detail: String,
        subtitle: String,
        @ViewBuilder mark: () -> Mark
    ) -> some View {
        GutterRow(column: column, minHeight: ListRowMetrics.minHeight, mark: mark) {
            RowText(title: title, detail: detail, subtitle: subtitle)
        }
        .padding(ListRowMetrics.insets)
    }

    private var conversationRows: some View {
        let column = ListColumn.conversation(dynamicTypeSize)
        let avatar = ListColumn.avatar(dynamicTypeSize)
        return CatalogPanel {
            VStack(spacing: 0) {
                conversationRow(column, avatar: avatar, title: "Chief", preview: "Heads up: Claude in cmux is asking to run cargo test -p cmux-mobile-link. Want me to allow it?") {
                    StatusDot(.needsYou, size: Sizing.unreadDot)
                }
                ListSeparator(leading: column.text, trailing: ListRowMetrics.separatorTrailing)
                conversationRow(column, avatar: avatar, title: "Mac mini", preview: "The nightly finished: 412 tests passed.") {
                    StatusDot(.unread, size: Sizing.unreadDot)
                }
                ListSeparator(leading: column.text, trailing: ListRowMetrics.separatorTrailing)
                conversationRow(column, avatar: avatar, title: "Studio", preview: "Nothing new since yesterday.") {}
            }
        }
    }

    private func conversationRow<Dot: View>(
        _ column: ListColumn,
        avatar: CGFloat,
        title: String,
        preview: String,
        @ViewBuilder dot: () -> Dot
    ) -> some View {
        let gutter = dot()
        return GutterRow(column: column, minHeight: avatar) {
            HStack(spacing: 0) {
                ZStack { gutter }.frame(width: ListColumn.conversationGutter)
                Avatar(.monogram(String(title.prefix(1))), size: avatar)
            }
        } content: {
            RowText(title: title, detail: "1:46 AM", subtitle: preview, subtitleLines: 2)
        } trailing: {
            DisclosureChevron().padding(.leading, Spacing.s)
        }
        .padding(.vertical, Spacing.m)
        .padding(.trailing, Spacing.l)
    }

    private var settingsRows: some View {
        let column = ListColumn.grouped(dynamicTypeSize)
        return CatalogPanel(ground: Palette.bgGrouped, padding: Spacing.l) {
            VStack(alignment: .leading, spacing: Spacing.xl) {
                settingsCard {
                    HStack(spacing: ListColumn.groupedGap) {
                        Avatar(.initial(of: "Aziz Albahar"), size: Sizing.accountAvatar)
                        VStack(alignment: .leading, spacing: Spacing.xxs) {
                            Text("Aziz Albahar").font(Typeface.rowTitleStrong).foregroundStyle(Palette.label)
                            Text(verbatim: "aziz@example.com").font(Typeface.meta).foregroundStyle(Palette.label2)
                        }
                        Spacer(minLength: Spacing.s)
                        DisclosureChevron()
                    }
                    .padding(.vertical, Spacing.xs)
                }
                settingsCard {
                    GutterRow(column: column, minHeight: Sizing.settingsRow - 22) {
                        TeamAvatar(name: "Manaflow", colorHex: "#BF5AF2", size: Sizing.teamAvatarSmall)
                    } content: {
                        Text("Manaflow").font(Typeface.rowTitle).foregroundStyle(Palette.label)
                    } trailing: {
                        DisclosureChevron()
                    }
                }
                VStack(alignment: .leading, spacing: Spacing.s) {
                    // A grouped list's header is the system's own, at the system position (the
                    // cell's content margin): the app draws none. This stands in for it.
                    Text("Connection")
                        .font(Typeface.rowTitleStrong)
                        .foregroundStyle(Palette.label2)
                        .padding(.leading, Spacing.l)
                    settingsCard {
                        HStack(spacing: Spacing.s) {
                            SettingsValueRow("Devices", symbol: "laptopcomputer.and.iphone", value: "13")
                            DisclosureChevron()
                        }
                        .frame(minHeight: settingsRowContent)
                        ListSeparator(leading: column.text)
                        HStack(spacing: Spacing.s) {
                            SettingsLabel("Screen Sharing", symbol: "rectangle.on.rectangle")
                            Spacer(minLength: Spacing.s)
                            DisclosureChevron()
                        }
                        .frame(minHeight: settingsRowContent)
                    }
                }
                settingsCard {
                    Toggle(isOn: $hapticsOn) { SettingsLabel("Haptic Feedback", symbol: "hand.tap") }
                        .frame(minHeight: settingsRowContent)
                    ListSeparator(leading: column.text)
                    Toggle(isOn: $compactOn) { SettingsLabel("Compact workspace list", symbol: "rectangle.grid.1x2") }
                        .frame(minHeight: settingsRowContent)
                    ListSeparator(leading: column.text)
                    SettingsValueRow("Version", symbol: "info.circle", value: "1.0.0 (412)")
                        .frame(minHeight: settingsRowContent)
                }
                .neutralControlTint()
                settingsCard {
                    SettingsLabel("Sign Out", symbol: "rectangle.portrait.and.arrow.right", role: .destructive)
                        .frame(minHeight: settingsRowContent)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    /// A settings row's content height here: the list gives a row 52 pt with 11 pt above and
    /// below, and this page draws its rows outside a list.
    private var settingsRowContent: CGFloat { Sizing.settingsRow - 22 }

    private func settingsCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 11) { content() }
            .padding(.horizontal, Spacing.l)
            .padding(.vertical, 11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.surface, in: .rect(cornerRadius: Radius.group, style: .continuous))
    }

    private var teamRows: some View {
        CatalogPanel(padding: Sizing.selectedRowInset) {
            VStack(spacing: 0) {
                TeamRow(name: "Manaflow", colorHex: "#BF5AF2", dots: [true, true, false], isSelected: true)
                TeamRow(name: "Rocket", colorHex: "#0A84FF", glyph: "🚀", dots: [true, false, false, false, false], overflow: 3, isSelected: false)
                TeamRow(name: "Personal", colorHex: nil, dots: [], isSelected: false)
                // A list that does not know the teams' Macs: no presence line.
                TeamRow(name: "Manaflow", colorHex: "#BF5AF2", isSelected: false)
            }
        }
    }

    private var banners: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            StatusBanner("Sample data", symbol: "theatermasks")
            StatusBanner("Connected", symbol: "checkmark")
            StatusBanner("Reconnecting…", showsSpinner: true)
            StatusBanner("Offline", symbol: "wifi.slash") {
                toast = Toast("Retrying")
            }
            StatusBanner("This device was signed out. Sign in again", symbol: "person.crop.circle.badge.exclamationmark", actionTitle: "Sign in") {
                toast = Toast("Sign in")
            }
            StatusBanner("Approve this iPhone on MacBook Pro", symbol: "lock.shield", showsSpinner: true, detail: "Look for cmux on your Mac")
        }
    }

    private var inputs: some View {
        VStack(alignment: .leading, spacing: Spacing.l) {
            CatalogSpecimen("inputFieldSurface(): surfaceRaised, radius 14, 52 pt") {
                TextField("Email", text: $email)
                    .font(Typeface.body)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .inputFieldSurface()
            }
            CatalogSpecimen("CodeBoxes: six letters and digits") {
                CodeBoxes(text: $code, characters: .alphanumeric, focusesOnAppear: false)
            }
            CatalogSpecimen("CodeBoxes: groups 4 + 4, digits") {
                CodeBoxes(text: $pairing, groups: [4, 4], characters: .digits, contentType: nil, boxSize: CGSize(width: 34, height: 48), focusesOnAppear: false)
            }
        }
    }
}

/// States: empty, failure, the failure card and the skeleton.
struct CatalogStates: View {
    @State private var isCreating = false
    @State private var isRetrying = false

    var body: some View {
        CatalogSection("States", note: "A list says it is empty only once it knows. While a first page loads it shows skeleton rows, after a short delay.") {
            CatalogGroup("Empty state") {
                frame("primary and text actions") {
                    EmptyStateView(
                        symbol: "macwindow", title: "No workspaces",
                        message: "Start one here and it opens on your Mac.",
                        primary: StateAction("New Workspace", isLoading: isCreating) { spin($isCreating) },
                        secondary: StateAction("Show My Macs") {}
                    )
                }
                frame("title only") {
                    EmptyStateView(symbol: "moon.zzz", title: "Your Mac is asleep")
                }
                frame("text action alone") {
                    EmptyStateView(
                        symbol: "desktopcomputer", title: "Starting the screen…",
                        secondary: StateAction("Close") {}
                    )
                }
            }
            CatalogGroup("Failure state") {
                frame(".failure: tonal Retry, the spinner in place of its title") {
                    EmptyStateView.failure(title: "Couldn't load workspaces", isRetrying: isRetrying) { spin($isRetrying) }
                }
                frame("retry: the shared RetryButton") {
                    EmptyStateView(
                        symbol: "wifi.slash", title: "Couldn't load workspaces",
                        message: "This iPhone is offline. Workspaces load when it's back online.",
                        retry: { try? await Task.sleep(for: .seconds(1)) }
                    )
                }
                frame("nothing to retry") {
                    EmptyStateView.failure(symbol: "exclamationmark.triangle", title: "Couldn't load devices", message: "This team has no access.", retry: nil)
                }
            }
            CatalogGroup("Failure card") {
                FailureCard(title: "Couldn't start the agent", message: "The Mac did not answer in time.") {}
                FailureCard(title: "Couldn't start the agent", message: "The Mac did not answer in time.", isLoading: true) {}
            }
            CatalogGroup("Skeleton", source: "shimmer every \(CatalogFormat.points(Motion.shimmerPeriod)) s, shown after \(CatalogFormat.seconds(Motion.skeletonDelay))") {
                skeleton("no mark", mark: .none)
                skeleton("dot", mark: .dot)
                skeleton("avatar", mark: .avatar)
                skeleton("square 36", mark: .square(Sizing.teamAvatar))
                CatalogSpecimen("with a caption") {
                    CatalogPanel { SkeletonList(rows: 2, delay: .zero, caption: "Loading workspaces…") }
                }
            }
        }
    }

    private func frame<Content: View>(_ caption: String, @ViewBuilder content: () -> Content) -> some View {
        CatalogSpecimen(caption) {
            CatalogPanel { content().frame(height: 280) }
        }
    }

    private func skeleton(_ caption: String, mark: SkeletonRow.Mark) -> some View {
        CatalogSpecimen(caption) {
            CatalogPanel { SkeletonList(rows: 2, mark: mark, delay: .zero) }
        }
    }

    private func spin(_ flag: Binding<Bool>) {
        flag.wrappedValue = true
        Task {
            try? await Task.sleep(for: .seconds(1))
            flag.wrappedValue = false
        }
    }
}

/// Motion: each spring played on a tap, the shake, the timings and the haptics.
struct CatalogMotion: View {
    @State private var shakes = 0

    var body: some View {
        CatalogSection("Motion", note: "A view animates with a token, never a literal duration. Under Reduce Motion a move becomes a snap crossfade and the shimmer stops.") {
            CatalogGroup("Springs", source: "tap one to play it") {
                ForEach(Motion.all, id: \.name) { entry in
                    CatalogSpringDemo(name: entry.name, spring: entry.spring, use: entry.use)
                }
            }
            CatalogGroup("Shake") {
                Button {
                    withAnimation(.linear(duration: Motion.shakeDuration).unlessReduceMotion) { shakes += 1 }
                } label: {
                    Text("Wrong code")
                        .font(Typeface.cta)
                        .foregroundStyle(Palette.dangerText)
                        .padding(.horizontal, Spacing.l)
                        .frame(minHeight: Sizing.touch)
                        .pressBackground(Palette.fill, in: Capsule())
                        .modifier(ShakeEffect(trigger: shakes))
                }
                .buttonStyle(.pressFillInLabel)
                CatalogCaption("offsets \(Motion.shakeOffsets.map(CatalogFormat.points).joined(separator: ", ")) over \(CatalogFormat.points(Motion.shakeDuration)) s")
            }
            CatalogGroup("Welcome intro", source: "WelcomeMotion, seconds on the intro's one clock") {
                ForEach(WelcomeMotion.all, id: \.name) { time in
                    CatalogValueRow(time.name, CatalogFormat.points(time.value))
                }
            }
            CatalogGroup("Loops") {
                CatalogSpecimen("ShimmeringText: a line that says work is under way") {
                    ShimmeringText(Text("Codex is working · Fix pricing page layout"))
                        .font(Typeface.rowSubtitle)
                }
                CatalogSpecimen("shimmer(): the band over a skeleton bar") {
                    Capsule().fill(Palette.surfaceRaised).frame(width: 220, height: Sizing.skeletonTitleBar).shimmer()
                }
                CatalogSpecimen("Spinner") { Spinner() }
            }
            CatalogGroup("Timings") {
                CatalogValueRow("shimmerPeriod", "\(CatalogFormat.points(Motion.shimmerPeriod)) s")
                CatalogValueRow("spinnerPeriod", "\(CatalogFormat.points(Motion.spinnerPeriod)) s")
                CatalogValueRow("skeletonDelay", CatalogFormat.seconds(Motion.skeletonDelay))
                CatalogValueRow("retryMinimumSpin", CatalogFormat.seconds(Motion.retryMinimumSpin))
                CatalogValueRow("toastDuration", CatalogFormat.seconds(Motion.toastDuration))
                CatalogValueRow("shakeDuration", "\(CatalogFormat.points(Motion.shakeDuration)) s")
                CatalogValueRow("staggerStep", "\(CatalogFormat.points(Motion.staggerStep)) s")
                CatalogValueRow("bannerEntryOffset", CatalogFormat.points(Motion.bannerEntryOffset))
            }
            CatalogGroup("Haptics", source: Haptics.isEnabled ? "on" : "off: the Settings switch or Low Power Mode") {
                LazyVGrid(columns: CatalogFormat.columns(minimum: 96), alignment: .leading, spacing: Spacing.s) {
                    Chip("send", isSelected: false) { Haptics.send() }
                    Chip("copy", isSelected: false) { Haptics.copy() }
                    Chip("threshold", isSelected: false) { Haptics.threshold() }
                    Chip("selection", isSelected: false) { Haptics.selection() }
                    Chip("success", isSelected: false) { Haptics.success() }
                    Chip("warning", isSelected: false) { Haptics.warning() }
                    Chip("error", isSelected: false) { Haptics.error() }
                }
                CatalogCaption("send: light 1.0 · copy: light 0.7 · threshold: light 0.5 · selection · success, warning, error: notification")
            }
        }
    }
}

/// One spring: a dot that crosses its track with the spring each time the row is tapped.
struct CatalogSpringDemo: View {
    let name: String
    let spring: Spring
    let use: String
    @State private var isAtEnd = false

    private static let dot: CGFloat = 20

    var body: some View {
        Button {
            isAtEnd.toggle()
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                    Text(verbatim: name).font(Typeface.meta.weight(.semibold)).foregroundStyle(Palette.label)
                    Text(use).font(Typeface.meta).foregroundStyle(Palette.label2).lineLimit(1)
                    Spacer(minLength: Spacing.s)
                    CatalogCaption("\(CatalogFormat.points(spring.duration)) s · bounce \(CatalogFormat.points(spring.bounce))")
                }
                GeometryReader { proxy in
                    Circle()
                        .fill(Palette.label)
                        .frame(width: Self.dot, height: Self.dot)
                        .offset(x: isAtEnd ? proxy.size.width - Self.dot : 0)
                        .motion(spring, value: isAtEnd)
                }
                .frame(height: Self.dot)
                .background(Palette.fill, in: .capsule)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.pressLine)
        .accessibilityLabel("Play \(name)")
        .accessibilityIdentifier("designCatalog.spring.\(name)")
    }
}
