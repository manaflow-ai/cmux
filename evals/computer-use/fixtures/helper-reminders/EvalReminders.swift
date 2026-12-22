// SPDX-License-Identifier: MIT
import AppKit
import CmuxRemoteLayerKit
import SwiftUI

// The app the helper-pane accessibility tier drives (cueval/ax_tier.py): a small reminders app, the same view in a cmux
// pane and in a window of its own. Copied into the bundled sample for an eval build only (README.md, "Helper panes").
//
//   --eval-reminders STATE   shows it; STATE.<n>.json is pane n's state, rewritten after every change
//   --eval-no-elements       never gives cmux its own elements, as on a macOS without the means: the pane shows its copy
//   --eval-size WxH          the standalone window's content size
//   --eval-origin X,Y        its top left on screen, in accessibility coordinates
//
// SIGUSR1 reads one JSON command from STATE.cmd: {"pane": n, "op": "reset" | "scroll", "speed": points per second}.
// The state is the only judge of a trial: `counts` has how often each control acted, so an action that ran twice shows.

@MainActor
final class EvalModel: ObservableObject {
    struct Item: Identifiable {
        let id: Int
        var title: String
        var done = false
    }

    static let words = ["water plants", "call the bank", "buy stamps", "book dentist", "renew passport", "fix the lamp",
                        "return library books", "clean the oven", "order printer ink", "pay the rent", "wash the car",
                        "back up photos", "sharpen knives", "sell the bike", "visit grandma", "learn a chord",
                        "paint the fence", "test smoke alarm", "write to Sam", "plan the picnic"]
    static func fresh() -> [Item] { (1...60).map { Item(id: $0, title: "\(words[($0 - 1) % words.count]) \($0)") } }

    @Published var items = EvalModel.fresh()
    @Published var draft = "" { didSet { changed("draft", draft, oldValue) } }
    @Published var search = "" { didSet { changed("search", search, oldValue) } }
    @Published var selected = 1
    @Published var title = "water plants 1" { didSet { changed("title", title, oldValue) } }
    @Published var flagged = false { didSet { changed("flag", flagged, oldValue) } }
    @Published var priority = 3.0 { didSet { changed("priority", priority, oldValue) } }
    @Published var list = "Home" { didSet { changed("list", list, oldValue) } }
    @Published var info = false

    let kit = EvalKitStrip(frame: .zero)
    let feed = EvalFeed(frame: .zero)
    private let path: String
    private let pane: Int
    private var counts: [String: Int] = [:]
    private var log: [[String]] = []
    private var sequence = 0
    private var quiet = false
    /// Tells cmux the content changed, as the SDK asks of an app whose change no input caused.
    var onContent: (() -> Void)?

    init(path: String, pane: Int) {
        self.path = "\(path).\(pane).json"
        self.pane = pane
        kit.act = { [weak self] in self?.record($0, $1) }
        feed.act = { [weak self] in self?.record($0, $1) }
        feed.moved = { [weak self] in self?.onContent?() }
        write()
    }

    var shown: [Item] { search.isEmpty ? items : items.filter { $0.title.localizedCaseInsensitiveContains(search) } }

    private func changed<T: Equatable>(_ name: String, _ new: T, _ old: T) {
        if new != old { record(name, "\(new)") }
    }

    func record(_ name: String, _ value: String) {
        guard !quiet else { return }
        counts[name, default: 0] += 1
        log.append([String(DispatchTime.now().uptimeNanoseconds), name, value])
        write()
        onContent?()
    }

    func add() {
        guard !draft.isEmpty else { return record("add-empty", "") }
        items.insert(Item(id: (items.map(\.id).max() ?? 0) + 1, title: draft), at: 0)
        record("add", draft)
        draft = ""
    }

