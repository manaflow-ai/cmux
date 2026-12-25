import AppKit
import CmuxRemoteLayerKit

/// The sample's "cmux" row: the access to cmux the person gave this helper, and a button that uses it
/// (PROTOCOL.md, "Using cmux from a helper"). What comes back, or the refusal as `code: message`, goes to the event log.
@MainActor
final class SampleCmuxRow: NSView {
    var log: ((String) -> Void)?
    private let status = NSTextField(labelWithString: "cmux: no access")
    private let list = NSButton(title: "List Workspaces", target: nil, action: nil)
    private let request = NSButton(title: "Request Access", target: nil, action: nil)
    /// The request under way: cmux shows one card at a time.
    private var requesting: Task<Void, Never>?
    private var cmux: RemoteLayerCmux?
    /// The listing under way, so a second press does not start another.
    private var listing: Task<Void, Never>?

    override init(frame: NSRect) {
        super.init(frame: frame)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        status.setAccessibilityLabel("cmux access")
        list.bezelStyle = .push
        list.target = self
        list.action = #selector(listWorkspaces)
        request.bezelStyle = .push
        request.target = self
        request.action = #selector(requestAccess)
        addSubview(status)
        addSubview(list)
        addSubview(request)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let buttonWidth = min(140, bounds.width * 0.3)
        request.frame = NSRect(x: bounds.width - buttonWidth, y: 0, width: buttonWidth, height: bounds.height)
        list.frame = NSRect(x: bounds.width - buttonWidth * 2 - 8, y: 0, width: buttonWidth, height: bounds.height)
        status.frame = NSRect(x: 0, y: (bounds.height - 18) / 2, width: max(bounds.width - buttonWidth * 2 - 16, 0), height: 18)
    }

    /// Shows `cmux`'s access and follows its changes.
    func follow(_ cmux: RemoteLayerCmux) {
        self.cmux = cmux
        cmux.onAccess = { [weak self] _ in self?.accessChanged() }
        show()
    }

    /// The pane connected or closed: whether this cmux offers anything is known only now.
    func connectionChanged() {
        show()
    }

    private func accessChanged() {
        show()
        log?("cmux: \(describe())")
    }

    private func show() {
        status.stringValue = "cmux: \(describe())"
        status.setAccessibilityValue(describe())
    }

    private func describe() -> String {
        guard let cmux, cmux.isAvailable else { return "not offered by this cmux" }
        let level = cmux.access.rawValue == "none" ? "no access" : "\(cmux.access.rawValue) access"
        return cmux.blocked.map { "\(level) (blocked: \($0))" } ?? level
    }

    @objc private func requestAccess() {
        guard let cmux, requesting == nil else { return }
        log?("cmux: asking for control access...")
        requesting = Task { @MainActor [weak self] in
            let level = await cmux.requestAccess(.control)
            guard let self else { return }
            self.log?("cmux: access is \(level.rawValue)")
            self.requesting = nil
        }
    }

    @objc private func listWorkspaces() {
        guard let cmux, listing == nil else { return }
        log?("cmux: workspace list...")
        listing = Task { @MainActor [weak self] in
            let lines: [String]
            do {
                let output = try await cmux.run("workspace", "list")
                let all = output.split(separator: "\n").map(String.init)
                lines = all.isEmpty ? ["(no workspaces)"] : Array(all.prefix(5)) + (all.count > 5 ? ["... \(all.count - 5) more"] : [])
            } catch let error as CmuxError {
                lines = ["\(error.code): \(error.message)"]
            } catch {
                lines = ["failed: \(error.localizedDescription)"]
            }
            guard let self else { return }
            for line in lines { self.log?("cmux: \(line)") }
            self.listing = nil
        }
    }
}
