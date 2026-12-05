import AppKit

/// The Computer tab's gate and control (Chief computer take-over): the note that stands in for a
/// screen, the control bar under a live one, and the person's input while they hold control.
extension HomeChiefProfileView {
    /// The note for `gate` (nil: the screen shows): which words and button, Rust's `chief_settings.gateNote`.
    func showGate(_ gate: Gate?) {
        let state = HomeChiefCardRules.GateState(gate: gate, popover: settings != nil, computerTab: tabs.selected == .computer,
                                                 provisionAsk: provisionAsk, provisioning: computer.provisioning,
                                                 provisionFailed: computer.provisionFailed,
                                                 offersSetUp: onProvision != nil || makeMachine != nil)
        let shown = HomeChiefCardRules.gateNote(state)
        // Upgrade is the popover's one primary action (it opens the plans page): the default button, only while the
        // Computer tab shows, so Return in the name field on Details never presses it.
        gateButton.keyEquivalent = shown.defaultButton ? "\r" : ""
        gateMoveButton.isHidden = shown.moveHidden
        gateLabel.ink = .primary
        if let label = shown.label { gateLabel.stringValue = words(label) }
        if let button = shown.button { gateButton.title = words(button) }
        if let hidden = shown.buttonHidden { gateButton.isHidden = hidden }
        // The pinned FFI's rule still names Try Again for an unread plan; the tab reads it again on its own (``planRetry``).
        if shown.button == .retryPlan { gateButton.isHidden = true }
    }

    /// Coming Soon in the screen's place: the glyph and one line, no button, no control bar, nothing read
    /// (``computerComingSoon``).
    func showComingSoon() {
        shownGate = nil
        gateBox.isHidden = false
        gateLabel.stringValue = HomeEngineStrings.computerComingSoon
        gateLabel.ink = .secondary
        gateButton.keyEquivalent = ""
        gateButton.isHidden = true
        gateMoveButton.isHidden = true
        computer.isHidden = true
        planRetry.succeeded()
        controlBar.isHidden = true
        inputs.drop()
        computer.screen.input = nil
        applyGateFill()
    }

    /// The note's words, with the Chief's name.
    private func words(_ label: HomeChiefCardRules.GateLabel) -> String {
        let chief = name()
        return switch label {
        case .paywall: HomeEngineStrings.computerPaywall(chief)
        case .needsCloudChief: HomeEngineStrings.computerNeedsCloudChief(chief)
        case .needsCloudOrMachine: HomeEngineStrings.computerNeedsCloudOrMachine(chief)
        case .provisioning: HomeEngineStrings.computerProvisioning(chief)
        case .notOnServer: HomeEngineStrings.computerNotOnServer
        case .localLimit: HomeEngineStrings.computerLocalLimit
        case .provisionFailed: HomeEngineStrings.computerProvisionFailed(chief)
        case .provisionNote: HomeEngineStrings.computerProvisionNote(chief)
        case .notSetUp: HomeEngineStrings.computerNotSetUp(chief)
        case .onMachine: HomeEngineStrings.computerOnMachine(chief)
        case .planUnreadable: HomeEngineStrings.computerPlanUnreadable(planError() ?? "")
        }
    }

    private func words(_ button: HomeChiefCardRules.GateButton) -> String {
        switch button {
        case .upgrade: HomeEngineStrings.computerUpgrade
        case .move: HomeEngineStrings.computerMove
        case .provision: HomeEngineStrings.computerProvision
        case .retryPlan: ""  // never shown (``showGate(_:)``)
        }
    }

    /// A plan that could not be read is read again on its own while its note shows (``planRetry``, the shared backoff), never
    /// a Try Again (Leo, 2026-11-22: "vacuous decisions like that should be just done"); a plan that reads ends it.
    func followPlanRead(_ gate: Gate?) {
        guard gate == .planUnreadable else { return planRetry.succeeded() }
        if !planRetry.isFailing { planRetry.failed() }
        planRetry.setInSight(isOpen && tabs.selected == .computer)
    }

    /// One read of the plan; the next waits for the backoff unless a plan reads first.
    func readPlanAgain() {
        planRetry.failed()
        onRetryPlan()
    }

    /// The bar shows under a computer it can change; the screen takes the person's input only while
    /// they hold control of a computer that takes it this way (a Cloud Chief's own; a Cloud machine's
    /// desktop opens on its own with Take Over). Rust's `chief_settings.profileControl`.
    func followControl() {
        let state = HomeChiefCardRules.ControlState(gate: shownGate, hasControl: control != nil, barLine: controlBar.shown != nil,
                                                    computerTab: tabs.selected == .computer, personDrives: controlBar.personDrives,
                                                    givingBack: controlBar.givingBack, canSend: control?.send != nil, open: isOpen)
        let shown = HomeChiefCardRules.profileControl(state)
        controlBar.isHidden = shown.barHidden
        let takesInput = shown.takesInput
        if takesInput {
            inputs.resume()
        } else {
            // Inputs still queued must not reach a computer the person gave back.
            inputs.drop()
        }
        if takesInput, computer.screen.input == nil {
            computer.screen.input = { [weak self] in self?.send($0) }
        } else if !takesInput, computer.screen.input != nil {
            computer.screen.input = nil
        }
    }

    /// Sends `input` after the ones before it, in order (one consumer; inputs queued behind a send
    /// coalesce). A send the computer refuses while the person still drives says so in the bar.
    func send(_ input: HomeChiefComputerInput) {
        inputs.send = control?.send
        inputs.enqueue(input)
    }

    /// Whether Set Up Computer is offered for a Chief of this Mac: its card is here to pick the computer once made.
    var setsUpLocally: Bool {
        (makeMachine != nil || (onProvision != nil && localComputer() != nil)) && settings?.source.isLocal == true
    }

    /// Set Up Computer: one ask at a time; the section reads the status again at once so the note follows it.
    /// A Chief of this Mac (``Gate/noComputer``) then uses its new computer for Computer Use (``localComputer``).
    func provision() {
        guard provisionAsk != .asking, let ask = shownGate == .noComputer ? provisionLocally() : onProvision else { return }
        provisionAsk = .asking
        computer.forgetProvisionFailure()
        refresh()
        // task-owner: one Set Up Computer ask; the Cloud service makes the computer in the background
        Task { [weak self] in
            let outcome: ProvisionAsk
            do { try await ask(); outcome = .idle } catch { outcome = Self.outcome(of: error) }
            guard let self else { return }
            provisionAsk = outcome
            if computer.isOpen { computer.open() }
            refresh()
        }
    }

    /// What a failed ask leaves on the note.
    static func outcome(of error: any Error) -> ProvisionAsk {
        switch error as? SetUpRefusal {
        case .localLimit?: .localLimit
        case .unavailable?: .unavailable
        case nil: .failed
        }
    }

    /// The ask for a Chief of this Mac: the Cloud service makes its own computer, then the Chief's card picks it for
    /// Computer Use (engine.json's `computer`), so its `cloud_computer` tool drives it. A pick the brain did not take fails.
    private func provisionLocally() -> (@MainActor () async throws -> Void)? {
        if let makeMachine, let settings {
            return {
                let machine = try await makeMachine()
                guard await settings.attach("machine:\(machine)") else { throw CancellationError() }
            }
        }
        guard let onProvision, let target = localComputer(), let settings else { return nil }
        return {
            try await onProvision()
            guard await settings.attach(target) else { throw CancellationError() }
        }
    }
}
