#if os(iOS)
import SwiftUI
import UIKit

/// The system's top bar layout region and the container's safe frame, both
/// in window coordinates, so the owned bar is placed in one coordinate space.
struct WorkspaceOwnedBarRegionReading: Equatable {
    /// UIKit's top bar region for one control's height.
    let region: CGRect
    /// The container's frame inside its safe area.
    let safeFrame: CGRect

    /// Where the owned bar row sits before placement.
    var rowSpan: WorkspaceOwnedBarRowSpan {
        WorkspaceOwnedBarRowSpan(top: safeFrame.minY, minX: safeFrame.minX, maxX: safeFrame.maxX)
    }
}

/// Reports where the system places a top bar in this view's window, from
/// UIKit's bar layout region (iOS 27.1). SwiftUI has no equivalent geometry
/// query, so a zero-size-content UIKit view reads it from behind the detail.
///
/// Reports `nil` on earlier systems, and when the app is built with an SDK
/// older than iOS 27.2's (UIKit 9127.1.13), whose headers may lack the API.
struct WorkspaceOwnedBarRegionReader: UIViewRepresentable {
    /// The height of the controls the region must hold.
    let extent: CGFloat
    let onChange: @MainActor (WorkspaceOwnedBarRegionReading?) -> Void

    func makeUIView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        return view
    }

    func updateUIView(_ view: ReaderView, context: Context) {
        view.extent = extent
        view.onChange = onChange
        view.setNeedsLayout()
    }

    final class ReaderView: UIView {
        var extent: CGFloat = 0
        var onChange: (@MainActor (WorkspaceOwnedBarRegionReading?) -> Void)?
        private var lastReading: WorkspaceOwnedBarRegionReading??

        override func layoutSubviews() {
            super.layoutSubviews()
            report()
        }

        override func safeAreaInsetsDidChange() {
            super.safeAreaInsetsDidChange()
            setNeedsLayout()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            setNeedsLayout()
        }

        private func report() {
            let reading = window == nil ? nil : currentReading()
            guard lastReading != .some(reading) else { return }
            lastReading = .some(reading)
            // Layout can run inside a SwiftUI update; publish after it.
            let onChange = onChange
            DispatchQueue.main.async {
                onChange?(reading)
            }
        }

        private func currentReading() -> WorkspaceOwnedBarRegionReading? {
            #if canImport(UIKit, _version: 9127.1.13)
            if #available(iOS 27.1, *), extent > 0 {
                let insets = edgeInsets(for: .bar(onEdge: UIRectEdge.top, extent: extent))
                let region = bounds.inset(by: insets)
                guard region.width > 0, region.height > 0 else { return nil }
                return WorkspaceOwnedBarRegionReading(
                    region: convert(region, to: nil),
                    safeFrame: convert(bounds.inset(by: safeAreaInsets), to: nil)
                )
            }
            #endif
            return nil
        }
    }
}
#endif
