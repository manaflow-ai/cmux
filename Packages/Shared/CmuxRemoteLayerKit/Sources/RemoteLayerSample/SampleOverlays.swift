import AppKit
import SwiftUI

/// What a view shows outside itself, each on a button: a tooltip, a popover, an alert run as a sheet, a sheet and an
/// alert run as a modal panel, in AppKit. The SDK
/// keeps each over the pane and gives it the pane's input (PROTOCOL.md, "Tooltips, popovers, alerts and sheets").
@MainActor
final class OverlayRow: NSView, NSPopoverDelegate, NSTextFieldDelegate {
    var log: ((String) -> Void)?
    private let tooltip = NSButton(title: "Tooltip", target: nil, action: nil)
    private let popoverButton = NSButton(title: "Popover", target: nil, action: nil)
    private let alertButton = NSButton(title: "Alert", target: nil, action: nil)
    private let sheetButton = NSButton(title: "Sheet", target: nil, action: nil)
    private let modalButton = NSButton(title: "Modal", target: nil, action: nil)
    private var popover: NSPopover?
    private var sheet: NSWindow?

    override init(frame: NSRect) {
        super.init(frame: frame)
        tooltip.toolTip = "A tooltip of the helper's, shown over the pane"
        tooltip.action = #selector(tooltipPressed)
        popoverButton.action = #selector(showPopover)
        alertButton.action = #selector(showAlert)
        sheetButton.action = #selector(showSheet)
        modalButton.action = #selector(runModalAlert)
        for button in [tooltip, popoverButton, alertButton, sheetButton, modalButton] {
            button.bezelStyle = .push
            button.target = self
            addSubview(button)
        }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let width = (bounds.width - 32) / 5
        for (index, button) in [tooltip, popoverButton, alertButton, sheetButton, modalButton].enumerated() {
            button.frame = NSRect(x: CGFloat(index) * (width + 8), y: 0, width: width, height: bounds.height)
        }
    }

    @objc private func tooltipPressed() { log?("tooltip: button pressed") }

    @objc private func showPopover() {
        let content = NSViewController()
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 96))
        let label = NSTextField(labelWithString: "A popover of the helper's")
        label.frame = NSRect(x: 12, y: 66, width: 196, height: 18)
        let field = NSTextField(string: "")
        field.placeholderString = "Type in the popover"
        field.frame = NSRect(x: 12, y: 38, width: 196, height: 22)
        field.delegate = self
        field.setAccessibilityLabel("Popover text field")
        let close = NSButton(title: "Close Popover", target: self, action: #selector(closePopover))
        close.frame = NSRect(x: 12, y: 6, width: 196, height: 28)
        [label, field, close].forEach(view.addSubview)
        content.view = view
        let popover = NSPopover()
        popover.contentViewController = content
        popover.contentSize = view.frame.size
        popover.behavior = .transient
        popover.delegate = self
        self.popover = popover
        popover.show(relativeTo: popoverButton.bounds, of: popoverButton, preferredEdge: .maxY)
    }

    @objc private func closePopover() { popover?.performClose(nil) }
    func popoverDidShow(_ notification: Notification) { log?("popover: shown") }
    func popoverDidClose(_ notification: Notification) { log?("popover: closed") }
    func controlTextDidChange(_ notification: Notification) {
        if let field = notification.object as? NSTextField { log?("overlay text: \(field.stringValue)") }
    }

    @objc private func showAlert() {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "An alert of the helper's"
        alert.informativeText = "It shows over the pane and blocks only this pane."
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        log?("alert: shown")
        alert.beginSheetModal(for: window) { [weak self] response in
            // main-proof: AppKit ends a sheet on the main thread
            MainActor.assumeIsolated { self?.log?("alert: \(response == .alertFirstButtonReturn ? "OK" : "Cancel")") }
        }
    }

    /// `runModal()`: the alert as a modal panel, with the helper's main thread inside its loop until a button ends it.
    @objc private func runModalAlert() {
        let alert = NSAlert()
        alert.messageText = "A modal alert of the helper's"
        alert.informativeText = "The helper runs a modal loop until you answer."
        alert.addButton(withTitle: "Yes")
        alert.addButton(withTitle: "No")
        log?("modal: shown")
        let response = alert.runModal()
        log?("modal: \(response == .alertFirstButtonReturn ? "Yes" : "No")")
    }

    @objc private func showSheet() {
        guard let window else { return }
        let sheet = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 280, height: 132), styleMask: [.titled], backing: .buffered, defer: true)
        sheet.isReleasedWhenClosed = false
        let label = NSTextField(labelWithString: "A sheet of the helper's")
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        label.frame = NSRect(x: 20, y: 92, width: 240, height: 20)
        let field = NSTextField(string: "")
        field.placeholderString = "Type in the sheet"
        field.frame = NSRect(x: 20, y: 58, width: 240, height: 22)
        field.delegate = self
        field.setAccessibilityLabel("Sheet text field")
        let done = NSButton(title: "Done", target: self, action: #selector(endSheet))
        done.keyEquivalent = "\r"
        done.frame = NSRect(x: 180, y: 14, width: 84, height: 30)
        [label, field, done].forEach { sheet.contentView?.addSubview($0) }
        sheet.initialFirstResponder = field
        self.sheet = sheet
        log?("sheet: shown")
        window.beginSheet(sheet) { [weak self] _ in
            // main-proof: AppKit ends a sheet on the main thread
            MainActor.assumeIsolated { self?.log?("sheet: closed") }
        }
    }

    @objc private func endSheet() {
        guard let sheet else { return }
        window?.endSheet(sheet)
        self.sheet = nil
    }
}

