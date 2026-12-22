public import AppKit
import CmuxNextDaemon
public import CmuxNextDesign
import SwiftUI

/// The Cloud v1 pane: a paid Classic account's machines and their workspaces, as classic cmux's right sidebar listed them.
/// It lives in the right dock (⌥⌘B); the sidebar's cloud button opens it there.
struct ClassicCloudPaneView: View {
    let controller: ClassicCloudController
    let palette: AutomationsPalette
    @State private var folded: Set<String> = []

    private var inventory: CloudClassicAppWiring { controller.inventory }

    var body: some View {
        VStack(spacing: 0) {
            header
            palette.separator.frame(height: 1)
            content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .background(palette.background)
        .accessibilityIdentifier("cmux.classicCloud.pane")
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text(ClassicCloudStrings.title).font(palette.header).foregroundStyle(palette.text)
            if case .loading = inventory.load { ProgressView().controlSize(.small) }
            Spacer(minLength: 0)
            iconButton("arrow.clockwise", ClassicCloudStrings.refresh) { inventory.reload() }
            iconButton("plus", ClassicCloudStrings.newMachine) { run { await controller.newMachineReporting() } }
                .accessibilityIdentifier("cmux.classicCloud.new")
        }
        .disabled(!inventory.isClassicEntitled)
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    @ViewBuilder private var content: some View {
        if !inventory.isClassicEntitled {
            message(ClassicCloudStrings.needsPlan)
        } else if inventory.sessions.isEmpty {
            switch inventory.load {
            case .failed(let error): failure(error)
            case .loaded: empty
            case .idle, .loading: ProgressView().controlSize(.small).padding(24)
            }
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if case .failed(let error) = inventory.load { failure(error) }
                    ForEach(Array(inventory.sessions), id: \.machineID) { session in
                        ClassicCloudMachineRow(session: session, controller: controller, palette: palette, isFolded: folded.contains(session.machineID)) {
                            if folded.remove(session.machineID) == nil { folded.insert(session.machineID) }
                        }
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }

    private var empty: some View {
        VStack(spacing: 8) {
            message(ClassicCloudStrings.empty)
            Button(ClassicCloudStrings.newMachine) { run { await controller.newMachineReporting() } }
        }
        .frame(maxWidth: .infinity)
    }

    private func failure(_ error: any Error) -> some View {
        VStack(spacing: 8) {
            Text(controller.host.errorText(error)).font(palette.caption).foregroundStyle(palette.danger)
                .multilineTextAlignment(.center).textSelection(.enabled)
            Button(ClassicCloudStrings.refresh) { inventory.reload() }
        }
        .frame(maxWidth: .infinity).padding(12)
    }

    private func message(_ text: String) -> some View {
        Text(text).font(palette.body).foregroundStyle(palette.secondary).multilineTextAlignment(.center)
            .frame(maxWidth: .infinity).padding(.horizontal, 12).padding(.top, 24)
    }

    private func iconButton(_ symbol: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).foregroundStyle(palette.secondary).frame(width: 24, height: 24).contentShape(Rectangle()) }
            .buttonStyle(.plain).help(label).accessibilityLabel(label)
    }

    /// One click's work; its failure is a toast.
    private func run(_ work: @escaping @MainActor () async -> Void) { Task { await work() } } // task-owner: one click, bounded by Classic's own deadlines
}

/// One machine: its state and name (a click wakes, connects and opens it), its workspaces, and its menu.
private struct ClassicCloudMachineRow: View {
    let session: ClassicCloudMachineSession
    let controller: ClassicCloudController
    let palette: AutomationsPalette
    let isFolded: Bool
    let fold: () -> Void
    @State private var hovers = false

    private var id: String { session.machineID }
    private var workspaces: [WorkspaceModel] { session.state == .connected ? ClassicCloudController.workspaces(of: session) : [] }

    var body: some View {
        let workspaces = workspaces
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Button(action: fold) {
                    Image(systemName: isFolded ? "chevron.right" : "chevron.down").font(palette.caption).foregroundStyle(palette.tertiary)
                        .frame(width: 16, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain).opacity(workspaces.isEmpty ? 0 : 1).disabled(workspaces.isEmpty)
                .accessibilityLabel(session.name)
                Button { run { await controller.openReporting(id) } } label: {
                    HStack(spacing: 6) {
                        Circle().fill(dot).frame(width: 7, height: 7)
                        Text(session.name).font(palette.emphasized).foregroundStyle(palette.text).lineLimit(1)
                        Spacer(minLength: 4)
                        Text(ClassicCloudStrings.state(session.state)).font(palette.caption).foregroundStyle(palette.tertiary).lineLimit(1)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(session.state == .connecting)
                .accessibilityIdentifier("cmux.classicCloud.machine.\(id)")
                Menu { menu } label: { Image(systemName: "ellipsis").foregroundStyle(palette.secondary) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel(ClassicCloudStrings.more)
            }
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(hovers ? palette.hover : .clear)
            .onHover { hovers = $0 }
            .contextMenu { menu }
            if !isFolded {
                ForEach(workspaces, id: \.id) { workspace in
                    Button { controller.show(workspace: workspace.id, on: id) } label: {
                        Text(workspace.displayName).font(palette.body).foregroundStyle(palette.secondary).lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 43).padding(.trailing, 8).padding(.vertical, 3)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    @ViewBuilder private var menu: some View {
        Button(ClassicCloudStrings.newWorkspace) { run { await controller.openReporting(id, create: true) } }
        if session.state != .paused {
            Button(ClassicCloudStrings.pause) { run { await controller.pause(session) } }
        } else {
            Button(ClassicCloudStrings.resume) { run { await controller.openReporting(id) } }
        }
        Button(ClassicCloudStrings.rename) { run { await controller.rename(session) } }
        Divider()
        Button(ClassicCloudStrings.delete, role: .destructive) { run { await controller.delete(session) } }
    }

    private var dot: Color {
        switch session.state {
        case .connected, .ready: palette.success
        case .connecting, .starting: palette.attention
        case .failed, .unreachable: palette.danger
        case .paused: palette.tertiary
        }
    }

    private func run(_ work: @escaping @MainActor () async -> Void) { Task { await work() } } // task-owner: one click, bounded by Classic's own deadlines
}

/// The pane's AppKit view: it draws in its window's theme and again when that changes (``AutomationsHostingView``'s rule).
@MainActor
public final class ClassicCloudHostingView: NSView {
    private let controller: ClassicCloudController
    private let tokens: @MainActor () -> ThemeTokens
    private var palette: AutomationsPalette
    private let hosting: NSHostingView<ClassicCloudPaneView>

    public init(controller: ClassicCloudController, tokens: @escaping @MainActor () -> ThemeTokens) {
        (self.controller, self.tokens) = (controller, tokens)
        let palette = AutomationsPalette(tokens: tokens())
        self.palette = palette
        hosting = NSHostingView(rootView: ClassicCloudPaneView(controller: controller, palette: palette))
        super.init(frame: .zero)
        hosting.autoresizingMask = [.width, .height]
        hosting.sizingOptions = []
        addSubview(hosting)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    public override func layout() {
        super.layout()
        if hosting.frame != bounds { hosting.frame = bounds }
    }

    /// Showing the pane reads the list again, so a machine made or paused elsewhere is there.
    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { controller.inventory.reload() }
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        let next = AutomationsPalette(tokens: tokens())
        guard next != palette else { return }
        palette = next
        hosting.rootView = ClassicCloudPaneView(controller: controller, palette: next)
    }
}
