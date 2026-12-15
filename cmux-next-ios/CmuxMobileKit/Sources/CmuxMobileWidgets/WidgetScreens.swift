#if canImport(SwiftUI) && os(iOS)
import CmuxSpinner
import SwiftUI

/// Settings > Widgets: the person's widgets, starters, and the way in to describe a new one.
public struct AgentWidgetsScreen: View {
    @State private var specs: [AgentWidgetSpec] = []
    @State private var snapshot: CmuxWidgetSnapshot = .empty
    @State private var studio: StudioRoute?
    @State private var request = ""
    private let host: AgentWidgetsHost

    struct StudioRoute: Identifiable, Hashable {
        let id = UUID()
        var spec: AgentWidgetSpec?
        var request: String?
        var demo = false
    }

    @State private var matrix: String?
    @State private var launched = false

    public init(host: AgentWidgetsHost = .shared) {
        self.host = host
    }

    /// The page's title, also its Settings row.
    public static var title: String { String(localized: "Widgets", bundle: .module) }

    public var body: some View {
        List {
            Section {
                DescribeWidgetCard(request: $request) { text in
                    studio = StudioRoute(spec: nil, request: text)
                    request = ""
                }
                .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16))
            } footer: {
                Text("An agent writes the widget from predefined components and checks it at every size. It runs on this iPhone and reads your agents, workspaces and notifications.", bundle: .module)
            }

            Section {
                if specs.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "square.grid.2x2")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                        Text("No widgets yet", bundle: .module).font(.headline)
                        Text("Describe one above, or start from one below.", bundle: .module)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 18)
                    .accessibilityIdentifier("widgets.empty")
                } else {
                    ForEach(specs) { spec in
                        Button {
                            studio = StudioRoute(spec: spec)
                        } label: {
                            SavedWidgetRow(spec: spec, snapshot: snapshot)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("widgets.saved.\(spec.name)")
                    }
                    .onDelete { offsets in
                        for index in offsets { host.delete(id: specs[index].id) }
                        reload()
                    }
                }
            } header: {
                Text("Your Widgets", bundle: .module)
            } footer: {
                if !specs.isEmpty {
                    Text("To add one, touch and hold your Home Screen or Lock Screen, tap Edit, then Add Widget, and choose cmux. Edit the widget to pick which one it shows.", bundle: .module)
                }
            }

            Section {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 14) {
                        ForEach(WidgetStarters.all) { starter in
                            Button {
                                studio = StudioRoute(spec: starter.spec())
                            } label: {
                                StarterCard(starter: starter, snapshot: snapshot.connected ? snapshot : .sample())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("widgets.starter.\(starter.id)")
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
                .listRowInsets(EdgeInsets())
            } header: {
                Text("Start From", bundle: .module)
            }
        }
        .navigationTitle(Text("Widgets", bundle: .module))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            debugLaunch()
            reload()
        }
        .sheet(item: $studio, onDismiss: reload) { route in
            NavigationStack {
                AgentWidgetStudioScreen(model: WidgetStudioModel(host: host, editing: route.spec), initialRequest: route.request, demo: route.demo)
            }
        }
        #if DEBUG
        .fullScreenCover(item: Binding(get: { matrix.flatMap(WidgetDebugLaunch.matrixStarter(id:)) }, set: { matrix = $0?.id })) { starter in
            AgentWidgetMatrixView(starter: starter, snapshot: WidgetDebugLaunch.matrixEmpty ? .empty : .sample(), part: WidgetDebugLaunch.matrixPart)
        }
        #endif
        .accessibilityIdentifier("widgets.screen")
    }

    /// DEBUG launch arguments (``WidgetDebugLaunch``), once.
    private func debugLaunch() {
        #if DEBUG
        guard !launched else { return }
        launched = true
        host.seedStartersIfAsked()
        if let id = WidgetDebugLaunch.matrix {
            matrix = id
        } else if WidgetDebugLaunch.demo {
            studio = StudioRoute(spec: nil, request: nil, demo: true)
        } else if let request = WidgetDebugLaunch.studio {
            studio = StudioRoute(spec: nil, request: request)
        }
        #endif
    }

    private func reload() {
        specs = host.store.specs()
        snapshot = host.snapshot()
    }
}

