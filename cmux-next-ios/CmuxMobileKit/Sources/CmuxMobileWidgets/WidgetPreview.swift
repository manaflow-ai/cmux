#if canImport(SwiftUI) && os(iOS)
import CmuxSpinner
import SwiftUI

/// One widget drawn at one family's real size, the way the Home or Lock Screen shows it:
/// rounded card with the widget's background for Home Screen sizes, white-on-wallpaper for
/// Lock Screen ones. Renders off the main thread; controls run the script's `onAction`.
public struct AgentWidgetPreview: View {
    let spec: AgentWidgetSpec
    let family: AgentWidgetFamily
    let snapshot: CmuxWidgetSnapshot
    let onAction: (@MainActor (String, String?) -> Void)?

    @State private var rendered: Rendered?

    struct Rendered: Equatable {
        var key: Int
        var result: Result<WidgetNode, WidgetRunError>
    }

    public init(spec: AgentWidgetSpec, family: AgentWidgetFamily, snapshot: CmuxWidgetSnapshot, onAction: (@MainActor (String, String?) -> Void)? = nil) {
        self.spec = spec
        self.family = family
        self.snapshot = snapshot
        self.onAction = onAction
    }

    private var key: Int {
        var hasher = Hasher()
        hasher.combine(spec)
        hasher.combine(family)
        hasher.combine(snapshot)
        return hasher.finalize()
    }

    public var body: some View {
        let size = family.size
        content
            .frame(width: size.width, height: size.height)
            .background { background }
            .clipShape(RoundedRectangle(cornerRadius: family.isAccessory ? (family == .circular ? size.width / 2 : 12) : 22, style: .continuous))
            .overlay {
                // A hairline edge, so a widget on the system background stays a shape on a grouped row.
                if !family.isAccessory {
                    RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5)
                }
            }
            .environment(\.agentWidgetFamily, family)
            .environment(\.widgetInteraction, interaction)
            .task(id: key) {
                let spec = spec, snapshot = snapshot, family = family, key = key
                let result = await Task.detached(priority: .userInitiated) {
                    WidgetRuntime.render(spec, snapshot: snapshot, context: WidgetRenderContext(family: family)).map(\.tree)
                }.value
                rendered = Rendered(key: key, result: result)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("widgets.preview.\(family.rawValue)")
    }

    @ViewBuilder private var content: some View {
        switch rendered?.result {
        case .success(let tree)?:
            AgentWidgetView(tree: tree, family: family)
                .padding(family.isAccessory ? (family == .circular ? 0 : 4) : 14)
                .foregroundStyle(family.isAccessory ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                .environment(\.colorScheme, family.isAccessory ? .dark : colorScheme)
        case .failure(let error)?:
            AgentWidgetErrorView(name: spec.name, message: error.localizedDescription, family: family)
                .padding(family.isAccessory ? 4 : 14)
        case nil:
            CmuxSpinner(size: 16)
        }
    }

    @Environment(\.colorScheme) private var colorScheme

    @ViewBuilder private var background: some View {
        if family.isAccessory {
            if family == .inline { Color.clear } else { Color.white.opacity(0.16) }
        } else if case .success(let tree)? = rendered?.result, tree.props["background"] != nil {
            AgentWidgetView.background(for: tree)
        } else {
            Color(uiColor: .secondarySystemGroupedBackground)
        }
    }

    private var interaction: WidgetInteraction {
        let onAction = onAction
        return WidgetInteraction(control: { action, value, label in
            guard let onAction else { return label }
            return AnyView(Button { onAction(action, value) } label: { label })
        }, link: { _, label in label })
    }
}

/// The Lock Screen families together on a wallpaper, as they sit under the clock.
public struct AgentWidgetLockScreenPreview: View {
    let spec: AgentWidgetSpec
    let snapshot: CmuxWidgetSnapshot

    public init(spec: AgentWidgetSpec, snapshot: CmuxWidgetSnapshot) {
        self.spec = spec
        self.snapshot = snapshot
    }

    public var body: some View {
        VStack(spacing: 10) {
            AgentWidgetPreview(spec: spec, family: .inline, snapshot: snapshot)
            Text(Date(), format: .dateTime.hour().minute())
                .font(.system(size: 64, weight: .semibold, design: .rounded))
                .foregroundStyle(.white.opacity(0.92))
            HStack(spacing: 12) {
                AgentWidgetPreview(spec: spec, family: .circular, snapshot: snapshot)
                AgentWidgetPreview(spec: spec, family: .rectangular, snapshot: snapshot)
            }
        }
        .padding(.vertical, 18)
        .frame(maxWidth: .infinity)
        .background(WidgetWallpaper())
        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .environment(\.colorScheme, .dark)
    }
}

/// A Home Screen-like wallpaper behind previews.
struct WidgetWallpaper: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        LinearGradient(
            colors: scheme == .dark
                ? [Color(red: 0.13, green: 0.10, blue: 0.20), Color(red: 0.30, green: 0.14, blue: 0.10)]
                : [Color(red: 0.98, green: 0.80, blue: 0.62), Color(red: 0.85, green: 0.48, blue: 0.40)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }
}
#endif
