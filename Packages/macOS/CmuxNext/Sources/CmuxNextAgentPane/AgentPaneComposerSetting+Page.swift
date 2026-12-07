import CmuxNextCompat
public import CmuxNextSettings

/// `agentPane.showContextUsage`, `agentPane.composerRing`, `agentPane.showDictation`, `agentPane.spellChecking`,
/// `agentPane.attachmentView`, `agentPane.scrollToBottomOnSend` and `agentPane.showMachineLoadWarnings` (``AgentPaneComposerSetting``) reach the page as the `composer`
/// event, read by the page's composerSettings.ts. The same event carries the Debug Settings
/// reasoning slider toggle and visual style, `plainFooter`, Debug Settings' plain footer look
/// (``AgentPaneTunables/composerPlainFooter``), `modelMenu`, what the model chip opens
/// (``AgentPaneTunables/modelMenu``), and `harnessSwitch`, whether a started chat can switch
/// harness (``AgentPaneTunables/harnessSwitchInStartedChat``), and `cloudEnvironments`, the launch
/// flag `CLOUD_ENVIRONMENTS_ENABLED` (``AgentPaneCloudEnvironmentsFlag``), and `unreadBar`, the
/// transcript's unread-bar arm (``AgentPaneUnreadBar``). None of the last five is a setting: each is read here, on the pane's side, each time the event is made.
extension AgentPageEvent {
    /// The composer's settings: `{showContextUsage, composerRing, showDictation, spellChecking, attachmentView, scrollToBottomOnSend, showMachineLoadWarnings, reasoningSlider, reasoningSliderStyle, plainFooter, modelMenu, harnessSwitch}`.
    public static func composer(_ setting: AgentPaneComposerSetting) -> AgentPageEvent {
        AgentPageEvent(kind: "composer", value: setting.pageValueWithLook)
    }
}

/// Pushing to a pane's page lives here, off ``AgentPaneView``, whose type is at its size limit;
/// the pane's model keeps the value a new page subscriber reads.
extension AgentPaneComposerSetting {
    /// Gives `view`'s page these settings (a change only, or every page while Debug Settings' plain
    /// footer look, model menu or harness switch changes).
    @MainActor public func push(to view: AgentPaneView) {
        guard Self.lookChanging || self != view.model.composer else { return }
        view.model.composer = self
        view.deliver([.composer(self)], scripts: [pageScript])
    }

    /// The page's value with the plain footer look, the model menu choice and the harness switch.
    var pageValueWithLook: JSONValue {
        var value = pageValue.objectValue ?? [:]
        value["plainFooter"] = .bool(AgentPaneTunables.composerPlainFooter.value)
        value["harnessPlacement"] = .string(AgentPaneTunables.harnessPlacement.value.rawValue)
        value["modelMenu"] = .string(AgentPaneTunables.modelMenu.value.rawValue)
        value["harnessSwitch"] = .bool(AgentPaneTunables.harnessSwitchInStartedChat.value)
        value["unreadBar"] = .string(AgentPaneUnreadBar.tunable.value.rawValue)
        value["cloudEnvironments"] = .bool(AgentPaneCloudEnvironmentsFlag.current.enabled)
        value["cloudLeaseOnOpen"] = .bool(AgentPaneCloudLeaseOnOpenFlag.current.enabled)
        return .object(value)
    }

    /// The script that gives a loaded old-host page the composer's settings.
    var pageScript: String { "window.cmuxAcpmuxComposer?.(\(pageValueWithLook.compactText));" }

    /// Debug Settings' plain footer look, model menu and harness switch as the pages last got them,
    /// and whether a change is being pushed (``push(to:)`` then sends every page the event again).
    @MainActor private static var lookShown = Look(plainFooter: false, modelMenu: .compact, harnessPlacement: .symbols, harnessSwitch: false,
                                                  unreadBar: AgentPaneUnreadBar.tunable.defaultValue)
    @MainActor private static var lookChanging = false
    @MainActor private static var lookObservation: Task<Void, Never>?

    /// Follows Debug Settings' plain footer look, model menu and harness switch for the agent tabs, and the
    /// unread-bar arm: `push` (the tabs' push of their page settings to every view) runs on each change.
    @MainActor public static func followLook(_ push: @escaping () -> Void) {
        lookObservation?.cancel()
        // task-owner: lives as long as the agent tabs (one per app); event-driven (Observation)
        lookObservation = Task {
            for await on in ObservationStream({
                Look(plainFooter: AgentPaneTunables.composerPlainFooter.value, modelMenu: AgentPaneTunables.modelMenu.value, harnessPlacement: AgentPaneTunables.harnessPlacement.value,
                     harnessSwitch: AgentPaneTunables.harnessSwitchInStartedChat.value, unreadBar: AgentPaneUnreadBar.tunable.value)
            }) {
                guard on != lookShown else { continue }
                lookShown = on
                lookChanging = true
                push()
                lookChanging = false
            }
        }
    }
}

/// The Debug Settings choices the `composer` event carries beside the settings.
nonisolated private struct Look: Equatable, Sendable {
    var plainFooter: Bool
    var modelMenu: AgentPaneModelMenuStyle
    var harnessPlacement: AgentPaneHarnessPlacement
    var harnessSwitch: Bool
    /// The unread-bar arm (``AgentPaneUnreadBar``): the transcript's, not the composer's, but the pane's
    /// Debug look choices all ride this event.
    var unreadBar: AgentPaneUnreadBar
}

extension AgentPaneComposerSetting {
    /// `self` (read from cmux.json) with `current`'s Debug Settings toggles, which cmux.json never
    /// sets: `reasoningSlider` and `reasoningSliderStyle`. Lives here, not in CmuxNextSettings, so
    /// the settings export's source hash does not move.
    public func keepingDebugToggles(of current: AgentPaneComposerSetting) -> AgentPaneComposerSetting {
        var kept = self
        kept.reasoningSlider = current.reasoningSlider
        kept.reasoningSliderStyle = current.reasoningSliderStyle
        return kept
    }
}
