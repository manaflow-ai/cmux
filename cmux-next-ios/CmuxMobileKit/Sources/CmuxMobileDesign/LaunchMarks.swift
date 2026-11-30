#if os(iOS)
import CmuxMobileLaunchClock
import Darwin
import Foundation
import Observation
import OSLog
import QuartzCore
import SwiftUI

/// Launch to first interaction, step by step: each mark is taken once per
/// process, in milliseconds since the process started (the kernel's start time,
/// so dyld and static initializers count). Every build emits a signpost per mark
/// (subsystem `dev.cmux.mobile`, category `launch`) for Instruments, and logs
/// `timing launch <mark> (<ms>)` under the `timing` category, next to
/// `ConnectTimeline`'s connect steps.
///
/// The marks (cmux-next-ios/design/launch-tti.md):
/// - `pre_main_init`, `pre_main_cpu` (with the first mark): when the main executable's first
///   static initializer ran (dyld loaded, bound and initialized every image before it), and the CPU
///   time the process had used by then; far below `pre_main_init`, the process waited (spawned
///   suspended, disk), it did not compute. `pre_main_pageins` counts its page-ins (a count, not ms).
/// - `main`: the process's entry ran (dyld and static initializers before it)
/// - `app_init`: the App's `init` began (UIKit's start before it, after `main`)
/// - `init_hang_watch`, `init_classic_leftovers`, `init_legacy_storage`, `init_read_first`,
///   `init_auth`, `app_init_done`: each of the App's `init` steps ended
/// - `did_finish_launching`, `did_finish_launching_done`: the app delegate's launch began and ended
/// - `first_runloop`: the main thread's first free turn after the app delegate's launch
/// - `first_idle`: the main run loop first went to sleep after the launch, past UIKit's commit of
///   the frame it built (what is left to `first_frame` is the render server's)
/// - `root_init`, `root_body`: the root view was first created, and first drew its body
/// - `shell_model_start`, `shell_model_built`, `shell_model_attached`: the signed-in shell's one model
///   began, was built, and was wired to the live coordinator
/// - `shell_body`, `list_body`: the shell and the Workspaces list first drew their bodies
/// - `list_make_view`: the Workspaces list's collection view was built
/// - `list_apply`, `list_apply_done`: the list's first snapshot apply began and ended
/// - `list_layout`, `list_layout_done`: the list's first layout with a size began and ended
/// - `terminal_engine_warm`, `terminal_engine_warm_done`: the terminal engine's warm start began and ended
/// - `first_frame`: the first SwiftUI frame (the launch mark) was presented
/// - `shell_frame`: the signed-in shell's first frame was presented
/// - `workspaces_list_frame`: the Workspaces list's first frame with rows was presented (the list rig's seeded rows)
/// - `workspace_row_tap`: a workspace row was tapped
/// - `chat_composer_ready`: an agent chat's composer, or the permission bar or sudo card in its place, was on screen
///   (first frame presented; not a hidden chat face)
/// - `chat_first_row_frame`: the first readable transcript row was laid out and presented
/// - `chat_latest_output_frame`: an agent chat's transcript first presented rows while following its end (the latest output line visible)
/// - `terminal_ready`: a terminal attached to its session presented a frame
/// - `terminal_first_row_frame`: the first non-empty terminal output row was presented
/// - `terminal_key_sent`: the first single printable key a terminal's session accepted
/// - `terminal_echo_presented`: that key's byte, as text in that terminal's output, was presented
/// - `demo_done` (DEBUG): a `-cmux-mobile-demo` driver finished and its last state stopped moving
/// - `shell_still` (DEBUG, with the board): the shell's first state stopped moving
/// - `list_hold` (DEBUG): the list stress rig (`CMUX_MOBILE_LIST_PASSES=0`) holds its screen, still
///
/// Time to readable (R1) and to the Mac's frame (R2), per tap (`ReadFirstUITests`,
/// `scripts/measure/ios-network-conditions.sh leg=sim`): `rearm(tap:)` records the tap
/// (`tap_launch` is the process start, `tap_foreground`, `tap_workspace_row`) and
/// clears the content marks; then `firstContent(_:cached:)` takes, once per tap and surface,
/// `<surface>_first_content_cached` (the first frame drawn from the phone's own store) or
/// `<surface>_first_content_live` (the first frame drawn from a Mac's reply). Surfaces:
/// `workspaces`, `home`, `chats_list`, `chat`, `terminal`, and `shown` (a warm return from the
/// background: the first frame of the page it kept on screen). R1 = the earliest content mark after the
/// tap; R2 = the `_live` one. Unlike the launch marks above, these are retaken after each tap.
///
/// Cost is constant: a fixed set of names, each taken once; the one-shot
/// display link of `markNextFrame` stops at its first frame.
///
/// DEBUG builds with `CMUX_MOBILE_LAUNCH_MARKS=1` also show the marks as one
/// JSON object in a nearly transparent label, `debug.launch-marks` (its
/// accessibility value), which `LaunchTTIUITests` and the all-UI-states
/// capture suites (`UIStateCapture.swift`) read.
@MainActor
public final class LaunchMarks {
    public static let shared = LaunchMarks()

