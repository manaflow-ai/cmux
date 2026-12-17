#if os(iOS)
import AVFoundation
import CmuxMobileDesign
import os
import SwiftUI
import UIKit

private let log = Logger(subsystem: "dev.cmux.mobile", category: "browser-stream")

/// The live page of a streamed browser tab: the Mac's frames, laid out
/// between the status bar and the tab toolbar at this phone's size, with
/// touch, scroll, pinch and typing going back to the page.
public struct StreamedBrowserPage: View {
    let model: StreamedBrowserModel
    var insets: EdgeInsets
    var reportScroll: @MainActor (CGFloat) -> Void
    var controls: Controls
    /// The page draws its own Keyboard button. Off when the browser's bottom row has it (the
    /// horizontal tabs' `[‹ ›] [address] [keyboard]`).
    var keyboardButton: Bool
    /// The active tab's page. A live page beside it (the paged strip's neighbours) never holds
    /// the keyboard: its key bar would sit over the tab on screen and take its typing.
    var isActive: Bool
    /// The keyboard rose because the page focused a field (it goes when the field does).
    @State private var raisedForField = false
    /// A JavaScript prompt's answer while its alert shows.
    @State private var promptText = ""
    @Environment(\.openURL) private var openURL

    /// What the page says when the Mac cannot stream browser tabs.
    public static let unavailableText = String(localized: "mobile.browser.browserUnavailable", defaultValue: "Browser tabs aren't available from this Mac.", bundle: .module)

    /// Where the tab toolbar puts its floating controls at the page's bottom corners (TabsKit's
    /// Thumb Dock, the page's ‹ › at the bottom left): the Keyboard button at the bottom right
    /// takes the same size, inset and center line, so the two read as one row.
    public struct Controls: Sendable, Equatable {
        /// The control's height and the Keyboard circle's diameter (TabsKit `metrics.control`).
        public var size: CGFloat
        /// From the screen's side edge (TabsKit `metrics.topSideInset` with the top bar).
        public var side: CGFloat
        /// The least room under the control, from the screen's bottom (TabsKit's
        /// `max(safeBottom, 20)`).
        public var bottomFloor: CGFloat

        public init(size: CGFloat = 48, side: CGFloat = 20, bottomFloor: CGFloat = 20) {
            self.size = size
            self.side = side
            self.bottomFloor = bottomFloor
        }

        /// The Keyboard button's distance above the page's bottom edge, for a page whose
        /// bottom inset is `bottomInset`: the dock rests `max(safeBottom, 20)` above the
        /// screen's bottom.
        public func lift(bottomInset: CGFloat) -> CGFloat { max(0, bottomFloor - bottomInset) }
    }

    public init(model: StreamedBrowserModel, insets: EdgeInsets, controls: Controls = Controls(), keyboardButton: Bool = true,
                isActive: Bool = true, reportScroll: @escaping @MainActor (CGFloat) -> Void) {
        self.model = model
        self.insets = insets
        self.controls = controls
        self.keyboardButton = keyboardButton
        self.isActive = isActive
        self.reportScroll = reportScroll
    }

