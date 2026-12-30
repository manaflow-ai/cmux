public import AppKit
/// Native AppKit Staff Flags section shown ONLY when `/v1/me/flags` returns `staff_eligible == true`.
@MainActor public final class StaffFlagsSettingsView: NSView {
    private struct ReloadKey: Equatable {
        let isVisible: Bool
        let isLoading: Bool
        let isSaving: Bool
        let overrideCount: Int
        let errorMessage: String?
        let snapshot: StaffFlagsSnapshot?
    }

    private let service: StaffFlagsService, stack = NSStackView()
    private var rowMap: [ObjectIdentifier: (key: String, choices: [StaffFlagValue?])] = [:], actionTask: Task<Void, Never>?
    private var appliedReloadKey: ReloadKey?
    private(set) var rebuildCount = 0
    public var onVisibilityLost: (@MainActor () -> Void)?
    public override var isFlipped: Bool { true }
    public init(service: StaffFlagsService) {
        self.service = service; super.init(frame: .zero)
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 10; stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16); stack.translatesAutoresizingMaskIntoConstraints = false; addSubview(stack)
        NSLayoutConstraint.activate([stack.topAnchor.constraint(equalTo: topAnchor), stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor)])
        setAccessibilityIdentifier("cmux.staffFlags.section"); service.onChange = { [weak self] in self?.reload() }; reload()
    }
    @available(*, unavailable) public required init?(coder: NSCoder) { fatalError("unsupported") }
    public override func viewWillMove(toWindow newWindow: NSWindow?) { super.viewWillMove(toWindow: newWindow); if newWindow == nil { cancelTasks() } }; public func cancelTasks() { actionTask?.cancel(); actionTask = nil }
    public func reload() {
        let key = ReloadKey(isVisible: service.isVisible, isLoading: service.isLoading, isSaving: service.isSaving,
                            overrideCount: service.overrideCount, errorMessage: service.errorMessage, snapshot: service.snapshot)
        let aligned = appliedReloadKey == key && isHidden == !service.isVisible && (!service.isVisible || !stack.arrangedSubviews.isEmpty)
        if aligned { return }
        appliedReloadKey = key
        rebuildCount += 1
        stack.arrangedSubviews.forEach { stack.removeArrangedSubview($0); $0.removeFromSuperview() }; rowMap.removeAll()
        isHidden = !service.isVisible; guard service.isVisible else { if !service.isLoading { onVisibilityLost?() }; return }
        let header = NSStackView(); header.spacing = 8; header.alignment = .centerY
        let title = NSTextField(labelWithString: String(localized: "staffFlags.title", defaultValue: "Staff Flags", table: "Cloud", bundle: .localizedModule)); title.font = .boldSystemFont(ofSize: 13); header.addArrangedSubview(title)
        if service.overrideCount > 0 { header.addArrangedSubview(pill(String(localized: "staffFlags.overridden", defaultValue: "\(service.overrideCount) overridden", table: "Cloud", bundle: .localizedModule), color: .controlAccentColor, id: "cmux.staffFlags.overrideCount")) }
        let sp = NSView(); sp.setContentHuggingPriority(.defaultLow, for: .horizontal); header.addArrangedSubview(sp)
        let ref = NSButton(title: String(localized: "staffFlags.refresh", defaultValue: "Refresh", table: "Cloud", bundle: .localizedModule), target: self, action: #selector(didRefresh)); ref.isEnabled = !(service.isLoading || service.isSaving); header.addArrangedSubview(ref)
        let rst = NSButton(title: String(localized: "staffFlags.resetAll", defaultValue: "Reset all to defaults", table: "Cloud", bundle: .localizedModule), target: self, action: #selector(didReset)); rst.isEnabled = service.overrideCount > 0 && !service.isSaving; rst.setAccessibilityIdentifier("cmux.staffFlags.resetAll"); header.addArrangedSubview(rst)
        stack.addArrangedSubview(header); header.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32).isActive = true
        if let err = service.errorMessage { let l = NSTextField(wrappingLabelWithString: err); l.font = .systemFont(ofSize: 11); l.textColor = .systemRed; l.setAccessibilityIdentifier("cmux.staffFlags.error"); stack.addArrangedSubview(l) }
        for def in service.definitions { let r = makeRow(for: def); stack.addArrangedSubview(r); r.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32).isActive = true }
    }
    private func makeRow(for def: StaffFlagsSnapshot.Definition) -> NSView {
        let src = service.source(for: def.key) ?? "default", killed = service.isKillSwitched(def.key), tint: NSColor = src == "personal_override" ? .controlAccentColor : (killed ? .systemOrange : .secondaryLabelColor)
        let opts: [StaffFlagValue] = def.type == .boolean ? [.bool(true), .bool(false)] : (def.allowedValues ?? []).map(StaffFlagValue.string), choices: [StaffFlagValue?] = [nil] + opts.map(Optional.some)
        let top = NSStackView(); top.spacing = 8; top.alignment = .centerY
        let keyLbl = NSTextField(labelWithString: def.key); keyLbl.font = .monospacedSystemFont(ofSize: 12, weight: .medium); top.addArrangedSubview(keyLbl)
        top.addArrangedSubview(pill(service.effectiveValue(for: def.key)?.displayText ?? "-", color: .secondaryLabelColor)); top.addArrangedSubview(pill(src, color: tint))
        let sp = NSView(); sp.setContentHuggingPriority(.defaultLow, for: .horizontal); top.addArrangedSubview(sp)
        let seg = NSSegmentedControl(labels: [String(localized: "staffFlags.default", defaultValue: "Default", table: "Cloud", bundle: .localizedModule)] + opts.map(\.displayText), trackingMode: .selectOne, target: self, action: #selector(didPick(_:)))
        seg.selectedSegment = choices.firstIndex(where: { $0 == service.personalOverride(for: def.key) }) ?? 0; seg.isEnabled = !(killed || def.staffOverridable == false || service.isSaving); rowMap[ObjectIdentifier(seg)] = (def.key, choices); top.addArrangedSubview(seg)
        let box = NSStackView(views: [top]); box.orientation = .vertical; box.alignment = .leading; box.spacing = 4; top.widthAnchor.constraint(equalTo: box.widthAnchor).isActive = true
        if let d = def.description, !d.isEmpty { let dl = NSTextField(wrappingLabelWithString: d); dl.font = .systemFont(ofSize: 11); dl.textColor = .secondaryLabelColor; box.addArrangedSubview(dl) }
        if killed { let kl = NSTextField(labelWithString: String(localized: "staffFlags.killSwitch", defaultValue: "Operator kill-switch active — overrides are disabled", table: "Cloud", bundle: .localizedModule)); kl.font = .systemFont(ofSize: 11); kl.textColor = .systemOrange; box.addArrangedSubview(kl) }
        return box
    }
    private func pill(_ text: String, color: NSColor, id: String? = nil) -> NSTextField { let l = NSTextField(labelWithString: " \(text) "); l.font = .systemFont(ofSize: 10, weight: .medium); l.textColor = color; l.wantsLayer = true; l.layer?.backgroundColor = color.withAlphaComponent(0.14).cgColor; l.layer?.cornerRadius = 5; if let id { l.setAccessibilityIdentifier(id) }; return l }
    private func runAction(_ work: @escaping @MainActor () async -> Void) { actionTask?.cancel(); actionTask = Task { @MainActor in await work() } }
    @objc private func didRefresh() { runAction { [service] in await service.refresh() } }; @objc private func didReset() { runAction { [service] in await service.resetAll() } }
    @objc private func didPick(_ sender: NSSegmentedControl) { guard let e = rowMap[ObjectIdentifier(sender)], sender.selectedSegment >= 0, sender.selectedSegment < e.choices.count else { return }; let next = e.choices[sender.selectedSegment]; if next != service.personalOverride(for: e.key) { runAction { [service] in await service.setOverride(key: e.key, value: next) } } }
}
/// Hosts `StaffFlagsSettingsView` in a native AppKit utility window when verified staff opens Feature Flags.
@MainActor public final class StaffFlagsWindowPresenter: NSObject, NSWindowDelegate {
    private var window: NSWindow?, view: StaffFlagsSettingsView?, openTask: Task<Void, Never>?
    public override init() { super.init() }; public func present(service: StaffFlagsService) {
        guard service.isVisible else { close(); return }
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 420), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false); w.title = String(localized: "staffFlags.title", defaultValue: "Staff Flags", table: "Cloud", bundle: .localizedModule); w.isReleasedWhenClosed = false; w.delegate = self
            let s = NSScrollView(); s.hasVerticalScroller = true; let v = StaffFlagsSettingsView(service: service); v.translatesAutoresizingMaskIntoConstraints = false; v.onVisibilityLost = { [weak self] in self?.window?.close() }; s.documentView = v
            NSLayoutConstraint.activate([v.topAnchor.constraint(equalTo: s.contentView.topAnchor), v.leadingAnchor.constraint(equalTo: s.contentView.leadingAnchor), v.widthAnchor.constraint(equalTo: s.contentView.widthAnchor)]); w.contentView = s; w.center(); window = w; view = v
        }
        window?.makeKeyAndOrderFront(nil)
    }
    public func refreshAndPresent(service: StaffFlagsService) { openTask?.cancel(); openTask = Task { @MainActor [weak self] in await service.refresh(); guard !Task.isCancelled, service.isVisible else { return }; self?.present(service: service) } }
    public func windowWillClose(_ notification: Notification) { openTask?.cancel(); openTask = nil; view?.cancelTasks() }; public func close() { openTask?.cancel(); openTask = nil; view?.cancelTasks(); window?.close() }
}