private struct DescribeWidgetCard: View {
    @Binding var request: String
    let submit: (String) -> Void
    @FocusState private var focused: Bool

    private let suggestions = [
        String(localized: "Show my running agents", bundle: .module),
        String(localized: "PR status board", bundle: .module),
        String(localized: "Retro scoreboard for wins and losses", bundle: .module),
        String(localized: "What's waiting on me", bundle: .module),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .foregroundStyle(.tint)
                Text("Describe a widget", bundle: .module)
                    .font(.headline)
            }
            HStack(spacing: 8) {
                TextField(String(localized: "A PR board with failing checks first…", bundle: .module), text: $request, axis: .vertical)
                    .lineLimit(1...4)
                    .focused($focused)
                    .submitLabel(.send)
                    .onSubmit { send() }
                    .accessibilityIdentifier("widgets.describe.field")
                Button(action: send) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.title2)
                }
                .disabled(request.nilIfBlank == nil)
                .accessibilityLabel(Text("Build", bundle: .module))
                .accessibilityIdentifier("widgets.describe.send")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    // visible-only: four fixed suggestions.
                    ForEach(suggestions, id: \.self) { suggestion in
                        Button {
                            submit(suggestion)
                        } label: {
                            Text(suggestion)
                                .font(.footnote.weight(.medium))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color.accentColor.opacity(0.12), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.tint)
                    }
                }
            }
        }
    }

    private func send() {
        guard let text = request.nilIfBlank else { return }
        submit(text)
    }
}

private struct SavedWidgetRow: View {
    let spec: AgentWidgetSpec
    let snapshot: CmuxWidgetSnapshot

