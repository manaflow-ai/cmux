package import CmuxNextDaemon
import Foundation

/// Service-layer helpers shared by `CmuxNextHostedChief` without depending on `CmuxNextHomeEngine`.
package nonisolated struct HostedChiefSelection {
    package nonisolated init() {}

    package static var defaultChiefName: String {
        String(localized: "home.chief.name", defaultValue: "Chief", table: "HostedChief", bundle: .localizedModule)
    }

    package static func computerTitle(_ chief: String) -> String {
        String(localized: "home.engine.computer.caption", defaultValue: "\(chief)’s screen", table: "HostedChief", bundle: .localizedModule)
    }

    private struct SummaryWire: Encodable {
        let id: String
        let title: String?
        let participants: [String]
        let createdAt: String
    }

    private struct SelectRequest: Encodable {
        let conversations: [SummaryWire]
    }

    /// Selects the chief conversation among `conversations` via Rust `chief_settings.selectChief`.
    package static func select(from conversations: [CmuxNextDaemon.ConversationSummary]) -> CmuxNextDaemon.ConversationSummary? {
        let wire = conversations.map {
            SummaryWire(id: $0.id, title: $0.title, participants: $0.participants.map(\.id), createdAt: $0.createdAt)
        }
        do {
            let id: String? = try HomeEngineRules.call("chief_settings.selectChief", SelectRequest(conversations: wire))
            return id.flatMap { id in conversations.first { $0.id == id } }
        } catch {
            return nil
        }
    }
}
