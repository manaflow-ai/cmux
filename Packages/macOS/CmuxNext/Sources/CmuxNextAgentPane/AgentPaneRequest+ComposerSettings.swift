import CmuxNextSettings

/// Decodes single-enum composer setting bridge calls (`pane.setAttachmentView`, `pane.setComposerRing`,
/// `pane.setDictationSource`, `pane.setFollowUpMode`), each writing only its own `agentPane.*` key.
extension AgentPaneRequest {
    nonisolated static func decodeComposerSetting(_ method: String, params: [String: Any]?) -> AgentPaneRequest {
        switch method {
        case "pane.setAttachmentView":
            guard let view = (params?["view"] as? String).flatMap(AgentPaneAttachmentView.init(rawValue:)) else {
                return .unsupported(method)
            }
            return .displaySetting(path: AgentPaneComposerSetting.attachmentViewPath, value: .string(view.rawValue))
        case "pane.setComposerRing":
            guard let ring = (params?["ring"] as? String).flatMap(AgentPaneComposerRing.init(rawValue:)) else {
                return .unsupported(method)
            }
            return .displaySetting(path: AgentPaneComposerSetting.composerRingPath, value: .string(ring.rawValue))
        case "pane.setDictationSource":
            guard let source = (params?["source"] as? String).flatMap(AgentPaneDictationSource.init(rawValue:)) else {
                return .unsupported(method)
            }
            return .displaySetting(path: AgentPaneComposerSetting.dictationSourcePath, value: .string(source.rawValue))
        case "pane.setFollowUpMode":
            guard let mode = (params?["mode"] as? String).flatMap(AgentPaneFollowUpMode.init(rawValue:)) else {
                return .unsupported(method)
            }
            return .displaySetting(path: AgentPaneComposerSetting.followUpModePath, value: .string(mode.rawValue))
        default:
            return .unsupported(method)
        }
    }
}
