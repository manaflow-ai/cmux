import AppKit
import CmuxNextDesign
import Darwin

/// How full this Mac's PTY table is: the PTYs open (one `/dev/ttysNNN` node each) and the most macOS
/// allows (`kern.tty.ptmx_max`). Two cheap reads, no process scan.
struct PtyTableUsage: Equatable {
    var open: Int
    var limit: Int

    /// This Mac's table now; nil when either part cannot be read. Off the main actor: it lists `/dev`.
    @concurrent nonisolated static func read() async -> PtyTableUsage? {
        var limit: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.tty.ptmx_max", &limit, &size, nil, 0) == 0, limit > 0,
              let names = try? FileManager.default.contentsOfDirectory(atPath: "/dev") else { return nil }
        return PtyTableUsage(open: names.count(where: isPtyNode), limit: Int(limit))
    }

    /// `ttys` and three or more digits: the legacy `ttys0`..`ttysf` nodes do not count against the limit.
    nonisolated static func isPtyNode(_ name: String) -> Bool {
        guard name.hasPrefix("ttys") else { return false }
        let digits = name.dropFirst(4)
        return digits.count >= 3 && digits.allSatisfy(\.isASCII) && digits.allSatisfy(\.isNumber)
    }
}

/// What a terminal whose shell could not start for lack of a free PTY shows in its own area, where Ghostty prints
/// "Your system cannot allocate any more pty devices" into its surface (ghostty-org/ghostty b87bbd55c546,
/// src/termio/Thread.zig): what happened, how full this Mac's table is and how much of it is cmux's, and what to
/// do. Nothing to click: the shell starts by itself once a PTY is free (``TerminalNoFreePtyChrome``'s retry). Built
/// the first time a terminal needs it.
final class TerminalNoFreePtyNotice: NSView {
    private let title = ThemedLabel(labelWithString: "")
    private let detail = ThemedLabel(wrappingLabelWithString: "")
    /// The words shown, for accessibility and tests.
    private(set) var shownText = ""

    init() {
        super.init(frame: .zero)
        title.font = .systemFont(ofSize: TypeScale.body, weight: TypeScale.emphasis)
        title.ink = .primary
        title.alignment = .center
        detail.font = .monospacedDigitSystemFont(ofSize: TypeScale.detail, weight: TypeScale.regular)
        detail.ink = .secondary
        detail.alignment = .center
        detail.preferredMaxLayoutWidth = 360
        let stack = NSStackView(views: [title, detail])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = Metrics.space2
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        setAccessibilityRole(.staticText)
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// Shows the notice for a terminal of this Mac (`local`) with its table (`usage`) and the terminals cmux has
    /// open (`cmuxTerminals`); either nil (an unreadable table, another machine's terminal) leaves its part out.
    /// Returns whether the words changed.
    @discardableResult
    func show(local: Bool, usage: PtyTableUsage?, cmuxTerminals: Int?) -> Bool {
        let strings = ModuleResourceBundle.terminal
        let heading = Self.titleText(local: local, strings: strings)
        let body = Self.detailText(usage: usage, cmuxTerminals: cmuxTerminals, strings: strings)
        let text = "\(heading)\n\(body)"
        let changed = isHidden || text != shownText
        isHidden = false
        guard text != shownText else { return changed }
        title.stringValue = heading
        detail.stringValue = body
        shownText = text
        setAccessibilityLabel(shownText)
        return changed
    }

    /// "This Mac" for a terminal of this Mac, else the machine it runs on.
    static func titleText(local: Bool = true, strings: ModuleResourceBundle = .terminal) -> String {
        local
            ? strings.text("terminal.noFreePty.title", defaultValue: "This Mac is out of terminals")
            : strings.text("terminal.noFreePty.title.remote", defaultValue: "This machine is out of terminals")
    }

    /// The table's line (when known) and what to do.
    static func detailText(usage: PtyTableUsage?, cmuxTerminals: Int?, strings: ModuleResourceBundle = .terminal) -> String {
        let todo = strings.text("terminal.noFreePty.wait",
                                defaultValue: "Close tabs or apps you no longer need. The shell starts once one is free.")
        guard let usage else { return todo }
        let limit = usage.limit
        let table: String
        switch (usage.open >= limit, cmuxTerminals) {
        case (true, let cmux?):
            table = strings.text("terminal.noFreePty.full.cmux",
                                 defaultValue: "macOS allows \(limit) at a time. All are in use, \(cmux) of them by cmux.")
        case (true, nil):
            table = strings.text("terminal.noFreePty.full", defaultValue: "macOS allows \(limit) at a time. All are in use.")
        case (false, let cmux?):
            let open = usage.open
            table = strings.text("terminal.noFreePty.used.cmux",
                                 defaultValue: "macOS allows \(limit) at a time. \(open) are in use, \(cmux) of them by cmux.")
        case (false, nil):
            let open = usage.open
            table = strings.text("terminal.noFreePty.used", defaultValue: "macOS allows \(limit) at a time. \(open) are in use.")
        }
        return "\(table)\n\(todo)"
    }
}

/// The no-free-PTY notice of one terminal host: built the first time its shell finds no free PTY, with this Mac's
/// table read off the main actor when the notice appears and when cmux's count changes, not on every status update
/// (it lists `/dev`). The notice shows at once; the table's line joins it when the read returns. While it shows, the
/// shell is started again by itself (``AutoRetry``: jittered backoff while in sight), never by a Try Again button.
@MainActor
final class TerminalNoFreePtyChrome {
    private(set) var notice: TerminalNoFreePtyNotice?
    /// How many terminals cmux has open on this Mac (nil: another machine's terminal).
    private(set) var cmuxTerminals: Int?
    private var table: PtyTableUsage?
    private var tableCount: Int?
    /// The table read in flight; a newer one or a hidden notice cancels it.
    private var tableRead: Task<Void, Never>?
    /// Starts the shell again while the notice shows; made the first time it does.
    private var retry: AutoRetry?
    /// A restart was sent and the notice has not left since: the next step waits instead of sending another.
    private var restartPending = false

