import AppKit
public import CmuxHomeCore
import CmuxNextDesign
public import CmuxNextHomeModel

/// "Message Requests" (plans/cmux-next/home-messaging-invites/DESIGN.md 2.3): invites from
/// people the user has not talked to, each with Accept, Decline and Block. They made no sound
/// and badge nothing; the sender learns nothing from a decline or a block. Accept closes the
/// sheet on the conversation; the others take the request off the sheet.
public final class HomeRequestsSheet: HomeSheetController {
    /// The host answers through the request model; false keeps the request and says it failed.
    public var onAnswer: (ConversationID, HomeRequestAnswer) async -> Bool = { _, _ in false }
    private var requests: [HomeMessageRequest]
    private let list = NSStackView()
    private struct RowMetricsKey: Equatable {
        let fontScale: CGFloat
        let space1: CGFloat
        let space2: CGFloat
        let space6: CGFloat
    }

    private struct RenderedRow {
        let request: HomeMessageRequest
        let view: NSView
        let buttonIDs: [ObjectIdentifier]
        let metrics: RowMetricsKey
    }

    /// Each answer button's request and answer.
    private var choices: [ObjectIdentifier: (ConversationID, HomeRequestAnswer)] = [:]
    private var renderedRows: [ConversationID: RenderedRow] = [:]
    private var emptyView: ThemedLabel?
    private var emptyFontScale: CGFloat?
    // task-owner: the one answer in flight; ends with its reply
    private var answering: Task<Void, Never>?
    var rowBuildCount = 0
    var emptyBuildCount = 0
    var listView: NSStackView { list }
    var choiceCount: Int { choices.count }

    public init(requests: [HomeMessageRequest]) {
        self.requests = requests
        super.init(title: HomeConversationStrings.requestsTitle, primary: HomeConversationStrings.requestsDone)
    }

    override func addContent(to stack: NSStackView) {
        let body = ThemedLabel(wrappingLabelWithString: HomeConversationStrings.requestsBody)
        body.font = Typography.caption
        body.ink = .secondary
        body.preferredMaxLayoutWidth = Self.width
        stack.addArrangedSubview(body)
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = Metrics.space4
        list.setAccessibilityIdentifier("cmux.home.requests.list")
        stack.addArrangedSubview(list)
        reloadList()
    }

    static var width: CGFloat { 420 - 2 * Metrics.space6 }

    /// Replaces the shown requests (the model listed them again).
    public func update(_ requests: [HomeMessageRequest]) {
        let changed = requests != self.requests
        self.requests = requests
        if isViewLoaded, changed || !matchesCurrentMetrics() { reloadList() }
    }

    private func currentMetrics() -> RowMetricsKey {
        RowMetricsKey(fontScale: Typography.userScale, space1: Metrics.space1, space2: Metrics.space2, space6: Metrics.space6)
    }

    private func matchesCurrentMetrics() -> Bool {
        if requests.isEmpty {
            return emptyView != nil && emptyFontScale == Typography.userScale
        }
        let metrics = currentMetrics()
        return renderedRows.values.allSatisfy { $0.metrics == metrics }
    }

    func reloadList() {
        let fontScale = Typography.userScale
        guard !requests.isEmpty else {
            renderedRows.removeAll(keepingCapacity: false)
            choices.removeAll(keepingCapacity: false)
            let none: ThemedLabel
            if let existing = emptyView, emptyFontScale == fontScale {
                none = existing
            } else {
                let label = ThemedLabel(labelWithString: HomeConversationStrings.requestsNone)
                label.font = Typography.body
                label.ink = .secondary
                emptyView = label
                emptyFontScale = fontScale
                emptyBuildCount += 1
                none = label
            }
            reconcileArrangedSubviews([none])
            return
        }
        emptyView = nil
        emptyFontScale = nil
        let metrics = currentMetrics()
        var previous = renderedRows
        renderedRows.removeAll(keepingCapacity: true)
        var desiredViews: [NSView] = []
        desiredViews.reserveCapacity(requests.count)
        for request in requests {
            if let existing = previous.removeValue(forKey: request.conversation) {
                if existing.request == request, existing.metrics == metrics {
                    renderedRows[request.conversation] = existing
                    desiredViews.append(existing.view)
                    continue
                }
                for id in existing.buttonIDs { choices.removeValue(forKey: id) }
            }
            let built = buildRow(request, metrics: metrics)
            if let replaced = renderedRows.updateValue(built, forKey: request.conversation) {
                for id in replaced.buttonIDs { choices.removeValue(forKey: id) }
            }
            desiredViews.append(built.view)
        }
        for stale in previous.values {
            for id in stale.buttonIDs { choices.removeValue(forKey: id) }
        }
        reconcileArrangedSubviews(desiredViews)
    }

