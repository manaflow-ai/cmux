#if os(iOS) && DEBUG
import CmuxSpinner
import SwiftUI

/// The spinner lab (DEBUG): every ``CmuxSpinnerStyle`` at every ``CmuxSpinnerScale`` side, and each
/// ``CmuxSpinnerRole`` with its style and the others it could take, side by side. Settings > Developer >
/// Switches > Spinner Lab opens it; `-cmux-mobile-spinner-lab sizes|roles` launches into it for captures
/// (`-cmux-mobile-gallery-appearance light|dark` picks the scheme).
public struct SpinnerLab: View {
    public enum Page: Int, Hashable, Sendable {
        /// Every style at every side.
        case sizes
        /// Each role, its style first.
        case roles
    }

    @State private var page: Page
    private let showsPicker: Bool

    public init(page: Page = .roles, showsPicker: Bool = true) {
        _page = State(initialValue: page)
        self.showsPicker = showsPicker
    }

    /// The page a launch argument names (`sizes`, `roles`).
    public static func page(argument: String?) -> Page {
        argument == "sizes" ? .sizes : .roles
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if showsPicker {
                    Picker(selection: $page) {
                        Text(verbatim: "Roles").tag(Page.roles)
                        Text(verbatim: "Sizes").tag(Page.sizes)
                    } label: { EmptyView() }
                    .pickerStyle(.segmented)
                }
                switch page {
                case .sizes: sizes
                case .roles: SpinnerLabRoles()
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .accessibilityIdentifier("spinnerLab")
    }

    private var sizes: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 0) {
                Text(verbatim: "").frame(width: 118, alignment: .leading)
                ForEach(CmuxSpinnerScale.allCases, id: \.self) { scale in
                    Text(verbatim: "\(scale.title) \(Int(scale.side))")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                }
            }
            ForEach(CmuxSpinnerStyle.allCases, id: \.self) { style in
                HStack(spacing: 0) {
                    Text(verbatim: style.title).font(.subheadline.weight(.semibold))
                        .frame(width: 118, alignment: .leading)
                    ForEach(CmuxSpinnerScale.allCases, id: \.self) { scale in
                        CmuxSpinner(scale, style: style).frame(maxWidth: .infinity)
                    }
                }
                .frame(height: 64)
                .padding(.horizontal, 12)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 14, style: .continuous))
                .accessibilityIdentifier("spinnerLab.row.\(style.rawValue)")
            }
            HStack(spacing: 0) {
                Text(verbatim: "On accent").font(.subheadline.weight(.semibold)).frame(width: 118, alignment: .leading)
                ForEach(CmuxSpinnerStyle.allCases, id: \.self) { style in
                    CmuxSpinner(.inline, tint: Color(uiColor: .systemBackground), style: style)
                        .frame(width: 34, height: 34)
                        .background(Color.primary, in: .circle)
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(height: 64)
            .padding(.horizontal, 12)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 14, style: .continuous))
        }
    }
}

/// Each role: what it waits for, its style (the `ui.spinner.<role>` switch's) and two others, each
/// drawn in the role's usual place.
struct SpinnerLabRoles: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            ForEach(CmuxSpinnerRole.allCases, id: \.self) { role in
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: role.title.uppercased()).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        // visible-only: three candidates, fixed
                        ForEach(Self.candidates(role), id: \.self) { style in
                            VStack(spacing: 6) {
                                SpinnerLabSample(role: role, style: style)
                                    .frame(maxWidth: .infinity, minHeight: 64)
                                    .background(Color(uiColor: .secondarySystemGroupedBackground),
                                                in: .rect(cornerRadius: 12, style: .continuous))
                                Text(verbatim: style == role.standard ? "\(style.title) ✓" : style.title)
                                    .font(.caption2.weight(style == role.standard ? .semibold : .regular))
                                    .foregroundStyle(style == role.standard ? .primary : .secondary)
                            }
                        }
                    }
                }
                .accessibilityIdentifier("spinnerLab.role.\(role.rawValue)")
            }
        }
    }

    /// The role's style first, then the two others worth weighing there.
    static func candidates(_ role: CmuxSpinnerRole) -> [CmuxSpinnerStyle] {
        let others: [CmuxSpinnerStyle] = switch role {
        case .page, .inline: [.arc, .dots]
        case .button, .connecting: [.spokes, .dots]
        case .thinking: [.spokes, .arc]
        }
        return [role.standard] + others
    }
}

/// One role's usual place, drawn with one style.
private struct SpinnerLabSample: View {
    let role: CmuxSpinnerRole
    let style: CmuxSpinnerStyle

    var body: some View {
        switch role {
        case .page:
            CmuxSpinner(label: Text(verbatim: "Loading…").font(.caption), role: role, style: style)
        case .inline:
            HStack(spacing: 6) {
                CmuxSpinner(.inline, role: role, style: style)
                Text(verbatim: "Updating…").font(.caption).foregroundStyle(.secondary)
            }
        case .button:
            CmuxSpinner(.inline, tint: CmuxMobileTheme.standard.colors.neutralOnAccent.color, role: role, style: style)
                .frame(width: 72, height: 36)
                .background(CmuxMobileTheme.standard.colors.neutralAccent.color, in: .capsule)
        case .thinking:
            HStack(spacing: 6) {
                CmuxSpinner(size: 22, role: role, style: style)
                Text(verbatim: "Thinking").font(.caption).foregroundStyle(.secondary)
            }
        case .connecting:
            HStack(spacing: 6) {
                CmuxSpinner(.inline, role: role, style: style)
                Text(verbatim: "Reaching your Mac…").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// The lab as the app's root, for captures: `-cmux-mobile-spinner-lab sizes|roles`,
/// `-cmux-mobile-gallery-appearance light|dark`.
public struct SpinnerLabRoot: View {
    public static var isRequested: Bool {
        ProcessInfo.processInfo.arguments.contains("-cmux-mobile-spinner-lab")
    }

    private let page: SpinnerLab.Page
    private let scheme: ColorScheme?

    public init(arguments: [String] = ProcessInfo.processInfo.arguments) {
        func value(_ flag: String) -> String? {
            arguments.firstIndex(of: flag).flatMap { i in arguments.indices.contains(i + 1) ? arguments[i + 1] : nil }
        }
        page = SpinnerLab.page(argument: value("-cmux-mobile-spinner-lab"))
        let look = value("-cmux-mobile-gallery-appearance")
        scheme = look == "dark" ? .dark : look == "light" ? .light : nil
    }

    public var body: some View {
        NavigationStack {
            SpinnerLab(page: page, showsPicker: false)
                .navigationTitle(Text(verbatim: "Spinner Lab"))
                .navigationBarTitleDisplayMode(.inline)
        }
        .preferredColorScheme(scheme)
    }
}

#endif
