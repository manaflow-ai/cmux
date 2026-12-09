import AppKit
import CmuxNextCompat
import CmuxNextDesign

/// The Primary Chief row (Lawrence 2026-11-02): texts to the cmux line go to the account's
/// primary Chief. The switch is on and fixed for the primary one (another Chief is made primary
/// instead); on another Chief, a click makes it primary through ``HomeChiefSettingsView/onMakePrimary``.
extension HomeChiefSettingsView {
    func addPrimaryRow(to target: NSStackView) {
        primaryBox.target = self
        primaryBox.action = #selector(primaryClicked)
        primaryBox.controlSize = .small
        primaryBox.setAccessibilityIdentifier("cmux.home.chief.primary")
        primaryBox.setAccessibilityLabel(HomeEngineStrings.primaryRow)
        // Its row only: what Primary means is the switch's tooltip, not a paragraph under it.
        primaryBox.toolTip = HomeEngineStrings.primaryNote
        primaryRowView.translatesAutoresizingMaskIntoConstraints = false
        target.addArrangedSubview(primaryRowView)
        primaryRowView.widthAnchor.constraint(equalTo: target.widthAnchor).isActive = true
        setPrimary(nil)
    }

    /// Wires the row to the cloud Chief whose main conversation is `conversation`: a click runs
    /// ``HomeDirectory/setPrimaryChief(_:)``, and the switch follows its default flag.
    public func bindPrimary(directory: HomeDirectory, conversation: String) {
        onMakePrimary = { [weak directory] in
            guard let directory, let record = directory.chiefs.first(where: { $0.mainConversation == conversation }) else {
                return HomeEngineStrings.primaryUnknown
            }
            return await directory.setPrimaryChief(record.id)
        }
        primaryWatch?.cancel()
        // task-owner: this view (a rebind cancels it; it ends at the first change after the card is released); event-driven (Observation).
        primaryWatch = Task { [weak self] in
            for await primary in ObservationStream({ directory.chiefs.first(where: { $0.mainConversation == conversation })?.isDefault }) {
                guard let self else { return }  // the card is gone: the watch ends
                setPrimary(primary)
            }
        }
    }

    /// Shows whether this Chief is primary; nil hides the row (a Chief with no account record). Rust's `chief_settings.primaryRow`.
    public func setPrimary(_ isPrimary: Bool?) {
        let row = HomeChiefCardRules.primaryRow(isPrimary)
        let changed = primaryRowView.isHidden != row.hidden || (primaryBox.state == .on) != row.on
        primaryRowView.isHidden = row.hidden
        primaryBox.state = row.on ? .on : .off
        primaryBox.isEnabled = row.enabled
        syncDividers()
        if changed { onResize() }
    }

    @objc func primaryClicked() {
        primaryBox.isEnabled = false
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let reason = await onMakePrimary() {
                setPrimary(false)
                note(reason, kept: false)
            } else {
                setPrimary(true)
            }
        }
    }
}
