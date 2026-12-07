import AppKit
import CmuxNextDesign

/// O(visible) discipline and size-before-unhide helpers for Chromium hosts and tab containers.
/// Hidden or parked views defer CDP emulation resizes, backdrop sampling, and geometry posts
/// until they become visible again, flushing once on reveal.
enum CEFHiddenDiscipline {
    static func isHidden(_ view: NSView) -> Bool {
        view.isHiddenOrHasHiddenAncestor || view.isParkedOrHasParkedAncestor
    }

    static func flushHost(_ host: CEFHostView) {
        guard host.needsCatchUpGeometry, !isHidden(host), host.window != nil else { return }
        host.needsCatchUpGeometry = false
        if !host.bounds.isEmpty {
            host.layerHosting.pageViewResized()
            host.inTree.pageViewResized()
        }
        host.pagesNeedUpdate(force: false)
    }

    static func flushContainer(_ container: CEFTabContentView) {
        guard container.needsCatchUpLayout, !isHidden(container) else { return }
        container.needsCatchUpLayout = false
        let wasEmpty = container.wasEmptyBeforeHiddenResize
        container.wasEmptyBeforeHiddenResize = false
        if container.commitAheadSize != nil { container.endCommitAhead() }
        container.tab?.deviceEmulationViewDidResize()
        container.tab?.pageWindowHostDidResize(wasEmpty: wasEmpty)
        container.layoutContent()
        if let host = container.tab?.host.hostView, host.superview === container {
            flushHost(host)
        }
    }

    static func prepareForReveal(_ container: CEFTabContentView, targetRect: CGRect) {
        guard targetRect.width >= 1, targetRect.height >= 1 else { return }
        container.tab?.host.targetCreationSize = targetRect.size
        if container.frame != targetRect { container.frame = targetRect }
        container.layoutContent()
        if !isHidden(container) {
            flushContainer(container)
        } else {
            container.needsCatchUpLayout = true
            if let host = container.tab?.host.hostView, host.superview === container {
                host.needsCatchUpGeometry = true
            }
        }
    }
    static func parkingDidChange(_ container: CEFTabContentView) {
        if isHidden(container) {
            container.leaveCommitAhead()
            container.dropHold(keepingKeyHold: true)
            container.refreshSyncedDrag()
            container.tab?.contentDidDisappear()
            return
        }
        flushContainer(container)
        guard let tab = container.tab, container.window != nil else { return }
        container.refreshSyncedDrag()
        tab.pageThemeDidChange()
        tab.contentDidAppear(in: container)
        container.resumePageHold()
    }
}

extension CEFHostView: ParkingObserver {
    func parkingDidChange() { CEFHiddenDiscipline.flushHost(self) }
}

extension CEFTabContentView: ParkingObserver, RevealPreparable {
    func parkingDidChange() { CEFHiddenDiscipline.parkingDidChange(self) }
    func prepareForReveal(targetRect: CGRect, scale: CGFloat) { CEFHiddenDiscipline.prepareForReveal(self, targetRect: targetRect) }
}