    private init() {}

    private static let signposter = OSSignposter(subsystem: "dev.cmux.mobile", category: "launch")
    private static let log = Logger(subsystem: "dev.cmux.mobile", category: "timing")

    /// The marks taken so far, in order, in ms since the process started.
    public private(set) var marks: [(name: String, ms: Double)] = []
    private var pending: Set<String> = []
    /// Runs after each mark is taken (DEBUG: the launch profile stops at `first_idle`).
    public var onMark: ((String) -> Void)?

    /// Whether `name` has been taken in this process.
    public func has(_ name: String) -> Bool { marks.contains { $0.name == name } }

    /// Takes `name` now, once per process.
    public func mark(_ name: String) {
        guard !has(name) else { return }
        if marks.isEmpty { takePreMain() }
        let ms = Date().timeIntervalSince(Self.processStart) * 1000
        marks.append((name, ms))
        Self.signposter.emitEvent("mark", "\(name, privacy: .public)")
        Self.log.info("timing launch \(name, privacy: .public) (\(Int(ms.rounded()), privacy: .public)ms)")
        #if DEBUG
        LaunchMarksBoard.shared?.update()
        #endif
        onMark?(name)
    }

    /// Takes `name` the first time the main run loop is about to sleep, after
    /// UIKit's commit of the frame built in this turn (the observer's order is
    /// the last), once per process.
    public func markWhenIdle(_ name: String) {
        guard !has(name), pending.insert(name).inserted else { return }
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, CFIndex.max) { observer, _ in
            CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes)
            // main-proof: the observer is on the main run loop.
            MainActor.assumeIsolated {
                LaunchMarks.shared.pending.remove(name)
                LaunchMarks.shared.mark(name)
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    /// The split of process start to `main` that a mark cannot take: read by the first static
    /// initializer (CmuxMobileLaunchClock), recorded with the first mark.
    private func takePreMain() {
        let clock = cmux_launch_clock()
        guard clock.valid != 0 else { return }
        marks.append(("pre_main_init", clock.wall_ms))
        marks.append(("pre_main_cpu", clock.cpu_ms))
        marks.append(("pre_main_pageins", Double(clock.pageins)))
        Self.log.info("timing launch pre_main_init (\(Int(clock.wall_ms.rounded()), privacy: .public)ms, cpu \(Int(clock.cpu_ms.rounded()), privacy: .public)ms, pageins \(clock.pageins, privacy: .public))")
    }

    /// Takes `name` when the next frame is presented (a one-shot display link),
    /// once per process: the frame that shows what was just laid out.
    public func markNextFrame(_ name: String) {
        guard !has(name), pending.insert(name).inserted else { return }
        OneFrame.after { [self] in pending.remove(name); mark(name) }
    }

    private var tapGeneration = 0

    /// A tap that should end in readable content: `tap_<name>` is retaken now and every
    /// `<surface>_first_content_*` mark is cleared, so the next ones belong to this tap.
    public func rearm(tap name: String) {
        tapGeneration &+= 1
        marks.removeAll { $0.name == "tap_\(name)" || $0.name.contains("_first_content_") }
        pending = pending.filter { !$0.contains("_first_content_") }
        mark("tap_\(name)")
    }

    /// `surface` drew its first content since the last tap: from the phone's store (`cached`) or
    /// from a Mac's reply. Taken on the next presented frame, once per tap, surface and source.
    public func firstContent(_ surface: String, cached: Bool) {
        let name = "\(surface)_first_content_\(cached ? "cached" : "live")"
        guard !has(name), pending.insert(name).inserted else { return }
        let generation = tapGeneration
        OneFrame.after { [self] in
            pending.remove(name)
            if generation == tapGeneration { mark(name) }
        }
    }

    #if DEBUG
    /// Takes `name` at the first frame after the next one where no layer in the
    /// app's windows holds an animation (a push, a sheet, a scroll settling),
    /// or once `bound` seconds pass (a spinner animates for ever), once per
    /// process: the capture suites shoot a state once it stops moving, not
    /// after a fixed pause. The walk runs once per frame, only until then.
    public func markWhenStill(_ name: String, bound: TimeInterval = 3) {
        guard !has(name), pending.insert(name).inserted else { return }
        let deadline = CACurrentMediaTime() + bound
        var frames = 0
        FrameLoop.run { [self] in
            frames += 1
            // The frame right after the change can come before its animations are added.
            guard frames > 1 else { return false }
            guard CACurrentMediaTime() >= deadline || !Self.anyLayerAnimating() else { return false }
            pending.remove(name)
            mark(name)
            return true
        }
    }

    private static func anyLayerAnimating() -> Bool {
        UIApplication.shared.connectedScenes.contains { scene in
            (scene as? UIWindowScene)?.windows.contains { !$0.isHidden && animating($0.layer) } ?? false
        }
    }

    private static func animating(_ layer: CALayer) -> Bool {
        if layer.animationKeys()?.isEmpty == false { return true }
        return layer.sublayers?.contains(where: animating) ?? false
    }
    #endif

    /// When this process started, from the kernel (falls back to the first read).
    public static let processStart: Date = {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0 else { return Date() }
        let start = info.kp_proc.p_starttime
        return Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
    }()

    /// Work summed up to the first frame (`list_cells_n`, `list_cells_ms`, ...): a count or a
    /// duration in ms, not a time since the process started. Adds nothing once `first_frame` is taken.
    public private(set) var totals: [(name: String, value: Double)] = []

    /// Adds `value` to the total `name` while the launch's first frame is still to come.
    public func add(_ name: String, _ value: Double) {
        guard !has("first_frame") else { return }
        if let index = totals.firstIndex(where: { $0.name == name }) {
            totals[index].value += value
        } else {
            totals.append((name, value))
        }
    }

    /// Times `body` into the totals `<name>_n` and `<name>_ms` while the first frame is to come.
    public func time<T>(_ name: String, _ body: () -> T) -> T {
        guard !has("first_frame") else { return body() }
        let start = CACurrentMediaTime()
        let result = body()
        add(name + "_n", 1)
        add(name + "_ms", (CACurrentMediaTime() - start) * 1000)
        return result
    }

    /// The marks and totals as one JSON object, `{"mark": ms, ...}`.
    public var json: String {
        let all = marks.map { ($0.name, $0.ms) } + totals.map { ($0.name, $0.value) }
        return "{" + all.map { String(format: "\"%@\":%.1f", $0.0, $0.1) }.joined(separator: ",") + "}"
    }
}

extension View {
    /// Marks `surface`'s first content per tap (`LaunchMarks.firstContent`): when the view appears
    /// with content, and again when its content turns from the phone's store to the Mac's reply.
    public func firstContentMark(_ surface: String, hasContent: Bool, cached: Bool) -> some View {
        onAppear { if hasContent { LaunchMarks.shared.firstContent(surface, cached: cached) } }
            .onChange(of: hasContent ? (cached ? 1 : 2) : 0) { _, state in
                if state != 0 { LaunchMarks.shared.firstContent(surface, cached: state == 1) }
            }
    }
}

/// A display link that fires once, at the next frame, then stops.
@MainActor
private final class OneFrame: NSObject {
    private var link: CADisplayLink?
    private var action: (() -> Void)?
    private static var live: Set<OneFrame> = []