    public var body: some View {
        ZStack(alignment: .bottomTrailing) {
            StreamSurface(model: model, keyboard: Bindable(model).keyboard, shown: model.keyboard, isActive: isActive, controls: controls,
                          reportScroll: reportScroll)
                .accessibilityIdentifier("browser.stream")
            if model.phase == .unavailable {
                unavailable
            } else if case let .waiting(reason) = model.phase {
                if model.canReopen {
                    reopen(reason)
                } else {
                    status(reason)
                }
            } else if model.phase == .connecting {
                status(String(localized: "mobile.browser.loading", defaultValue: "Loading browser session…", bundle: .module))
            } else if let notice = model.notice {
                refusal(notice)
            }
            // Opens the keyboard; while it shows, the bar above it has Hide Keyboard
            // (this button would sit under the keyboard).
            // It sits on the ‹ › dock's center line, at its size and its inset from the edge
            // (I30: it was 44 pt, 12 pt from the edge, 10 pt above the dock's center).
            if keyboardButton, !model.keyboard {
                Button {
                    model.keyboard = true
                } label: {
                    Image(systemName: "keyboard")
                        .font(.system(size: 17, weight: .medium))
                        .frame(width: controls.size, height: controls.size)
                        .contentShape(.circle)
                }
                .buttonStyle(.cmuxPressGlass)
                .glassEffect(.regular.interactive(), in: .circle)
                .padding(.trailing, controls.side)
                .padding(.bottom, controls.lift(bottomInset: insets.bottom))
                .transition(.opacity)
                .accessibilityLabel(Text(String(localized: "mobile.browser.sim.keyboard", defaultValue: "Keyboard", bundle: .module)))
                .accessibilityIdentifier("browser.keyboard")
            }
            if StreamedBrowserOverlay.enabled {
                StreamedBrowserOverlay(model: model)
                    // Bottom left, clear of the page's own top area (a page clock).
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .allowsHitTesting(false)
            }
        }
        .padding(.top, insets.top)
        .padding(.bottom, insets.bottom)
        // Between the screen's side insets (iPhone Duo's vertical bar): the streamed viewport is
        // that wide, and the Keyboard button stays clear of the bar; the page's color runs under it.
        .padding(.leading, insets.leading)
        .padding(.trailing, insets.trailing)
        // Around the page (above it under the toolbar and status bar, below and beside it): the
        // page's own background, one steady color (`StreamedBrowserModel.topColor`), not a band.
        .background { StreamPageFill(color: model.topColor) }
        .onAppear {
            model.setVisible(true)
            model.reconnect()
        }
        // The page focused a field: the keyboard rises (and goes again when the page
        // blurs a field it raised it for); the page lays out above it, and Chromium
        // keeps the focused field in view as its viewport shrinks.
        .onChange(of: model.field) { _, after in
            // A field gained focus (a new one too, after the person lowered the keyboard), on the
            // tab on screen: a page beside it that focuses a field (an autofocus on load) leaves
            // the keyboard to the tab the person is in.
            if after != nil, !model.keyboard, isActive {
                model.keyboard = true
                raisedForField = true
            } else if after == nil, raisedForField {
                model.keyboard = false
                raisedForField = false
            }
        }
        .onChange(of: model.keyboard) { _, shown in if !shown { raisedForField = false } }
        .onDisappear {
            model.setVisible(false)
            // A page that leaves the screen takes its keyboard with it.
            model.keyboard = false
        }
        // The page's `<select>`: its options in a sheet. Swiping it away cancels; the page
        // closing the popup itself closes the sheet.
        .sheet(item: Binding(get: { model.selectMenu }, set: { [shown = model.selectMenu?.token] next in
            // Only the select this sheet showed: a late write never cancels a newer one.
            if next == nil, let shown { model.choose(.cancel, in: shown) }
        })) { open in
            StreamedSelectSheet(open: open) { model.choose($0, in: open.token) }
        }
        // A JavaScript alert, confirm, prompt or leave-page question as a system alert,
        // gone without an answer when the page closes it itself.
        .alert(model.dialog?.dialog.title ?? "", isPresented: Binding(get: { model.dialog != nil }, set: { _ in }),
               presenting: model.dialog) { open in
            if open.dialog.kind == .prompt {
                TextField(String(localized: "mobile.browser.dialog.answerField", defaultValue: "Answer", bundle: .module), text: $promptText)
                    .accessibilityIdentifier("browser.dialog.field")
            }
            // Answer only the question this alert displayed. The host may replace it
            // before SwiftUI redraws; a stale tap must leave the new question unanswered.
            if open.dialog.hasCancel {
                Button(String(localized: "mobile.browser.cancel", defaultValue: "Cancel", bundle: .module), role: .cancel) {
                    model.answerDialog(open.token, accept: false)
                }
            }
            Button(open.dialog.acceptTitle) {
                model.answerDialog(open.token, accept: true, text: promptText)
            }
        } message: { open in
            if !open.dialog.message.isEmpty { Text(open.dialog.message) }
        }
        .onChange(of: model.dialog?.token, initial: true) { _, _ in promptText = model.dialog?.dialog.defaultText ?? "" }
    }