/// The same in SwiftUI, as most helpers are written: `.help`, `.popover`, `.alert`, `.sheet`, `.confirmationDialog`,
/// and `.onHover` with a control it reveals.
struct SwiftUIOverlays: View {
    let log: @MainActor (String) -> Void
    @State private var popover = false
    @State private var alert = false
    @State private var sheet = false
    @State private var dialog = false
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 6) {
            Button("Help") { log("swiftui: help button pressed") }
                .help("A SwiftUI help tag, shown over the pane")
                .accessibilityLabel("SwiftUI Help")
            Button("Popover") { popover = true }
                .accessibilityLabel("SwiftUI Popover")
                .popover(isPresented: $popover) {
                    VStack(spacing: 8) {
                        Text("A SwiftUI popover")
                        Button("Close SwiftUI Popover") { popover = false }
                    }
                    .padding(12)
                }
            Button("Alert") { alert = true }
                .accessibilityLabel("SwiftUI Alert")
                .alert("A SwiftUI alert", isPresented: $alert) {
                    Button("Agree") { log("swiftui alert: Agree") }
                    Button("Decline", role: .cancel) { log("swiftui alert: Decline") }
                }
            Button("Sheet") { sheet = true }
                .accessibilityLabel("SwiftUI Sheet")
                .sheet(isPresented: $sheet) {
                    VStack(spacing: 12) {
                        Text("A SwiftUI sheet").font(.headline)
                        Button("Close SwiftUI Sheet") { sheet = false }
                    }
                    .padding(24)
                    .frame(minWidth: 240)
                }
            Button("Confirm") { dialog = true }
                .accessibilityLabel("SwiftUI Confirm")
                .confirmationDialog("A SwiftUI confirmation", isPresented: $dialog) {
                    Button("Delete It", role: .destructive) { log("swiftui confirm: Delete It") }
                    Button("Keep It", role: .cancel) { log("swiftui confirm: Keep It") }
                }
            HStack(spacing: 4) {
                Text(hovering ? "Hovering" : "Hover")
                if hovering {
                    Button("Revealed") { log("swiftui hover: revealed control pressed") }
                }
            }
            .onHover { inside in
                hovering = inside
                log("swiftui hover: \(inside ? "entered" : "exited")")
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("SwiftUI hover zone")
            Spacer(minLength: 0)
        }
        .controlSize(.small)
        .lineLimit(1)
        .onChange(of: popover) { _, shown in log("swiftui popover: \(shown ? "shown" : "closed")") }
        .onChange(of: sheet) { _, shown in log("swiftui sheet: \(shown ? "shown" : "closed")") }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}
