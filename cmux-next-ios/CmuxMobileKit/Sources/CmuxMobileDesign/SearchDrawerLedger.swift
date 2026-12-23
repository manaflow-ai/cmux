#if os(iOS)
import UIKit

/// UI tests (DEBUG builds launched with `CMUX_MOBILE_SEARCH_LEDGER=1`; nothing otherwise): where a
/// pull-down search list's rows and its search field were drawn, every frame, read as the
/// accessibility value of one element on the window, `search.ledger`:
///
/// `frames=N list=CLASS,CONTENT,HEIGHT notes=NOTE,... trace=MS,ROWS,FIELD,OFFSET,TOP,LIST,DRAWN,PARENT,SAFE,BOTTOM;...`
///
/// - `list`: the watched list's class, its content height and its height now; `notes`: what the tuck did
///   (`tuck`, `tuck.skip.short`: a list too short to hide the field, `tuck.skip.offset`: already scrolled).
///
/// - `MS`: ms since the readout started.
/// - `ROWS`: the window y of the list's content top (its first row or header), as drawn
///   (presentation layers, so an animation's in-between frames count).
/// - `FIELD`: the window y of the search field's bottom, as drawn; -1 with no field.
/// - `OFFSET`, `TOP`: the list's `contentOffset.y` and `adjustedContentInset.top` (the model values).
/// - `LIST`, `DRAWN`, `PARENT`: the window y of the list's frame top (model, then as drawn) and of its
///   superview's top as drawn; `SAFE`: the list's `safeAreaInsets.top`; `BOTTOM`: how far above the
///   window's bottom the list's content can end (the list's own bottom there, plus its bottom inset):
///   at least the keyboard's height while it is up, so no row stays under it.
///
/// Only frames where something moved are kept, the last 240. XCUITest's own reads wait for the app to
/// go idle, so they never see a jump that lasts a third of a second and comes back; this does.
@MainActor
final class SearchDrawerLedger {
    static let isOn: Bool = {
        #if DEBUG
        ProcessInfo.processInfo.environment["CMUX_MOBILE_SEARCH_LEDGER"] == "1"
        #else
        false
        #endif
    }()

    private static var watched: [ObjectIdentifier: SearchDrawerLedger] = [:]

    /// Starts reading `scroll` (and the search field over it) every frame, once per list.
    static func watch(_ scroll: UIScrollView) {
        #if DEBUG
        guard isOn, watched[ObjectIdentifier(scroll)] == nil else { return }
        let ledger = SearchDrawerLedger(scroll)
        watched[ObjectIdentifier(scroll)] = ledger
        current = ledger
        #endif
    }

    /// Notes a step of the pull-down search (the tuck's choice) on the list being read.
    static func note(_ text: String) {
        #if DEBUG
        current?.notes.append(text)
        PullDownSearchTrace.hook?(text)
        #endif
    }

    #if DEBUG
    private static weak var current: SearchDrawerLedger?
    private var notes: [String] = []
    private weak var scroll: UIScrollView?
    private var link: CADisplayLink?
    private let start = CACurrentMediaTime()
    private var frames: [String] = []
    private var count = 0
    private var last: [Int] = []

    private init(_ scroll: UIScrollView) {
        self.scroll = scroll
        let link = CADisplayLink(target: Tick(self), selector: #selector(Tick.tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    fileprivate func frame() {
        guard let scroll, let window = scroll.window else {
            if scroll == nil { link?.invalidate() }
            return
        }
        install(on: window)
        let windowLayer = window.layer.presentation() ?? window.layer
        let listLayer = scroll.layer.presentation() ?? scroll.layer
        // The content's top as drawn: the list's frame top less its drawn bounds origin (the offset).
        let listTop = listLayer.convert(CGPoint(x: 0, y: listLayer.bounds.minY), to: windowLayer).y - listLayer.bounds.minY
        var field = -1
        if let bar = PullDownSearch.searchBar(over: scroll), bar.window != nil {
            let target: UIView = bar.searchTextField
            let layer = target.layer.presentation() ?? target.layer
            if layer.bounds.height > 1 {
                field = Int(layer.convert(CGPoint(x: 0, y: layer.bounds.maxY), to: windowLayer).y.rounded())
            }
        }
        // Where the list itself sits (its frame's top in the window: model, then as drawn), its
        // superview's top as drawn, and the list's safe area top: which of them moved in a jump.
        let modelTop = scroll.convert(CGPoint(x: 0, y: scroll.bounds.minY), to: window).y
        let drawnTop = listLayer.convert(CGPoint(x: 0, y: listLayer.bounds.minY), to: windowLayer).y
        var superTop = -9_999
        if let parent = scroll.superview {
            let layer = parent.layer.presentation() ?? parent.layer
            superTop = Int(layer.convert(CGPoint(x: 0, y: layer.bounds.minY), to: windowLayer).y.rounded())
        }
        let values = [Int(listTop.rounded()), field, Int(scroll.contentOffset.y.rounded()), Int(scroll.adjustedContentInset.top.rounded()),
                      Int(modelTop.rounded()), Int(drawnTop.rounded()), superTop, Int(scroll.safeAreaInsets.top.rounded()),
                      Int((window.bounds.maxY - scroll.convert(scroll.bounds, to: window).maxY + scroll.adjustedContentInset.bottom).rounded())]
        guard values != last else { return }
        last = values
        count += 1
        let ms = Int(((CACurrentMediaTime() - start) * 1_000).rounded())
        frames.append("\(ms),\(values.map(String.init).joined(separator: ","))")
        if frames.count > 240 { frames.removeFirst(frames.count - 240) }
    }

    var readout: String {
        let list = scroll.map { "\(type(of: $0)),\(Int($0.contentSize.height.rounded())),\(Int($0.bounds.height.rounded()))" } ?? "none"
        return "frames=\(count) list=\(list) notes=\(notes.joined(separator: ",")) trace=\(frames.joined(separator: ";"))"
    }

    private func install(on window: UIWindow) {
        guard !window.subviews.contains(where: { $0 is Probe }) else { return }
        window.addSubview(Probe(frame: CGRect(x: 0, y: 0, width: 2, height: 2)))
    }

    /// The readout's element: no touches, nothing drawn.
    private final class Probe: UIView {
        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            isAccessibilityElement = true
            accessibilityIdentifier = "search.ledger"
            accessibilityLabel = "Search ledger"
            accessibilityTraits = .staticText
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        override var accessibilityValue: String? {
            get { SearchDrawerLedger.current?.readout ?? "frames=0 trace=" }
            set {}
        }
    }

    /// A display link's target that does not keep the ledger alive.
    private final class Tick: NSObject {
        weak var owner: SearchDrawerLedger?
        init(_ owner: SearchDrawerLedger) { self.owner = owner }
        @objc func tick(_ link: CADisplayLink) {
            guard let owner else { return link.invalidate() }
            MainActor.assumeIsolated { owner.frame() }
        }
    }
    #endif
}
#if DEBUG
/// DEBUG builds: every step of the pull-down search's tuck (`tuck`, `tuck.wait.rows`, `tuck.rows`, `reveal`), for a list
/// that traces its first frames (`WorkspacesMetalOpenTrace`).
@MainActor
public enum PullDownSearchTrace {
    public static var hook: ((String) -> Void)?
}
#endif
#endif