    /// An honest state, with the page in Safari on this iPhone when it has a web address.
    private var unavailable: some View {
        VStack(spacing: 12) {
            Text(Self.unavailableText)
                .font(.callout)
                .multilineTextAlignment(.center)
            if let url = model.url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                Button(String(localized: "mobile.browser.openInSafari", defaultValue: "Open in Safari", bundle: .module)) { openURL(url) }
                    .buttonStyle(.glass)
                    .accessibilityIdentifier("browser.openInSafari")
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("browser.unavailable")
    }

    /// The Mac stopped the page or another viewer took it: say so, with a
    /// way back (never a frozen frame).
    private func reopen(_ text: String) -> some View {
        VStack(spacing: 10) {
            Text(text)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button(String(localized: "mobile.browser.reopen", defaultValue: "Reopen", bundle: .module)) { model.reopen() }
                .buttonStyle(.glass)
                .accessibilityIdentifier("browser.reopen")
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The Mac did not load an address: why, over the live page, until the next
    /// navigation or a tap.
    private func refusal(_ text: String) -> some View {
        Button { model.dismissNotice() } label: {
            Label(text, systemImage: "lock")
                .font(.footnote)
                .multilineTextAlignment(.leading)
                .padding(.horizontal, 14).padding(.vertical, 10)
        }
        .buttonStyle(.cmuxPressGlass)
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 16))
        .padding(.horizontal, 16).padding(.top, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .accessibilityIdentifier("browser.refused")
        .accessibilityHint(Text(String(localized: "mobile.browser.dismissHint", defaultValue: "Dismisses this message", bundle: .module)))
    }

    private func status(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .glassEffect(.regular, in: .capsule)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The measurement overlay (DEBUG, or `-cmux-mobile-browser-meter`): frame rate,
/// bitrate, capture-to-decoded latency, decode time, and this phone's wall
/// clock in milliseconds to compare with a clock rendered by the Mac's page.
struct StreamedBrowserOverlay: View {
    let model: StreamedBrowserModel

    static var enabled: Bool {
        #if DEBUG
        // Public fixture captures show the product controls without the diagnostic meter.
        !ProcessInfo.processInfo.arguments.contains("-cmux-mobile-browser-events")
        #else
        // Release (Production, TestFlight): only for a measurement launch with
        // the explicit argument, never from a stored setting (Codex QA F13).
        ProcessInfo.processInfo.arguments.contains("-cmux-mobile-browser-meter")
        #endif
    }

    var body: some View {
        TimelineView(.animation) { context in
            let meter = model.meter
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: "phone \(Self.clock(context.date))")
                Text(verbatim: "\(meter.fps) fps · \(meter.kbps) kbps · \(meter.width)×\(meter.height) · \(meter.carrier)")
                Text(verbatim: "latency \(meter.latencyMillis.map { String(format: "%.0f", $0) } ?? "–") ms · decode \(String(format: "%.1f", meter.decodeMillis)) ms")
            }
            .font(.system(size: 11, weight: .semibold, design: .monospaced))
            .foregroundStyle(.white)
            .padding(6)
            .background(.black.opacity(0.6), in: .rect(cornerRadius: 6))
            .padding(6)
            .accessibilityIdentifier("browser.meter")
        }
    }

    static func clock(_ date: Date) -> String {
        let ms = Int64(date.timeIntervalSince1970 * 1000)
        return String(format: "%02d:%02d.%03d", (ms / 60000) % 60, (ms / 1000) % 60, ms % 1000)
    }
}

/// The grid card: the last frame, else a globe (an iPhone for a simulator tab).
public struct StreamedBrowserCard: View {
    let model: StreamedBrowserModel
    let placeholder: String
    /// A simulator's frame is shown whole and centred; a page's fills the width from the top.
    let fit: Bool
    /// A page's insets (`StreamedBrowserPage`'s): its picture sits where the
    /// page draws it, so the card can stand in for an opening page and the
    /// live picture replaces it in place. Nil: the picture starts at the top.
    let insets: EdgeInsets?

    public init(model: StreamedBrowserModel, placeholder: String = "globe", fit: Bool = false,
                insets: EdgeInsets? = nil) {
        self.model = model
        self.placeholder = placeholder
        self.fit = fit
        self.insets = insets
    }

    public var body: some View {
        ZStack(alignment: .top) {
            Color(uiColor: .systemBackground)
            if fit, let image = model.snapshot?.image {
                StreamPageFill.color(model.topColor)
                Image(decorative: image, scale: 1).resizable().interpolation(.medium).scaledToFit()
                    // Centred between the page's sides: a card on iPhone Duo's inner display shows
                    // the band between them (TabsKit's `wholePageCards`).
                    .padding(.leading, insets?.leading ?? 0)
                    .padding(.trailing, insets?.trailing ?? 0)
            } else if let image = model.snapshot?.image, let insets {
                // The page's layer: the picture fitted in the area between the insets, on the
                // page's background (as the live page draws it).
                StreamPageFill.color(model.topColor)
                Image(decorative: image, scale: 1).resizable().interpolation(.medium).scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.top, insets.top)
                    .padding(.bottom, insets.bottom)
                    .padding(.leading, insets.leading)
                    .padding(.trailing, insets.trailing)
            } else if let image = model.snapshot?.image {
                GeometryReader { geo in
                    Image(decorative: image, scale: 1).resizable().interpolation(.medium)
                        .frame(width: geo.size.width,
                               height: geo.size.width * CGFloat(image.height) / CGFloat(max(1, image.width)))
                }
            } else {
                Image(systemName: placeholder)
                    .font(.system(size: 72, weight: .light))
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.leading, insets?.leading ?? 0)
                    .padding(.trailing, insets?.trailing ?? 0)
            }
        }
    }
}

/// The page's background around its picture (`StreamedBrowserModel.topColor`), black until the
/// page has one. It cross-fades when the page's background changes (a new page, a theme switch).
struct StreamPageFill: View {
    let color: CGColor?

    /// The cross-fade between two of a page's backgrounds.
    static let crossFade: TimeInterval = 0.25
    static let black = CGColor(gray: 0, alpha: 1)

    static func color(_ color: CGColor?) -> Color { Color(cgColor: color ?? black) }

