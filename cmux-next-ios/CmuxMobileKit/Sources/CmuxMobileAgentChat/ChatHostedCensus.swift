#if os(iOS) && DEBUG
import CmuxMobileDesign
import CmuxMobileMarkdown
import CmuxMobileModel
import Foundation

/// Developer builds: which SwiftUI ("hosted") rows the transcript measures and shows, by row
/// kind, and why a kind that has a native drawing was hosted. The performance dashboard sums
/// these per second (`ChatPerfSignal.count`), and the scroll bench reports them per pass:
///
/// - `chat.hostedMeasure.<kind>`, `chat.hostedMeasureMs.<kind>`: a row measured in the off-screen
///   sizer (`ChatSteadyHeights.measure`), and the main thread's CPU milliseconds for it.
/// - `chat.hostedCell.<kind>`, `chat.hostedCellMs.<kind>`: a hosted cell configured for a row,
///   and the CPU milliseconds of the configure, of the cell's layout passes (SwiftUI builds the
///   row's views there) and of its sizing passes.
/// - `chat.hostedWhy.<why>`: why the measured row was not native. A kind with a native drawing
///   adds its name (`chat.hostedWhy.open.tool`).
///
/// Every name is one of the fixed words below: a row's kind and state, never its text. With no
/// dashboard and no bench nothing is timed, built or posted.
@MainActor
enum ChatHostedCensus {
    private static var armed = false
    private static var on = false

