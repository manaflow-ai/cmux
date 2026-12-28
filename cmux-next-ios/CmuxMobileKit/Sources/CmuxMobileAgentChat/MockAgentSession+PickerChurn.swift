// DEBUG and Demo builds only: mock content is never compiled into Production.
#if DEBUG
import CmuxAgentBrands
import CmuxMobileModel
import Foundation

/// `CMUX_MOBILE_MOCK_PICKER_CHURN=KIND[,KIND...]`: the demo chat works while its composer's picker is
/// open (issue 89369, `ComposerPickerScrollUITests`). A turn streams a chunk every 100 ms, over a Mac
/// with one agent per known brand (a menu long enough to scroll), and every 700 ms each KIND sends:
/// - `turns`: the turn ends and the next starts;
/// - `same`: the models, modes and effort again, unchanged;
/// - `hidden`: the Mac's agents with a value no menu row shows changed (an agent's start effort);
/// - `shown`: a model more or less in the last agent's list.
/// `tokens` alone streams only.
extension MockAgentSession {
    static let pickerChurn: Set<String>? = ProcessInfo.processInfo.environment["CMUX_MOBILE_MOCK_PICKER_CHURN"]
        .map { Set($0.split(separator: ",").map(String.init)) }

    func runPickerChurn(_ kinds: Set<String>) async {
        var turn = 0
        func start() {
            turn += 1
            emit(.userMessage(text: "Keep going", promptId: "p-churn-\(turn)", turnId: "churn-\(turn)", attachments: [], at: Date()))
            emit(.turnStarted(turnId: "churn-\(turn)", at: Date()))
        }
        emit(.harnessChoices(Self.churnAgents(tick: 0, kinds: [])))
        start()
        var tick = 0
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(100))
            tick += 1
            emit(.update(.agentMessageChunk(text: "word \(tick) ", messageId: "m-churn-\(turn)")))
            guard tick % 7 == 0 else { continue }
            let step = tick / 7
            if kinds.contains("turns") {
                emit(.turnResult(turnId: "churn-\(turn)", status: .completed, errorText: nil, at: Date()))
                start()
            }
            if kinds.contains("same") { emitPickerState() }
            // Always sent: the tab's own read of the mock Mac's two agents may land after the first list.
            emit(.harnessChoices(Self.churnAgents(tick: step, kinds: kinds)))
        }
    }

    private static func churnAgents(tick: Int, kinds: Set<String>) -> [AgentHarnessChoice] {
        let odd = tick % 2 == 1
        let brands = AgentBrandCatalog.agents
        return brands.enumerated().map { index, brand in
            let last = index == brands.count - 1
            var models = [AgentModelChoice(id: "\(brand.id)-1", name: "\(brand.name) One")]
            if last, odd, kinds.contains("shown") { models.append(AgentModelChoice(id: "\(brand.id)-2", name: "\(brand.name) Two")) }
            return AgentHarnessChoice(id: brand.id, name: brand.name, family: brand.id, isDefault: brand.id == "claude", models: models,
                                      startEffort: last && odd && kinds.contains("hidden") ? "high" : "low")
        }
    }
}
#endif