    var body: some View {
        Rectangle()
            .fill(Self.color(color))
            // motion: allow a 0.25 s color cross-fade in place (nothing moves): the dissolve Reduce Motion itself uses.
            .animation(.easeInOut(duration: Self.crossFade), value: color)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

struct StreamSurface: UIViewRepresentable {
    let model: StreamedBrowserModel
    @Binding var keyboard: Bool
    /// The keyboard's state as a value, so a change from outside the page (the bottom row's
    /// Keyboard toggle) updates the view.
    var shown = false
    /// The active tab's page (``StreamedBrowserPage/isActive``): only it holds the keyboard.
    var isActive = true
    var controls = StreamedBrowserPage.Controls()
    var reportScroll: @MainActor (CGFloat) -> Void

    func makeUIView(context: Context) -> StreamView {
        let view = StreamView(model: model)
        view.keyboardChanged = { shown in
            if keyboard != shown { keyboard = shown }
        }
        return view
    }

    func updateUIView(_ view: StreamView, context: Context) {
        view.reportScroll = reportScroll
        view.controls = controls
        view.pageColor = model.topColor
        view.fieldChanged()
        switch Self.focus(isActive: isActive, keyboard: keyboard, holdsKeyboard: view.isFirstResponder) {
        case .take:
            // Not in a window yet, or focus held elsewhere: the button comes back.
            if !view.becomeFirstResponder() {
                DispatchQueue.main.async { keyboard = false }
            }
        case .resign:
            view.resignFirstResponder()
        case .lower:
            DispatchQueue.main.async { keyboard = false }
        case .keep:
            break
        }
    }

    /// What the page's key input does with the keyboard on an update.
    enum Focus: Equatable {
        /// Take it (the Keyboard button, or a field the page focused).
        case take
        /// Let it go, and its key bar with it.
        case resign
        /// Not holding it: the page's keyboard state goes down so its Keyboard button is back.
        case lower
        case keep
    }

    /// Only the active tab's page holds the keyboard. Another tab on screen (a swipe, a chip, the
    /// quick slide landed on a tab beside this one, which stays mounted) takes it from the page,
    /// and a page beside the active one never takes it (Aziz, 2026-12-04: the browser's key bar
    /// stayed up over the terminal he switched to).
    static func focus(isActive: Bool, keyboard: Bool, holdsKeyboard: Bool) -> Focus {
        if !isActive { return holdsKeyboard ? .resign : keyboard ? .lower : .keep }
        if keyboard, !holdsKeyboard { return .take }
        if !keyboard, holdsKeyboard { return .resign }
        return .keep
    }
}

/// Shows the decoder's layer and turns touches into rb input (CSS pixels).
final class StreamView: UIView, UIKeyInput, UIContextMenuInteractionDelegate {
    let model: StreamedBrowserModel
    var reportScroll: (@MainActor (CGFloat) -> Void)?
    var keyboardChanged: ((Bool) -> Void)?
    private let video: AVSampleBufferDisplayLayer
    private var lastPan: CGPoint = .zero
    private var momentum: CADisplayLink?
    private var velocity: CGPoint = .zero
    private var momentumAt: CGPoint = .zero
    private var lastStep: CFTimeInterval = 0
    /// How much of the view the software keyboard covers: the page lays out above it,
    /// so the field being typed in stays in sight (as Safari's page shrinks).
    private var covered: CGFloat = 0
    /// The software keyboard's frame on the screen, when it shows: `covered` is
    /// worked out again at each layout (rotation, split view), not only per notification.
    private var keyboardOnScreen: CGRect?
    /// The page's floating controls (the Keyboard button's), which the key bar's Hide
    /// Keyboard lines up under.
    var controls = StreamedBrowserPage.Controls() {
        didSet { if controls != oldValue { keyBar?.controls = controls } }
    }
    /// The page's background (`StreamedBrowserModel.topColor`): what shows around the picture inside
    /// the page (below a picture shorter than the page, while it changes size), as `StreamPageFill`
    /// draws it outside.
    var pageColor: CGColor? {
        didSet {
            guard pageColor != oldValue else { return }
            let color = UIColor(cgColor: pageColor ?? StreamPageFill.black)
            held.backgroundColor = color.cgColor
            // A page view made for a page that has its color takes it at once (a page rebuilt, a
            // tab shown again), as `StreamPageFill` does; only a change on screen cross-fades.
            guard window != nil, oldValue != nil else { backgroundColor = color; return }
            // motion: allow the same color cross-fade as `StreamPageFill` (nothing moves).
            UIView.animate(withDuration: StreamPageFill.crossFade) { self.backgroundColor = color }
        }
    }
    private var keyBar: StreamKeyBar?
    /// The picture that was on the layer, held in its frame while the layer changes to a
    /// picture of a new size: the layer draws an enqueued picture a frame or more after the
    /// layout commits, and for that long the old picture, fitted into the new frame, lost
    /// width (I30: 227 of 390 pt in a UI test on an iPhone 16e). Its backing (the page's
    /// background) covers the new frame too, so nothing else shows around it.
    private let held = CALayer()
    private let heldPicture = CALayer()
    /// The size of the picture the layer is changing to, while `held` shows.
    private var awaitedPicture: CGSize?
    private var heldUntil: CFTimeInterval = 0
    private var heldWatch: CADisplayLink?
    /// Find in page: the system find bar; the Mac's browser finds (`rb.find`).
    private lazy var finder = StreamedBrowserFindController(model: model)

    init(model: StreamedBrowserModel) {
        self.model = model
        video = model.decoder.layer
        super.init(frame: .zero)
        backgroundColor = .black
        // The picture is drawn at the view's full width from its top (`videoFrame`): a
        // picture taller than the page (the keyboard just rose) is cut at the bottom, never
        // shrunk.
        clipsToBounds = true
        video.removeFromSuperlayer()
        layer.addSublayer(video)
        held.backgroundColor = UIColor.black.cgColor
        held.isHidden = true
        heldPicture.contentsGravity = .resize
        held.addSublayer(heldPicture)
        layer.insertSublayer(held, above: video)
        // A picture of a new size (the Mac answered a new page size): it draws and the layer
        // is laid out for it in one main-thread turn, the old picture held over it until the
        // layer shows the new one. Until then every layout keeps the frame of the picture
        // still on the layer (`pictureSize`).
        model.decoder.setPictureResize { [weak self] size, previous, draw in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.hold(previous, until: size) }
                draw()
                MainActor.assumeIsolated { self?.placeVideo() }
            }
        }
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        pan.maximumNumberOfTouches = 1
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
        addGestureRecognizer(tap)
        addGestureRecognizer(pan)
        addGestureRecognizer(pinch)
        // A long press shows the page's own menu for that spot (links, images, text), as
        // a secondary click does on the Mac: Safari's long press, with the Mac's rows.
        addInteraction(UIContextMenuInteraction(delegate: self))
        // On the page itself: the find bar's interaction needs a view that can take the keyboard.
        finder.install(in: self)
        finder.pageHasFocus = { [weak self] in self?.isFirstResponder ?? false }
        finder.ended = { [weak self] restoreFocus in
            guard let self else { return }
            if restoreFocus { _ = becomeFirstResponder() } else if !isFirstResponder { cover(nil) }
        }
        isAccessibilityElement = true
        accessibilityTraits = .allowsDirectInteraction
        accessibilityIdentifier = "browser.page"
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardFrame(_:)),
                                               name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardHidden(_:)),
                                               name: UIResponder.keyboardWillHideNotification, object: nil)
    }

    /// The visible page: the view less what the keyboard covers.
    private var pageSize: CGSize { CGSize(width: bounds.width, height: max(64, bounds.height - covered)) }

    @objc private func keyboardFrame(_ note: Notification) {
        // The page's own keyboard, or the find bar's: the page lays out above either, so the
        // match the Mac scrolls to stays in sight.
        guard isFirstResponder || finder.isActive,
              let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue else { return }
        keyboardOnScreen = end
        setNeedsLayout()
    }

    @objc private func keyboardHidden(_ note: Notification) { cover(nil) }

    private func cover(_ keyboard: CGRect?) {
        keyboardOnScreen = keyboard
        setNeedsLayout()
    }

    /// How much of this view the keyboard covers now.
    private func coveredNow() -> CGFloat {
        guard let window, let keyboard = keyboardOnScreen else { return 0 }
        return StreamedBrowserKey.covered(page: convert(bounds, to: window),
                                          keyboard: window.convert(keyboard, from: window.screen.coordinateSpace))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        covered = coveredNow()
        placeVideo()
        model.layout(points: pageSize, screenScale: Double(window?.screen.scale ?? traitCollection.displayScale))
    }

    /// Where the picture is drawn: the view's full width from its top, as tall as the
    /// picture's own aspect makes it (before the first picture, the visible page).
    ///
    /// Only the height ever follows the page: when the keyboard rises, the page asks the
    /// Mac for a shorter page at the same width, and until that picture comes the taller
    /// one stays put, cut by the keyboard. The layer used to be the visible page itself,
    /// and the old picture, fitted into it, shrank in width too for a frame or two (I30:
    /// 430 to 247 pt on an iPhone 16 Plus).
    static func videoFrame(width: CGFloat, page: CGSize, picture: CGSize?) -> CGRect {
        guard let picture, picture.width > 0, picture.height > 0, width > 0 else {
            return CGRect(origin: .zero, size: page)
        }
        return CGRect(x: 0, y: 0, width: width, height: (width * picture.height / picture.width).rounded())
    }

    /// Holds `previous` in the frame the layer showed it in, over a backing (the page's color) as tall as
    /// the frame of a picture of `size`, until the layer shows that picture.
    fileprivate func hold(_ previous: BrowserVideoDecoder.PictureImage?, until size: CGSize) {
        guard let previous, video.frame.width > 0 else { return }
        let next = Self.videoFrame(width: bounds.width, page: pageSize, picture: size)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        held.frame = CGRect(x: 0, y: 0, width: bounds.width, height: max(video.frame.maxY, next.maxY))
        heldPicture.frame = video.frame
        heldPicture.contents = previous.image
        held.isHidden = false
        CATransaction.commit()
        awaitedPicture = size
        // The layer shows a picture within a few frames; past this it lets go anyway.
        heldUntil = CACurrentMediaTime() + 0.5
        guard heldWatch == nil else { return }
        let watch = CADisplayLink(target: self, selector: #selector(watchHeld(_:)))
        watch.add(to: .main, forMode: .common)
        heldWatch = watch
    }

    /// Each frame while `held` shows: lets go once the layer shows the awaited picture.
    @objc private func watchHeld(_ link: CADisplayLink) {
        let shown = video.sampleBufferRenderer.displayedPixelBuffer()
            .map { CGSize(width: CVPixelBufferGetWidth($0), height: CVPixelBufferGetHeight($0)) }
        let drawn = shown != nil && shown == awaitedPicture
        guard drawn || link.timestamp >= heldUntil else { return }
        if !drawn { log.info("held picture let go at its deadline: the layer showed \(String(describing: shown)), awaiting \(String(describing: self.awaitedPicture))") }
        link.invalidate()
        heldWatch = nil
        awaitedPicture = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        held.isHidden = true
        heldPicture.contents = nil
        CATransaction.commit()
    }

    fileprivate func placeVideo() {
        let frame = Self.videoFrame(width: bounds.width, page: pageSize, picture: model.decoder.pictureSize)
        guard video.frame != frame else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        video.frame = frame
        CATransaction.commit()
    }

    private func css(_ point: CGPoint) -> (x: Double, y: Double) { model.css(point, in: pageSize) }

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        stopMomentum()
        let (x, y) = css(gesture.location(in: self))
        model.input(model.wire.pointer("move", x: x, y: y, buttons: 0), mustDeliver: false)
        model.input(model.wire.pointer("down", x: x, y: y, buttons: 1))
        model.input(model.wire.pointer("up", x: x, y: y, buttons: 0))
    }

    @objc private func panned(_ gesture: UIPanGestureRecognizer) {
        let at = css(gesture.location(in: self))
        let translation = gesture.translation(in: self)
        switch gesture.state {
        case .began:
            stopMomentum()
            lastPan = translation
            model.input(model.wire.wheel(x: at.x, y: at.y, dx: 0, dy: 0, phase: "began", momentum: "none"))
        case .changed:
            let dx = translation.x - lastPan.x
            let dy = translation.y - lastPan.y
            lastPan = translation
            model.input(model.wire.wheel(x: at.x, y: at.y, dx: dx, dy: dy, phase: "changed", momentum: "none"), mustDeliver: false)
            #if DEBUG
            if dx != 0 { EdgeSwipeProbe.count("wheelX") }
            #endif
            reportScroll?(dy)
        case .ended, .cancelled, .failed:
            model.input(model.wire.wheel(x: at.x, y: at.y, dx: 0, dy: 0, phase: "ended", momentum: "none"))
            let v = gesture.velocity(in: self)
            if gesture.state == .ended, hypot(v.x, v.y) > 200 { startMomentum(velocity: v, at: CGPoint(x: at.x, y: at.y)) }
        default:
            break
        }
    }

    /// The fling after a pan, as macOS momentum wheel events (decay 0.95 per 1/60 s).
    private func startMomentum(velocity: CGPoint, at: CGPoint) {
        self.velocity = velocity
        momentumAt = at
        lastStep = CACurrentMediaTime()
        model.input(model.wire.wheel(x: at.x, y: at.y, dx: 0, dy: 0, phase: "none", momentum: "began"))
        let link = CADisplayLink(target: self, selector: #selector(stepMomentum(_:)))
        link.add(to: .main, forMode: .common)
        momentum = link
    }

    @objc private func stepMomentum(_ link: CADisplayLink) {
        let now = link.timestamp
        let dt = max(0, min(0.05, now - lastStep))
        lastStep = now
        let decay = pow(0.95, dt * 60)
        velocity = CGPoint(x: velocity.x * decay, y: velocity.y * decay)
        if hypot(velocity.x, velocity.y) < 20 {
            stopMomentum()
            return
        }
        model.input(model.wire.wheel(x: momentumAt.x, y: momentumAt.y, dx: velocity.x * dt, dy: velocity.y * dt,
                                     phase: "none", momentum: "changed"), mustDeliver: false)
    }

    private func stopMomentum() {
        guard let link = momentum else { return }
        link.invalidate()
        momentum = nil
        model.input(model.wire.wheel(x: momentumAt.x, y: momentumAt.y, dx: 0, dy: 0, phase: "none", momentum: "ended"))
    }

    @objc private func pinched(_ gesture: UIPinchGestureRecognizer) {
        let (x, y) = css(gesture.location(in: self))
        let phase: String = switch gesture.state {
        case .began: "began"
        case .changed: "changed"
        case .ended: "ended"
        default: "cancelled"
        }
        model.input(model.wire.pinch(phase: phase, scale: gesture.scale, x: x, y: y), mustDeliver: phase != "changed")
    }

    // MARK: Page menu (long press)

    /// Where the long press is, in this view.
    private var menuPoint: CGPoint = .zero
    /// The page's menu for the menu on screen (nil until the menu shows).
    private var menuWait: StreamMenuWait?
    /// An empty spot at the press: the menu opens from it instead of lifting the whole page.
    private lazy var menuAnchor: UIView = {
        let anchor = UIView(frame: CGRect(x: 0, y: 0, width: 2, height: 2))
        anchor.isUserInteractionEnabled = false
        anchor.backgroundColor = .clear
        addSubview(anchor)
        return anchor
    }()

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard model.phase == .live else { return nil }
        menuPoint = location
        let (x, y) = css(location)
        let wait = StreamMenuWait()
        menuWait = wait
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            UIMenu(children: [UIDeferredMenuElement.uncached { completion in
                // UIKit asks for the rows on the main thread, only once the menu shows: the
                // page is asked then (a press that turns into a scroll asks nothing), and the
                // menu fills in when its rows arrive.
                MainActor.assumeIsolated {
                    guard let self else { return completion([]) }
                    if !wait.asked {
                        wait.asked = true
                        self.stopMomentum()
                        self.model.requestContextMenu(x: x, y: y) { open in wait.arrived(open) }
                    }
                    wait.whenArrived { [weak self] open in completion(self?.menuElements(open) ?? []) }
                }
            }])
        }
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                configuration: UIContextMenuConfiguration,
                                highlightPreviewForItemWithIdentifier identifier: any NSCopying) -> UITargetedPreview? {
        pressPreview()
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                configuration: UIContextMenuConfiguration,
                                dismissalPreviewForItemWithIdentifier identifier: any NSCopying) -> UITargetedPreview? {
        pressPreview()
    }

    /// The menu closed: a menu nobody chose from is cancelled on the page (its choice, when
    /// there was one, has already gone; `choose` sends each menu's answer once).
    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willEndFor configuration: UIContextMenuConfiguration,
                                animator: (any UIContextMenuInteractionAnimating)?) {
        guard let wait = menuWait else { return }
        menuWait = nil
        let model = model
        // This press's menu only (never a later press's), cancelled when nothing was picked:
        // `choose` answers each menu once, so a pick sent first wins, and a menu still on its
        // way is cancelled when it comes.
        let abandon: @MainActor @Sendable () -> Void = {
            wait.whenArrived { open in if let open { model.choose(.cancel, in: open.token) } }
        }
        // UIKit runs the chosen row's handler as the menu closes: the cancel goes after it.
        guard let animator else {
            Task { @MainActor in abandon() }
            return
        }
        animator.addCompletion { Task { @MainActor in abandon() } }
    }

    private func pressPreview() -> UITargetedPreview {
        menuAnchor.center = menuPoint
        let parameters = UIPreviewParameters()
        parameters.backgroundColor = .clear
        parameters.visiblePath = UIBezierPath(rect: menuAnchor.bounds)
        return UITargetedPreview(view: menuAnchor, parameters: parameters)
    }

    /// The page's rows as a system menu: separators as sections, submenus nested, checked
    /// rows marked. A page that sent no menu (it handles the press itself) says so.
    private func menuElements(_ open: StreamedBrowserModel.OpenMenu?) -> [UIMenuElement] {
        let rows = open?.menu.phoneItems ?? []
        guard let open, !rows.isEmpty else {
            return [UIAction(title: String(localized: "mobile.browser.noActions", defaultValue: "No actions for this spot", bundle: .module), attributes: .disabled) { _ in }]
        }
        return Self.sections(rows) { [weak self] id in self?.model.choose(.command(id), in: open.token) }
    }

    static func sections(_ rows: [RemoteBrowserMenuItem], choose: @escaping @MainActor (Int64) -> Void) -> [UIMenuElement] {
        var sections: [[UIMenuElement]] = [[]]
        for row in rows {
            if row.type == "separator" {
                sections.append([])
                continue
            }
            if row.type == "submenu" {
                sections[sections.count - 1].append(UIMenu(title: row.label, children: Self.sections(row.items, choose: choose)))
                continue
            }
            let id = row.id
            let action = UIAction(title: row.label, identifier: UIAction.Identifier("browser.menu.\(id)"),
                                  attributes: row.enabled ? [] : .disabled, state: row.checked ? .on : .off) { _ in choose(id) }
            sections[sections.count - 1].append(action)
        }
        let filled = sections.filter { !$0.isEmpty }
        if filled.count == 1 { return filled[0] }
        return filled.map { UIMenu(title: "", options: .displayInline, children: $0) }
    }

    // MARK: Keyboard

    override var canBecomeFirstResponder: Bool { true }

    /// Hardware keys sent to the page, by press: their key-up goes on release (so a
    /// held arrow repeats on the Mac), and UIKit never sees half of them.
    private var heldKeys: [ObjectIdentifier: StreamedHardwareKey] = [:]

    private static func modifiers(_ flags: UIKeyModifierFlags) -> RemoteBrowserWire.Modifiers {
        var modifiers: RemoteBrowserWire.Modifiers = []
        if flags.contains(.shift) { modifiers.insert(.shift) }
        if flags.contains(.control) { modifiers.insert(.control) }
        if flags.contains(.alternate) { modifiers.insert(.option) }
        if flags.contains(.command) { modifiers.insert(.command) }
        return modifiers
    }

    /// A hardware keyboard's arrows, Escape, Home/End and shortcuts go to the page
    /// directly (the text path never sees them); everything else types as usual.
    /// Command-V stays the edit menu's Paste (`paste(_:)`: the phone's clipboard).
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var rest = Set<UIPress>()
        for press in presses {
            guard let key = press.key else { rest.insert(press); continue }
            let modifiers = Self.modifiers(key.modifierFlags)
            if modifiers == .command, key.keyCode == .keyboardV {
                rest.insert(press)
            } else if modifiers == .command, key.keyCode == .keyboardF {
                // The Mac's Cmd-F: this phone's find bar over the page (never the Mac's own).
                finder.present()
            } else if modifiers == .command || modifiers == [.command, .shift], key.keyCode == .keyboardG {
                // Find Next / Find Previous.
                finder.step(forward: modifiers == .command)
            } else if let hardware = StreamedHardwareKey(usage: key.keyCode.rawValue,
                                                         characters: key.charactersIgnoringModifiers,
                                                         modifiers: modifiers) {
                heldKeys[ObjectIdentifier(press)] = hardware
                model.input(hardware.events(model.wire)[0])
            } else {
                rest.insert(press)
            }
        }
        if !rest.isEmpty { super.pressesBegan(rest, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        super.pressesEnded(releaseHeld(presses), with: event)
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        super.pressesCancelled(releaseHeld(presses), with: event)
    }

    /// Sends the key-up of each held key and returns the presses that were not ours.
    private func releaseHeld(_ presses: Set<UIPress>) -> Set<UIPress> {
        var rest = Set<UIPress>()
        for press in presses {
            if let hardware = heldKeys.removeValue(forKey: ObjectIdentifier(press)) {
                model.input(hardware.events(model.wire)[1])
            } else {
                rest.insert(press)
            }
        }
        return rest
    }


    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { keyboardChanged?(true) }
        return became
    }

    /// Dismissing the keyboard only hides it: the page's focus on the Mac stays.
    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            keyboardChanged?(false)
            cover(nil)
        }
        return resigned
    }

    /// The keys iOS lacks (Escape, Tab, arrows, shortcuts), Paste and Done.
    override var inputAccessoryView: UIView? {
        if let keyBar { return keyBar }
        let bar = StreamKeyBar(target: self, controls: controls)
        keyBar = bar
        return bar
    }

    var hasText: Bool { true }
    var autocorrectionType: UITextAutocorrectionType { get { .no } set {} }
    var autocapitalizationType: UITextAutocapitalizationType { get { .none } set {} }
    var spellCheckingType: UITextSpellCheckingType { get { .no } set {} }
    var smartQuotesType: UITextSmartQuotesType { get { .no } set {} }
    var smartDashesType: UITextSmartDashesType { get { .no } set {} }
    var keyboardType: UIKeyboardType { get { .default } set {} }
    /// A password field on the page: iOS neither suggests nor learns what is typed.
    var isSecureTextEntry: Bool { get { model.field?.inputType == "password" } set {} }
    private var secure = false

    /// The focused field changed: the keyboard's traits follow it (secure entry).
    func fieldChanged() {
        let now = isSecureTextEntry
        guard now != secure else { return }
        secure = now
        if isFirstResponder { reloadInputViews() }
    }

    func insertText(_ text: String) {
        for event in StreamedBrowserKey.typed(text, wire: model.wire) { model.input(event) }
    }

    func deleteBackward() {
        model.input(model.wire.key("Backspace", key: "Backspace", down: true))
        model.input(model.wire.key("Backspace", key: "Backspace", down: false))
    }

    func send(_ key: StreamedBrowserKey) {
        for event in key.events(model.wire) { model.input(event) }
    }

    /// The phone's clipboard text into the page (the Mac's own Paste would paste the
    /// Mac's clipboard). iOS asks the person before an app reads it.
    func pastePhoneClipboard() {
        guard let text = UIPasteboard.general.string, !text.isEmpty else { return }
        model.input(model.wire.commit(text))
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        action == #selector(paste(_:)) ? UIPasteboard.general.hasStrings : super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) { pastePhoneClipboard() }

    // The standard find actions (a key command or menu that sends them): the find bar.
    override func find(_ sender: Any?) { finder.present() }
    override func findNext(_ sender: Any?) { finder.step(forward: true) }
    override func findPrevious(_ sender: Any?) { finder.step(forward: false) }

    func done() { _ = resignFirstResponder() }
}

