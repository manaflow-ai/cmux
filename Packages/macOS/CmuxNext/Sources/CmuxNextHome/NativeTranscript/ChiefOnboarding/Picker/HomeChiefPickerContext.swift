import CmuxNextHomeModel
import Foundation

/// One row of the model picker: a model, a harness, an effort, a permission mode, or a group's header. A value with
/// an identity, so a list is built from the rows themselves and never by index.
struct HomeChiefPickerRow: Identifiable, Equatable {
    enum Kind: Equatable { case header, item }

    var id: String
    var kind = Kind.item
    var title: String
    /// The text at the row's end ("Sign in", a lever's value).
    var detail: String?
    /// The harness whose mark leads the row.
    var mark: String?
    /// An SF Symbol at the row's end (a lever's chevron); the check mark takes its place on the picked row.
    var glyph: String?
    var isOn = false
    var isEnabled = true
    /// A small dot on an icon row: the harness is connected (true) or not (false); nil draws none.
    var badge: Bool?
    /// The detail is the row's value (a lever): it takes the text's ink and the title the quieter one.
    var valueLeads = false
    /// What a click asks for; nil: the picker itself handles the row.
    var action: HomeChiefOnboardingAction?
}

/// What the model picker shows: the Chief's engine, what the startup check found, and the permission mode. A value
/// copy of ``HomeChiefOnboardingState``'s parts, with the rows each layout draws.
struct HomeChiefPickerContext: Equatable {
    var engine: HomeChiefOnboardingEngine?
    var setup: HomeChiefOnboardingSetup
    var mode: ChiefPermissionMode
    var canChooseMode: Bool
    var modeManaged: Bool
    var modelName: String

    init(_ state: HomeChiefOnboardingState) {
        engine = state.engine
        setup = state.setup
        mode = state.mode
        canChooseMode = state.canChooseMode
        modeManaged = state.modeManaged
        modelName = state.modelName
    }

    /// The harness the turns run on.
    var harness: String? { engine?.harness ?? setup.winner }

    var harnesses: [HomeChiefOnboardingEngine.Harness] { engine?.harnesses ?? HomeChiefOnboardingEngine.offered }

    /// Whether `id` can run a turn: the check found it ready, or did not look at it.
    func isReady(_ id: String) -> Bool { setup.connection(id).map(\.isReady) ?? true }

    /// "Sign in", "Install": what `id` needs before it can run; nil when it is ready.
    func need(_ id: String) -> String? {
        guard let connection = setup.connection(id), !connection.isReady else { return nil }
        return HomeChiefOnboardingStrings.status(connection.status)
    }

    /// "Claude subscription · api.anthropic.com" for `id`; what it needs when it is not connected; that the check
    /// has not answered when it knows neither.
    func receipt(_ id: String?) -> String {
        guard let id, let connection = setup.connection(id) else { return HomeChiefOnboardingStrings.notChecked }
        if !connection.isReady { return HomeChiefOnboardingStrings.connect(HomeChiefOnboardingStrings.harnessName(id), status: connection.status) }
        return HomeChiefOnboardingState.receipt(connection) ?? HomeChiefOnboardingStrings.status(connection.status)
    }

    /// The same on two lines, the account over the endpoint, for a pane with the room.
    func receiptLines(_ id: String?) -> String {
        guard let connection = setup.connection(id), connection.isReady else { return receipt(id) }
        let parts = [connection.account, connection.endpoint].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? receipt(id) : parts.joined(separator: "\n")
    }

    /// The pill's second text: "High · Bypass".
    var detailLine: String {
        ([engine?.effortTitle, HomeChiefOnboardingStrings.modeName(mode)] as [String?]).compactMap { $0 }.joined(separator: " · ")
    }

    // MARK: Rows

    /// The offered harnesses; `browsed` (the one whose models show) is the picked row.
    func harnessRows(browsed: String?) -> [HomeChiefPickerRow] {
        harnesses.map { harness in
            HomeChiefPickerRow(id: "harness:\(harness.id)", title: harness.title, detail: need(harness.id), mark: harness.id,
                               isOn: harness.id == browsed, badge: setup.connection(harness.id).map(\.isReady))
        }
    }

    /// `harness`'s models that match `query` (all of them for an empty one). A harness that is not connected has
    /// one row instead: its sign-in or install.
    func modelRows(harness id: String, query: String = "") -> [HomeChiefPickerRow] {
        guard isReady(id) else {
            let title = HomeChiefOnboardingStrings.connect(HomeChiefOnboardingStrings.harnessName(id), status: setup.connection(id)?.status)
            return query.isEmpty || matches(title, query) ? [HomeChiefPickerRow(id: "connect:\(id)", title: title, glyph: "arrow.up.forward", action: .connect(id))] : []
        }
        let models = id == harness && engine?.groups.isEmpty != false ? engine?.models ?? [] : engine?.groups.first { $0.id == id }?.models ?? []
        let running = id == harness
        return models.filter { !$0.isHeader && (query.isEmpty || matches($0.title, query)) }.map { model in
            HomeChiefPickerRow(id: "model:\(id)/\(model.id)", title: model.title, isOn: running && engine?.model == model.value,
                               isEnabled: engine?.busy != true,
                               action: running ? .model(model.value) : .engine(harness: id, model: model.value))
        }
    }

    /// Every harness's models that match `query`, each under its harness's header; a harness with no match has no
    /// header. A query that names a harness keeps all of its models.
    func groupedRows(query: String = "") -> [HomeChiefPickerRow] {
        harnesses.flatMap { harness -> [HomeChiefPickerRow] in
            let rows = modelRows(harness: harness.id, query: !query.isEmpty && matches(harness.title, query) ? "" : query)
            guard !rows.isEmpty else { return [] }
            return [HomeChiefPickerRow(id: "header:\(harness.id)", kind: .header, title: harness.title, detail: need(harness.id), mark: harness.id)] + rows
        }
    }

    /// The efforts the running model takes; empty when it sets its own.
    var effortRows: [HomeChiefPickerRow] {
        (engine?.efforts ?? []).compactMap { item in
            item.value.map { value in
                HomeChiefPickerRow(id: "effort:\(value)", title: item.title, isOn: engine?.effort == value, isEnabled: engine?.busy != true,
                                   action: .effort(value))
            }
        }
    }

    var modeRows: [HomeChiefPickerRow] {
        ChiefPermissionMode.allCases.map { mode in
            HomeChiefPickerRow(id: "mode:\(mode.rawValue)", title: HomeChiefOnboardingStrings.modeName(mode), isOn: mode == self.mode,
                               isEnabled: canChooseMode, action: .choose(mode))
        }
    }

    /// The line under the permission modes: that an administrator sets it, else what the picked one does.
    var modeLine: String { modeManaged ? HomeChiefOnboardingStrings.managed : HomeChiefOnboardingStrings.modeDetail(mode) }

    private func matches(_ text: String, _ query: String) -> Bool {
        text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }
}
