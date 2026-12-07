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
}

extension CEFHostView: ParkingObserver {
    func parkingDidChange() { CEFHiddenDiscipline.flushHost(self) }
}

extension CEFTabContentView: ParkingObserver, RevealPreparable {
    func parkingDidChange() {
        if CEFHiddenDiscipline.isHidden(self) {
            leaveCommitAhead()
            dropHold(keepingKeyHold: true)
            refreshSyncedDrag()
            tab?.contentDidDisappear()
        } else {
            CEFHiddenDiscipline.flushContainer(self)
            guard let tab, window != nil else { return }
            refreshSyncedDrag()
            tab.pageThemeDidChange()
            if tab.host.visibleTab !== tab || tab.host.hostView.superview !== self {
                tab.contentDidAppear(in: self)
            }
            resumePageHold()
        }
    }
    func prepareForReveal(targetRect: CGRect, scale: CGFloat) { CEFHiddenDiscipline.prepareForReveal(self, targetRect: targetRect) }
}

extension CEFTab {
    /// Backstop for `setContentVisible(true)`: if the container is already in a window, unhidden,
    /// and unparked, yet the shared `CEFHostView` is not attached (e.g. an unparked prewarmed
    /// workspace or reveal order that missed `viewDidUnhide`), present it now so the page never
    /// stays blank until a tab switch.
    func ensurePresentedIfContainerVisible() {
        guard !isClosed, container.window != nil, !CEFHiddenDiscipline.isHidden(container),
              host.visibleTab !== self || host.hostView.superview !== container else { return }
        CEFHiddenDiscipline.flushContainer(container)
        container.refreshSyncedDrag()
        pageThemeDidChange()
        contentDidAppear(in: container)
        container.resumePageHold()
    }
}
