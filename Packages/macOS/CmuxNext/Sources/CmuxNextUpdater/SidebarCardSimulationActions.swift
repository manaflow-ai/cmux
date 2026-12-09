public import CmuxNextActions

/// Command Palette (`Cmd+Shift+P`) debug actions that simulate each sidebar update/notice card
/// in the active window's live sidebar without needing debug-socket RPC calls.
@MainActor
public struct SidebarCardSimulationActions {
    public init() {}

    public static func bind(into registry: ActionRegistry, updater: UpdaterService) {
        registry.bindEffect("debug.simulateUpdatedCard", effect: { [weak updater] _ in
            guard let updater else { return .done }
            updater.debugStage(version: nil, notes: nil)
            updater.debugShowTip(nil)
            _ = updater.whatsNew.debugPretendUpdated(from: "0.0.1")
            return .done
        })
        registry.bindEffect("debug.simulateStagedUpdateCard", effect: { [weak updater] _ in
            guard let updater else { return .done }
            updater.whatsNew.dismissUpdated()
            _ = UpdateSimulation.stageSample(updater, version: nil, changes: nil)
            return .done
        })
        registry.bindEffect("debug.simulateUpdateAvailableCard", effect: { [weak updater] _ in
            guard let updater else { return .done }
            updater.whatsNew.dismissUpdated()
            updater.debugStage(version: nil, notes: nil)
            updater.debugShowFound(version: "1.99.0", asked: true)
            return .done
        })
        registry.bindEffect("debug.simulateGettingNewestCard", effect: { [weak updater] _ in
            guard let updater else { return .done }
            updater.whatsNew.dismissUpdated()
            updater.debugShowGettingNewest(pulled: true)
            return .done
        })
        registry.bindEffect("debug.simulateTipCard", effect: { [weak updater] _ in
            guard let updater else { return .done }
            updater.whatsNew.dismissUpdated()
            updater.debugStage(version: nil, notes: nil)
            updater.debugShowTip(TipCatalog.all.first?.id)
            return .done
        })
        registry.bindEffect("debug.simulateStarCard", effect: { [weak updater] _ in
            guard let updater else { return .done }
            updater.whatsNew.dismissUpdated()
            updater.debugStage(version: nil, notes: nil)
            _ = updater.debugStarPrompt(press: nil)
            return .done
        })
        registry.bindEffect("debug.clearSimulatedSidebarCards", effect: { [weak updater] _ in
            guard let updater else { return .done }
            updater.whatsNew.dismissUpdated()
            updater.debugStage(version: nil, notes: nil)
            updater.debugShowTip(nil)
            return .done
        })
    }
}
