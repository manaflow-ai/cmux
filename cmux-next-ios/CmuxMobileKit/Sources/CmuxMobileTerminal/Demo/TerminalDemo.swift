#if os(iOS) && DEBUG
import CmuxMobileDesign
import SwiftUI
import UIKit

/// DEBUG only. Launch with `-CmuxMobileTerminalDemo` (optionally
/// `-CmuxMobileTerminalDemoPhases scroll,keyboard,tui,vim,attachments,artifacts`) to
/// open a mock terminal and drive it: scroll flings, keyboard show and hide,
/// composer typing, TUI mode with the keyboard, the joystick, attachments and
/// the artifacts sheet. Each phase start is appended to
/// `Documents/terminal-demo-timeline.txt` (wall clock) to line up with a recording.
public struct TerminalDemoRoot: View {
    @State private var model: TerminalModel
    @State private var host: TerminalTabHost

    public init() {
        // `-CmuxMobileTerminalDemoLight`: a light terminal theme (the Mac's
        // Solarized Light), set before the terminal engine reads its colors,
        // for this launch only: the next test's launch keeps its own theme.
        if CommandLine.arguments.contains("-CmuxMobileTerminalDemoLight") {
            CmuxMobileMacTheme.shared.apply(CmuxMobileMacAppearance(theme: .init(
                background: "#fdf6e3", foreground: "#657b83",
                palette: ["#073642", "#dc322f", "#859900", "#b58900", "#268bd2", "#d33682", "#2aa198", "#eee8d5"],
                accent: "blue")), keep: false)
        }
        let session: any TerminalSession = TerminalHostGridDemoSession.requestedSpec
            .flatMap(TerminalHostGridDemoSession.init(spec:)) ?? MockTerminalSession(
            // `-CmuxMobileTerminalDemoNoIntro`: only the login line and a prompt (nothing referenced yet).
            playsIntro: !CommandLine.arguments.contains("-CmuxMobileTerminalDemoNoIntro"), macResize: Self.macResize,
            rowCodes: CommandLine.arguments.contains("-CmuxMobileTerminalDemoRowCodes"))
        let model = TerminalModel(session: session, artifactSource: MockArtifactSource(), title: "zsh — cmux-next")
        _model = State(initialValue: model)
        _host = State(initialValue: TerminalTabHost(model: model))
    }

    public static var isRequested: Bool { CommandLine.arguments.contains("-CmuxMobileTerminalDemo") }

    /// `-CmuxMobileTerminalDemoMac`: the mock answers a resize as the Mac does
    /// (its grid, a mirror reset and a replay, a round trip later:
    /// `-CmuxMobileTerminalDemoMacMs`, default 60).
    private static var macResize: Duration? {
        guard CommandLine.arguments.contains("-CmuxMobileTerminalDemoMac") else { return nil }
        let ms = UserDefaults.standard.integer(forKey: "CmuxMobileTerminalDemoMacMs")
        return .milliseconds(ms > 0 ? ms : 60)
    }

    /// `-CmuxMobileTerminalDemoEmbedded`: the workspace tab page (TabsKit chrome
    /// insets, UIKit-presented Files and Links) instead of the standalone screen.
    private static let embedded = CommandLine.arguments.contains("-CmuxMobileTerminalDemoEmbedded")