    func toggle(_ id: Int, _ on: Bool) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].done = on
        record("done-\(id)", "\(on)")
    }

    func edit(_ id: Int) {
        guard let item = items.first(where: { $0.id == id }) else { return }
        selected = id
        quiet = true
        title = item.title
        quiet = false
        record("edit-\(id)", item.title)
    }

    func save() {
        if let index = items.firstIndex(where: { $0.id == selected }) { items[index].title = title }
        record("save", title)
    }

    func command() {
        let cmd = (path as NSString).deletingPathExtension.replacingOccurrences(of: ".\(pane)", with: "", options: [.backwards, .anchored]) + ".cmd"
        guard let data = FileManager.default.contents(atPath: cmd),
              let ask = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (ask["pane"] as? Int ?? pane) == pane else { return }
        if ask["op"] as? String == "scroll" { feed.run(speed: ask["speed"] as? Double ?? 0) }
        if ask["op"] as? String == "reset" { reset() }
        write()
        onContent?()
    }

    private func reset() {
        quiet = true
        feed.run(speed: 0)
        items = Self.fresh()
        (draft, search, selected, title) = ("", "", 1, "water plants 1")
        (flagged, priority, list, info) = (false, 3, "Home", false)
        kit.reset()
        feed.home()
        kit.window?.makeFirstResponder(nil)
        (counts, log) = ([:], [])
        quiet = false
    }

    private func write() {
        sequence += 1
        let values: [String: Any] = [
            "draft": draft, "search": search, "selected": selected, "title": title, "flag": flagged, "priority": priority,
            "list": list, "info": info, "done": items.filter(\.done).map(\.id), "saved": items.first { $0.id == selected }?.title ?? "",
            "first": items.first?.title ?? "", "items": items.count, "kit": kit.values, "feed_y": feed.offset, "feed_speed": feed.speed,
        ]
        let state: [String: Any] = ["pid": Int(getpid()), "pane": pane, "seq": sequence, "counts": counts, "values": values, "log": log.suffix(200).map { $0 }]
        guard let data = try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys]) else { return }
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }
}

struct EvalReminders: View {
    @ObservedObject var model: EvalModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("New reminder", text: $model.draft).accessibilityIdentifier("new-title").frame(width: 190)
                Button("Add") { model.add() }.accessibilityIdentifier("add")
                TextField("Search", text: $model.search).accessibilityIdentifier("search").frame(width: 150)
                Text("\(model.shown.count) shown").accessibilityIdentifier("shown-count")
            }
            HStack(alignment: .top, spacing: 12) {
                List(model.shown) { item in
                    HStack {
                        Toggle(item.title, isOn: Binding(get: { item.done }, set: { model.toggle(item.id, $0) }))
                            .toggleStyle(.checkbox).accessibilityIdentifier("done-\(item.id)")
                        Spacer()
                        Button("Edit") { model.edit(item.id) }.accessibilityIdentifier("edit-\(item.id)")
                    }
                }
                .accessibilityIdentifier("reminders")
                .frame(width: 320, height: 250)
                VStack(alignment: .leading, spacing: 8) {
                    Text("Reminder \(model.selected)").font(.headline).accessibilityIdentifier("detail-heading")
                    HStack {
                        TextField("Title", text: $model.title).accessibilityIdentifier("detail-title")
                        Button("Save") { model.save() }.accessibilityIdentifier("save")
                    }
                    Toggle("Flagged", isOn: $model.flagged).toggleStyle(.checkbox).accessibilityIdentifier("flag")
                    HStack {
                        Text("Priority \(Int(model.priority))").accessibilityIdentifier("priority-value")
                        Slider(value: $model.priority, in: 0...10, step: 1).accessibilityIdentifier("priority").accessibilityLabel("Priority")
                    }
                    Picker("List", selection: $model.list) {
                        ForEach(["Home", "Work", "Errands"], id: \.self) { Text($0) }
                    }
                    .accessibilityIdentifier("list-picker")
                    HStack {
                        Button("Info") { model.info = true; model.record("info", "open") }
                            .accessibilityIdentifier("info")
                            .popover(isPresented: $model.info) {
                                VStack {
                                    Text("Created today")
                                    Button("Got it") { model.info = false; model.record("info-confirm", "") }.accessibilityIdentifier("info-confirm")
                                }
                                .padding()
                            }
                        Menu("More") {
                            Button("Duplicate") { model.record("duplicate", "") }
                            Button("Archive") { model.record("archive", "") }
                        }
                        .accessibilityIdentifier("more").frame(width: 100)
                    }
                }
                .frame(width: 300)
            }
            EvalHosted(view: model.kit).frame(height: 60)
            EvalHosted(view: model.feed).frame(width: 420, height: 170)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