    static func after(_ action: @escaping () -> Void) {
        let frame = OneFrame()
        frame.action = action
        let link = CADisplayLink(target: frame, selector: #selector(step))
        link.add(to: .main, forMode: .common)
        frame.link = link
        live.insert(frame)
    }

    @objc private func step() {
        link?.invalidate()
        link = nil
        Self.live.remove(self)
        let action = action
        self.action = nil
        action?()
    }
}

#if DEBUG
/// A display link that calls `step` every frame until it returns true.
@MainActor
private final class FrameLoop: NSObject {
    private var link: CADisplayLink?
    private var step: (() -> Bool)?
    private static var live: Set<FrameLoop> = []

    static func run(_ step: @escaping () -> Bool) {
        let loop = FrameLoop()
        loop.step = step
        let link = CADisplayLink(target: loop, selector: #selector(tick))
        link.add(to: .main, forMode: .common)
        loop.link = link
        live.insert(loop)
    }

    @objc private func tick() {
        guard let step, step() else { return }
        link?.invalidate()
        link = nil
        self.step = nil
        Self.live.remove(self)
    }
}

/// The marks for a UI test to read (`CMUX_MOBILE_LAUNCH_MARKS=1`, DEBUG only).
@MainActor
@Observable
public final class LaunchMarksBoard {
    public static let shared: LaunchMarksBoard? =
        ProcessInfo.processInfo.environment["CMUX_MOBILE_LAUNCH_MARKS"] == "1" ? LaunchMarksBoard() : nil

    public private(set) var text = "{}"
    /// The launch profile's report (`LaunchProfile`, `CMUX_MOBILE_LAUNCH_PROFILE=1`), once made.
    public var profile = ""

    func update() { text = LaunchMarks.shared.json }
}

/// The board as a nearly transparent label (`debug.launch-marks`), over the app's root.
public struct LaunchMarksProbe: View {
    public init() {}

    public var body: some View {
        if let board = LaunchMarksBoard.shared {
            Text(board.text)
                .lineLimit(1)
                .frame(width: 4, height: 4)
                .clipped()
                .opacity(0.02)
                .allowsHitTesting(false)
                .accessibilityIdentifier("debug.launch-marks")
                .accessibilityLabel(board.text)
            if !board.profile.isEmpty {
                Text(verbatim: "profile")
                    .frame(width: 4, height: 4)
                    .clipped()
                    .opacity(0.02)
                    .allowsHitTesting(false)
                    .accessibilityIdentifier("debug.launch-profile")
                    .accessibilityLabel(board.profile)
            }
        }
    }
}
#endif
#endif
