import AppKit
import Testing
@testable import CmuxRemoteLayerKit

/// 2026-12-15 app campaign (06-browser): the app's view turned `translatesAutoresizingMaskIntoConstraints` off and laid
/// out a toolbar and a web view with constraints to itself. The SDK sized the view by its autoresizing mask, which such
/// a view ignores, so it collapsed to its toolbar at the pane's bottom and the page never showed. The SDK pins it.
@Suite("A view laid out with constraints fills the pane")
@MainActor
struct RemoteLayerConstraintRootTests {
    /// A toolbar strip at the top and content below it, constrained to the view only, as the browser's.
    final class Toolbar: NSView {
        let bar = NSView(), content = NSView()

        override init(frame: NSRect) {
            super.init(frame: frame)
            translatesAutoresizingMaskIntoConstraints = false
            for view in [bar, content] {
                view.translatesAutoresizingMaskIntoConstraints = false
                addSubview(view)
            }
            NSLayoutConstraint.activate([
                bar.leadingAnchor.constraint(equalTo: leadingAnchor), bar.trailingAnchor.constraint(equalTo: trailingAnchor),
                bar.topAnchor.constraint(equalTo: topAnchor), bar.heightAnchor.constraint(equalToConstant: 38),
                content.leadingAnchor.constraint(equalTo: leadingAnchor), content.trailingAnchor.constraint(equalTo: trailingAnchor),
                content.topAnchor.constraint(equalTo: bar.bottomAnchor), content.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
        }

        required init?(coder: NSCoder) { nil }
    }

    @Test("it takes the pane's size, and follows a resize")
    func pinned() throws {
        let view = Toolbar(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        let helper = RemoteLayerHelper(name: "Browser", view: view)
        let stage = try #require(helper.view.superview)
        stage.layoutSubtreeIfNeeded()
        #expect(view.frame == stage.bounds)
        stage.setFrameSize(NSSize(width: 547, height: 962))
        stage.layoutSubtreeIfNeeded()
        #expect(view.frame == stage.bounds)
        #expect(abs(view.content.frame.height - (962 - 38)) < 0.5)
    }

    @Test("a view sized by its mask is left to it")
    func masked() throws {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        let helper = RemoteLayerHelper(name: "Masked", view: view)
        let stage = try #require(helper.view.superview)
        stage.setFrameSize(NSSize(width: 547, height: 962))
        stage.layoutSubtreeIfNeeded()
        #expect(view.translatesAutoresizingMaskIntoConstraints)
        #expect(view.frame == stage.bounds)
    }
}
