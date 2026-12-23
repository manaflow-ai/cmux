#if DEBUG || CMUX_BENCH_HOOKS
import AppKit
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
public import CmuxNextControl
import CmuxNextWakeups
public import CmuxNextSettings

/// `debug.metal_transcript` (DEBUG builds) and the launch hook: the Metal transcript prototype's debug window and the
/// switch beside the React pane. Windows open with `orderFrontRegardless` (never activating the app).
///
/// Every window takes `detail` (`normal`, the pane's default, or `verbose`: every tool and edit opened).
/// `action`: `open` (`fixture`, default `mixed-10k`; `size` for the huge sets; `appearance` `light`|`dark`; `screen`, a
/// screen's name; `width`, `height`; `stream`: append the `stream` fixture to the newest item at 30 chunks a second),
/// `bench` (`fixtures`, comma separated; `out`, the JSON path), `close`, `live` (`enabled`: the Metal transcript beside
/// every agent chat pane), `inject` (`fixture`, default `mixed-40`; `kinds`, `count`: only those, `table-tool` a Shell call with a wide table; `text`: one Markdown reply; `stream`: that reply, or the stream fixture's, streamed; `session`: a fixture's items as acpmux records into
/// a live pane's chat, so the page and the Metal side draw the same records), `replay` (`records`: a session page's JSON,
/// sent into a live pane's chat one record each `gap` ms, default 60; `session`), `scroll` (`kind`, `nth` or `offset`),
/// `select` (`from`, `to`: [block, index] on every Metal view; omitted clears), `press` (`x`, `y`: points from the
/// Metal side's top-left; the control there runs as a click's would, for a window that is not key, which takes no
/// first click), `page_click` (`selector`, `nth`, default the last: a click on the React page's element); both take
/// `session` (else the chat on screen), `state`.
@MainActor
public final class AgentPaneMetalDebug {
    /// The open debug window (`open`, `bench`, the launch hook); nil once it closes.
    private var screen: MetalTranscriptDebugWindow?

    private init() {}

    /// Opens the debug window on `CMUX_METAL_TRANSCRIPT_FIXTURE` or runs `CMUX_METAL_TRANSCRIPT_BENCH`, if set, in the
    /// React pane's look (``MacAgentPanePresenter``): Normal detail on a fixture, Verbose for the bench (so the huge
    /// fixtures' tool output and diffs draw), or `CMUX_METAL_TRANSCRIPT_DETAIL=normal|verbose`; `_SCREEN`,
    /// `_APPEARANCE`, `_FIXTURE_SIZE`, `_BENCH_OUT` as the `open` and `bench` actions take them.
    private func openFromEnvironment() {
        let environment = MetalTranscriptDebug.environment
        var params: [String: JSONValue] = [:]
        for (key, name) in [("CMUX_METAL_TRANSCRIPT_SCREEN", "screen"), ("CMUX_METAL_TRANSCRIPT_APPEARANCE", "appearance"),
                            ("CMUX_METAL_TRANSCRIPT_DETAIL", "detail"), ("CMUX_METAL_TRANSCRIPT_BENCH_OUT", "out")] {
            if let value = environment[key] { params[name] = .string(value) }
        }
        if let size = environment["CMUX_METAL_TRANSCRIPT_FIXTURE_SIZE"].flatMap(Int.init) { params["size"] = .number(Double(size)) }
        if let bench = environment["CMUX_METAL_TRANSCRIPT_BENCH"] {
            params["action"] = .string("bench")
            params["fixtures"] = .string(bench)
        } else if let fixture = environment["CMUX_METAL_TRANSCRIPT_FIXTURE"] {
            params["action"] = .string("open")
            params["fixture"] = .string(fixture)
        } else {
            return
        }
        // After the launch window's frame commit, through the socket's `open` path (a launch-time open did not show).
        AfterFrameCommit().run { [self] in _ = handle(params) }
    }

    private static func presenter(_ detail: String) -> MacAgentPanePresenter {
        MacAgentPanePresenter(detail: detail == "verbose" ? .verbose : .normal)
    }