    /// The dashboard's switch or launch variable is on, or the scroll bench runs.
    static var isOn: Bool {
        if !armed {
            armed = true
            on = reads()
            NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { on = reads() }
            }
        }
        return on
    }

    private static let launched: Bool = {
        let environment = ProcessInfo.processInfo.environment
        return environment["CMUX_MOBILE_CHAT_BENCH"] == "1" || !(environment["CMUX_MOBILE_PERF_DASHBOARD"] ?? "").isEmpty
    }()

    private static func reads() -> Bool { launched || DevSwitch.perfDashboard.current() == "on" }

    /// The calling thread's CPU time in milliseconds: what a loaded host cannot add to.
    static func cpuMs() -> Double {
        var time = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time)
        return Double(time.tv_sec) * 1000 + Double(time.tv_nsec) / 1e6
    }

    /// `row` was measured in the off-screen sizer in `cpuMs`.
    static func measured(_ row: ChatRow, cpuMs: Double, accessibilitySize: Bool, disclosures: ChatDisclosures) {
        let kind = row.censusKind
        ChatPerfSignal.count("chat.hostedMeasure." + kind)
        ChatPerfSignal.count("chat.hostedMeasureMs." + kind, cpuMs)
        let why = why(row, accessibilitySize: accessibilitySize, disclosures: disclosures)
        ChatPerfSignal.count(why == .notCandidate || why == .math ? "chat.hostedWhy." + why.rawValue : "chat.hostedWhy." + why.rawValue + "." + kind)
    }

    /// A hosted cell was configured for a row of `kind`.
    static func configured(_ kind: String, cpuMs: Double) {
        ChatPerfSignal.count("chat.hostedCell." + kind)
        ChatPerfSignal.count("chat.hostedCellMs." + kind, cpuMs)
    }

    /// `row`'s height came from its text (`ChatHostedHeights`): no view was built to measure it.
    static func fromText(_ row: ChatRow) {
        ChatPerfSignal.count("chat.hostedFromText." + row.censusKind)
    }

    /// `CMUX_MOBILE_CHAT_HEIGHT_CHECK=1`: the height from the row's text against the off-screen measure's.
    static func checked(_ row: ChatRow, fromText: CGFloat, measured: CGFloat) {
        let kind = row.censusKind
        ChatPerfSignal.count("chat.hostedTextCheck." + kind)
        guard abs(fromText - measured) > 0.5 else { return }
        ChatPerfSignal.count("chat.hostedTextMiss." + kind)
        ChatPerfSignal.count("chat.hostedTextMissPt." + kind, Double(abs(fromText - measured)))
        ChatPerfSignal.event("chat.hostedTextMiss", "\(kind) text \(Int(fromText)) measured \(Int(measured))")
    }

    /// A hosted cell of `kind` laid its row out or sized it.
    static func cellWork(_ kind: String, cpuMs: Double) {
        ChatPerfSignal.count("chat.hostedCellMs." + kind, cpuMs)
    }

    enum Why: String {
        /// The kind has no native drawing.
        case notCandidate
        /// A math block: it needs the web renderer.
        case math
        /// A paragraph or list with inline math.
        case inlineMath
        /// An accessibility text size: the SwiftUI rows stack and wrap.
        case access
        /// A disclosure (tool row, group, thought) opening or closing.
        case settling
        /// An open tool row or group, or a thought the person opened.
        case open
        /// A thought the person closed (it stays SwiftUI once touched).
        case touched
        /// A tool row whose call returned an image.
        case images
        /// A diff with Wrap Code on.
        case wrap
        /// A call still running (a tool row, a group with one, an edit), or a thought still being written.
        case running
        /// A finished edit whose diff is still being worked out.
        case diffWait
        /// Eligible, and the native layout still gave none.
        case noLayout
    }

    /// The first reason `row` is not native, in `ChatNativeEligibility.drawsNatively`'s order.
    static func why(_ row: ChatRow, accessibilitySize: Bool, disclosures: ChatDisclosures) -> Why {
        if case .block(_, let block) = row.kind, case .math = block.kind { return .math }
        guard ChatNativeEligibility.isCandidate(row.kind, more: ChatListEngine.moreNativeKinds) else { return .notCandidate }
        if accessibilitySize { return .access }
        switch row.kind {
        case .tool(let call):
            let key = "tool-\(call.id)"
            if disclosures.isSettling(key) { return .settling }
            if disclosures.isOpen(key) == true { return .open }
            if call.hasImages { return .images }
            if call.isRunning { return .running }
        case .toolGroup(let calls, _):
            let key = "group-\(calls.first?.id ?? "")"
            if disclosures.isSettling(key) { return .settling }
            if disclosures.isOpen(key) == true { return .open }
            if calls.contains(where: \.isRunning) { return .running }
        case .thought(_, let isLive):
            let key = "thought-\(row.id)"
            if disclosures.isSettling(key) { return .settling }
            if let chosen = disclosures.isOpen(key) { return chosen ? .open : .touched }
            if isLive { return .running }
        case .edit(let call, let files):
            if CmuxMobilePreferences.wrapCode() { return .wrap }
            if call.isRunning { return .running }
            if files == nil { return .diffWait }
        case .block(_, let block):
            switch block.kind {
            case .paragraph(let text): if ChatInlineText.needsWeb(text) { return .inlineMath }
            case .list(let list): if list.items.contains(where: { ChatInlineText.needsWeb($0.text) }) { return .inlineMath }
            default: break
            }
        default: break
        }
        return .noLayout
    }
}

extension ChatRow {
    /// The row's kind as one fixed word (`ChatHostedCensus`).
    var censusKind: String {
        switch kind {
        case .sessionStart: "sessionStart"
        case .prompt: "prompt"
        case .chiefContext: "chiefContext"
        case .incoming: "incoming"
        case .steer(let message): message.incoming == nil ? "steer" : "steerIncoming"
        case .block(_, let block):
            switch block.kind {
            case .heading: "heading"
            case .paragraph: "para"
            case .list: "list"
            case .code: "code"
            case .table: "table"
            case .quote: "quote"
            case .math: "math"
            case .rule: "rule"
            }
        case .thought(_, let isLive): isLive ? "thoughtLive" : "thought"
        case .worked: "worked"
        case .tool: "tool"
        case .toolGroup: "toolGroup"
        case .edit: "edit"
        case .permission: "permission"
        case .question: "question"
        case .subagents: "subagents"
        case .working: "working"
        case .editedFiles: "editedFiles"
        case .stopped: "stopped"
        case .failed: "failed"
        case .actions: "actions"
        case .nextStep: "nextStep"
        case .whoElse: "whoElse"
        case .notice: "notice"
        case .backgroundLine: "backgroundLine"
        case .subagentOf: "subagentOf"
        case .subagentFooter: "subagentFooter"
        }
    }
}
#endif