#endif

#if os(iOS)
/// The page's menu for one long press: it may arrive before or after the system asks
/// for the menu's rows.
@MainActor
final class StreamMenuWait {
    /// The page was asked for its menu (the menu showed).
    var asked = false
    private var result: StreamedBrowserModel.OpenMenu??
    private var waiting: [(StreamedBrowserModel.OpenMenu?) -> Void] = []

    func arrived(_ open: StreamedBrowserModel.OpenMenu?) {
        result = .some(open)
        let waiting = waiting
        self.waiting = []
        for waiter in waiting { waiter(open) }
    }

    func whenArrived(_ then: @escaping (StreamedBrowserModel.OpenMenu?) -> Void) {
        if let result { then(result) } else { waiting.append(then) }
    }
}

/// A `<select>`'s options, as Safari lists them: a tap picks one (a multiple select
/// toggles rows and Done sends them); Cancel or a swipe leaves the page as it was.
struct StreamedSelectSheet: View {
    let open: StreamedBrowserModel.OpenMenu
    let choose: (RemoteBrowserMenuChoice) -> Void
    @State private var picked: Set<Int> = []

    init(open: StreamedBrowserModel.OpenMenu, choose: @escaping (RemoteBrowserMenuChoice) -> Void) {
        self.open = open
        self.choose = choose
        let checked = open.menu.items.indices.filter { open.menu.items[$0].checked }
        _picked = State(initialValue: Set(open.menu.multiple ? checked : open.menu.selected.map { [$0] } ?? []))
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(Array(open.menu.items.enumerated()), id: \.offset) { index, item in
                    row(index, item)
                }
            }
            .listStyle(.insetGrouped)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "mobile.browser.cancel", defaultValue: "Cancel", bundle: .module)) { choose(.cancel) }
                        .accessibilityIdentifier("browser.select.cancel")
                }
                if open.menu.multiple {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(String(localized: "mobile.browser.done", defaultValue: "Done", bundle: .module)) { choose(.indices(picked.sorted())) }
                            .accessibilityIdentifier("browser.select.done")
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .accessibilityIdentifier("browser.select")
    }

    @ViewBuilder
    private func row(_ index: Int, _ item: RemoteBrowserMenuItem) -> some View {
        switch item.type {
        case "separator":
            EmptyView()
        case "group":
            Text(item.label)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
        default:
            Button {
                if open.menu.multiple {
                    if picked.contains(index) { picked.remove(index) } else { picked.insert(index) }
                } else {
                    choose(.indices([index]))
                }
            } label: {
                HStack {
                    Text(item.label).foregroundStyle(item.enabled ? Color.primary : Color.secondary)
                    Spacer()
                    if picked.contains(index) {
                        Image(systemName: "checkmark").foregroundStyle(.tint)
                    }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.cmuxPressFill)
            .disabled(!item.enabled)
            .accessibilityAddTraits(picked.contains(index) ? .isSelected : [])
            .accessibilityIdentifier("browser.select.option.\(index)")
        }
    }
}
#endif
