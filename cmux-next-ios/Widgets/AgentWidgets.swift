import AppIntents
import CmuxMobileWidgets
import SwiftUI
import WidgetKit

/// The cmux widget extension: one configurable widget, "Agent Widget", that draws any widget
/// the person made in cmux (Settings > Widgets). The person picks which one when they edit
/// the widget on the Home or Lock Screen. Each refresh runs the widget's script in
/// JavaScriptCore against the data the app last shared (verify/agent-widgets.md).
@main
struct CmuxAgentWidgets: WidgetBundle {
    var body: some Widget {
        AgentWidget()
    }
}

struct AgentWidget: Widget {
    static let kind = "dev.cmux.agent-widget"

    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: Self.kind, intent: SelectAgentWidgetIntent.self, provider: AgentWidgetProvider()) { entry in
            AgentWidgetEntryView(entry: entry)
        }
        .configurationDisplayName(Text("Agent Widget"))
        .description(Text("A widget you described and an agent built: agents, PRs, a scoreboard, anything."))
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .accessoryCircular, .accessoryRectangular, .accessoryInline])
        .contentMarginsDisabled()
        // Widget push (PROTOCOL.md "Widget push"): a Mac's change wakes the timeline below.
        .pushHandler(AgentWidgetPushHandler.self)
    }
}

/// WidgetKit's push token for these widgets. The app registers it (it holds the account's
/// session; the extension has none): this only keeps it where the app can see it changed.
struct AgentWidgetPushHandler: WidgetPushHandler {
    init() {}

    func pushTokenDidChange(_ pushInfo: WidgetPushInfo, widgets: [WidgetInfo]) {
        WidgetStore.shared.setWidgetPushToken(pushInfo.token.map { String(format: "%02x", $0) }.joined())
    }
}

// MARK: Configuration

struct AgentWidgetEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Widget"
    static let defaultQuery = AgentWidgetQuery()

    var id: String
    var name: String
    var symbol: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", image: .init(systemName: symbol))
    }

    init(spec: AgentWidgetSpec) {
        id = spec.id
        name = spec.name
        symbol = spec.symbol
    }
}

struct AgentWidgetQuery: EntityQuery {
    func entities(for identifiers: [AgentWidgetEntity.ID]) async throws -> [AgentWidgetEntity] {
        let store = WidgetStore.shared
        return identifiers.compactMap { store.spec(id: $0).map(AgentWidgetEntity.init) }
    }

    func suggestedEntities() async throws -> [AgentWidgetEntity] {
        WidgetStore.shared.specs().map(AgentWidgetEntity.init)
    }

    func defaultResult() async -> AgentWidgetEntity? {
        WidgetStore.shared.specs().first.map(AgentWidgetEntity.init)
    }
}

struct SelectAgentWidgetIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Choose Widget"
    static let description = IntentDescription("Pick one of the widgets you made in cmux.")

    @Parameter(title: "Widget")
    var widget: AgentWidgetEntity?

    init() {}
}

/// A tap on a widget's button or toggle: runs the script's `onAction` in this extension,
/// keeps the state it returns, and WidgetKit redraws the widget.
struct RunAgentWidgetActionIntent: AppIntent {
    static let title: LocalizedStringResource = "Run Widget Action"
    static let isDiscoverable = false

    @Parameter(title: "Widget") var widgetID: String
    @Parameter(title: "Action") var action: String
    @Parameter(title: "Value") var value: String?

    init() {}

    init(widgetID: String, action: String, value: String?) {
        self.widgetID = widgetID
        self.action = action
        self.value = value
    }

    func perform() async throws -> some IntentResult {
        WidgetActionRunner.run(widgetID: widgetID, action: action, value: value, store: .shared)
        return .result()
    }
}

// MARK: Timeline

struct AgentWidgetEntry: TimelineEntry {
    enum Content {
        case tree(WidgetNode)
        case failure(String)
        /// No widget made yet, or the chosen one was deleted.
        case none
    }

    var date: Date
    var widgetID: String?
    var name: String
    var content: Content
    var family: AgentWidgetFamily
}