    public var body: some View {
        Group {
            if Self.embedded {
                TerminalTabPage(host: host, insets: EdgeInsets(top: 62, leading: 0, bottom: 90, trailing: 0), isInteractive: true)
            } else {
                NavigationStack {
                    TerminalScreen(model: model)
                }
            }
        }
        // `-CmuxMobileTerminalDemoLight` also draws the key row's glass light, on a simulator
        // whose own appearance stays dark (the knob look captures).
        .preferredColorScheme(CommandLine.arguments.contains("-CmuxMobileTerminalDemoLight") ? .light : nil)
        .overlay(alignment: .topLeading) {
            // The driver's last step, for UI tests (`kbtui`).
            Text(model.demoNote)
                .font(.system(size: 2))
                .foregroundStyle(.clear)
                .allowsHitTesting(false)
                .accessibilityIdentifier("debug.terminal-demo")
        }
        .task {
            // The host grid demo is a still: no scripted phases. Its page's
            // layout goes in the step label, for UI tests.
            guard TerminalHostGridDemoSession.requestedSpec == nil else {
                for _ in 0..<20 {
                    try? await ContinuousClock().sleep(for: .milliseconds(250))
                    model.demoNote = "hostgrid " + (model.controller?.debugState ?? "-")
                }
                return
            }
            let phases = UserDefaults.standard.string(forKey: "CmuxMobileTerminalDemoPhases")?
                .split(separator: ",").map(String.init)
            await TerminalDemoDriver(model: model).run(phases: phases)
        }
    }
}

@MainActor
final class TerminalDemoDriver {
    let model: TerminalModel
    private var stepLog: [String] = []
    private var stepResizes = 0

    init(model: TerminalModel) { self.model = model }
    let clock = ContinuousClock()

    private func wait(_ seconds: Double) async {
        try? await clock.sleep(for: .milliseconds(Int(seconds * 1000)))
    }

    private func mark(_ label: String) {
        let line = String(format: "%.3f %@\n", Date().timeIntervalSince1970, label)
        print("[terminal-demo] \(line)", terminator: "")
        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let url = documents.appendingPathComponent("terminal-demo-timeline.txt")
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }

    private func type(_ text: String) async {
        for character in text {
            model.composerText.append(character)
            await wait(0.06)
        }
    }

    private func joystick(_ dx: CGFloat, _ dy: CGFloat, seconds: Double) async {
        let steps = 8
        for step in 1...steps {
            model.joystickEngine.update(CGSize(width: dx * CGFloat(step) / CGFloat(steps), height: dy * CGFloat(step) / CGFloat(steps)))
            await wait(0.02)
        }
        await wait(seconds)
    }

    /// The `knob` phase: each `JoystickLook` (`-CmuxMobileTerminalDemoKnobLooks dot,dial,...`,
    /// default all) at rest, pressed, dragged right at the middle speed and up at the top speed,
    /// `-CmuxMobileTerminalDemoKnobHold` seconds each (default 1.4). With
    /// `-CmuxMobileTerminalDemoKnobPose rest|pressed|right|up` it holds that one pose of the stored
    /// look instead, for stills.
    private func knobLooks() async {
        let engine = model.joystickEngine
        let defaults = UserDefaults.standard
        let hold = defaults.double(forKey: "CmuxMobileTerminalDemoKnobHold")
        let seconds = hold > 0 ? hold : 1.4
        func pose(_ name: String) async {
            switch name {
            case "pressed":
                engine.touching = true
                engine.update(.zero)
            case "right":
                engine.touching = true
                await joystick(20, 0, seconds: 0)
            case "up":
                engine.touching = true
                await joystick(0, -28, seconds: 0)
            default:
                engine.release()
            }
            mark("knob \(JoystickLook(stored: defaults.string(forKey: JoystickLook.defaultsKey)).rawValue) \(name)")
        }
        if let pinned = defaults.string(forKey: "CmuxMobileTerminalDemoKnobPose") {
            await pose(pinned)
            return
        }
        let looks = defaults.string(forKey: "CmuxMobileTerminalDemoKnobLooks")?
            .split(separator: ",").compactMap { JoystickLook(rawValue: String($0)) } ?? JoystickLook.allCases
        for look in looks {
            defaults.set(look.rawValue, forKey: JoystickLook.defaultsKey)
            for name in ["rest", "pressed", "right", "up", "rest"] {
                await pose(name)
                await wait(seconds)
            }
        }
    }

    /// Comes to rest with the longest streamed rows on the dock's edge, so what a style covers shows.
    private static let jumpFling: CGFloat = -2100