struct EvalHosted<Content: NSView>: NSViewRepresentable {
    let view: Content
    func makeNSView(context: Context) -> Content { view }
    func updateNSView(_ view: Content, context: Context) {}
}

/// Plain AppKit controls, beside the SwiftUI ones.
@MainActor
final class EvalKitStrip: NSView, NSTextFieldDelegate {
    var act: ((String, String) -> Void)?
    private var presses = 0
    private let press = NSButton(title: "Kit Press", target: nil, action: nil)
    private let plain = NSButton(title: "Kit Plain", target: nil, action: nil)
    private let check = NSButton(checkboxWithTitle: "Kit Check", target: nil, action: nil)
    private let field = NSTextField(string: "kit text")
    private let slider = NSSlider(value: 2, minValue: 0, maxValue: 10, target: nil, action: nil)
    private let pop = NSPopUpButton(frame: .zero, pullsDown: false)

    override init(frame: NSRect) {
        super.init(frame: frame)
        pop.addItems(withTitles: ["Alpha", "Beta", "Gamma"])
        field.delegate = self
        slider.setAccessibilityLabel("Kit Slider")
        field.setAccessibilityLabel("Kit Field")
        let all: [(NSControl, String, Selector?, NSRect)] = [
            (press, "kit-press", #selector(pressed), NSRect(x: 0, y: 30, width: 130, height: 28)),
            (plain, "kit-plain", #selector(plainPressed), NSRect(x: 140, y: 30, width: 100, height: 28)),
            (check, "kit-check", #selector(checked), NSRect(x: 250, y: 32, width: 100, height: 24)),
            (field, "kit-field", nil, NSRect(x: 0, y: 2, width: 200, height: 24)),
            (slider, "kit-slider", #selector(slid), NSRect(x: 210, y: 2, width: 160, height: 24)),
            (pop, "kit-pop", #selector(picked), NSRect(x: 380, y: 0, width: 110, height: 28)),
        ]
        for (control, name, action, place) in all {
            control.frame = place
            control.setAccessibilityIdentifier(name)
            control.target = self
            control.action = action
            addSubview(control)
        }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var values: [String: Any] {
        ["presses": presses, "check": check.state == .on, "field": field.stringValue, "slider": slider.doubleValue, "pop": pop.titleOfSelectedItem ?? ""]
    }

    func reset() {
        presses = 0
        press.title = "Kit Press"
        check.state = .off
        field.stringValue = "kit text"
        slider.doubleValue = 2
        pop.selectItem(at: 0)
    }

    @objc private func pressed() {
        presses += 1
        press.title = "Kit Pressed \(presses)"
        act?("kit-press", "\(presses)")
    }

    @objc private func plainPressed() { act?("kit-plain", "") }
    @objc private func checked() { act?("kit-check", check.state == .on ? "on" : "off") }
    @objc private func slid() { act?("kit-slider", "\(slider.doubleValue)") }
    @objc private func picked() { act?("kit-pop", pop.titleOfSelectedItem ?? "") }
    func controlTextDidChange(_ notification: Notification) { act?("kit-field", field.stringValue) }
}

/// A list that can scroll by itself, up and down at a steady speed: what an automation tool meets while content moves.
@MainActor
final class EvalFeed: NSScrollView {
    var act: ((String, String) -> Void)?
    var moved: (() -> Void)?
    private(set) var speed = 0.0
    private var timer: DispatchSourceTimer?
    private var last = DispatchTime.now()
    private var direction = 1.0
    static let row: CGFloat = 28, rows = 120

    private final class Flipped: NSView {
        override var isFlipped: Bool { true }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        let page = Flipped(frame: NSRect(x: 0, y: 0, width: 400, height: Self.row * CGFloat(Self.rows)))
        for n in 1...Self.rows {
            let y = Self.row * CGFloat(n - 1)
            let label = NSTextField(labelWithString: "Item \(n)")
            label.frame = NSRect(x: 8, y: y + 5, width: 120, height: 18)
            let open = NSButton(title: "Open \(n)", target: self, action: #selector(opened(_:)))
            open.tag = n
            open.frame = NSRect(x: 220, y: y, width: 110, height: 26)
            open.setAccessibilityIdentifier("feed-open-\(n)")
            page.addSubview(label)
            page.addSubview(open)
        }
        documentView = page
        hasVerticalScroller = true
        borderType = .lineBorder
        setAccessibilityIdentifier("feed")
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var offset: Double { contentView.bounds.origin.y }

    @objc private func opened(_ sender: NSButton) { act?("feed-open-\(sender.tag)", String(format: "%.1f", offset)) }

    func home() { place(0) }

    private func place(_ y: Double) {
        contentView.scroll(to: NSPoint(x: 0, y: y))
        reflectScrolledClipView(contentView)
    }

    func run(speed: Double) {
        self.speed = speed
        timer?.cancel()
        timer = nil
        guard speed > 0 else { return }
        last = .now()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: 1.0 / 60)
        timer.setEventHandler { [weak self] in
            // main-proof: the timer's queue is the main queue
            MainActor.assumeIsolated { self?.tick() }
        }
        timer.resume()
        self.timer = timer
    }

    private func tick() {
        let now = DispatchTime.now()
        let elapsed = Double(now.uptimeNanoseconds - last.uptimeNanoseconds) / 1e9
        last = now
        let end = Double(Self.row) * Double(Self.rows) - Double(contentView.bounds.height)
        var y = offset + direction * speed * elapsed
        if y >= end { (y, direction) = (end, -1) }
        if y <= 0 { (y, direction) = (0, 1) }
        place(y)
        moved?()
    }
}

@MainActor
enum EvalMode {
    private static var models: [EvalModel] = []
    private static var signals: DispatchSourceSignal?

    private static func argument(_ name: String) -> String? {
        let all = CommandLine.arguments
        return all.firstIndex(of: name).flatMap { all.indices.contains($0 + 1) ? all[$0 + 1] : nil }
    }

    private static func make(_ path: String) -> EvalModel {
        let model = EvalModel(path: path, pane: models.count + 1)
        models.append(model)
        return model
    }

    /// Runs the eval app instead of the sample when the process was asked for it; never returns then.
    static func runIfAsked() {
        guard let path = argument("--eval-reminders") else { return }
        signal(SIGUSR1, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        source.setEventHandler {
            // main-proof: the source's queue is the main queue
            MainActor.assumeIsolated { models.forEach { $0.command() } }
        }
        source.resume()
        signals = source
        let token = NSSelectorFromString("remoteTokenForLocalUIElement:")
        if CommandLine.arguments.contains("--eval-no-elements"), let kind = NSClassFromString("NSAccessibilityRemoteUIElement"),
           let method = class_getClassMethod(kind, token) {
            let none: @convention(block) (AnyObject, AnyObject) -> AnyObject? = { _, _ in nil }
            method_setImplementation(method, imp_implementationWithBlock(none))
        }
        if ProcessInfo.processInfo.environment["CMUX_REMOTE_LAYER_FD"] != nil {
            RemoteLayerHelper(name: "Eval Reminders") { _, _ in
                let model = make(path)
                let surface = RemoteLayerSurface(view: NSHostingView(rootView: EvalReminders(model: model)))
                model.onContent = { [weak surface] in surface?.contentDidChange() }
                return surface
            }.run()
        }
        standalone(path)
    }

    private static func standalone(_ path: String) -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        func pair(_ name: String, _ split: Character, _ other: NSPoint) -> NSPoint {
            let parts = (argument(name) ?? "").split(separator: split).compactMap { Double($0) }
            return parts.count == 2 ? NSPoint(x: parts[0], y: parts[1]) : other
        }
        let size = pair("--eval-size", "x", NSPoint(x: 700, y: 640)), origin = pair("--eval-origin", ",", NSPoint(x: 60, y: 60))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: size.x, height: size.y),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Eval Reminders"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: EvalReminders(model: make(path)))
        window.setContentSize(NSSize(width: size.x, height: size.y))
        if let screen = NSScreen.screens.first { window.setFrameTopLeftPoint(NSPoint(x: origin.x, y: screen.frame.height - origin.y)) }
        DispatchQueue.main.async {
            window.makeKeyAndOrderFront(nil)
            app.activate()
        }
        withExtendedLifetime(window) { app.run() }
        exit(0)
    }
}
