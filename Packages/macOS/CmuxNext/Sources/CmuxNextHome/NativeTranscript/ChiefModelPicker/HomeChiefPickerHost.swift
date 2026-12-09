public import AppKit
import CmuxNextDesign

/// Chief's one model picker (``HomeChiefModelPicker``) in a chat: the top "Chief >" pill and Meet Chief's inline pill
/// open the same floating panel, always under "Chief >", so the transcript never moves and people learn where Chief's
/// model changes. Its picks go to the host as Meet Chief's actions (the transcript's `onChiefOnboarding`).
@MainActor
public final class HomeChiefPickerHost {
    let picker = HomeChiefModelPicker()
    /// What the picker shows (the engine and the mode); nil before the engine first answers, or not a Chief chat.
    private var state: HomeChiefOnboardingState?
    /// More Settings… in the picker: the host opens Settings > Chief.
    public var onMoreSettings: () -> Void = {}
    private weak var view: HomeNativeTranscriptView?

    init() {}

    /// Connects the picker to `view`'s header pill and Meet Chief's card; called once from the view's init.
    func attach(to view: HomeNativeTranscriptView) {
        self.view = view
        let card = view.chiefOnboarding
        card.onPill = { [weak self] in self?.toggle() }
        card.onVariant = { [weak self] variant in self?.pickVariant(variant) }
        card.onStage = { [weak self] appearance in self?.picker.setAppearance(appearance) }
        picker.onVariant = { [weak self] variant in self?.pickVariant(variant) }
        picker.onAction = { [weak self] action in
            guard let self else { return }
            if action == .moreSettings { return onMoreSettings() }
            self.view?.onChiefOnboarding(action)
        }
        picker.onClose = { [weak self, weak view] in
            guard let view else { return }
            let card = view.chiefOnboarding
            card.pill.isOpen = false
            // Closed because the person left (another app, another window): the keys stay where they went.
            let key = NSApp.keyWindow
            guard NSApp.isActive, key == nil || key === view.window || key === self?.picker.panelWindow else { return }
            // The keys go back where the picker was opened from: the inline pill while Meet Chief shows, else the box.
            if !card.isHidden, card.state != nil {
                FocusRoute(.person, "Chief model picker closed: back to the pill").moveKeyboard(in: view.window, to: card.pill)
            } else {
                view.transcript.focusPrimaryInputForTyping()
            }
        }
    }

    /// What the picker shows: the Chief's engine and its permission mode (nil: nothing to pick yet).
    /// - Parameter state: The engine and the mode, nil before the engine first answers or when this is not a Chief chat.
    public func setState(_ state: HomeChiefOnboardingState?) {
        guard state != self.state else { return }
        self.state = state
        if let snapshot { picker.update(snapshot) } else { picker.close() }
    }

    /// Whether the picker can open (a Chief chat whose engine answered).
    public var canShow: Bool { snapshot != nil }

    /// Whether the picker shows.
    public var isShown: Bool { picker.isShown }

    /// Opens the picker under the top "Chief >" pill, or closes it. False when it cannot open.
    @discardableResult
    public func toggle() -> Bool {
        if picker.isShown {
            picker.close()
            return true
        }
        return open()
    }

    /// Closes the picker.
    public func close() { picker.close() }

    @discardableResult
    private func open() -> Bool {
        guard let view, let snapshot, view.window != nil else { return false }
        view.onChiefOnboarding(.pickerOpened)
        let card = view.chiefOnboarding
        let appearance = card.isHidden ? nil : card.stage.appearance
        picker.show(ChiefPickerVariant.stored, from: view.namePill, toggles: view.namePillToggles + [card.pill], snapshot: snapshot,
                    appearance: appearance)
        card.pill.isOpen = picker.isShown
        return picker.isShown
    }

    /// A design picked (the DEV bar, Control-Option-1 to 4): kept, and opened at once so the four compare at a key.
    private func pickVariant(_ variant: ChiefPickerVariant) {
        ChiefPickerVariant.stored = variant
        view?.chiefOnboarding.showVariant(variant)
        picker.close()
        open()
    }

    private var snapshot: ChiefPickerSnapshot? {
        guard let state, let engine = state.engine else { return nil }
        return ChiefPickerSnapshot(engine: engine, mode: state.mode, canChooseMode: state.canChooseMode, modeManaged: state.modeManaged)
    }
}
