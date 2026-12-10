#if os(iOS)
import CmuxMobileDesign
import CmuxSpinner
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// The Workspaces list's last item while the rest of a long list loads on first connect: under the
/// last row that has come in, never in place of rows. The rows above it are whole and in order.
struct WorkspacesLoadingMore: Equatable {
    /// The prototype's look (`WorkspacesLoadingFooterProto.Style`).
    var style: String
    var shown: Int
    var total: Int
}

#if DEBUG
/// DEBUG prototype, `WorkspacesLoadingFooterGallery`: the real Workspaces list in the mock rig with
/// the loading footer under its rows, one look per run, so the looks can be compared in the app.
///
/// `CMUX_MOBILE_LOADING_FOOTER=spinner|count|shimmer|skeleton` picks the look;
/// `_SHOWN` rows land first, then `_BATCH` more every `_EVERY` seconds (0: they never do) until
/// `_TOTAL`. The rig (`ListStressRig`) lands the batches through the store, as pages would.
@MainActor @Observable
public final class WorkspacesLoadingFooterProto {
    public static let shared = WorkspacesLoadingFooterProto()

    public enum Style: String, CaseIterable, Sendable { case spinner, count, shimmer, skeleton }

    public let style: Style?
    public let total: Int
    public let initial: Int
    public let batch: Int
    public let every: Double
    /// The rows that have come in.
    public var shown: Int

    init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        style = environment["CMUX_MOBILE_LOADING_FOOTER"].flatMap(Style.init(rawValue:))
        total = environment["CMUX_MOBILE_LOADING_FOOTER_TOTAL"].flatMap(Int.init) ?? 1487
        initial = environment["CMUX_MOBILE_LOADING_FOOTER_SHOWN"].flatMap(Int.init) ?? 9
        batch = environment["CMUX_MOBILE_LOADING_FOOTER_BATCH"].flatMap(Int.init) ?? 6
        every = environment["CMUX_MOBILE_LOADING_FOOTER_EVERY"].flatMap(Double.init) ?? 0
        shown = initial
    }

    var footer: WorkspacesLoadingMore? {
        guard let style, shown < total else { return nil }
        return WorkspacesLoadingMore(style: style.rawValue, shown: shown, total: total)
    }
}
#endif

/// The footer's look. One row tall (`WorkspaceRow.minHeight` in the row's margins), takes no
/// touches, one VoiceOver element, and still under Reduce Motion (the spinner stops, the shimmer
/// and the skeleton's sweep do not run).
struct WorkspacesLoadingFooter: View {
    let model: WorkspacesLoadingMore
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        content
            .allowsHitTesting(false)
            .accessibilityElement(children: .ignore)
            // placeholder-ok: the rows past the ones shown are on their way; nothing stands in for them.
            .accessibilityLabel(label)
            .accessibilityIdentifier("workspaces.loadingMore.\(model.style)")
    }

    private var label: Text {
        model.style == "count"
            ? Text("Loading \(model.shown.formatted()) of \(model.total.formatted()) workspaces")
            : Text("Loading more workspaces")
    }

    @ViewBuilder private var content: some View {
        switch model.style {
        case "count":
            // Left at the rows' title column, the bar under the words.
            VStack(alignment: .leading, spacing: 6) {
                Text("Loading \(model.shown.formatted()) of \(model.total.formatted())")
                    .font(theme.type.rowSubtitle)
                    .foregroundStyle(theme.colors.label2)
                    .monospacedDigit()
                    .contentTransition(reduceMotion ? .identity : .numericText())
                ProgressView(value: Double(model.shown), total: Double(max(model.total, 1)))
                    .progressViewStyle(.linear)
                    .tint(theme.colors.label3.color)
                    .frame(maxWidth: 180)
                    .scaleEffect(x: 1, y: 0.5, anchor: .center)
            }
            .frame(maxWidth: .infinity, minHeight: WorkspaceRow.minHeight - 20, alignment: .leading)
            .padding(.leading, WorkspaceRow.textLeading(typeSize))
        case "shimmer":
            ShimmerText(text: String(localized: "Loading more workspaces"))
                .font(theme.type.rowSubtitle)
                .frame(maxWidth: .infinity, minHeight: WorkspaceRow.minHeight - 20, alignment: .leading)
                .padding(.leading, SectionTitle.leading(typeSize))
        case "skeleton":
            // For comparison only: two placeholder rows, which read as rows that are not there.
            SkeletonList(rows: 2, leadingSquare: nil, delay: .zero)
        default:
            HStack(spacing: 8) {
                if reduceMotion {
                    Image(systemName: "ellipsis")
                        .foregroundStyle(theme.colors.label3)
                } else {
                    CmuxSpinner()
                        .controlSize(.small)
                }
                Text("Loading workspaces…")
                    .font(theme.type.rowSubtitle)
                    .foregroundStyle(theme.colors.label2)
            }
            .frame(maxWidth: .infinity, minHeight: WorkspaceRow.minHeight - 20)
        }
    }
}
#endif