    /// The `jump` phase: each `TerminalJumpStyle` (`-CmuxMobileTerminalDemoJumpStyles corner,key`,
    /// default all) through every state it has, `-CmuxMobileTerminalDemoJumpHold` seconds each
    /// (default 3), or only `-CmuxMobileTerminalDemoJumpStates up,new`. The step label reads
    /// `jump STYLE STATE dock=Y rows=N` once the state stands: the dock's top edge in the page (what
    /// a style that takes no height never moves) and the new rows counted.
    private func jumpStyles() async {
        let defaults = UserDefaults.standard
        let hold = defaults.double(forKey: "CmuxMobileTerminalDemoJumpHold")
        let seconds = hold > 0 ? hold : 3
        func list(_ key: String) -> [String]? {
            defaults.string(forKey: key)?.split(separator: ",").map(String.init)
        }
        let styles = list("CmuxMobileTerminalDemoJumpStyles")?.compactMap(TerminalJumpStyle.init(rawValue:)) ?? TerminalJumpStyle.allCases
        let states = list("CmuxMobileTerminalDemoJumpStates") ?? ["bottom", "up", "new", "select", "keyboard", "hidden", "back"]
        func stream(_ command: String) { model.session.send(Data((command + "\r").utf8)) }
        stream("stream 240 0")
        await wait(3)
        for style in styles {
            defaults.set(style.rawValue, forKey: TerminalJumpStyle.defaultsKey)
            for state in states {
                model.demoNote = "jump \(style.rawValue) \(state) going"
                switch state {
                case "bottom":
                    model.scrollToBottom()
                case "up":
                    model.controller?.fling(velocity: Self.jumpFling)
                    await wait(2)
                case "new":
                    // Straight to the shell: sent from the composer it would take the reader down.
                    stream("stream 24 60")
                    await wait(2.4)
                case "select":
                    model.controller?.demoSelectWords()
                case "keyboard":
                    model.controller?.selection.clear()
                    if !model.keyboardVisible { model.toggleKeyboard() }
                    await wait(1.2)
                    if !model.isScrolledUp { model.controller?.fling(velocity: Self.jumpFling); await wait(2) }
                case "hidden":
                    if model.keyboardVisible { model.toggleKeyboard() }
                    await wait(1)
                    model.setChromeHidden(true)
                    await wait(0.6)
                default:
                    model.setChromeHidden(false)
                    await wait(0.6)
                    model.scrollToBottom()
                }
                await wait(0.8)
                let dock = Int(model.controller?.dockView.frame.minY ?? 0)
                model.demoNote = "jump \(style.rawValue) \(state) dock=\(dock) rows=\(model.jumpBadge ?? "0")"
                mark(model.demoNote)
                await wait(seconds)
            }
        }
        model.demoNote = "jump done"
    }