    /// The `debug.metal_transcript` control method, holding the one instance it answers with. AppControl builds its
    /// table once at launch, so building this also schedules the launch hook (``openFromEnvironment()``): the app's own
    /// files keep no wiring for it.
    public static func method() -> ControlMethod {
        let debug = AgentPaneMetalDebug()
        debug.openFromEnvironment()
        return .mainActor("debug.metal_transcript") { call in .value(debug.handle(call.params)) }
    }

    private func handle(_ params: [String: JSONValue]) -> JSONValue {
        switch params["action"]?.stringValue ?? "state" {
        case "open":
            guard let screen = open(params) else { return .object(["error": .string("no Metal device")]) }
            let fixture = params["fixture"]?.stringValue ?? "mixed-10k"
            let size = params["size"]?.intValue
            let items = TranscriptFixtures.Set(name: fixture, size: size).map { TranscriptFixtures.items($0) } ?? []
            // A picture is the chat's "Read <path>" row and chip, its PNG the one `inject` sends.
            let mapped = AgentPaneMetalInject.pictureRows(items)
            screen.view.setItems(mapped.items)
            for image in mapped.images {
                guard let data = Data(base64Encoded: image.base64), let picture = NSBitmapImageRep(data: data)?.cgImage.flatMap(TranscriptPixels.init) else { continue }
                screen.view.surface.setImage(picture, forItemID: image.id)
            }
            if params["stream"]?.boolValue == true { Self.startStream(screen.view) }
            return state()
        case "bench":
            guard let screen = open(params) else { return .object(["error": .string("no Metal device")]) }
            let fixtures = (params["fixtures"]?.stringValue ?? "mixed-1k").split(separator: ",").map(String.init)
            Self.runBench(screen, fixtures: fixtures, size: params["size"]?.intValue, out: params["out"]?.stringValue)
            return state()
        case "close":
            screen?.window.close()
            return state()
        case "inject" where params["stream"]?.boolValue == true:
            // A prompt, then a reply streamed a few words at a time (`text`, else 6 KB of the stream fixture's Markdown).
            let fixture = TranscriptFixtures.items(.stream(bytes: 6_000)).first.map { String(decoding: $0.text, as: UTF8.self) }
            guard let session = AgentPaneMetalStream.start(params["text"]?.stringValue ?? fixture ?? "",
                                                           session: params["session"]?.stringValue) else {
                return .object(["error": .string("no agent chat pane with the Metal side (turn on `live` and open a chat)")])
            }
            return .object(["session": .string(session), "streaming": .bool(true)])
        case "inject":
            let fixture = params["fixture"]?.stringValue ?? "mixed-40"
            var items = TranscriptFixtures.Set(name: fixture, size: params["size"]?.intValue).map { TranscriptFixtures.items($0) } ?? []
            if let kinds = params["kinds"]?.stringValue {
                let picked = Swift.Set(kinds.split(separator: ",").map(String.init))
                items = Self.pick(items, kinds: picked, count: params["count"]?.intValue ?? 1)
                if picked.contains("table-tool") { items += AgentPaneMetalInject.tableTool }
            }
            // `text`: one reply of that Markdown instead (a Rust fence, say), after a prompt.
            if let text = params["text"]?.stringValue {
                items = [TranscriptItem(id: "text-prompt", role: .user, kind: .text, string: "Show it"),
                         TranscriptItem(id: "text-reply", role: .assistant, kind: .text, string: text)]
            }
            guard let sent = AgentPaneMetalSide.inject(items, session: params["session"]?.stringValue) else {
                return .object(["error": .string("no agent chat pane with the Metal side (turn on `live` and open a chat)")])
            }
            return .object(["session": .string(sent.session), "frames": .number(Double(sent.frames)),
                            "items": .number(Double(items.count))])
        case "replay":
            guard let sent = AgentPaneMetalSide.replay(params["records"]?.stringValue ?? "[]", gap: params["gap"]?.intValue ?? 60,
                                                       session: params["session"]?.stringValue) else {
                return .object(["error": .string("no agent chat pane with the Metal side, or `records` is not JSON")])
            }
            return .object(["session": .string(sent.session), "frames": .number(Double(sent.frames))])
        case "scroll":
            guard let screen else { return .object(["error": .string("no debug window")]) }
            Self.scroll(screen.view, to: params["kind"]?.stringValue, nth: params["nth"]?.intValue ?? 0,
                   offset: params["offset"]?.doubleValue)
            return state()
        case "press":
            let point = CGPoint(x: params["x"]?.doubleValue ?? 0, y: params["y"]?.doubleValue ?? 0)
            let session = params["session"]?.stringValue
            guard let action = AgentPaneMetalSide.press(at: point, session: session) else {
                return .object(["error": .string("no control there"), "side": .string(AgentPaneMetalSide.pressTarget(session))])
            }
            return .object(["pressed": .string(action)])
        case "page_click":
            guard let selector = params["selector"]?.stringValue,
                  AgentPaneMetalSide.clickPage(selector, nth: params["nth"]?.intValue,
                                                session: params["session"]?.stringValue) else {
                return .object(["error": .string("no agent chat pane with the Metal side")])
            }
            return .object(["clicked": .string(selector)])
        case "live":
            AgentPaneMetalSide.setEnabled(params["enabled"]?.boolValue ?? (AgentPaneMetalSide.paneCount == 0))
            return state()
        case "select":
            // `from`, `to`: [block, UTF-16 index] (omitted: clears), on every live side and the debug window.
            let ends = [params["from"], params["to"]].map { $0?.arrayValue?.compactMap(\.intValue) ?? [] }
            let selection = ends.allSatisfy({ $0.count == 2 })
                ? TranscriptSelection(anchor: TranscriptPosition(block: ends[0][0], index: ends[0][1]),
                                      focus: TranscriptPosition(block: ends[1][0], index: ends[1][1]))
                : nil
            let views = AgentPaneMetalSide.views + [screen?.view].compactMap { $0 }
            for view in views { view.surface.selection = selection }
            return .object(["views": .number(Double(views.count)),
                            "text": .array(views.map { .string($0.surface.selectedText ?? "") })])
        default:
            return state()
        }
    }