    private func reconcileArrangedSubviews(_ desired: [NSView]) {
        let arranged = list.arrangedSubviews
        if arranged.count == desired.count, zip(arranged, desired).allSatisfy({ $0 === $1 }) { return }
        for view in arranged where !desired.contains(where: { $0 === view }) {
            view.removeFromSuperview()
        }
        let remaining = list.arrangedSubviews
        if remaining.count == desired.count, zip(remaining, desired).allSatisfy({ $0 === $1 }) { return }
        for view in remaining {
            list.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        for view in desired { list.addArrangedSubview(view) }
    }

    private func buildRow(_ request: HomeMessageRequest, metrics: RowMetricsKey) -> RenderedRow {
        rowBuildCount += 1
        let name = ThemedLabel(labelWithString: request.inviter)
        name.font = Typography.header
        let head = NSStackView(views: [name])
        head.spacing = metrics.space2
        if request.trusted {
            let tag = ThemedLabel(labelWithString: HomeConversationStrings.requestTrusted)
            tag.font = Typography.caption
            tag.ink = .secondary
            head.addArrangedSubview(tag)
        }
        let column = NSStackView(views: [head])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = metrics.space1
        let bodyFont = Typography.body
        let maxWidth = Self.width
        if request.isGroup {
            let groupLine = request.title.map(HomeConversationStrings.requestGroup) ?? HomeConversationStrings.requestGroupUntitled
            let label = ThemedLabel(wrappingLabelWithString: groupLine)
            label.font = bodyFont
            label.preferredMaxLayoutWidth = maxWidth
            label.maximumNumberOfLines = 3
            column.addArrangedSubview(label)
        }
        if !request.preview.isEmpty {
            let label = ThemedLabel(wrappingLabelWithString: request.preview)
            label.font = bodyFont
            label.preferredMaxLayoutWidth = maxWidth
            label.maximumNumberOfLines = 3
            column.addArrangedSubview(label)
        }
        let accept = button(HomeConversationStrings.requestAccept, request.conversation, .accept, kind: "accept", isDefault: true)
        let decline = button(HomeConversationStrings.requestDecline, request.conversation, .decline, kind: "decline", isDefault: false)
        let block = button(HomeConversationStrings.requestBlock, request.conversation, .block, kind: "block", isDefault: false)
        let buttons = NSStackView(views: [accept, decline, block])
        buttons.spacing = metrics.space2
        column.addArrangedSubview(buttons)
        column.setAccessibilityElement(true)
        column.setAccessibilityRole(.group)
        column.setAccessibilityLabel(Self.accessibilityText(for: request))
        return RenderedRow(
            request: request,
            view: column,
            buttonIDs: [ObjectIdentifier(accept), ObjectIdentifier(decline), ObjectIdentifier(block)],
            metrics: metrics
        )
    }

    private static func accessibilityText(for request: HomeMessageRequest) -> String {
        var result = ""
        let groupTitle = request.isGroup ? (request.title ?? "") : ""
        for part in [request.inviter, groupTitle, request.preview] where !part.isEmpty {
            if !result.isEmpty { result.append(", ") }
            result.append(part)
        }
        return result
    }

    private func button(_ title: String, _ conversation: ConversationID, _ answer: HomeRequestAnswer, kind: String,
                        isDefault: Bool) -> NSButton {
        let button: ThemedBezelButton = isDefault
            ? ThemedDefaultButton(title: title, target: self, action: #selector(choose(_:)))
            : ThemedBezelButton(title: title, target: self, action: #selector(choose(_:)))
        button.setAccessibilityIdentifier("cmux.home.requests.\(kind).\(conversation.rawValue)")
        choices[ObjectIdentifier(button)] = (conversation, answer)
        return button
    }

    @objc private func choose(_ sender: NSButton) {
        guard answering == nil, let (conversation, answer) = choices[ObjectIdentifier(sender)] else { return }
        let ask = onAnswer
        show(nil)
        answering = Task { [weak self] in
            let done = await ask(conversation, answer)
            guard let self else { return }
            answering = nil
            guard done else {
                show(HomeConversationStrings.requestFailed)
                return
            }
            if answer == .accept {
                close(showing: conversation)
            } else {
                requests.removeAll { $0.conversation == conversation }
                reloadList()
            }
        }
    }

    override func submit() { close(showing: nil) }
}
