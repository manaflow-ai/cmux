#if os(iOS)
import SwiftUI
import UIKit

public extension View {
    /// Workspaces' pull to refresh (``ListPullToRefresh``, the wheel that stays in the list under
    /// the pull-down search field) on a SwiftUI `List`, so Home's list refreshes exactly as the
    /// Workspaces list does. `nil` leaves the list without one. Put it on the `List` itself, as
    /// `cmuxMobilePullDownSearch`: it finds the screen's list the same way.
    func cmuxMobileListPullToRefresh(_ action: (() async -> Void)?) -> some View {
        background { ListPullToRefreshProbe(action: action) }
    }
}

/// Finds the `List`'s collection view and drives a ``ListPullToRefresh`` on it. A SwiftUI
/// `List` keeps its collection view's delegate, so the call Workspaces' collection makes
/// from its delegate comes from the list's offset (`scrolled`).
struct ListPullToRefreshProbe: UIViewRepresentable {
    let action: (() async -> Void)?

    func makeUIView(context: Context) -> Probe { Probe() }

    func updateUIView(_ uiView: Probe, context: Context) {
        uiView.action = action
        uiView.attachIfNeeded()
    }

    static func dismantleUIView(_ uiView: Probe, coordinator: ()) {
        uiView.detach()
    }

    final class Probe: UIView {
        var action: (() async -> Void)?
        private weak var scrollView: UIScrollView?
        private var control: ListPullToRefresh?
        private var offsetObservation: NSKeyValueObservation?
        /// UI tests' readout (`CMUX_MOBILE_LIST_REFRESH_SECONDS` set): whether it found the list,
        /// the furthest pull, and how many refreshes ran, as this view's accessibility value.
        private let readout = ProcessInfo.processInfo.environment["CMUX_MOBILE_LIST_REFRESH_SECONDS"] != nil
        private var furthest: CGFloat = 0
        private var began = 0

        private func publish() {
            guard readout else { return }
            isAccessibilityElement = true
            accessibilityIdentifier = "list.pullToRefresh.readout"
            accessibilityValue = "attached=\(control != nil) list=\(scrollView.map { Int($0.bounds.height) } ?? 0) furthest=\(Int(furthest)) began=\(began) refreshing=\(control?.isRefreshing == true)"
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            // The list is in the hierarchy one pass after this probe.
            DispatchQueue.main.async { [weak self] in self?.attachIfNeeded() }
        }

        func attachIfNeeded() {
            guard action != nil else { return detach() }
            guard control == nil, window != nil, let controller = owningController(),
                  let scroll = Self.firstCollectionView(in: controller.view) else { return }
            scrollView = scroll
            control = ListPullToRefresh(scrollView: scroll) { [weak self] in
                self?.began += 1
                self?.publish()
                await self?.action?()
                DispatchQueue.main.async { self?.publish() }
            }
            offsetObservation = scroll.observe(\.contentOffset, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.scrolled() }
            }
            publish()
        }

        func detach() {
            offsetObservation?.invalidate()
            offsetObservation = nil
            control?.detach()
            control = nil
            scrollView = nil
        }

        private func scrolled() {
            guard let control, let scrollView else { return }
            if readout, scrollView.isDragging {
                furthest = max(furthest, -(scrollView.contentOffset.y + scrollView.adjustedContentInset.top))
                publish()
            }
            control.scrolled()
        }

        private func owningController() -> UIViewController? {
            var responder: UIResponder? = self
            while let next = responder?.next {
                if let controller = next as? UIViewController { return controller }
                responder = next
            }
            return nil
        }

        private static func firstCollectionView(in view: UIView) -> UICollectionView? {
            for subview in view.subviews {
                if let match = subview as? UICollectionView { return match }
                if let match = firstCollectionView(in: subview) { return match }
            }
            return nil
        }
    }
}
#endif
