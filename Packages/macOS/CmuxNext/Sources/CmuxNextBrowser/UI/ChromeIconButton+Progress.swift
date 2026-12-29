import AppKit

extension ChromeIconButton {
    /// How a running download shows on the Downloads button. Experiment: the default key
    /// `browser.downloadProgressLook` holds `ring` (shipped), `bar` or `fill`; read per update, so a
    /// `defaults write` flips it without a relaunch.
    enum ProgressLook: String {
        case ring, bar, fill
        static var current: ProgressLook {
            ProgressLook(rawValue: UserDefaults.standard.string(forKey: "browser.downloadProgressLook") ?? "") ?? .ring
        }
    }

    func makeRingLayer(in layer: CALayer) -> CAShapeLayer {
        let ring = CAShapeLayer()
        ring.fillColor = nil
        ring.lineWidth = 1.5
        ring.lineCap = .round
        ring.actions = ["strokeEnd": NSNull(), "path": NSNull(), "strokeColor": NSNull(), "hidden": NSNull()]
        layer.addSublayer(ring)
        return ring
    }
}