struct AgentWidgetProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> AgentWidgetEntry {
        sampleEntry(family: context.family.agentFamily)
    }

    func snapshot(for configuration: SelectAgentWidgetIntent, in context: Context) async -> AgentWidgetEntry {
        // The widget gallery shows a starter on sample data until the person has made one.
        if context.isPreview, WidgetStore.shared.specs().isEmpty {
            return sampleEntry(family: context.family.agentFamily)
        }
        return entry(for: configuration, family: context.family.agentFamily, now: Date()).entry
    }

    func timeline(for configuration: SelectAgentWidgetIntent, in context: Context) async -> Timeline<AgentWidgetEntry> {
        // The Macs' newest sealed slices, at most 5 s; any failure draws the stored snapshot.
        await WidgetPushSync.refresh(store: .shared)
        let now = Date()
        let (entry, minutes) = entry(for: configuration, family: context.family.agentFamily, now: now)
        return Timeline(entries: [entry], policy: .after(now.addingTimeInterval(TimeInterval(minutes * 60))))
    }

    private func sampleEntry(family: AgentWidgetFamily) -> AgentWidgetEntry {
        let spec = WidgetStarters.agents.spec(id: "sample")
        switch WidgetRuntime.render(spec, snapshot: .sample(), context: WidgetRenderContext(family: family)) {
        case .success(let output):
            return AgentWidgetEntry(date: Date(), widgetID: nil, name: spec.name, content: .tree(output.tree), family: family)
        case .failure(let error):
            return AgentWidgetEntry(date: Date(), widgetID: nil, name: spec.name, content: .failure(error.localizedDescription), family: family)
        }
    }

    private func entry(for configuration: SelectAgentWidgetIntent, family: AgentWidgetFamily, now: Date) -> (entry: AgentWidgetEntry, minutes: Int) {
        let store = WidgetStore.shared
        let chosen = configuration.widget.flatMap { store.spec(id: $0.id) } ?? (configuration.widget == nil ? store.specs().first : nil)
        guard let spec = chosen else {
            return (AgentWidgetEntry(date: now, widgetID: nil, name: "", content: .none, family: family), 60)
        }
        let output = WidgetActionRunner.render(spec: spec, family: family, now: now, store: store)
        switch output {
        case .success(let tree):
            return (AgentWidgetEntry(date: now, widgetID: spec.id, name: spec.name, content: .tree(tree), family: family), spec.refreshMinutes)
        case .failure(let error):
            return (AgentWidgetEntry(date: now, widgetID: spec.id, name: spec.name, content: .failure(error.localizedDescription), family: family), spec.refreshMinutes)
        }
    }
}

extension WidgetFamily {
    var agentFamily: AgentWidgetFamily {
        switch self {
        case .systemSmall: .small
        case .systemMedium: .medium
        case .systemLarge, .systemExtraLarge: .large
        case .accessoryCircular: .circular
        case .accessoryRectangular: .rectangular
        case .accessoryInline: .inline
        @unknown default: .medium
        }
    }
}

// MARK: View

struct AgentWidgetEntryView: View {
    let entry: AgentWidgetEntry

    var body: some View {
        content
            .containerBackground(for: .widget) { background }
    }

    @ViewBuilder private var content: some View {
        switch entry.content {
        case .tree(let tree):
            let view = AgentWidgetView(tree: tree, family: entry.family)
                .padding(entry.family.isAccessory ? 0 : 14)
                .environment(\.widgetInteraction, interaction)
            if let url = AgentWidgetView.url(for: tree) {
                view.widgetURL(url)
            } else {
                view
            }
        case .failure(let message):
            AgentWidgetErrorView(name: entry.name, message: message, family: entry.family)
                .padding(entry.family.isAccessory ? 0 : 14)
        case .none:
            AgentWidgetUnsetView(family: entry.family)
                .padding(entry.family.isAccessory ? 0 : 14)
                .widgetURL(URL(string: "cmux://widgets"))
        }
    }

    @ViewBuilder private var background: some View {
        if entry.family == .circular {
            AccessoryWidgetBackground()
        } else if !entry.family.isAccessory, case .tree(let tree) = entry.content, tree.props["background"] != nil {
            AgentWidgetView.background(for: tree)
        } else {
            Color(uiColor: .systemBackground)
        }
    }

    private var interaction: WidgetInteraction {
        let widgetID = entry.widgetID
        return WidgetInteraction(control: { action, value, label in
            guard let widgetID else { return label }
            return AnyView(Button(intent: RunAgentWidgetActionIntent(widgetID: widgetID, action: action, value: value)) { label })
        })
    }
}