    var isShown: Bool { notice?.isHidden == false }
    var shownText: String? { isShown ? notice?.shownText : nil }

    /// Sets cmux's count; returns whether it changed.
    func setCmuxTerminals(_ count: Int?) -> Bool {
        guard count != cmuxTerminals else { return false }
        cmuxTerminals = count
        return true
    }

    /// Shows the notice (`showing`) or hides it; `install` adds it to the host the first time. `restart` (the tab's
    /// restart) is tried again by itself while it shows, until the link's `status` says the shell runs. Returns
    /// whether it changed.
    @discardableResult
    func sync(showing: Bool, status: TerminalConnectionStatus, restart: (@MainActor () -> Void)?,
              install: (NSView) -> Void) -> Bool {
        syncRetry(showing: showing, status: status, restart: restart)
        guard showing else {
            guard let notice, !notice.isHidden else { return false }
            tableRead?.cancel()
            notice.isHidden = true
            return true
        }
        let notice = self.notice ?? {
            let made = TerminalNoFreePtyNotice()
            self.notice = made
            install(made)
            made.addSubview(AutoRetrySightView { [weak self] in self?.retry?.setInSight($0) })
            made.addSubview(NoticeWindowSight { [weak self] in self?.retry?.setInSight(false) })
            return made
        }()
        // The table is this Mac's: read only for a terminal of this Mac (the App sets the count for those only).
        let local = cmuxTerminals != nil
        if notice.isHidden || tableCount != cmuxTerminals {
            tableCount = cmuxTerminals
            tableRead?.cancel()
            table = nil // never an older read beside a newer count
            tableRead = local ? Task { [weak self] in
                let read = await PtyTableUsage.read()
                guard !Task.isCancelled, let self, let notice = self.notice, !notice.isHidden else { return }
                self.table = read
                if notice.show(local: true, usage: read, cmuxTerminals: self.cmuxTerminals) {
                    notice.superview?.needsLayout = true
                }
            } : nil
        }
        return notice.show(local: local, usage: table, cmuxTerminals: cmuxTerminals)
    }

    /// Arms the retry while the notice shows; ends it when the shell runs (resetting its spacing), the terminal stops
    /// for another reason or the tab cannot restart. A try's in-between states (the shell starting) keep it, and the
    /// notice showing again arms the next try. A restart not yet answered (the notice never left) skips one step, so
    /// two restarts never overlap.
    private func syncRetry(showing: Bool, status: TerminalConnectionStatus, restart: (@MainActor () -> Void)?) {
        guard showing, let restart else {
            restartPending = false
            switch status {
            case .connected: retry?.succeeded()
            case .restoring, .starting: break
            default: retry?.stop()
            }
            return
        }
        let retry = self.retry ?? AutoRetry(owner: "terminal.noFreePty")
        self.retry = retry
        retry.setAttempt { [weak self] in
            guard let self, isShown else { return } // the notice showing again arms the next try
            if restartPending { restartPending = false } else { restartPending = true; restart() }
            self.retry?.failed()
        }
        if !retry.isFailing || (retry.inSight && !retry.isScheduled) { retry.failed() }
    }

    /// Lays the shown notice out in the middle of the terminal's `area` with the host's `place` (no button: the shell
    /// starts by itself); false while it is hidden.
    func layout(in area: CGRect, width: CGFloat, place: (NSView, CGFloat, (CGSize) -> CGPoint) -> CGRect) -> Bool {
        guard let notice, !notice.isHidden else { return false }
        _ = place(notice, max(0, area.width - 48)) { size in
            CGPoint(x: (width - size.width) / 2, y: area.midY - size.height / 2)
        }
        return true
    }

    /// Tells the notice's retry when the notice leaves its window (a hidden tab or workspace): ``AutoRetrySightView``
    /// reports only a window's occlusion, and its report when the notice comes back runs the next try at once.
    private final class NoticeWindowSight: NSView {
        private let left: @MainActor () -> Void

        init(left: @escaping @MainActor () -> Void) {
            self.left = left
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { left() }
        }
    }
}
