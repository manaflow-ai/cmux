import SwiftUI

/// Every token and component on one page: the design system's living catalog.
/// The app shows it at Settings > Developer > Design System.
public struct DesignSystemGallery: View {
    @Environment(\.theme) private var theme
    @State private var toast: Toast?
    @State private var chip = 0
    @State private var isOn = true
    @State private var code = "314"
    @State private var text = ""

    public init() {}

    public var body: some View {
        List {
            colors
            typography
            buttons
            marks
            rows
            inputs
            states
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Design System")
        .navigationBarTitleDisplayMode(.inline)
        .toast($toast)
    }

    private var colors: some View {
        Section("Colors") {
            swatch("background", theme.colors.background)
            swatch("backgroundGrouped", theme.colors.backgroundGrouped)
            swatch("surface", theme.colors.surface)
            swatch("surfaceRaised", theme.colors.surfaceRaised)
            swatch("bubble", theme.colors.bubble)
            swatch("fill", theme.colors.fill)
            swatch("fillSelected", theme.colors.fillSelected)
            swatch("separator", theme.colors.separator)
            swatch("label", theme.colors.label)
            swatch("label2", theme.colors.label2)
            swatch("label3", theme.colors.label3)
            swatch("accent", theme.colors.accent)
            swatch("success", theme.colors.success)
            swatch("danger", theme.colors.danger)
            swatch("warning", theme.colors.warning)
            swatch("needsYou", theme.colors.needsYou)
            swatch("offline", theme.colors.offline)
            ScrollView(.horizontal) {
                HStack(spacing: theme.metrics.spacing.s) {
                    ForEach(TeamColor.palette) { color in
                        Avatar(name: color.name, colorHex: color.dark)
                    }
                }
            }
            .scrollIndicators(.hidden)
        }
    }

    private func swatch(_ name: String, _ token: ColorToken) -> some View {
        HStack(spacing: theme.metrics.spacing.m) {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(token)
                .frame(width: 44, height: 28)
                .overlay { RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(theme.colors.separator, lineWidth: theme.metrics.hairline) }
            Text(verbatim: name).font(theme.type.codeBody).foregroundStyle(theme.colors.label)
        }
    }

    private var typography: some View {
        Section("Typography") {
            sample("heroTitle", theme.type.heroTitle)
            sample("welcomeTitle", theme.type.welcomeTitle)
            sample("sidebarTitle", theme.type.sidebarTitle)
            sample("sheetTitle", theme.type.sheetTitle)
            sample("screenTitle", theme.type.screenTitle)
            sample("body", theme.type.body)
            sample("rowSubtitle", theme.type.rowSubtitle)
            sample("chip", theme.type.chip)
            sample("meta", theme.type.meta)
            sample("codeBody", theme.type.codeBody)
            sample("legal", theme.type.legal)
        }
    }

    private func sample(_ name: String, _ font: Font) -> some View {
        Text(verbatim: name).font(font).foregroundStyle(theme.colors.label)
    }

    private var buttons: some View {
        Section("Buttons") {
            CapsuleButton("Primary") { toast = Toast("Primary", symbol: "checkmark") }
            CapsuleButton("Loading", isLoading: true) {}
            CapsuleButton("Disabled") {}.disabled(true)
            CapsuleButton("Continue with email", systemImage: "envelope", kind: .tonal, size: .welcome) {}
            CapsuleButton("Glass", systemImage: "sparkle", kind: .glass) {}
            CapsuleButton("Delete", kind: .destructive) {}
            HStack(spacing: theme.metrics.spacing.m) {
                CapsuleButton("Inline", size: .inline) {}
                CapsuleButton("Tonal", kind: .tonal, size: .inline) {}
                TextButton("Text") {}
            }
            HStack(spacing: theme.metrics.spacing.l) {
                GlassCircleButton("line.3.horizontal", label: "Teams") {}
                GlassCircleButton("square.and.pencil", label: "New") {}
                GlassCircleButton("plus", label: "New Task", size: theme.metrics.floatingButton) {}
            }
        }
        .listRowSeparator(.hidden)
    }

    private var marks: some View {
        Section("Marks") {
            HStack(spacing: theme.metrics.spacing.l) {
                LogoMark().fill(theme.colors.label).frame(width: 28, height: 40)
                Avatar(name: "Manaflow", colorHex: "#0A84FF")
                Avatar(name: "Rocket", colorHex: "#5E5CE6", glyph: "🚀")
                Avatar(name: "Aziz", size: theme.metrics.accountAvatar)
                CountBadge(3)
            }
            HStack(spacing: theme.metrics.spacing.l) {
                ForEach(StatusTone.allCases, id: \.self) { StatusDot($0) }
            }
        }
    }

    private var rows: some View {
        Section("Rows") {
            ListRow(Text(verbatim: "Fix the flaky login test"), subtitle: Text(verbatim: "Claude · cmux · 2m")) {
                Avatar(name: "C", colorHex: "#FF9F0A")
            } trailing: {
                StatusDot(.needsYou)
            }
            ListRow(Text(verbatim: "Workspace"), subtitle: Text(verbatim: "Two lines of preview text that wraps onto the second line of the row"), subtitleLines: 2, trailing: {
                RowMeta(Text(verbatim: "9:41"))
            })
            HStack { SettingsLabel("Devices", systemImage: "laptopcomputer.and.iphone"); Spacer(); RowValue(verbatim: "2") }
            Toggle(isOn: $isOn) { SettingsLabel("Haptic feedback", systemImage: "iphone.radiowaves.left.and.right") }
            SettingsLabel("Sign out", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive)
            ChipRow {
                Chip("All", isSelected: chip == 0) { chip = 0 }
                Chip("Needs you", count: 2, isSelected: chip == 1) { chip = 1 }
                Chip("Finished", isSelected: chip == 2) { chip = 2 }
                Chip("Errors", isSelected: chip == 3) { chip = 3 }
            }
            .listRowInsets(EdgeInsets())
        }
    }

    private var inputs: some View {
        Section("Inputs") {
            TextField("you@example.com", text: $text).inputFieldStyle()
            CodeField(code: $code).frame(maxWidth: .infinity)
        }
        .listRowSeparator(.hidden)
    }

    private var states: some View {
        Section("States") {
            EmptyStateView(symbol: "tray", title: "No Conversations", message: "Start one and it shows up here.") {
                CapsuleButton("New Message", size: .inline) {}
            }
            .frame(height: 220)
            FailureCard(title: "Couldn't load", message: "Check your connection and try again.") {}
            SkeletonList(rows: 3, leadingSquare: 36, showsImmediately: true).listRowInsets(EdgeInsets())
            ForEach(ConnectionState.allCases, id: \.self) { ConnectionBanner($0) {}.frame(maxWidth: .infinity) }
        }
        .listRowSeparator(.hidden)
    }
}
