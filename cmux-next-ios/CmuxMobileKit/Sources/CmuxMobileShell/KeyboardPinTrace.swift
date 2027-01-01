#if DEBUG && os(iOS)
import CmuxMobileSupport
import GameController
import QuartzCore
import UIKit

/// `-cmux-mobile-kbd-pin-trace`: one line per display frame to
/// `Documents/kbd-pin-trace.txt` with the keyboard and the focused composer
/// field as drawn (presentation layers), for every composer in the app (Chief,
/// agent chat, terminal), plus a line per keyboard notification
/// (verify/keyboard-pin.md, `verify/scripts/kbd_pin_trace.py`).
///
/// It never changes a view, a responder or a layout of the app. UI tests read
/// the latest frame from `probe`, a 1 pt label in the key window that takes no
/// touches (ComposerKeyboardPinUITests).
@MainActor
final class KeyboardPinTrace: NSObject {
    static let flag = "-cmux-mobile-kbd-pin-trace"
    /// The composers' text fields, in the order a tie is broken.
    static let fieldIDs = ["conversation.composer.text", "terminal.composer.field", "chat.composer.field"]

    private static var shared: KeyboardPinTrace?
    private var link: CADisplayLink?
    private let handle: FileHandle?
    private let probe = UILabel(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
    private let start = CACurrentMediaTime()

    static func startIfRequested() {
        guard shared == nil, CommandLine.arguments.contains(flag) else { return }
        shared = KeyboardPinTrace()
    }

    /// A demo's step (`demo=<label>` on the probe and a line in the file).
    static func note(_ label: String) {
        guard let shared else { return }
        shared.demo = label
        shared.fieldRest.counting = true
        shared.write(String(format: "t=%.4f demo=%@", CACurrentMediaTime() - shared.start, label))
    }

    /// The navigation screen whose composer field last held the keyboard (`composerPageReading`).
    private weak var composerPage: UIViewController?

    /// ComposerBackSwipeUITests: the screen whose composer last held the keyboard, as drawn, while it
    /// is in the window, even once its field lets the keyboard go: `cpx=<its x> cpw=<its width>
    /// cpop=<0 no transition, 1 one, 2 an interactive one> cfn=<its composer fields drawn on screen>
    /// cf=<the first one's frame>` (`cpx=-` without one). A back swipe slides the screen; its
    /// composer moves with it, by the same x and at the same y.
    private func composerPageReading(in window: UIWindow) -> String {
        guard let page = composerPage, let view = page.viewIfLoaded, view.window === window else { return "cpx=-" }
        let drawn = MobileKeyboardProbe().onScreen(view, in: window)
        let coordinator = page.navigationController?.transitionCoordinator
        let fields = Self.drawnComposerFields(under: view, in: window)
        let first = fields.first.map { String(format: "%.2f,%.2f,%.2f,%.2f", $0.minX, $0.minY, $0.width, $0.height) } ?? "-"
        return String(format: "cpx=%.2f cpw=%.1f cpop=%d cfn=%d cf=%@", drawn.minX, drawn.width,
                      coordinator == nil ? 0 : (coordinator?.isInteractive == true ? 2 : 1), fields.count, first)
    }

    /// The navigation controller's screen `view` is on.
    static func navigationPage(of view: UIView) -> UIViewController? {
        var responder: UIResponder? = view
        while let current = responder {
            if let controller = current as? UIViewController, controller.parent is UINavigationController { return controller }
            responder = current.next
        }
        return nil
    }

    /// The composer fields under `root` drawn inside `window` (not hidden or clear on the way down), as drawn.
    static func drawnComposerFields(under root: UIView, in window: UIWindow) -> [CGRect] {
        var found: [CGRect] = []
        func walk(_ view: UIView) {
            guard !view.isHidden, (view.layer.presentation() ?? view.layer).opacity > 0.01 else { return }
            if let id = view.accessibilityIdentifier, fieldIDs.contains(id) {
                let rect = MobileKeyboardProbe().onScreen(view, in: window)
                if rect.width > 1, rect.height > 1, rect.intersects(window.bounds) { found.append(rect) }
            }
            for sub in view.subviews { walk(sub) }
        }
        walk(root)
        return found
    }

    /// The trace file. A UI test on the simulator reads it from the path in
    /// the probe's `file=` (KeyboardToggleInterruptUITests prints it).
    static let traceURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("kbd-pin-trace.txt")

    private var demo = "-"
    /// The last keyboard notifications, `name@t:dur/inherited/endY`.
    private var events: [String] = []
    /// The field's bottom edge as drawn, per frame: `jumps` counts frames
    /// where it moved without an animation (KeyboardToggleInterruptUITests).
    private var fieldSteps = FieldStepMeter()
    /// Where the keyboard notifications since the last frame said the keyboard ends. A keyboard
    /// read at one of them is its placeholder, which reports its end frame before its animation
    /// attaches: `FieldStepMeter` takes the keyboard there from its neighbours instead.
    private var announcedEnds: [CGFloat] = []
    /// The field's bottom edge against where it rests with no keyboard: `fbl` counts the frames
    /// since a demo's first step that drew it lower (KeyboardToggleInterruptUITests: a reversed
    /// show drew it off the screen for a few frames).
    private var fieldRest = FieldRestMeter()
    /// The content at the composer's top edge against that edge, per frame:
    /// `breaks` counts frames where the composer moved and the content did
    /// not move with it (`ChatBottomPin`, ChatBottomPinUITests).
    private var pin = ChatBottomPinMeter()
    /// The newest row on screen against its page while a chat opens: `moves` counts frames where
    /// it moved with nothing the reader did moving it (`ChatOpenStillMeter`, ChatOpenStillUITests).
    private var opening = ChatOpenStillMeter()
    /// The same rule for every frame a chat shows, not only its opening (I58: "the gui ui shakes
    /// near the bottom").
    private var resting = ChatOpenStillMeter(window: .infinity)
    /// The transcript's own follow and jump motion, frame by frame (I57: a jump that snaps; I58: a
    /// follow step too large for a frame).
    private var followSteps = ChatFollowStepMeter()
    /// The transcript the last frame measured, the keyboard's top and the composer's top then.
    private var shownTranscript: ObjectIdentifier?
    private var lastKeyboardTop: CGFloat?
    private var lastComposerTop: CGFloat?
    /// The vertical scroll indicator against the chrome over its scroll view and the composer under
    /// it (`ScrollIndicatorEdges`, ComposerScrollIndicatorUITests), since that scroll view showed.
    private var indicatorMeter = ScrollIndicatorEdgeMeter()
    private var meteredScroll: ObjectIdentifier?
    /// Each send's frames from the tap on: the person's message no later than "Working", no empty
    /// transcript, the send button inside the composer, no jump of the older turns, no keyboard
    /// gone in one frame (`ChatSendTransitionMeter`, ChatSendTransitionFramesUITests).
    private var sendMeter = ChatSendTransitionMeter()
    /// The send the meter judges: the transcript it was sent in and its number there.
    private var meteredSend: (transcript: ObjectIdentifier, serial: Int)?
    /// `-cmux-mobile-scroll-indicator-probe`: the indicator flashes on each frame where its track or
    /// the content moved, so UIKit lays the thumb out at the new place (a faded thumb keeps that
    /// frame) and recordings show it. Never on a still screen: a thumb flashed every frame kept the
    /// app from going idle, and each XCUITest query waited for it.
    private let flashesIndicators = CommandLine.arguments.contains(KeyboardPinTrace.scrollIndicatorFlag)
    /// What the last flash saw: the edges, the insets, the offset and the content's height.
    private var flashedState: [CGFloat] = []
    static let scrollIndicatorFlag = "-cmux-mobile-scroll-indicator-probe"

    private override init() {
        let url = Self.traceURL
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try? FileHandle(forWritingTo: url)
        super.init()
        probe.isUserInteractionEnabled = false
        probe.alpha = 0.02
        probe.isAccessibilityElement = true
        probe.accessibilityIdentifier = "debug.kbd-pin"
        probe.accessibilityLabel = "keyboard pin probe"
        let center = NotificationCenter.default
        for (name, label) in Self.keyboardNotifications {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let event = KeyboardEvent(note.userInfo ?? [:])
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // The keyboard's own animation, which a nested layout pass inherits.
                    let inherited = UIView.inheritedAnimationDuration
                    self.events.append(String(format: "%@@%.2f:%.2f/%.2f/%.0f", label, CACurrentMediaTime() - self.start, event.duration, inherited, event.end.minY))
                    if self.events.count > 24 { self.events.removeFirst(self.events.count - 24) }
                    if label.hasPrefix("will"), event.duration > 0 { self.announcedEnds.append(event.end.minY) }
                    self.write(String(format: "t=%.4f ", CACurrentMediaTime() - self.start)
                               + KeyboardPinTrace.keyboardLine(label, event, inherited: inherited, window: KeyboardPinTrace.keyWindow))
                }
            }
        }
        ChatMotionLog.sink = { [weak self] line in
            guard let self else { return }
            self.write(String(format: "t=%.4f ev=chat ", CACurrentMediaTime() - self.start) + line)
        }
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    /// A failed write (a full disk) drops the line: `write(_:)` of `FileHandle` raises an
    /// Objective-C exception there and took the app down mid-test.
    private func write(_ line: String) {
        try? handle?.write(contentsOf: Data((line + "\n").utf8))
    }

