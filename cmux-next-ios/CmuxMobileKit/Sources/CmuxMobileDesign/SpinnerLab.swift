#if os(iOS) && DEBUG
import CmuxSpinner
import SwiftUI

/// The spinner lab (DEBUG): every ``CmuxSpinnerStyle`` at every ``CmuxSpinnerScale`` side, and one
/// style in the app's places (a terminal attaching, a chat loading, a list's paging footer, a button
/// waiting), drawn with the same design-system parts those screens use. Settings > Developer >
/// Switches > Spinner Lab opens it; `-cmux-mobile-spinner-lab sizes|context[:STYLE]` launches into it
/// for captures (`-cmux-mobile-gallery-appearance light|dark` picks the scheme).
public struct SpinnerLab: View {
    public enum Page: Hashable, Sendable {
        /// Every style at every side.
        case sizes
        /// One style (nil: the `ui.spinner` switch's) in the app's places.
        case context(CmuxSpinnerStyle?)
    }

    @State private var page: Page
    @AppStorage(CmuxSpinnerStyle.switchKey) private var switchValue: String = ""
    private let showsPicker: Bool

    public init(page: Page = .sizes, showsPicker: Bool = true) {
        _page = State(initialValue: page)
        self.showsPicker = showsPicker
    }

    /// The page a launch argument names (`sizes`, `context`, `context:dots`).
    public static func page(argument: String?) -> Page {
        guard let argument else { return .sizes }
        let parts = argument.split(separator: ":").map(String.init)
        guard parts.first == "context" else { return .sizes }
        return .context(parts.count > 1 ? CmuxSpinnerStyle(rawValue: parts[1]) : nil)
    }

    private var current: CmuxSpinnerStyle { CmuxSpinnerStyle(switchValue: switchValue) }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if showsPicker {
                    Picker(selection: Binding(get: { page == .sizes ? 0 : 1 }, set: { page = $0 == 0 ? .sizes : .context(nil) })) {
                        Text(verbatim: "Sizes").tag(0)
                        Text(verbatim: "In context").tag(1)
                    } label: { EmptyView() }
                    .pickerStyle(.segmented)
                }
                switch page {
                case .sizes: sizes
                case .context(let style): SpinnerLabContexts(style: style ?? current)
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
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: style.title).font(.subheadline.weight(.semibold))
                        if style == current {
                            Text(verbatim: "ui.spinner").font(.caption2.monospaced()).foregroundStyle(.tint)
                        }
                    }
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

/// The lab as the app's root, for captures: `-cmux-mobile-spinner-lab sizes|context[:STYLE]`,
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

/// One style in the app's places, each drawn with the parts its screen uses.
struct SpinnerLabContexts: View {
    let style: CmuxSpinnerStyle

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(verbatim: style.title).font(.title3.weight(.semibold))
            place("Terminal attaching") { terminal }
            place("Chat loading") { chat }
            place("List paging footer") { footer }
            place("Button loading") { buttons }
        }
    }

    private func place(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: title.uppercased()).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            content()
        }
    }

    /// The terminal page before its Mac attaches: the last rows, one quiet line by the composer, and
    /// the send button waiting on an upload.
    private var terminal: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: "~/cmux on feat-cmux-next").foregroundStyle(.green.opacity(0.85))
                Text(verbatim: "$ cargo test -p cmux-terminal").foregroundStyle(.white.opacity(0.9))
                Text(verbatim: "   Compiling cmux-terminal v0.1.0").foregroundStyle(.white.opacity(0.55))
            }
            .font(.system(size: 12, design: .monospaced))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            HStack(spacing: 8) {
                CmuxSpinner(.inline, tint: .white.opacity(0.6), style: style)
                Text(verbatim: "Attaching to Studio Mac…").font(.footnote).foregroundStyle(.white.opacity(0.6))
                Spacer()
                CmuxSpinner(.inline, tint: .black, style: style)
                    .frame(width: 32, height: 32)
                    .background(.white, in: .circle)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
        }
        .background(Color.black, in: .rect(cornerRadius: 14, style: .continuous))
        .environment(\.colorScheme, .dark)
    }

    /// An existing chat's history on its way (AgentChatLoadingState): the spinner and what it waits for.
    private var chat: some View {
        VStack(spacing: 12) {
            CmuxSpinner(style: style)
            Text(verbatim: "Loading this chat from Studio Mac…").font(.subheadline).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 120)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 14, style: .continuous))
    }

    /// The last rows of a list and its edge reading the next page (PagedList's edge: a small spinner).
    private var footer: some View {
        VStack(spacing: 0) {
            ForEach(["Fix pricing page", "Ship the iOS spinner"], id: \.self) { title in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: title).font(.body)
                        Text(verbatim: "Claude · 2 min ago").font(.footnote).foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                Divider().padding(.leading, 14)
            }
            CmuxSpinner(style: style)
                .controlSize(.small)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
        }
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 14, style: .continuous))
    }

    /// A primary capsule waiting (PrimaryCapsule's loading label) and a secondary chip busy beside it.
    private var buttons: some View {
        HStack(spacing: 12) {
            ZStack {
                Text(verbatim: "Continue").opacity(0)
                CmuxSpinner(tint: CmuxMobileTheme.standard.colors.neutralOnAccent.color, style: style)
            }
            .font(.body.weight(.semibold))
            .frame(maxWidth: .infinity)
            .frame(height: 52)
            .background(CmuxMobileTheme.standard.colors.neutralAccent.color, in: .capsule)
            HStack(spacing: 8) {
                CmuxSpinner(.inline, tint: Color(uiColor: .label), style: style)
                Text(verbatim: "Saving")
            }
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 16)
            .frame(height: 40)
            .background(Color(uiColor: .tertiarySystemFill), in: .capsule)
        }
    }
}
#endif
