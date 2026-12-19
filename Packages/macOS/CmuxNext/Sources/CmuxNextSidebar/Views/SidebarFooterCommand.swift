import AppKit
import os
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextIcons
import CmuxNextWakeups

/// Search and Create share a single slot, including its keyboard and accessibility order.
@MainActor final class SidebarFooterCommand {
    private let search = SidebarIconButton(icon: .search, pointSize: { Metrics.iconSize }, label: Strings.searchButton)
    private let plus = SidebarIconButton(plus: Strings.createButton)
    private let shortcutObservation = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    private(set) var style: SidebarPlusStyle = .off
    var button: SidebarIconButton { style == .off ? search : plus }

    func install(in host: SidebarView) {
        search.setAccessibilityIdentifier("cmux.sidebar.search")
        search.onPress = { [weak host] in host?.onSearch?() }
        plus.setAccessibilityIdentifier("cmux.sidebar.create")
        plus.takesKeyFocus = true
        plus.onPress = { [weak host, weak self] in
            guard let self, style != .off, let host, let menu = host.createMenuProvider?() else { return }
            host.chromeMenuOpenChanged(true)
            defer { host.chromeMenuOpenChanged(false) }
            menu.update()
            let point = CmuxPopoverAnchor.menuPoint(in: plus, gap: PopupPlacement.defaultGap + menu.size.height, edge: .minY)
            menu.popUp(positioning: nil, at: point, in: plus)
        }
        host.addSubview(search)
        update(in: host)
    }

    func update(in host: SidebarView) {
        let next = host.design.sidebarSections.plus
        guard next != style else { return }
        let old = button
        style = next
        guard old !== button else { return }
        button.frame = old.frame
        button.alphaValue = old.alphaValue
        button.isHidden = old.isHidden
        host.replaceSubview(old, with: button)
    }

    func followShortcut(_ shortcut: @escaping @MainActor () -> String?) {
        // task-owner: the footer cancels its shortcut observation on replacement and teardown.
        let task = Task { [weak search] in
            for await key in ObservationStream({ shortcut() }) { search?.themedToolTipShortcut = key }
        }
        shortcutObservation.withLock { previous in
            previous?.cancel()
            previous = task
        }
    }

    nonisolated deinit { shortcutObservation.withLock { $0?.cancel() } }
}