    static var keyWindow: UIWindow? {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first { $0.isKeyWindow }
    }

    /// The keyboard notifications a trace logs, and their names in the file.
    static let keyboardNotifications: [(Notification.Name, String)] = [
        (UIResponder.keyboardWillShowNotification, "willShow"),
        (UIResponder.keyboardDidShowNotification, "didShow"),
        (UIResponder.keyboardWillHideNotification, "willHide"),
        (UIResponder.keyboardDidHideNotification, "didHide"),
        (UIResponder.keyboardWillChangeFrameNotification, "willChange"),
        (UIResponder.keyboardDidChangeFrameNotification, "didChange"),
    ]

    /// What a keyboard notification carries, read where it arrives.
    struct KeyboardEvent: Sendable {
        let end: CGRect
        let duration: Double
        let curve: Int
        let local: Bool

        init(_ info: [AnyHashable: Any]) {
            end = (info[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue ?? .zero
            duration = (info[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0
            curve = (info[UIResponder.keyboardAnimationCurveUserInfoKey] as? Int) ?? -1
            local = (info[UIResponder.keyboardIsLocalUserInfoKey] as? Bool) ?? true
        }
    }

    /// A keyboard notification's line after its time: `ev=<label> end=<x,y,w,h> dur= curve= local=
    /// inh=<the animation a nested layout pass inherits>`, and where `window` sits in the screen's
    /// and the scene's coordinate spaces (an iPhone app on an iPad).
    static func keyboardLine(_ label: String, _ event: KeyboardEvent, inherited: Double, window: UIWindow?) -> String {
        var place = ""
        if let window {
            let inScreen = window.convert(window.bounds, to: window.screen.coordinateSpace)
            let screen = window.screen.bounds
            place = String(format: " winscreen=%.1f,%.1f,%.1f,%.1f screen=%.0fx%.0f",
                           inScreen.minX, inScreen.minY, inScreen.width, inScreen.height, screen.width, screen.height)
        }
        let end = event.end
        return String(format: "ev=%@ end=%.1f,%.1f,%.1f,%.1f dur=%.3f curve=%d local=%d inh=%.3f",
                      label, end.minX, end.minY, end.width, end.height, event.duration, event.curve, event.local ? 1 : 0, inherited) + place
    }

    @objc private func tick(_ link: CADisplayLink) {
        defer { announcedEnds.removeAll(keepingCapacity: true) }
        guard let window = Self.keyWindow else { return }
        if probe.window !== window { window.addSubview(probe) }
        var parts = [String(format: "t=%.4f", link.targetTimestamp - start)]
        parts.append(String(format: "win=%.0fx%.0f", window.bounds.width, window.bounds.height))
        parts.append("orient=\(window.windowScene?.effectiveGeometry.interfaceOrientation.rawValue ?? 0)")
        parts.append("hw=\(GCKeyboard.coalesced == nil ? 0 : 1)")
        if let keyboard = Self.keyboardRect(in: window) {
            parts.append(String(format: "kb=%.2f kbx=%.1f kbw=%.1f kbh=%.1f", keyboard.minY, keyboard.minX, keyboard.width, keyboard.height))
        } else {
            parts.append("kb=-")
        }
        if let field = Self.composerField(in: window) {
            let rect = MobileKeyboardProbe().onScreen(field, in: window)
            parts.append(String(format: "field=%@ fy=%.2f fb=%.2f fx=%.1f fw=%.1f fr=%d",
                                field.accessibilityIdentifier ?? "?", rect.minY, rect.maxY, rect.minX, rect.width,
                                field.isFirstResponder ? 1 : 0))
            parts.append(Self.caretReading(field, in: window))
            // Timed when read: a late callback still carries its frame's timestamp.
            let drawnKeyboard = Self.keyboardRect(in: window)
            let keyboardTop = drawnKeyboard?.minY ?? window.bounds.maxY
            let placeholder = announcedEnds.contains { abs($0 - keyboardTop) <= 0.5 }
            // A keyboard read at a notified end frame (ComposerPullDownFramesUITests skips it).
            parts.append("kbp=\(placeholder ? 1 : 0)")
            // A composer pull's keyboard top (the finger plus the dismiss padding): UIKit moves neither the
            // placeholder nor the layout guide during an interactive dismissal on iOS 27.
            if let pullTop = MobileComposerPull.active?.keyboardTopUnderFinger {
                parts.append(String(format: "pull=%.2f", pullTop))
            }
            if field.isFirstResponder, let page = Self.navigationPage(of: field) { composerPage = page }
            fieldSteps.add(time: CACurrentMediaTime() - start, frame: link.targetTimestamp - start,
                           bottom: rect.maxY, keyboardTop: placeholder ? nil : keyboardTop)
            fieldRest.add(bottom: rect.maxY, keyboardDrawn: drawnKeyboard != nil,
                          floor: window.bounds.maxY - window.safeAreaInsets.bottom)
            if let guide = Self.keyboardGuide(above: field) {
                let frame = guide.owningView.map { window.convert(guide.layoutFrame, from: $0) } ?? .zero
                parts.append(String(format: "kg=%.2f kgh=%.1f", frame.minY, frame.height))
            }
            if let dock = Self.dockGuide(above: field) {
                let frame = dock.owningView.map { window.convert(dock.layoutFrame, from: $0) } ?? .zero
                parts.append(String(format: "dg=%.2f", frame.minY))
                if let owner = dock.owningView {
                    // The dock's view as laid out (what the dock measures the keyboard against) and
                    // as drawn (a sheet still moving under a presentation).
                    let laid = owner.convert(owner.bounds, to: window)
                    let drawn = MobileKeyboardProbe().onScreen(owner, in: window)
                    parts.append(String(format: "dv=%.2f,%.2f dvd=%.2f,%.2f", laid.minY, laid.maxY, drawn.minY, drawn.maxY))
                }
            }
            if let scroll = Self.content(behind: field, in: window) {
                let frame = MobileKeyboardProbe().onScreen(scroll, in: window)
                let bounds = (scroll.layer.presentation() ?? scroll.layer).bounds
                // The content's bottom edge on screen.
                let bottom = frame.minY + scroll.contentSize.height - bounds.minY
                parts.append(String(format: "cb=%.2f off=%.2f inb=%.2f trk=%d", bottom, bounds.minY, scroll.contentInset.bottom, scroll.isTracking ? 1 : 0))
            }
        } else {
            parts.append("field=-")
        }
        parts.append(composerPageReading(in: window))
        // ChatBottomPin: the composer's top edge and the content's y at it, as drawn.
        let found = Self.pinSource(in: window)
        let composerTop = found.flatMap { $0.source.chatPinComposerTop(in: window) }
        var pinnedContentY: CGFloat?
        if let found, let composerTop {
            let transcript = found.transcript
            let frame = MobileKeyboardProbe().onScreen(transcript, in: window)
            let offset = (transcript.layer.presentation() ?? transcript.layer).bounds.minY
            let contentY = ChatBottomPin.contentY(composerTop: composerTop, scrollTop: frame.minY, offset: offset)
            pinnedContentY = contentY
            // The reader's own scroll: the finger, and the momentum it left.
            pin.add(composerTop: composerTop, contentY: contentY, fingerDriving: transcript.isTracking || transcript.isDecelerating)
            parts.append(String(format: "ct=%.2f ca=%.2f ptrk=%d pdec=%d", composerTop, contentY, transcript.isTracking ? 1 : 0,
                                transcript.isDecelerating ? 1 : 0))
            if let row = found.source.chatPinRowTop(in: window) {
                parts.append(String(format: "rt=%.2f", row))
            }
            // A transcript drag over the keyboard: the finger and the dismiss padding, whose sum is where UIKit
            // draws the keyboard's top edge once it is below the docked one (TranscriptPullDownFramesUITests).
            if transcript.isTracking, let guide = Self.keyboardGuide(above: transcript) {
                parts.append(String(format: "fin=%.2f pad=%.2f", transcript.panGestureRecognizer.location(in: window).y,
                                    guide.keyboardDismissPadding))
            }
        } else {
            parts.append("ct=-")
        }
        // ChatOpenStillMeter: the newest row drawn, in its page's own coordinates, while a chat opens.
        let keyboardTop = Self.keyboardRect(in: window)?.minY ?? window.bounds.maxY
        if let found {
            let transcript = found.transcript
            let id = ObjectIdentifier(transcript)
            if shownTranscript != id {
                shownTranscript = id
                opening.open(at: CACurrentMediaTime() - start)
                resting.open(at: CACurrentMediaTime() - start)
                write(String(format: "t=%.4f ev=open transcript=%@", CACurrentMediaTime() - start,
                             String(describing: type(of: transcript))))
            }
            let reading = Self.newestRow(of: transcript, page: found.page, in: window)
            let keyboardStill = lastKeyboardTop.map { abs($0 - keyboardTop) <= 0.5 } ?? true
            // A composer that appears or goes moves nothing; one that moves carries the transcript.
            var composerStill = true
            if let was = lastComposerTop, let now = composerTop { composerStill = abs(was - now) <= 0.5 }
            // The transcript's own follow or jump moves the rows on purpose: judged by `followSteps`.
            let motion = found.source.chatPinMotion
            let still = keyboardStill && composerStill && !transcript.isTracking && !transcript.isDecelerating && motion == .none
            let now = CACurrentMediaTime() - start
            // Where the reader sees the rows: at the composer's edge, so the keyboard carrying them is not the follow.
            followSteps.add(time: now, motion: motion, offset: pinnedContentY ?? (transcript.layer.presentation() ?? transcript.layer).bounds.minY)
            opening.add(time: now, row: reading?.row, y: reading?.y, content: transcript.contentSize.height, still: still)
            resting.add(time: now, row: reading?.row, y: reading?.y, content: transcript.contentSize.height, still: still)
            let layer = transcript.layer
            let model: CGRect = layer.bounds
            let drawn: CGRect = (layer.presentation() ?? layer).bounds
            let row: Int = reading?.row ?? -1
            let rowY: CGFloat = reading?.y ?? -1
            let pageTop: CGFloat = reading?.pageTop ?? -1
            let pageScale: CGFloat = reading?.scale ?? -1
            let stillFlag: Int = still ? 1 : 0
            let contentHeight: CGFloat = transcript.contentSize.height
            parts.append(String(format: "ri=%d ry=%.2f pgy=%.2f pgs=%.4f", row, rowY, pageTop, pageScale))
            parts.append(String(format: "moff=%.2f doff=%.2f bh=%.2f mbh=%.2f cs=%.2f ib=%.2f still=%d",
                                model.minY, drawn.minY, drawn.height, model.height, contentHeight,
                                transcript.contentInset.bottom, stillFlag))
            parts.append("anim=" + Self.animationKeys(transcript: transcript, page: found.page, cell: reading?.cell))
            parts.append("fm=\(motion.rawValue)")
            if let reading = (found.source as? any ChatSendTransitionSource)?.chatSendTransition(in: window) {
                parts.append(sendReading(reading, transcript: id, keyboardTop: keyboardTop, in: window))
            }
        } else if shownTranscript != nil {
            shownTranscript = nil
            opening.close()
            resting.close()
        }
        lastKeyboardTop = keyboardTop
        lastComposerTop = composerTop
        parts.append(indicatorReading(in: window))
        let line = parts.joined(separator: " ")
        // Built in parts: one array literal of all of them took the type checker past its limit.
        let openingLog: String = opening.log.isEmpty ? "-" : opening.log.joined(separator: ",")
        let openingParts: [String] = [
            "os=\(opening.opens)", "osf=\(opening.frames)", "osm=\(opening.moves)",
            String(format: "osmax=%.2f ostravel=%.2f", opening.largest, opening.travel),
            "oslog=" + openingLog,
        ]
        let restingLog: String = resting.log.isEmpty ? "-" : resting.log.joined(separator: ",")
        let restingParts: [String] = [
            "rsf=\(resting.frames)", "rsm=\(resting.moves)",
            String(format: "rsmax=%.2f", resting.largest),
            "rslog=" + restingLog,
        ]
        let followLog: String = followSteps.log.isEmpty ? "-" : followSteps.log.joined(separator: ",")
        let followParts: [String] = [
            "fsj=\(followSteps.jumps)", "fsjf=\(followSteps.jumpFrames)",
            String(format: "fsjmax=%.1f", followSteps.jumpLargest),
            "fsf=\(followSteps.followFrames)", String(format: "fsfmax=%.1f", followSteps.followLargest),
            "fss=\(followSteps.snaps)", "fslog=" + followLog,
        ]
        let filePath: String = Self.traceURL.path.replacingOccurrences(of: " ", with: "%20")
        let jumpLog: String = fieldSteps.log.isEmpty ? "-" : fieldSteps.log.joined(separator: ",")
        let eventLog: String = events.isEmpty ? "-" : events.joined(separator: ",")
        let summary: String = [
            "fj=\(fieldSteps.jumps)",
            String(format: "fjmax=%.1f", fieldSteps.largestJump),
            String(format: "fbrest=%.1f fbmax=%.1f", fieldRest.rest ?? -1, fieldRest.lowest ?? -1),
            "fbl=\(fieldRest.framesBelow)",
            "pb=\(pin.breaks)", "pbf=\(pin.frames)",
            String(format: "pbmax=%.2f pbdrift=%.2f", pin.largest, pin.drift),
            openingParts.joined(separator: " "),
            restingParts.joined(separator: " "),
            followParts.joined(separator: " "),
            indicatorMeter.summary,
            sendMeter.summary,
            "strm=\(UIAccessibility.isReduceMotionEnabled ? 1 : 0)",
            "demo=\(demo)",
            "file=" + filePath,
            "fjlog=" + jumpLog,
            "evlog=" + eventLog,
        ].joined(separator: " ")
        probe.accessibilityValue = line + " " + summary
        write(line)
    }

    /// One frame of the send that started a turn last, handed to `sendMeter` while it is judged
    /// (`ChatSendTransitionMeter.window`), and its line: `sn=<send> sft=<seconds since the tap>
    /// sm=<message shown> sw=<"Working" shown> so=<older turns shown> soy=<an older row's top>
    /// sbtn=<the send button's frame> scard=<the composer card's frame>` (`-` for none).
    private func sendReading(_ reading: ChatSendTransitionReading, transcript: ObjectIdentifier, keyboardTop: CGFloat,
                             in window: UIWindow) -> String {
        if meteredSend?.transcript != transcript || meteredSend?.serial != reading.serial {
            meteredSend = (transcript, reading.serial)
            sendMeter.begin(hadTurns: reading.hadTurns)
        }
        let time = CACurrentMediaTime() - reading.sentAt
        guard time <= ChatSendTransitionMeter.window + 0.1 else { return "sn=\(reading.serial) sft=-" }
        let marks = Self.sendMarks(in: window)
        // A button drawn outside every card is the one judged; else the first with its card.
        var button: CGRect?
        var card: CGRect?
        for candidate in marks.buttons {
            let holder = marks.cards.first { $0.insetBy(dx: -ChatSendTransitionMeter.buttonTolerance, dy: -ChatSendTransitionMeter.buttonTolerance).contains(candidate) }
            if holder == nil || button == nil {
                button = candidate
                card = holder ?? marks.cards.min { abs($0.midY - candidate.midY) < abs($1.midY - candidate.midY) }
            }
            if holder == nil { break }
        }
        sendMeter.add(ChatSendTransitionMeter.Frame(time: time, messageShown: reading.messageShown, workingShown: reading.workingShown,
                                                    olderShown: reading.olderShown, sendButton: button, composer: card ?? marks.cards.first,
                                                    olderRowY: reading.olderRowY, keyboardTop: keyboardTop))
        func text(_ rect: CGRect?) -> String {
            rect.map { String(format: "%.1f,%.1f,%.1f,%.1f", $0.minX, $0.minY, $0.width, $0.height) } ?? "-"
        }
        return String(format: "sn=%d sft=%.4f sm=%d sw=%d so=%d soy=%@ sbtn=%@ scard=%@", reading.serial, time,
                      reading.messageShown ? 1 : 0, reading.workingShown ? 1 : 0, reading.olderShown ? 1 : 0,
                      reading.olderRowY.map { String(format: "%.2f", $0) } ?? "-", text(button), text(card ?? marks.cards.first))
    }

    /// The composer's marked views as drawn in `window` (`ChatSendTransitionMark`): the send (or
    /// stop) buttons and the cards one can see, each in window coordinates. A page beside the one
    /// shown keeps its composer laid out off screen: only what is drawn inside the window counts.
    static func sendMarks(in window: UIWindow) -> (buttons: [CGRect], cards: [CGRect]) {
        var buttons: [CGRect] = []
        var cards: [CGRect] = []
        let probe = MobileKeyboardProbe()
        func walk(_ view: UIView) {
            guard !view.isHidden else { return }
            if let id = view.accessibilityIdentifier, id == ChatSendTransitionMark.sendButton || id == ChatSendTransitionMark.card {
                let rect = probe.onScreen(view, in: window)
                if rect.width > 1, rect.height > 1, window.bounds.contains(CGPoint(x: rect.midX, y: min(rect.midY, window.bounds.maxY - 1))),
                   ChatSendTransitionMark.drawnOpacity(of: view) > 0.05 {
                    if id == ChatSendTransitionMark.sendButton { buttons.append(rect) } else { cards.append(rect) }
                }
                return
            }
            for sub in view.subviews { walk(sub) }
        }
        walk(window)
        return (buttons, cards)
    }

    /// The vertical scroll indicator of the surface on screen (`ScrollIndicatorEdgesSource`), as
    /// drawn: `ith=<thumb top>,<thumb bottom>,<opacity>` (`-` when UIKit drew none), the edges it
    /// should run between `ie=<chrome bottom>,<composer top>`, where the content rests
    /// (`iat=top|bottom|mid|short`), and what sets the track: the insets
    /// (`ivi=<top>,<bottom>`), whether UIKit adds the safe area (`iaa`), the scroll view's safe
    /// area (`isa=<top>,<bottom>`) and frame on screen (`isf=<top>,<bottom>`).
    private func indicatorReading(in window: UIWindow) -> String {
        guard let found = Self.indicatorSource(in: window), let edges = found.source.indicatorEdges(in: window) else {
            return "ith=- ie=-"
        }
        let scroll = found.scroll
        let id = ObjectIdentifier(scroll)
        if meteredScroll != id {
            meteredScroll = id
            indicatorMeter = ScrollIndicatorEdgeMeter()
        }
        let probe = MobileKeyboardProbe()
        if flashesIndicators {
            let vi = scroll.verticalScrollIndicatorInsets
            let state = [edges.chromeBottom, edges.composerTop, vi.top, vi.bottom, scroll.contentOffset.y,
                         scroll.contentSize.height, scroll.bounds.height].map { ($0 * 2).rounded() / 2 }
            if state != flashedState {
                flashedState = state
                scroll.flashScrollIndicators()
            }
        }
        let frame = probe.onScreen(scroll, in: window)
        let inset = scroll.adjustedContentInset
        let y = scroll.contentOffset.y
        let scrolls = scroll.contentSize.height + inset.top + inset.bottom > scroll.bounds.height + 1
        let atTop = scrolls && abs(y + inset.top) <= 0.5
        let atBottom = scrolls && abs(y - (scroll.contentSize.height + inset.bottom - scroll.bounds.height)) <= 0.5
        var parts: [String] = []
        if let thumb = Self.verticalIndicator(of: scroll) {
            let rect = probe.onScreen(thumb, in: window)
            let opacity = (thumb.layer.presentation() ?? thumb.layer).opacity
            parts.append(String(format: "ith=%.2f,%.2f,%.2f", rect.minY, rect.maxY, opacity))
            // Judged while it shows: a faded thumb is not laid out again until the next flash.
            if scrolls, opacity > 0.01, rect.height > 1 {
                indicatorMeter.add(time: CACurrentMediaTime() - start, thumbMinY: rect.minY, thumbMaxY: rect.maxY,
                                   chromeBottom: edges.chromeBottom, composerTop: edges.composerTop,
                                   atTop: atTop, atBottom: atBottom)
            }
        } else {
            parts.append("ith=-")
        }
        let vi = scroll.verticalScrollIndicatorInsets
        let safe = scroll.safeAreaInsets
        parts.append(String(format: "ie=%.2f,%.2f iat=%@ ivi=%.2f,%.2f iaa=%d isa=%.1f,%.1f isf=%.2f,%.2f",
                            edges.chromeBottom, edges.composerTop,
                            !scrolls ? "short" : atBottom ? "bottom" : atTop ? "top" : "mid",
                            vi.top, vi.bottom, scroll.automaticallyAdjustsScrollIndicatorInsets ? 1 : 0,
                            safe.top, safe.bottom, frame.minY, frame.maxY))
        return parts.joined(separator: " ")
    }

    /// The surface whose indicator the probe measures: the one whose scroll view shows the most of
    /// itself in the window (a workspace's tab pages keep their neighbours laid out beside it).
    static func indicatorSource(in window: UIWindow) -> (source: any ScrollIndicatorEdgesSource, scroll: UIScrollView)? {
        var best: (source: any ScrollIndicatorEdgesSource, scroll: UIScrollView)?
        var bestArea: CGFloat = 0
        func walk(_ view: UIView) {
            guard !view.isHidden, view.alpha > 0.01 else { return }
            if let source = view.next as? any ScrollIndicatorEdgesSource, let scroll = source.indicatorScrollView,
               scroll.window === window {
                let visible = MobileKeyboardProbe().onScreen(scroll, in: window).intersection(window.bounds)
                let area = visible.isNull ? 0 : visible.width * visible.height
                if area > bestArea {
                    best = (source, scroll)
                    bestArea = area
                }
            }
            for sub in view.subviews { walk(sub) }
        }
        walk(window)
        return best
    }

    /// The vertical scroll indicator drawn in `scroll`: UIKit's (a private subview, or one level
    /// down in a container of UIKit's) or the app's own where a surface draws one (Chief's
    /// transcript, `ConversationScrollIndicatorBar`); nil when none. A scroll view can hold both,
    /// one of them hidden: the one in use is read.
    static func verticalIndicator(of scroll: UIScrollView) -> UIView? {
        func isVertical(_ view: UIView) -> Bool {
            NSStringFromClass(type(of: view)).contains("ScrollIndicator") && view.bounds.height > view.bounds.width
        }
        let direct = scroll.subviews.filter(isVertical)
        if let shown = direct.last(where: { !$0.isHidden }) ?? direct.last { return shown }
        for sub in scroll.subviews where !(sub is UICollectionViewCell) && NSStringFromClass(type(of: sub)).hasPrefix("_") {
            if let nested = sub.subviews.last(where: isVertical) { return nested }
        }
        return nil
    }

    /// Chief's caret and the field it shows in, as drawn (ChiefComposerCaretUITests; Aziz,
    /// 2026-12-06: "the cursor for the text I'm writing ... gets focused above the single line I'm
    /// looking at outside visible bounds"). On screen, in points: `cr=<top>,<bottom>,<x>,<opacity>`
    /// UIKit's drawn cursor (`cr=-` when it draws none; `crn=` cursor views in the window, `crk=` the
    /// one's class and `crp=` its superview's), `crm=<top>,<bottom>,<x>` the caret rect
    /// UIKit gives for the selection's end, `vis=<top>,<bottom>` the text's visible region (the text
    /// view's bounds within the field's glass), `gl=<top>,<bottom>` the glass, then the text view's
    /// `tvo=` content offset, `tvc=` content height, `tvh=` bounds height and `tvs=` scrolling, the
    /// selection `sel=<location>,<length>`, the text's UTF-16 length `tl=`, the laid-out lines `ln=`
    /// (the empty line after a final newline counts), `lp=<line height>,<leading>`, and
    /// `cv=<top>,<bottom>` the composer the glass sits in and `cc=<top>,<bottom>` the view that holds
    /// it. Only for a TextKit 1 field (Chief's): reading `layoutManager` turns a TextKit 2 view into
    /// TextKit 1. `cursors` are UIKit's cursor views in the window (``cursorViews(in:)``), found
    /// again when not given.
    static func caretReading(_ field: UIView, in window: UIWindow, cursors given: [UIView]? = nil) -> String {
        guard let text = field as? UITextView, text.textLayoutManager == nil else { return "cr=- crm=-" }
        let probe = MobileKeyboardProbe()
        let visible = probe.onScreen(text, in: window)
        var glass: UIView? = text.superview
        while let current = glass, !(current is UIVisualEffectView) { glass = current.superview }
        let glassRect = glass.map { probe.onScreen($0, in: window) } ?? visible
        let shown = visible.intersection(glassRect)
        var parts: [String] = []
        // UIKit's cursor view, wherever its selection display put it in the window (the text view,
        // or a container beside it): the one nearest the text view.
        let cursors = given ?? cursorViews(in: window)
        let cursor = cursors.first { $0.isDescendant(of: text) } ?? cursors.first { glass.map($0.isDescendant(of:)) ?? false }
            ?? cursors.min { abs(probe.onScreen($0, in: window).midY - visible.midY) < abs(probe.onScreen($1, in: window).midY - visible.midY) }
        if let cursor {
            let rect = probe.onScreen(cursor, in: window)
            let opacity = (cursor.layer.presentation() ?? cursor.layer).opacity
            parts.append(String(format: "cr=%.2f,%.2f,%.2f,%.2f crn=%d crk=%@ crp=%@", rect.minY, rect.maxY, rect.minX, opacity, cursors.count,
                                NSStringFromClass(type(of: cursor)), cursor.superview.map { NSStringFromClass(type(of: $0)) } ?? "-"))
        } else {
            parts.append("cr=- crn=0")
        }
        if let range = text.selectedTextRange {
            let rect = Self.onScreen(text.caretRect(for: range.end), of: text, in: window)
            parts.append(String(format: "crm=%.2f,%.2f,%.2f", rect.minY, rect.maxY, rect.minX))
        } else {
            parts.append("crm=-")
        }
        let manager = text.layoutManager
        var lines = 0
        manager.enumerateLineFragments(forGlyphRange: manager.glyphRange(for: text.textContainer)) { _, _, _, _, _ in lines += 1 }
        if !manager.extraLineFragmentRect.isEmpty { lines += 1 }
        let font = text.font ?? UIFont.preferredFont(forTextStyle: .body)
        let selection = text.selectedRange
        parts.append(String(format: "vis=%.2f,%.2f gl=%.2f,%.2f tvo=%.2f tvc=%.2f tvh=%.2f tvs=%d sel=%d,%d tl=%d ln=%d lp=%.3f,%.3f",
                            shown.minY, shown.maxY, glassRect.minY, glassRect.maxY, text.contentOffset.y,
                            text.contentSize.height, text.bounds.height, text.isScrollEnabled ? 1 : 0,
                            selection.location, selection.length, (text.text as NSString?)?.length ?? 0, lines,
                            font.lineHeight, font.leading))
        let composer = glass?.superview
        for (key, view) in [("cv", composer), ("cc", composer?.superview)] {
            if let view {
                let rect = probe.onScreen(view, in: window)
                parts.append(String(format: "%@=%.2f,%.2f", key, rect.minY, rect.maxY))
            } else {
                parts.append("\(key)=-")
            }
        }
        return parts.joined(separator: " ")
    }

    /// UIKit's cursor views in `window`: narrow views taller than 4 pt whose class names a cursor,
    /// outside any hidden view. A walk of the whole window.
    static func cursorViews(in window: UIWindow) -> [UIView] {
        var cursors: [UIView] = []
        func collect(_ view: UIView) {
            if view.isHidden { return }
            if NSStringFromClass(type(of: view)).localizedCaseInsensitiveContains("cursor"), view.bounds.width < 8, view.bounds.height > 4 {
                cursors.append(view)
                return
            }
            view.subviews.forEach(collect)
        }
        collect(window)
        return cursors
    }

    /// `rect` in `view`'s bounds, on screen as drawn (presentation layers, as `MobileKeyboardProbe`).
    static func onScreen(_ rect: CGRect, of view: UIView, in window: UIWindow) -> CGRect {
        var layer: CALayer? = view.layer
        var result = rect
        while let current = layer, current !== window.layer {
            let drawn = current.presentation() ?? current
            guard let superlayer = current.superlayer else { break }
            result = drawn.convert(result, to: superlayer.presentation() ?? superlayer)
            layer = superlayer
        }
        return result
    }

    /// The keyboard as drawn, window coordinates; nil when none is on screen.
    static func keyboardRect(in window: UIWindow) -> CGRect? {
        MobileKeyboardProbe().drawnFrame(in: window)
    }

    /// The composer field to follow: the first responder if a composer has
    /// it, else the lowest visible composer field.
    static func composerField(in window: UIWindow) -> UIView? {
        var found: [UIView] = []
        func walk(_ view: UIView) {
            guard !view.isHidden, view.alpha > 0.01 else { return }
            if let id = view.accessibilityIdentifier, fieldIDs.contains(id) { found.append(view) }
            for sub in view.subviews { walk(sub) }
        }
        walk(window)
        if let responder = found.first(where: \.isFirstResponder) { return responder }
        return found.max { MobileKeyboardProbe().onScreen($0, in: window).maxY < MobileKeyboardProbe().onScreen($1, in: window).maxY }
    }

    /// The nearest keyboard layout guide an ancestor already has (never
    /// creates one: `keyboardLayoutGuide` would).
    static func keyboardGuide(above field: UIView) -> UIKeyboardLayoutGuide? {
        var view: UIView? = field
        while let current = view {
            if let guide = current.layoutGuides.lazy.compactMap({ $0 as? UIKeyboardLayoutGuide }).first { return guide }
            view = current.superview
        }
        return nil
    }

    /// The nearest `MobileKeyboardDock` guide an ancestor has.
    static func dockGuide(above field: UIView) -> UILayoutGuide? {
        var view: UIView? = field
        while let current = view {
            if let guide = current.layoutGuides.first(where: { $0.identifier == "MobileKeyboardDock" }) { return guide }
            view = current.superview
        }
        return nil
    }

    /// The chat surface on screen (`ChatBottomPinSource`): the one holding the
    /// composer field that has the keyboard, else the one whose transcript
    /// shows the most of itself in the window (a workspace's tab pages keep
    /// their neighbours laid out beside the one shown). A conversation under a
    /// sheet shows more of itself than the sheet's own: the Chief tab's root
    /// under New Message, whose conversation under To: is the one typed in.
    static func pinSource(in window: UIWindow) -> (source: any ChatBottomPinSource, transcript: UIScrollView, page: UIView)? {
        var shown: [(source: any ChatBottomPinSource, transcript: UIScrollView, page: UIView, area: CGFloat)] = []
        var typedIn: UIView?
        func walk(_ view: UIView) {
            guard !view.isHidden, view.alpha > 0.01 else { return }
            if let source = view.next as? any ChatBottomPinSource, let transcript = source.chatPinTranscript,
               transcript.window === window {
                let visible = MobileKeyboardProbe().onScreen(transcript, in: window).intersection(window.bounds)
                let area = visible.isNull ? 0 : visible.width * visible.height
                if area > 0 { shown.append((source, transcript, view, area)) }
            }
            if typedIn == nil, view.isFirstResponder, let id = view.accessibilityIdentifier, fieldIDs.contains(id) {
                typedIn = view
            }
            for sub in view.subviews { walk(sub) }
        }
        walk(window)
        let holding = typedIn.map { field in shown.filter { field.isDescendant(of: $0.page) } } ?? []
        // The first of the largest, as the walk meets them.
        return (holding.isEmpty ? shown : holding).max { $0.area < $1.area }.map { ($0.source, $0.transcript, $0.page) }
    }

    /// The newest row drawn in a transcript (the lowest visible cell of a collection view, else the
    /// lowest subview of the scroll view's content): its index, and its top in the page's own
    /// coordinates as drawn this frame (`page` scaled or moved by a transition is measured in its
    /// own points).
    static func newestRow(of transcript: UIScrollView, page: UIView, in window: UIWindow)
        -> (row: Int, y: CGFloat, pageTop: CGFloat, scale: CGFloat, cell: UIView)? {
        let probe = MobileKeyboardProbe()
        var newest: (row: Int, view: UIView)?
        if let list = transcript as? UICollectionView {
            for cell in list.visibleCells where !cell.isHidden {
                guard let path = list.indexPath(for: cell) else { continue }
                let row = path.section * 100_000 + path.item
                if newest.map({ row > $0.row }) ?? true { newest = (row, cell) }
            }
        } else {
            for (index, sub) in transcript.subviews.enumerated() where !sub.isHidden && sub.bounds.height > 1 {
                if newest.map({ sub.frame.maxY > $0.view.frame.maxY }) ?? true { newest = (index, sub) }
            }
        }
        guard let newest, page.bounds.height > 0 else { return nil }
        let pageRect = probe.onScreen(page, in: window)
        let scale = pageRect.height / page.bounds.height
        guard scale > 0.01 else { return nil }
        let rowTop = probe.onScreen(newest.view, in: window).minY
        return (newest.row, (rowTop - pageRect.minY) / scale, pageRect.minY, scale, newest.view)
    }

    /// The animations attached this frame to the transcript, its page and the newest row, and to the
    /// transcript's ancestors up to the page: `transcript:bounds,position|page:...` (`-` when none).
    static func animationKeys(transcript: UIScrollView, page: UIView, cell: UIView?) -> String {
        func keys(_ view: UIView) -> String? {
            let keys = view.layer.animationKeys() ?? []
            return keys.isEmpty ? nil : keys.joined(separator: ",")
        }
        var found: [String] = []
        if let k = keys(transcript) { found.append("t:" + k) }
        if let cell, let k = keys(cell) { found.append("r:" + k) }
        var view = transcript.superview
        var depth = 0
        while let current = view, depth < 12 {
            if let k = keys(current) { found.append("a\(depth):" + k) }
            if current === page { break }
            view = current.superview
            depth += 1
        }
        if let k = keys(page), !found.contains(where: { $0.hasSuffix(k) }) { found.append("p:" + k) }
        return found.isEmpty ? "-" : found.joined(separator: "|").replacingOccurrences(of: " ", with: "_")
    }

    /// The tallest scroll view (not a text view) under the field's column.
    static func content(behind field: UIView, in window: UIWindow) -> UIScrollView? {
        let fieldRect = MobileKeyboardProbe().onScreen(field, in: window)
        var best: UIScrollView?
        var bestHeight: CGFloat = 0
        func walk(_ view: UIView) {
            guard !view.isHidden else { return }
            if let scroll = view as? UIScrollView, !(scroll is UITextView), scroll.bounds.height > bestHeight {
                let rect = MobileKeyboardProbe().onScreen(scroll, in: window)
                if rect.minX <= fieldRect.midX, rect.maxX >= fieldRect.midX, rect.height > window.bounds.height / 3 {
                    best = scroll
                    bestHeight = scroll.bounds.height
                }
            }
            for sub in view.subviews { walk(sub) }
        }
        walk(window)
        return best
    }
}

/// The composer field's bottom edge and the keyboard's top as drawn, per
/// frame. A frame is a jump when the field covers more than 30 pt beyond what
/// the keyboard covered in the same interval, faster than any keyboard
/// animation moves it (2500 pt/s): a constraint applied outside an animation
/// moves the field in one frame while the keyboard is elsewhere. Riding the
/// keyboard, even a keyboard that steps 100 pt in a frame, is never a jump.
/// The interval is the longer of the two reads' and their display frames': after
/// a stalled main thread one step can span several frames' motion.
/// The keyboard's placeholder reports its end frame before its animation
/// attaches. That reading is the mean of its neighbours, so a step is judged
/// one frame late. It is either a one-frame keyboard excursion over 100 pt or
/// a reading the caller passes as nil: the keyboard at the end a notification
/// just announced. After a stalled main thread that reading can sit level with
/// the frame before it, which the excursion rule cannot see.
struct FieldStepMeter {
    private(set) var jumps = 0
    private(set) var largestJump: CGFloat = 0
    /// The latest jumps, `t:field step/keyboard step`.
    private(set) var log: [String] = []
    private var readings: [(time: Double, frame: Double, field: CGFloat, keyboard: CGFloat?)] = []

    mutating func add(time: Double, frame: Double, bottom: CGFloat, keyboardTop: CGFloat?) {
        readings.append((time, frame, bottom, keyboardTop))
        guard readings.count >= 3 else { return }
        if readings.count > 3 { readings.removeFirst() }
        let (a, b, c) = (readings[0], readings[1], readings[2])
        guard let before = a.keyboard else { return }
        var keyboard = b.keyboard ?? (before + (c.keyboard ?? before)) / 2
        if let after = c.keyboard, abs(keyboard - before) > 100, abs(keyboard - after) > 100,
           (keyboard - before) * (keyboard - after) > 0 {
            keyboard = (before + after) / 2
        }
        readings[1].keyboard = keyboard
        let interval = max(b.time - a.time, b.frame - a.frame, 1.0 / 60)
        let fieldStep = b.field - a.field
        let keyboardStep = keyboard - before
        if abs(fieldStep - keyboardStep) > 30, abs(fieldStep) / CGFloat(interval) > 2500 {
            record(b.time, fieldStep, keyboardStep)
        }
    }

    private mutating func record(_ time: Double, _ step: CGFloat, _ keyboardStep: CGFloat) {
        jumps += 1
        largestJump = max(largestJump, abs(step))
        log.append(String(format: "%.2f:%.0f/%.0f", time, step, keyboardStep))
        if log.count > 8 { log.removeFirst(log.count - 8) }
    }
}

/// Where the composer field rests with no keyboard, and the frames since counting started that
/// drew it lower. The rest is the lowest place it stayed within 0.5 pt for 20 frames with no
/// keyboard drawn, over the whole run (the bar can settle higher before the screen's first layout
/// finishes), and never below `floor`, the window's safe-area bottom: a field left stuck lower is
/// below rest, not a new one. A rest found later recounts the frames before it.
struct FieldRestMeter {
    private(set) var rest: CGFloat?
    private(set) var lowest: CGFloat?
    private(set) var framesBelow = 0
    var counting = false
    private var bottoms: [CGFloat] = []
    private var anchor: CGFloat?
    private var still = 0

    mutating func add(bottom: CGFloat, keyboardDrawn: Bool, floor: CGFloat) {
        if !keyboardDrawn, let anchor, abs(bottom - anchor) <= 0.5 {
            still += 1
        } else {
            anchor = bottom
            still = 0
        }
        if still >= 20, bottom <= floor + 1, bottom > (rest ?? -.greatestFiniteMagnitude) {
            rest = bottom
            framesBelow = bottoms.reduce(0) { $0 + ($1 > bottom + 1 ? 1 : 0) }
        }
        guard counting else { return }
        bottoms.append(bottom)
        lowest = max(lowest ?? bottom, bottom)
        if let rest, bottom > rest + 1 { framesBelow += 1 }
    }
}
#endif