    func run(phases: [String]?) async {
        let all = ["scroll", "keyboard", "tui", "vim", "attachments", "artifacts", "follow", "kbcodex", "rowprobe"]
        let selected = phases ?? all
        mark("start")
        // The knob looks need no settled terminal, only its key row.
        for _ in 0..<(selected == ["knob"] || selected == ["jump"] ? 2 : 10) {
            await wait(1)
            mark("state " + (model.controller?.debugState ?? "-"))
        }
        for phase in all where selected.contains(phase) {
            mark("phase \(phase)")
            switch phase {
            case "scroll": await scroll()
            case "keyboard": await keyboard()
            case "tui": await tui()
            case "vim": await vim()
            case "attachments": await attachments()
            case "artifacts": await artifacts()
            case "follow": await follow()
            case "kbcodex": await keyboardOverCodex()
            case "rowprobe": await rowProbe()
            default: break
            }
            await wait(1)
            mark("state " + (model.controller?.debugState ?? "-"))
        }
        // Opt-in only (not in `all`): every cursor knob look at rest, pressed and dragged.
        if selected.contains("knob") { await knobLooks() }
        // Opt-in only: every Jump to bottom style in every state.
        if selected.contains("jump") { await jumpStyles() }
        // Opt-in only (not in `all`): the keyboard reversed mid-animation.
        if selected.contains("kbinterrupt") { await keyboardInterrupt() }
        if selected.contains("kbtui") { await keyboardOverTUI() }
        if selected.contains("kbclaude") { await keyboardOverTUI(command: "claude") }
        // The same with the agent's transcript streaming under its header (Aziz, 2026-12-04).
        if selected.contains("kbclaudestream") { await keyboardOverTUI(command: "claude --stream") }
        // Claude Code as it really draws: no fixed header, the whole screen
        // scrolls and is redrawn for each line (Aziz, 2026-12-04 19:4x).
        if selected.contains("kbclaudereal") { await keyboardOverTUI(command: "claude --real") }
        if selected.contains("kbclauderealstream") { await keyboardOverTUI(command: "claude --real --stream") }
        if selected.contains("kbshell") { await keyboardOverShell() }
        if selected.contains("findlower") { await findThenLowerKeyboard() }
        if selected.contains("historyfling") { await historyFling() }
        if selected.contains("photos") { await photoLibrary(keyboard: false) }
        if selected.contains("photoskb") { await photoLibrary(keyboard: true) }
        // Files and Links opened over the page and left open, for UI tests to measure.
        if selected.contains("filesopen") {
            model.showArtifacts = true
            await wait(1.5)
            model.demoNote = "files open"
        }
        mark("end")
        if let log = model.controller?.presentLog, !log.isEmpty,
           let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            try? log.joined(separator: "\n").write(to: documents.appendingPathComponent("present-log.txt"), atomically: true, encoding: .utf8)
        }
    }

    /// Find in the composer's place: opened with the keyboard up, a query typed, the keyboard
    /// lowered and raised under it, stepped, closed; then opened with the keyboard down
    /// (Aziz, 2026-12-04: "while find is on it replaces the composer bar until it's away").
    private func findThenLowerKeyboard() async {
        mark("find kb show")
        model.controller?.focusTerminal()
        await wait(1.5)
        mark("find show")
        model.showFind()
        await wait(1.5)
        for character in "Checking" {
            model.findQuery.append(character)
            model.controller?.findQueryChanged(model.findQuery)
            await wait(0.08)
        }
        await wait(1)
        mark("find lower")
        model.toggleKeyboard()
        await wait(2)
        mark("find step")
        model.findStep(forward: true)
        await wait(0.8)
        model.findStep(forward: true)
        await wait(1)
        mark("find raise")
        model.toggleKeyboard()
        await wait(2)
        mark("find hide")
        model.hideFind()
        await wait(2)
        mark("find kb down")
        model.toggleKeyboard()
        await wait(1.5)
        mark("find show, keyboard down")
        model.showFind()
        await wait(2)
        model.toggleKeyboard()
        await wait(1.5)
        mark("find hide 2")
        model.hideFind()
        await wait(1.5)
        mark("state " + (model.controller?.debugState ?? "-"))
    }

    /// D1: keyboard hide and show over Codex's short document, 10 times each.
    private func keyboardOverCodex() async {
        // Taller than the rows above the keyboard, shorter than the page (D1).
        model.composerText = "codex " + (UserDefaults.standard.string(forKey: "CmuxMobileDemoCodexRows") ?? "14")
        model.send()
        await wait(2)
        for index in 1...10 {
            mark("kb show \(index)")
            model.toggleKeyboard()
            await wait(1.8)
            mark("state " + (model.controller?.debugState ?? "-"))
            mark("kb hide \(index)")
            model.toggleKeyboard()
            await wait(1.8)
            mark("state " + (model.controller?.debugState ?? "-"))
        }
    }

    /// Round 8: which numbering each Ghostty point tag reads, over a short
    /// screen, scrollback, `clear` and more scrollback.
    private func rowProbe() async {
        func probe(_ label: String) {
            mark("probe \(label) " + (model.controller?.debugRowProbe ?? "-"))
        }
        probe("intro")
        for (label, command, seconds) in [("stream600", "stream 600 0", 6.0), ("clear", "clear", 20.0), ("stream30", "stream 30 0", 2.0),
                                          ("clear2", "clear", 2.0), ("stream3000", "stream 3000 0", 20.0)] {
            model.composerText = command
            model.send()
            await wait(seconds)
            probe(label)
            mark("state " + (model.controller?.debugState ?? "-"))
        }
    }

    /// Follows a 30 s numbered stream with no touch (termqa D7: one-frame jumps).
    private func follow() async {
        model.composerText = "stream 3000 8"
        model.send()
        await wait(32)
    }

    private func scroll() async {
        mark("fling up 7000")
        model.controller?.fling(velocity: -7000)
        await wait(3)
        mark("fling up 3500")
        model.controller?.fling(velocity: -3500)
        await wait(2.5)
        mark("fling down 9000")
        model.controller?.fling(velocity: 9000)
        await wait(3)
        mark("scroll to bottom")
        model.scrollToBottom()
        await wait(1.5)
    }

    /// Leo, 2026-11-21: "this claude code cli is often slow to scroll up and
    /// down from ios". A Mac terminal attaches with its latest rows first; a
    /// reader's first fling up slows into the top of them and asks for the
    /// older rows, which come back as a reset and a replay of the whole
    /// window. The fling runs to its end and the older rows come after it:
    /// `historyfling done stopped=N fetches=N top=ROW`.
    private func historyFling() async {
        model.composerText = "historywindow 150 2000 60"
        model.send()
        await wait(3)
        model.scrollToBottom()
        await wait(1.5)
        let before = model.controller?.flingsStoppedByReset ?? 0
        mark("fling up into the top of the rows held")
        model.controller?.flingToNearTop()
        await wait(6)
        let stopped = (model.controller?.flingsStoppedByReset ?? 0) - before
        let fetches = (model.session as? MockTerminalSession)?.historyFetches ?? 0
        model.demoNote = "historyfling done stopped=\(stopped) fetches=\(fetches) state=\(model.controller?.debugState ?? "-")"
        mark(model.demoNote)
    }

    private func keyboard() async {
        mark("keyboard show (composer)")
        model.toggleKeyboard()
        await wait(1.8)
        mark("state " + (model.controller?.debugState ?? "-"))
        mark("type")
        await type("echo hello from the composer")
        await wait(0.6)
        mark("send")
        model.send()
        await wait(1.2)
        mark("send empty (Enter)")
        model.send()
        await wait(1.2)
        mark("keyboard hide")
        model.toggleKeyboard()
        await wait(1.8)
        mark("keyboard show")
        model.toggleKeyboard()
        await wait(1.8)
        mark("keyboard hide")
        model.toggleKeyboard()
        await wait(1.5)
    }

    /// `kbinterrupt`: the keyboard key and then the terminal 0.1 s apart (the
    /// keyboard is still moving), the same calls a tap on each makes; then the
    /// keyboard key twice 0.1 s apart. Each second action reverses the first
    /// from where the keyboard is, never after it settles.
    /// `kbtui` (opt-in): vim, then the keyboard key pressed to show and hide
    /// the keyboard five times. `demoNote` (the `debug.terminal-demo` label) ends
    /// at `done.rz<before>-<after>`: the PTY resizes sent before and after.
    /// `-CmuxMobileTerminalDemoTUI htop` runs htop (it reports the mouse)
    /// instead of vim.
    /// `kbclaude` (opt-in): the same with the mock Claude Code screen (its
    /// header box on the first rows, the cursor in its input box at the
    /// bottom).
    /// `kbclaudestream` (opt-in): `kbclaude` with its transcript streaming.
    /// `kbclaudereal` (opt-in): a screen drawn as Claude Code draws its own
    /// (`claude --real`: no fixed header, everything scrolls);
    /// `kbclauderealstream`: the same, redrawn for a new line every 120 ms.
    /// A full-screen app gets the rows above the keyboard: each toggle is one
    /// resize, and the done label's `redraw=` gives how long each redraw
    /// took after the keyboard stopped (`TerminalModel.keyboardRedrawMs`).
    private func keyboardOverTUI(command: String? = nil) async {
        let program = command ?? (UserDefaults.standard.string(forKey: "CmuxMobileTerminalDemoTUI") == "htop" ? "htop" : "vim README.md")
        model.controller?.surface.sendText(program, pressReturn: true)
        // Past the resize settle (250 ms), so every size before the toggles is counted.
        await wait(2.5)
        guard model.isTUI else {
            note("done.notui")
            return
        }
        let before = model.ptyResizesSent
        note("tui.rz\(before)")
        // Keyboard down, vim settled: the UI test's first screenshot. Each
        // step outlasts the keyboard's animation, the 250 ms resize settle and
        // the UI test's screenshot on a slow simulator host: a toggle before
        // the last one settled reverses it and sends no resize.
        await wait(2.5)
        // `-CmuxMobileTerminalDemoToggle` picks how the keyboard moves:
        // `key` (the keyboard key, the default), `tap` (a tap on the
        // terminal shows it; the key hides it), `system` (shown by the key,
        // hidden from outside our code: the terminal resigns, as a swipe or
        // the system does, so only will-hide claims the rows), `reverse`
        // (shown, then hidden 80 ms later, before the Mac answers),
        // `double` (shown, hidden and shown again 100 ms apart) and `send`
        // (the composer shows it, a message is sent from it, the key hides it).
        let mode = UserDefaults.standard.string(forKey: "CmuxMobileTerminalDemoToggle") ?? "key"
        for round in 0..<5 {
            switch mode {
            case "tap":
                note("show\(round)")
                model.controller?.debugTapTerminal()
                await wait(2.5)
                note("hide\(round)")
                model.toggleKeyboard()
            case "send":
                // Leo's flow (ask-b8451d6e4b): the composer takes the keyboard,
                // a message goes from it to the app, and the keyboard key
                // then puts the keyboard away.
                note("show\(round)")
                model.focusComposer()
                await wait(1.5)
                await type("jj")
                model.send()
                await wait(0.6)
                note("hide\(round)")
                model.toggleKeyboard()
            case "system":
                note("show\(round)")
                model.toggleKeyboard()
                await wait(2.5)
                note("hide\(round)")
                _ = model.controller?.surface.resignFirstResponder()
            case "reverse":
                note("show\(round)")
                model.toggleKeyboard()
                await wait(0.08)
                note("hide\(round)")
                model.toggleKeyboard()
            case "double":
                note("show\(round)")
                model.toggleKeyboard()
                await wait(0.1)
                model.toggleKeyboard()
                await wait(0.1)
                model.toggleKeyboard()
                await wait(2.5)
                note("hide\(round)")
                model.toggleKeyboard()
            default:
                note("show\(round)")
                model.toggleKeyboard()
                await wait(2.5)
                note("hide\(round)")
                model.toggleKeyboard()
            }
            await wait(2.5)
        }
        await wait(0.5)
        note("done.rz\(before)-\(model.ptyResizesSent)")
    }

    /// `kbshell` (opt-in): the primary screen, then the keyboard key pressed
    /// to show and hide the keyboard five times. A shell never resizes for
    /// the keyboard (R1-1); `demoNote` ends at `done.rz<before>-<after>`.
    /// `-CmuxMobileTerminalDemoShell` picks what the screen shows:
    /// `prompt` (the default), `follow` (a long build log, at its end),
    /// `reading` (the same log, scrolled up), `stream` (numbered rows
    /// streaming through the toggles) or `inline` (an inline agent's box on
    /// the primary screen, like Codex CLI).
    private func keyboardOverShell() async {
        let scenario = UserDefaults.standard.string(forKey: "CmuxMobileTerminalDemoShell") ?? "prompt"
        switch scenario {
        case "follow", "reading":
            model.composerText = "cargo build"
            model.send()
            await wait(6)
            if scenario == "reading" {
                model.controller?.fling(velocity: -3500)
                await wait(2.5)
            }
        case "stream":
            model.composerText = "stream 3000 30"
            model.send()
            await wait(1.5)
        case "inline":
            model.composerText = "codex 14"
            model.send()
            await wait(2)
        case "codes":
            // Numbered rows ending in their row code (the continuity check).
            model.composerText = "rowlines 200"
            model.send()
            await wait(3)
        default:
            await wait(1)
        }
        let before = model.ptyResizesSent
        note("shell.rz\(before)")
        await wait(1.6)
        for round in 0..<5 {
            note("show\(round)")
            model.toggleKeyboard()
            await wait(2.5)
            note("hide\(round)")
            model.toggleKeyboard()
            await wait(2.5)
        }
        await wait(0.5)
        note("done.rz\(before)-\(model.ptyResizesSent)")
    }

    private func note(_ label: String) {
        mark(label)
        // Each toggle step's PTY resizes, kept as a cumulative log: a UI test
        // that misses a label (its probe reads the latest one) still reads
        // every step at the end (`done...steps=show0:1,hide0:1,...`).
        if let last = stepLog.last, last.hasSuffix(":") {
            stepLog[stepLog.count - 1] += "\(model.ptyResizesSent - stepResizes)"
        }
        if label.range(of: #"^(show|hide)\d+$"#, options: .regularExpression) != nil {
            stepLog.append(label + ":")
            stepResizes = model.ptyResizesSent
        }
        // `redraw=` before `steps=`, which readers take to the label's end.
        model.demoNote = label.hasPrefix("done.")
            ? label + ".redraw=" + model.keyboardRedrawMs.map(String.init).joined(separator: ",") + ".steps=" + stepLog.joined(separator: ",")
            : label
    }

    private func keyboardInterrupt() async {
        model.controller?.focusTerminal()
        await wait(1.5)
        for round in 1...3 {
            mark("kbinterrupt hide \(round)")
            model.toggleKeyboard()
            await wait(0.1)
            mark("kbinterrupt terminal \(round)")
            model.controller?.focusTerminal()
            await wait(1.5)
        }
        model.toggleKeyboard()
        await wait(1.5)
        for round in 1...2 {
            mark("kbinterrupt show \(round)")
            model.toggleKeyboard()
            await wait(0.1)
            mark("kbinterrupt key \(round)")
            model.toggleKeyboard()
            await wait(1.5)
        }
    }

    private func tui() async {
        mark("run htop")
        model.controller?.surface.sendText("htop", pressReturn: true)
        await wait(2.5)
        mark("keyboard show (direct)")
        model.toggleKeyboard()
        await wait(2.2)
        mark("state " + (model.controller?.debugState ?? "-"))
        mark("keyboard hide")
        model.toggleKeyboard()
        await wait(2.2)
        mark("keyboard show")
        model.toggleKeyboard()
        await wait(2)
        mark("quit htop")
        model.controller?.surface.sendText("q", pressReturn: false)
        await wait(1.5)
        mark("keyboard hide")
        model.controller?.hideKeyboard()
        await wait(1.5)
    }

    private func vim() async {
        mark("run vim")
        model.controller?.surface.sendText("vim README.md", pressReturn: true)
        await wait(1.5)
        model.controller?.focusTerminal()
        await wait(1.5)
        mark("joystick gear 1 down")
        await joystick(0, 12, seconds: 1.2)
        mark("joystick gear 2 right")
        await joystick(20, 0, seconds: 1.0)
        mark("joystick gear 3 down")
        await joystick(0, 28, seconds: 0.5)
        mark("joystick gear 3 up")
        await joystick(0, -28, seconds: 0.4)
        model.joystickEngine.release()
        await wait(0.8)
        mark("key bar arrows + esc")
        model.keyBar(.down)
        await wait(0.3)
        model.keyBar(.right)
        await wait(0.3)
        model.keyBar(.escape)
        await wait(0.5)
        mark("sticky ctrl")
        model.keyBar(.control)
        await wait(0.8)
        model.keyBar(.control)
        model.keyBar(.control)
        await wait(0.8)
        model.keyBar(.control)
        await wait(0.5)
        mark(":q")
        model.controller?.surface.sendText(":q", pressReturn: true, fullScreenApp: model.isTUI)
        await wait(1.2)
        model.controller?.hideKeyboard()
        await wait(1.5)
    }

    /// `photos`, `photoskb` (opt-in): the composer's photo library opened and closed twice, as the attach menu's
    /// Photo Library does (`showPhotoPicker`), with the keyboard down (`photos`) or up (`photoskb`); the first open
    /// builds the lazy picker. PhotosPickerSlideUITests reads each sheet from the sheet trace. It goes around the menu:
    /// in the simulator the attach menu ignores XCUITest's tap on its items, on the base as well
    /// (PhotosPickerFirstTapUITests, T53).
    private func photoLibrary(keyboard: Bool) async {
        for open in ["first", "later"] {
            if model.keyboardVisible != keyboard {
                if keyboard { model.toggleKeyboard() } else { model.hideKeyboard() }
                await wait(1.5)
            }
            if open == "first" {
                // The composer has been on screen 10 s and more: the test reads the photo library count here,
                // while the note still says so. The note changes in the same turn as the request below.
                model.demoNote = "photos ready"
                await wait(4)
            }
            mark("photo library \(open), keyboard \(keyboard ? "up" : "down")")
            model.demoNote = "photos \(open)"
            model.showPhotoPicker = true
            // Held past the sheet's settling: a fresh simulator's first system picker can be slow to come up.
            await wait(6)
            model.showPhotoPicker = false
            await wait(2)
        }
        model.demoNote = "photos done"
    }

    private func attachments() async {
        mark("photo picker")
        model.showPhotoPicker = true
        await wait(3)
        model.showPhotoPicker = false
        await wait(1.2)
        mark("file importer")
        model.showFileImporter = true
        await wait(3)
        model.showFileImporter = false
        await wait(1.2)
        mark("attachments added")
        let image = await MockArtifactSource.screenshotPNG().flatMap(UIImage.init(data:))
        model.addAttachment(ComposerAttachment(kind: .image, name: "terminal.png", thumbnail: image))
        await wait(0.4)
        if let url = try? await MockArtifactSource.recordingURL() {
            model.addAttachment(ComposerAttachment(kind: .video, name: "demo.mp4", thumbnail: await TerminalComposer.videoThumbnail(url)))
        }
        await wait(0.4)
        model.addAttachment(ComposerAttachment(kind: .file, name: "build.log", byteCount: 48_213))
        await wait(1)
        model.focusComposer()
        await wait(1.2)
        await type("summarize these")
        await wait(0.8)
        mark("send with attachments")
        model.send()
        await wait(1.5)
        model.controller?.hideKeyboard()
        await wait(1.5)
    }

    private func artifacts() async {
        mark("artifacts sheet")
        model.showArtifacts = true
        await wait(2.5)
        for reference in ["index.html", "README.md", "screenshots/terminal.png", "src/link/mux.rs", "recordings/demo.mp4"] {
            guard let artifact = model.artifacts.first(where: { $0.reference == reference }) else { continue }
            mark("preview \(reference)")
            model.previewShowsSource = false
            model.artifactPath = [artifact]
            await wait(2.5)
            if artifact.kind == .html || artifact.kind == .markdown {
                mark("source \(reference)")
                model.previewShowsSource = true
                await wait(2)
            }
            model.artifactPath = []
            await wait(1)
        }
        model.showArtifacts = false
        await wait(1)
    }
}
#endif
