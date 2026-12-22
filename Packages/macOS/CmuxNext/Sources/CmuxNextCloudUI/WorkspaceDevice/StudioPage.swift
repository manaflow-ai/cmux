package import AppKit
import CmuxNextDaemon
import WebKit

/// These are native pane contents. The containing split, parking, selection,
/// drag targets and focus restoration are cmux's, on each window independently.
package class StudioPage: NSView {
    let work: String
    let id: String
    weak var device: StudioDevice?
    var pane: String?
    package var focusTarget: NSView { self }
    package var isPreview: Bool { self is StudioBrowserPage }
    var lastUsed = ProcessInfo.processInfo.systemUptime
    var visible: Bool { window != nil && !isHiddenOrHasHiddenAncestor }
    private var showing = false

    init(work: String, tab: String, device: StudioDevice) {
        self.work = work
        self.id = tab
        self.device = device
        super.init(frame:.zero)
    }
    package required init?(coder: NSCoder) { nil }
    package override var isFlipped: Bool { true }
    package override var acceptsFirstResponder: Bool { true }
    package override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); visibility() }
    package override func viewDidHide() { super.viewDidHide(); visibility() }
    package override func viewDidUnhide() { super.viewDidUnhide(); visibility() }

    private func visibility() {
        guard visible != showing else { return }
        showing = visible
        if !showing { suspend(); return }
        lastUsed = ProcessInfo.processInfo.systemUptime
        connect()
        refresh()
        device?.trimPages()
    }

    package func find(_ action: NSTextFinder.Action) {}
    func refresh() {}
    func connect() {}
    func suspend() {}
    func disconnect() {}
    func receivePreview(_ event: StudioMessage) {}
    func shutdown() { suspend(); disconnect(); device = nil; pane = nil }

    package static func localURL(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "http" && url.user == nil && url.password == nil &&
        ["localhost", "0.0.0.0", "127.0.0.1", "[::1]", "::1"].contains(url.host?.lowercased() ?? "")
    }
}

extension StudioDevice {
    package func content(_ key: String, in pane: String, focused: Bool) -> StudioPage? {
        guard let id = StudioKey.id(key), let i = position(id), let tab = tab(id) else { return nil }
        selected(key, focused: focused)
        guard tab.kind != .terminal else { return nil }
        let work = layout.works[i.w].id
        let page: StudioPage
        if let existing = pages[id] {
            page = existing
        } else {
            switch tab.kind {
            case .chat: page = StudioChatPage(work:work, tab:id, device:self)
            case .browser: page = StudioBrowserPage(work:work, tab:id, device:self)
            case .terminal: return nil
            }
            pages[id] = page
        }
        page.pane = pane
        page.lastUsed = ProcessInfo.processInfo.systemUptime
        return page
    }

    package func existingPage(_ key: String) -> StudioPage? {
        guard let id = StudioKey.id(key), let page = pages[id] else { return nil }
        return page
    }

    func refreshPages() {
        for page in pages.values where page.visible { page.refresh() }
    }

    func trimPages() {
        for browser in [true, false] {
            let limit = browser ? layout.preferences.previews : 8
            let pool = pages.values.filter { ($0 is StudioBrowserPage) == browser }
            let inactive = pool.filter { page in
                guard !page.visible, let i = position(page.id) else { return false }
                return layout.works[i.w].panes[i.p].selection != page.id || page.window == nil
            }.sorted { $0.lastUsed < $1.lastUsed }
            for old in inactive.prefix(max(0, pool.count - limit)) {
                pages[old.id] = nil
                old.shutdown()
                history.forget(old.id)
            }
        }
    }

    package func openPort(_ url: URL, source: String) -> Bool {
        guard StudioPage.localURL(url), let id = StudioKey.id(source), let i = position(id) else { return false }
        let pane = layout.works[i.w].panes[i.p].key
        add(.browser, in:pane, url:url.absoluteString)
        return true
    }
}

final class StudioBrowserPage: StudioPage {
    private let bar = NSTextField()
    private let back = NSButton()
    private let forward = NSButton()
    private let refreshButton = NSButton()
    private let host = NSView()
    private let status = NSTextField(wrappingLabelWithString:"")
    private var preview: StudioPreview?
    private var navigation = ""
    private var attempted = false
    override var focusTarget: NSView {
        if let view = preview?.view, view.superview != nil, !view.isHidden { return view }
        return bar
    }

