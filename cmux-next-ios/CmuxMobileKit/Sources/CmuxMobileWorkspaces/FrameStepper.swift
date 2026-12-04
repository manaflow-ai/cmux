#if os(iOS)
import CmuxTabsKit
import CmuxMobileAgentChat
import CmuxMobileBrowserStream
import CmuxMobileDesign
import CmuxMobileLinkFFI
import CmuxMobileModel
import CmuxMobileScreenSharing
import Observation
import QuartzCore
import OSLog
import SwiftUI
import UIKit

/// Calls `step` once per display frame until it returns false.
@MainActor
final class FrameStepper: NSObject {
    private var link: CADisplayLink?
    private let step: @MainActor () -> Bool

    init(step: @escaping @MainActor () -> Bool) {
        self.step = step
    }

    func start() {
        guard link == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(frame))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    @objc private func frame() {
        if !step() { stop() }
    }
}
#endif
