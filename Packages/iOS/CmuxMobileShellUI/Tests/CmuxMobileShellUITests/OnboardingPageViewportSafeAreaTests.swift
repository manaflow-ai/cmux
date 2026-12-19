#if os(iOS)
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileShellUI

/// Held sideways, the unfolded iPhone Duo keeps a status strip as a trailing
/// safe area. The onboarding pager must not show the next page there.
@MainActor
@Suite struct OnboardingPageViewportSafeAreaTests {
    @Test func nextPageStaysOutOfATrailingSafeArea() async throws {
        let size = CGSize(width: 951, height: 669)
        let strip: CGFloat = 40
        let host = UIHostingController(rootView: OnboardingPageViewport(
            stage: .agents,
            onNavigate: { _ in }
        ) { _ in
            Color.white
        })
        host.additionalSafeAreaInsets = UIEdgeInsets(top: 0, left: 0, bottom: 0, right: strip)
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        for _ in 0..<20 {
            await Task.yield()
        }
        window.layoutIfNeeded()

        let pager = try #require(Self.pagingScrollView(in: window), "No pager scroll view")
        let visible = Self.visibleRect(of: pager.layer, in: window.layer)
        #expect(visible.width > 0, "The pager is not on screen")
        // Pages are as wide as the safe area, so anything the pager shows past
        // its trailing edge belongs to the next page.
        #expect(
            visible.maxX <= size.width - strip + 0.5,
            "The pager shows \(visible.maxX - (size.width - strip))pt in the trailing safe area"
        )
    }

    /// The pager's frame as seen through every clipping layer above it.
    private static func visibleRect(of layer: CALayer, in root: CALayer) -> CGRect {
        var visible = layer.convert(layer.bounds, to: root)
        var current: CALayer? = layer
        while let clip = current, clip !== root {
            if clip.masksToBounds {
                visible = visible.intersection(clip.convert(clip.bounds, to: root))
            }
            if let mask = clip.mask {
                visible = visible.intersection(clip.convert(mask.frame, to: root))
            }
            current = clip.superlayer
        }
        return visible
    }

    private static func pagingScrollView(in view: UIView) -> UIScrollView? {
        if let scrollView = view as? UIScrollView,
           scrollView.contentSize.width > scrollView.bounds.width + 1 {
            return scrollView
        }
        for subview in view.subviews {
            if let found = pagingScrollView(in: subview) {
                return found
            }
        }
        return nil
    }
}
#endif