    override init(work: String, tab: String, device: StudioDevice) {
        super.init(work:work, tab:tab, device:device)
        bar.placeholderString = "localhost:8000"
        bar.stringValue = device.tab(id)?.address ?? ""
        bar.bezelStyle = .roundedBezel
        bar.target = self
        bar.action = #selector(open)
        bar.setAccessibilityLabel("Workspace address")
        for (button, label, symbol, action) in [(back, "Back", "chevron.left", #selector(goBack)),
                                               (forward, "Forward", "chevron.right", #selector(goForward)),
                                               (refreshButton, "Reload", "arrow.clockwise", #selector(reload))] {
            button.bezelStyle = .accessoryBarAction
            button.image = NSImage(systemSymbolName:symbol, accessibilityDescription:label)
            button.toolTip = label
            button.target = self
            button.action = action
            addSubview(button)
        }
        back.isEnabled = false
        forward.isEnabled = false
        status.alignment = .center
        status.textColor = .secondaryLabelColor
        addSubview(bar)
        addSubview(status)
        addSubview(host)
        refresh()
    }

    required init?(coder: NSCoder) { nil }
    override func layout() {
        super.layout()
        for (i, button) in [back,forward,refreshButton].enumerated() {
            button.frame = NSRect(x:8 + 30 * CGFloat(i), y:7, width:27, height:25)
        }
        bar.frame = NSRect(x:102,y:7,width:max(0,bounds.width - 114),height:24)
        status.frame = NSRect(x:24,y:bounds.height / 2 - 16,width:max(0,bounds.width - 48),height:70)
        host.frame = NSRect(x:0,y:40,width:bounds.width,height:max(0,bounds.height - 40))
        preview?.view.frame = host.bounds
    }

    override func refresh() {
        if device?.online != true { status.stringValue = device?.detail ?? "Cloud is offline." }
        else if !attempted { status.stringValue = "Enter the port of a server running in this workspace." }
    }

    override func connect() {
        guard visible else { return }
        if let preview { preview.show(in:host, visible:true) }
        else if !bar.stringValue.isEmpty, device?.online == true { open() }
    }
    override func suspend() { preview?.show(in:host, visible:false) }
    override func disconnect() {
        navigation = ""
        preview?.close()
        preview = nil
        device?.bridge.send(["op":"previewClose","work":work,"tab":id])
        back.isEnabled = false
        forward.isEnabled = false
    }

    @objc private func goBack() { preview?.view.goBack() }
    @objc private func goForward() { preview?.view.goForward() }
    @objc private func reload() {
        if let browser = preview, !browser.view.isHidden { browser.view.reload() } else { open() }
    }
    @objc private func open() {
        guard let device, device.online, let i = device.position(id) else { return refresh() }
        var raw = bar.stringValue.trimmingCharacters(in:.whitespacesAndNewlines)
        if raw.isEmpty { raw = "localhost:8000" }
        if raw.allSatisfy(\.isNumber) { raw = "localhost:" + raw }
        if !raw.contains("://") { raw = "http://" + raw }
        guard let url = URL(string:raw), Self.localURL(url), (1...65535).contains(url.port ?? 80) else {
            status.stringValue = "Use a workspace address such as http://0.0.0.0:8000/."
            bar.selectText(nil)
            return
        }
        if let browser = preview, !browser.sameServer(as:raw) { disconnect() }
        let item = device.layout.works[i.w]
        attempted = true
        let token = StudioKey.make()
        navigation = token
        let address = url.absoluteString
        bar.stringValue = address
        device.update(id) { $0.address = address }
        device.publish()
        if item.name.isEmpty {
            status.stringValue = "Preparing workspace…"
            device.request("claim", work:work, tab:id, fields:["template":item.template]) { [weak self] response in
                guard let self, self.navigation == token else { return }
                guard response["type"] as? String == "workspace" else {
                    self.status.stringValue = response["text"] as? String ?? "Couldn’t open the workspace."
                    return
                }
                self.load(address, token:token)
            }
        } else { load(address, token:token) }
    }
    private func load(_ address: String, token: String) {
        guard visible, let device, device.online else { return }
        if preview == nil { preview = StudioPreview(work:work, tab:id, frame:host.bounds) }
        preview?.onEvent = { [weak self] event in self?.receivePreview(event) }
        preview?.begin(id:token,url:address)
        preview?.show(in:host,visible:true)
        status.stringValue = "Opening preview…"
        device.bridge.send(["op":"previewNative", "work":work, "tab":id, "request":token, "text":address])
    }

    override func receivePreview(_ event: StudioMessage) {
        guard event["request"] as? String == navigation, event["work"] as? String == work, event["tab"] as? String == id else { return }
        let text = event["text"] as? String ?? ""
        switch event["type"] as? String {
        case "preview": preview?.load(event)
        case "previewLocation":
            bar.stringValue = text
            device?.update(id) { $0.address = text }
            back.isEnabled = event["back"] as? Bool == true
            forward.isEnabled = event["forward"] as? Bool == true
            status.stringValue = ""
        case "previewError", "error": status.stringValue = text
        default: break
        }
    }
}