    var body: some View {
        HStack(spacing: 14) {
            AgentWidgetPreview(spec: spec, family: .small, snapshot: snapshot)
                .scaleEffect(0.5)
                .frame(width: 85, height: 85)
                .allowsHitTesting(false)
            VStack(alignment: .leading, spacing: 3) {
                Label(spec.name, systemImage: spec.symbol)
                    .font(.headline)
                    .lineLimit(1)
                Text(spec.prompt)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                if spec.disabledReason != nil {
                    Label(String(localized: "Stopped: ran too long", bundle: .module), systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
    }
}

private struct StarterCard: View {
    let starter: WidgetStarters.Starter
    let snapshot: CmuxWidgetSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            AgentWidgetPreview(spec: starter.spec(id: "starter-\(starter.id)"), family: .small, snapshot: snapshot)
                .scaleEffect(0.76)
                .frame(width: 130, height: 130)
                .allowsHitTesting(false)
            Label(starter.name, systemImage: starter.symbol)
                .font(.footnote.weight(.semibold))
                .lineLimit(1)
                .frame(width: 130, alignment: .leading)
        }
    }
}

/// The creation chat: previews on top, the conversation, the composer.
public struct AgentWidgetStudioScreen: View {
    @Bindable var model: WidgetStudioModel
    let initialRequest: String?
    let demo: Bool
    @State private var message = ""
    @State private var showsCode = false
    @State private var sentInitial = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(model: WidgetStudioModel, initialRequest: String? = nil, demo: Bool = false) {
        self.model = model
        self.initialRequest = initialRequest
        self.demo = demo
    }

    public var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 16) {
                    previews
                    if let reason = model.unavailableReason, model.draft == nil {
                        Label(reason, systemImage: "laptopcomputer.slash")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .accessibilityIdentifier("widgets.studio.unavailable")
                    }
                    // visible-only: one creation chat, capped at WidgetStudioModel.shownLines.
                    ForEach(model.lines.suffix(WidgetStudioModel.shownLines)) { line in
                        StudioLine(line: line)
                            .id(line.id)
                    }
                    if model.isWriting {
                        HStack(spacing: 8) {
                            CmuxSpinner(size: 16)
                            Text("\(model.authorName) is writing your widget…", bundle: .module)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        .id("writing")
                        .accessibilityIdentifier("widgets.studio.writing")
                    }
                    if let draft = model.draft {
                        DisclosureGroup(isExpanded: $showsCode) {
                            Text(draft.source)
                                .font(.system(size: 11, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(10)
                                .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        } label: {
                            Label(String(localized: "Script", bundle: .module), systemImage: "curlybraces")
                                .font(.footnote.weight(.semibold))
                        }
                        .accessibilityIdentifier("widgets.studio.code")
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(16)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: model.lines.count) {
                withAnimation(reduceMotion ? nil : .default) { proxy.scrollTo("bottom", anchor: .bottom) }
            }
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .safeAreaBar(edge: .bottom) { composer }
        .navigationTitle(model.draft?.name ?? String(localized: "New Widget", bundle: .module))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(String(localized: "Cancel", bundle: .module)) {
                    model.cancel()
                    dismiss()
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(model.isEditing ? String(localized: "Save", bundle: .module) : String(localized: "Add", bundle: .module)) {
                    model.save()
                    dismiss()
                }
                .disabled(model.draft == nil || model.isWriting)
                .accessibilityIdentifier("widgets.studio.save")
            }
        }
        .task {
            guard !sentInitial else { return }
            sentInitial = true
            #if DEBUG
            if demo {
                await WidgetStudioDemo.run(model: model, type: { message = $0 }, send: { text in
                    model.send(text)
                    message = ""
                }, add: {
                    model.save()
                    dismiss()
                })
                return
            }
            #endif
            if let initialRequest { model.send(initialRequest) }
        }
        .accessibilityIdentifier("widgets.studio")
    }

    @ViewBuilder private var previews: some View {
        VStack(spacing: 12) {
            Picker(selection: $model.family) {
                Text("Small", bundle: .module).tag(AgentWidgetFamily.small)
                Text("Medium", bundle: .module).tag(AgentWidgetFamily.medium)
                Text("Large", bundle: .module).tag(AgentWidgetFamily.large)
                Text("Lock", bundle: .module).tag(AgentWidgetFamily.rectangular)
            } label: {
                EmptyView()
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("widgets.studio.family")

            ZStack {
                WidgetWallpaper()
                if let draft = model.draft {
                    if model.family.isAccessory {
                        AgentWidgetLockScreenPreview(spec: draft, snapshot: model.snapshot)
                            .padding(12)
                    } else {
                        AgentWidgetPreview(spec: draft, family: model.family, snapshot: model.snapshot) { action, value in
                            model.perform(action: action, value: value)
                        }
                        .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
                        .padding(.vertical, 22)
                    }
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: model.isWriting ? "sparkles" : "square.grid.2x2")
                            .font(.system(size: 30, weight: .semibold))
                            .symbolEffect(.pulse, isActive: model.isWriting)
                        Text(model.isWriting ? String(localized: "Building…", bundle: .module) : String(localized: "Your widget appears here", bundle: .module))
                            .font(.subheadline.weight(.medium))
                    }
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(height: 214)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(minHeight: model.family == .large && model.draft != nil ? 426 : 214)
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
            .animation(reduceMotion ? nil : .snappy, value: model.family)
        }
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField(
                model.draft == nil ? String(localized: "Describe your widget", bundle: .module) : String(localized: "Ask for a change", bundle: .module),
                text: $message,
                axis: .vertical
            )
            .lineLimit(1...5)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .accessibilityIdentifier("widgets.studio.field")
            Button {
                model.send(message)
                message = ""
            } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 32))
            }
            .disabled(message.nilIfBlank == nil || !model.canSend)
            .accessibilityLabel(Text("Send", bundle: .module))
            .accessibilityIdentifier("widgets.studio.send")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

private struct StudioLine: View {
    let line: WidgetStudioModel.Line

    var body: some View {
        switch line {
        case .person(_, let text):
            HStack {
                Spacer(minLength: 48)
                Text(text)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    // The app's accent is monochrome (white in dark mode), so the bubble inverts the
                    // label colors instead of putting white text on the accent.
                    .foregroundStyle(Color(uiColor: .systemBackground))
                    .background(Color.primary, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
        case .agent(_, let name, let text):
            VStack(alignment: .leading, spacing: 4) {
                Text(name).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Text(text)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.trailing, 32)
        case .failure(_, let text):
            Label(text, systemImage: "exclamationmark.triangle.fill")
                .font(.footnote)
                .foregroundStyle(.orange)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("widgets.studio.failure")
        }
    }
}
#endif