    private func open(_ params: [String: JSONValue]) -> MetalTranscriptDebugWindow? {
        self.screen?.window.close()
        let detail = params["detail"]?.stringValue ?? (params["action"]?.stringValue == "bench" ? "verbose" : "normal")
        let size = CGSize(width: params["width"]?.doubleValue ?? 1440, height: params["height"]?.doubleValue ?? 900)
        guard let screen = MetalTranscriptDebugWindow(size: size, presenter: Self.presenter(detail)) else { return nil }
        self.screen = screen
        screen.onClose = { [weak self, weak screen] in if self?.screen === screen { self?.screen = nil } }
        if let appearance = params["appearance"]?.stringValue {
            screen.window.appearance = NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua)
        }
        if let name = params["screen"]?.stringValue,
           let target = NSScreen.screens.first(where: { $0.localizedName.localizedCaseInsensitiveContains(name) }) {
            let visible = target.visibleFrame
            screen.window.setFrameOrigin(NSPoint(x: visible.minX + 40, y: visible.maxY - screen.window.frame.height - 40))
        }
        screen.show()
        return screen
    }

    /// Scrolls the debug window to `offset`, or to the `nth` block of a kind (`user`, `text`, `code`, `thought`,
    /// `tool`, `diff`, `image`, `table`, `list`, `quote`, `heading`), 48 points below the window's top: a still of one
    /// content type with no wheel event (a capture never activates the app).
    private static func scroll(_ view: MetalTranscriptNSView, to kind: String?, nth: Int, offset: Double?) {
        let document = view.surface.document
        if let offset { return view.benchSetOffset(offset) }
        guard let kind else { return }
        var seen = 0
        for (index, block) in document.blocks.enumerated() where block.flags.contains(.firstInItem) || block.kind == .codeLine
            || block.kind == .table || block.kind == .listItem || block.kind == .quote || block.kind == .heading {
            let item = document.items[Int(block.item)]
            let matches = switch kind {
            case "user": item.role == .user && block.flags.contains(.firstInItem)
            case "text": item.role == .assistant && item.kind == .text && block.flags.contains(.firstInItem)
            case "code": block.kind == .codeLine && (index == 0 || document.blocks[index - 1].kind != .codeLine)
            case "thought": item.kind == .thought && block.flags.contains(.firstInItem)
            case "tool": item.kind == .tool && block.flags.contains(.firstInItem)
            case "diff": item.kind == .diff && block.flags.contains(.firstInItem)
            case "image": item.kind == .image && block.flags.contains(.firstInItem)
            case "table": block.kind == .table && (index == 0 || document.blocks[index - 1].kind != .table)
            case "list": block.kind == .listItem && (index == 0 || document.blocks[index - 1].kind != .listItem)
            case "quote": block.kind == .quote && (index == 0 || document.blocks[index - 1].kind != .quote)
            case "heading": block.kind == .heading
            default: false
            }
            guard matches else { continue }
            if seen == nth { return view.benchSetOffset(max(0, document.top(of: index) - 48)) }
            seen += 1
        }
    }

    /// `count` assistant items of `kinds` (`text`: prose with no code fence, `code`: with one, `thought`, `tool`,
    /// `diff`, `image`), each after the prompt it answered: one content type at the chat's bottom for a parity still.
    private static func pick(_ items: [TranscriptItem], kinds: Swift.Set<String>, count: Int) -> [TranscriptItem] {
        var out: [TranscriptItem] = []
        var prompt: TranscriptItem?
        var taken = 0
        for item in items where taken < count {
            if item.role == .user { prompt = item; continue }
            let fenced = item.text.withUnsafeBufferPointer { bytes in
                bytes.indices.dropLast(2).contains { bytes[$0] == 96 && bytes[$0 + 1] == 96 && bytes[$0 + 2] == 96 }
            }
            let kind = switch item.kind {
            case .text: fenced ? "code" : "text"
            case .thought: "thought"
            case .tool: "tool"
            case .diff: "diff"
            case .image: "image"
            }
            guard kinds.contains(kind) else { continue }
            if let prompt { out.append(prompt) }
            prompt = nil
            out.append(item)
            taken += 1
        }
        return out
    }

    /// The bench on `fixtures`, markdown-huge at `size` bytes (default 100 MB), its results written to `out`. The
    /// window's title follows it (`state`'s `window.title`): the newest phase, then `bench done`.
    private static func runBench(_ screen: MetalTranscriptDebugWindow, fixtures: [String], size: Int?, out: String?) {
        var options = MetalTranscriptBench.Options()
        if let size { options.markdownHugeBytes = size }
        let run = MetalTranscriptBench(host: screen.view, options: options)
        let window = screen.window
        run.log = { [weak window] line in
            print(line)
            if let data = line.dropFirst("METALBENCH ".count).data(using: .utf8),
               let result = try? JSONDecoder().decode(MetalTranscriptBench.Result.self, from: data) {
                window?.title = "Metal transcript bench: \(result.fixture) \(result.phase)"
            }
        }
        let url = URL(fileURLWithPath: out ?? NSTemporaryDirectory() + "metal-bench.json")
        Task {
            let results = await run.run(fixtures: fixtures)
            MetalTranscriptBench.write(results, to: url)
            window.title = "Metal transcript bench done: \(results.count) results"
            run.log("METALBENCH wrote \(url.path)")
        }
    }

    private static func startStream(_ view: MetalTranscriptNSView) {
        let bytes = TranscriptFixtures.items(.stream(bytes: 200_000)).first?.text ?? []
        var at = 0
        var last: CFTimeInterval = 0
        view.onTick = { [weak view] link in
            guard let view, at < bytes.count, link.timestamp - last >= 1.0 / 30 else { return }
            last = link.timestamp
            let end = min(bytes.count, at + 48)
            view.appendText(Array(bytes[at..<end]))
            at = end
        }
    }

    private static func rect(_ rect: NSRect) -> JSONValue {
        .array([rect.minX, rect.minY, rect.width, rect.height].map { .number(Double($0)) })
    }

    private func state() -> JSONValue {
        var out: [String: JSONValue] = ["live": .bool(AgentPaneMetalSwitch.atLaunch || AgentPaneMetalSide.paneCount > 0),
                                        "live_panes": .number(Double(AgentPaneMetalSide.paneCount))]
        // Metal only or side by side (``AgentPaneMetalLayout``), and each live pane's Metal and page frames, pane points.
        out["layout"] = .string(AgentPaneMetalPicks().layout.rawValue)
        out["frames"] = .array(AgentPaneMetalSide.frames.map { pair in
            .object(["metal": Self.rect(pair.metal), "page": Self.rect(pair.page)])
        })
        out["first_content_ms"] = .array(AgentPaneMetalSide.firstContent.map {
            .object(["after_window_shown": .number(Double($0.shown)), "after_launch": .number(Double($0.launched))])
        })
        // The first frame at the reader's kept place; the longest the half showed nothing on screen once its page drew
        // (ms, -1: none), and what it was then.
        out["first_place_ms"] = .array(AgentPaneMetalSide.placeMarks.map { .number(Double($0.atPlace ?? -1)) })
        out["blank_frame_ms"] = .array(AgentPaneMetalSide.placeMarks.map { .number(Double($0.blank ?? -1)) })
        out["blank_why"] = .array(AgentPaneMetalSide.placeMarks.map { .string($0.why ?? "") })
        // How each pane's place was decided: its row, the anchor's record, or the bottom when the row never came.
        out["place_how"] = .array(AgentPaneMetalSide.placeMarks.map { .string($0.how ?? "") })
        // Since each pane's last seed, ms: its tail (memory, disk, none), the reset, the page drawing, the place, the frame.
        out["place_steps"] = .array(AgentPaneMetalSide.placeMarks.map { .string($0.steps.joined(separator: ", ")) })
        // Where each live half's rows come from (``AgentPaneMetalRowSource``), and what its last changes cost the main thread.
        out["rows_from"] = .array(AgentPaneMetalPageRows.states.map { .string($0) })
        // Each live half's row at its top now, the view's offset, the chat's height, and whether it is at the bottom.
        out["top_item"] = .array(AgentPaneMetalSide.views.map { view in
            let viewport = view.surface.viewport, document = view.surface.document
            guard document.blockCount > 0 else { return .string("") }
            let item = document.items[Int(document.blocks[viewport.anchorBlock].item)].id
            return .string("\(item) at \(Int(viewport.offset)) of \(Int(document.totalHeight)), bottom \(viewport.isAtBottom)")
        })
        // Each live half's blocks laid out with text past their height (DEBUG; drawn over the next block), and the last.
        out["unfit_blocks"] = .array(AgentPaneMetalSide.views.map { view in
            let stats = view.surface.document.stats
            return .string(stats.unfitBlocks == 0 ? "" : "\(stats.unfitBlocks): \(stats.lastUnfit ?? "")")
        })
        if let screen, screen.window.isVisible {
            let frame = screen.window.frame
            out["window"] = .object([
                "number": .number(Double(screen.window.windowNumber)),
                "frame": .array([frame.minX, frame.minY, frame.width, frame.height].map { .number(Double($0)) }),
                "screen": .string(screen.window.screen?.localizedName ?? ""),
                "title": .string(screen.window.title),
                "max_fps": .number(Double(screen.window.screen?.maximumFramesPerSecond ?? 0)),
                "blocks": .number(Double(screen.view.surface.document.blockCount)),
            ])
        }
        out["screens"] = .array(NSScreen.screens.map {
            .object(["name": .string($0.localizedName), "max_fps": .number(Double($0.maximumFramesPerSecond))])
        })
        return .object(out)
    }
}
#endif
