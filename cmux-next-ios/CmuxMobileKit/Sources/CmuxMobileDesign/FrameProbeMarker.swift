#if os(iOS)
import SwiftUI
import UIKit

/// Marks a view for the tabs' frame probe (`-cmux-frame-probe`, CmuxTabsKit `TabsKitFrameProbe`):
/// a view filling this one's frame, named `frameprobe.<name>`, that announces itself as it reaches
/// a window. The probe samples where it is drawn every display frame of a transition. Nothing is
/// added without the argument.
public extension View {
    @ViewBuilder func cmuxFrameProbeMarker(_ name: String) -> some View {
        if CmuxFrameProbeMarker.isOn {
            background { CmuxFrameProbeMarker(name: name).allowsHitTesting(false).accessibilityHidden(true) }
        } else {
            self
        }
    }
}

public struct CmuxFrameProbeMarker: UIViewRepresentable {
    /// The notification CmuxTabsKit's probe listens for (`TabsKitFrameProbe.markerNotification`).
    public static let notification = Notification.Name("frameprobe.marker")
    public static let isOn = ProcessInfo.processInfo.arguments.contains("-cmux-frame-probe")

    let name: String

    public func makeUIView(context: Context) -> UIView {
        let view = MarkerView()
        view.isUserInteractionEnabled = false
        view.accessibilityIdentifier = "frameprobe." + name
        return view
    }

    public func updateUIView(_ view: UIView, context: Context) {
        view.accessibilityIdentifier = "frameprobe." + name
    }

    private final class MarkerView: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { NotificationCenter.default.post(name: CmuxFrameProbeMarker.notification, object: self) }
        }
    }
}
#endif
