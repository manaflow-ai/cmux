import CmuxNextSettings

/// A validated write of one single-enum `agentPane.*` composer setting from the page bridge
/// (`pane.setAttachmentView`, `pane.setComposerRing`, `pane.setDictationSource`, `pane.setFollowUpMode`).
nonisolated struct AgentPaneComposerSettingWrite: Equatable, Sendable {
    let path: [String]
    let value: JSONValue

    init?(method: String, params: [String: Any]?) {
        switch method {
        case "pane.setAttachmentView":
            guard let view = (params?["view"] as? String).flatMap(AgentPaneAttachmentView.init(rawValue:)) else { return nil }
            (path, value) = (AgentPaneComposerSetting.attachmentViewPath, .string(view.rawValue))
        case "pane.setComposerRing":
            guard let ring = (params?["ring"] as? String).flatMap(AgentPaneComposerRing.init(rawValue:)) else { return nil }
            (path, value) = (AgentPaneComposerSetting.composerRingPath, .string(ring.rawValue))
        case "pane.setDictationSource":
            guard let source = (params?["source"] as? String).flatMap(AgentPaneDictationSource.init(rawValue:)) else { return nil }
            (path, value) = (AgentPaneComposerSetting.dictationSourcePath, .string(source.rawValue))
        case "pane.setFollowUpMode":
            guard let mode = (params?["mode"] as? String).flatMap(AgentPaneFollowUpMode.init(rawValue:)) else { return nil }
            (path, value) = (AgentPaneComposerSetting.followUpModePath, .string(mode.rawValue))
        default:
            return nil
        }
    }
}
