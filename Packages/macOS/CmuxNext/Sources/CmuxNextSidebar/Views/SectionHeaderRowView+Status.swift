import AppKit
import CmuxNextDesign

extension SectionHeaderRowView {
    /// The header's mark for `machine` (``MachineLinkState``, the composer strip's same word):
    /// green once its daemon finished the handshake, a spinner on its way, red when down, grey
    /// when paused. This Mac and a Cloud machine draw nothing while connected: a Cloud header is a name, a chevron
    /// and a +, like a group's (Leo 2026-10-30: "JUST DEPICT IT SIMILARLY TO EVERYTHING ELSE").
    static func tone(_ machine: SidebarMachine, hostGroup: Bool) -> StatusTone? {
        switch (machine.kind, machine.status) {
        case (.local, .connected), (.local, .updateAvailable), (.cloud, .connected), (.cloud, .updateAvailable): return nil
        // An optional update is not the sidebar's to say (Lawrence 2026-10-21: "what is chief
        // update available"): the header reads as connected, its green dot as the composer
        // strip's, and the tooltip says it.
        default: break
        }
        return switch machine.status.linkState {
        case .connected: .success
        case .connecting: .working
        case .offline: .danger
        case .paused: .quiet
        case .attention: .attention
        }
    }

    /// The machine as its header draws it: automatic recovery (`holdsStatusLabel`)
    /// keeps the cached connected look, with no spinner or connection label, since it redials on its own
    /// (Leo, 2026-11-14: "i also want all our connectivity stuff to be quiet"). Presentation
    /// words follow the drawn state; diagnostic fields remain on the source machine.
    static func drawn(_ machine: SidebarMachine) -> SidebarMachine {
        guard machine.holdsStatusLabel else { return machine }
        var held = machine
        held.status = .connected
        return held
    }

    /// A machine's state in words, for the header's label and the dot's tooltip.
    static func statusWords(_ status: SidebarMachine.Status) -> String {
        switch status {
        case .connected: Strings.statusConnected
        case .connecting: Strings.statusConnecting
        case .reconnecting: Strings.statusReconnecting
        case .offline: Strings.statusOffline
        case .updateAvailable: Strings.statusUpdateAvailable
        case .updateRequired: Strings.statusUpdateRequired
        case .installRequired: Strings.statusInstallRequired
        case .installing: Strings.statusInstalling
        case .authFailed: Strings.statusAuthFailed
        case .unreachable: Strings.statusUnreachable
        case .failed: Strings.statusFailed
        case .disconnected: Strings.statusDisconnected
        case .paused: Strings.statusPaused
        case .pausedIdle: Strings.statusPausedIdle
        case .pausing: Strings.statusPausing
        case .resuming: Strings.statusResuming
        case .deleting: Strings.statusDeleting
        }
    }

    /// The header's tooltip: what a bare status dot means in words ("Offline"). Where the words
    /// already show beside the dot (a remote group, an update state) or no dot draws (This Mac),
    /// only the detail an update state carries.
    static func statusToolTip(words: String, detail: String?, bareDot: Bool) -> String? {
        guard bareDot else { return detail }
        guard let detail, !detail.isEmpty else { return words }
        return words + " — " + detail
    }

    /// The status text beside a machine header's dot. A remote group (remote-groups-DESIGN.md slice 5)
    /// names every state, Connected and Offline included; another machine only what needs attention.
    static func statusText(_ status: SidebarMachine.Status, hostGroup: Bool) -> String? {
        switch status {
        case .connected: hostGroup ? Strings.statusConnected : nil
        case .connecting: hostGroup ? Strings.statusConnecting : nil
        case .offline: hostGroup ? Strings.statusOffline : nil
        // Never on the header: an optional update reads as connected (the tooltip says it).
        case .updateAvailable: hostGroup ? Strings.statusConnected : nil
        case .reconnecting: Strings.statusReconnecting
        case .updateRequired: Strings.statusUpdateRequired
        case .installRequired: Strings.statusInstallRequired
        case .installing: Strings.statusInstalling
        case .authFailed: Strings.statusAuthFailed
        case .unreachable: Strings.statusUnreachable
        case .failed: Strings.statusFailed
        case .disconnected: Strings.statusDisconnected
        case .paused: Strings.statusPaused
        case .pausedIdle: Strings.statusPausedIdle
        case .pausing: Strings.statusPausing
        case .resuming: Strings.statusResuming
        case .deleting: Strings.statusDeleting
        }
    }

    /// The header's tooltip, one line: the status words or detail, then a Cloud
    /// machine's cost and the account's cap (`SidebarMachine.Cost.lines`) as of `now`.
    static func machineToolTip(status: String?, cost: SidebarMachine.Cost?, now: Date) -> String? {
        let parts = [status].compactMap { $0?.isEmpty == false ? $0 : nil } + (cost?.lines(now: now) ?? [])
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
