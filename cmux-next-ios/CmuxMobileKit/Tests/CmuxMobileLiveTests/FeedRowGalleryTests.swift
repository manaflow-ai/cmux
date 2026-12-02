#if os(iOS)
import CmuxAgentQuestion
import CmuxMobileAgentChat
@testable import CmuxMobileFeed
import CmuxMobileDesign
import CmuxMobileMarkdown
import Foundation
import Testing
import UIKit

/// Every Feed row the app draws (each event kind and each of its states), drawn by the real cell
/// in light and dark, at the phone widths and text sizes people use. The gallery records one PNG per
/// case for review (`Attachment`, and `FEED_ROW_GALLERY_DIR` when set, which the review page reads);
/// the checks below hold what the 2026-11-28 row audit changed.
@MainActor
@Suite struct FeedRowGalleryTests {
    struct Case {
        var name: String
        var item: FeedItem
        var state = FeedRowState()
    }

    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    static func item(_ id: String, _ kind: FeedItem.Kind, _ markdown: String, agent: String = "Claude", harness: String = "claude",
                     workspace: String = "cmux", tab: String = "", quote: FeedItem.Quote? = nil, ago: TimeInterval = 240) -> FeedItem {
        var item = FeedItem(id: id, kind: kind, workspaceID: "w-\(workspace)", tabID: "t-\(id)", agentName: agent, harness: harness,
                            workspaceTitle: workspace, markdown: markdown, quote: quote, createdAt: Date().addingTimeInterval(-ago))
        item.tabTitle = tab
        return item
    }

    static func question(_ state: AgentQuestion.State = .pending, items: [AgentQuestion.Item]? = nil) -> AgentQuestion {
        AgentQuestion(
            id: "q-release", source: AgentQuestion.Source(harness: .claude, session: "t", permission: "p", agentName: "Claude"),
            items: items ?? [
                AgentQuestion.Item(id: "channel", header: "Release", prompt: "Which channel should this build go to first?", options: [
                    AgentQuestion.Option(id: "nightly", label: "Nightly", detail: "Everyone on nightly gets it tonight."),
                    AgentQuestion.Option(id: "rc", label: "Release candidate", detail: "Cut rc2 and ask the team to dogfood."),
                    AgentQuestion.Option(id: "testflight", label: "TestFlight only"),
                ]),
                AgentQuestion.Item(id: "notes", header: "Changelog", prompt: "Which items belong in the changelog?", options: [
                    AgentQuestion.Option(id: "transport", label: "Switchable transport"),
                    AgentQuestion.Option(id: "feed", label: "Feed inline answers"),
                ], multiSelect: true),
            ],
            state: state
        )
    }

    static let singleItem = [AgentQuestion.Item(id: "route", prompt: "Keep the old route as a redirect?", options: [
        AgentQuestion.Option(id: "keep", label: "Keep it as a 301"),
        AgentQuestion.Option(id: "drop", label: "Drop it and update the links"),
    ])]
    static let multiItem = [AgentQuestion.Item(id: "notes", header: "Changelog", prompt: "Which items belong in the changelog?", options: [
        AgentQuestion.Option(id: "transport", label: "Switchable transport"),
        AgentQuestion.Option(id: "feed", label: "Feed inline answers"),
        AgentQuestion.Option(id: "diff", label: "Diff viewer"),
    ], multiSelect: true, allowsOther: false)]

    static func permission(_ command: String?, options: [ACPPermissionOption]? = nil) -> ACPPermissionRequest {
        ACPPermissionRequest(
            id: "perm", toolCall: ACPToolCall(id: "x", title: command == nil ? "Edit Package.swift" : "Run command",
                                              kind: command == nil ? .edit : .execute, status: .pending,
                                              rawInput: command.map { .object(["command": .string($0)]) }),
            options: options ?? [
                ACPPermissionOption(id: "allow", name: "Allow once", kind: .allowOnce),
                ACPPermissionOption(id: "always", name: "Always allow", kind: .allowAlways),
                ACPPermissionOption(id: "deny", name: "Deny", kind: .rejectOnce),
            ],
            cwd: "~/Development/web"
        )
    }

    static let longBody = """
    ## Feed rendering plan

    The Feed renders every event body natively so tables, code and math all work.

    1. **Pool.** Six views are prewarmed with the template, so scripts parse once per view.
    2. **Measure.** Heights are measured off screen and cached per width.
    3. **Cap.** Bodies longer than eight lines show a fade and *Show more*.
    4. **Reuse.** A recycled view gets new content through one call, never a page load.

    ```swift
    let height = renderer.cachedHeight(markdown: body, width: column)
    ```

    Measured on the simulator: first paint of a cell is under one frame once the pool is warm.
    """

    static var cases: [Case] {
        var all: [Case] = []
        func add(_ name: String, _ item: FeedItem, _ state: FeedRowState = FeedRowState()) { all.append(Case(name: name, item: item, state: state)) }

        // Replies and turns
        add("response-short-unread", item("r1", .response, "Rebased onto the release branch; the diff is down to two files.", ago: 30))
        var read = item("r2", .response, "Lint is clean after the import fix. Pushing now.", agent: "Codex", harness: "codex", workspace: "cmux.com", ago: 4000)
        read.isRead = true
        add("response-read", read)
        add("response-quote-you", item("r3", .response, "Implemented both tools: **44 tests** passed.",
                                       quote: .init("Write a Brainfuck-to-C compiler and an optimizing interpreter in Python")))
        add("response-quote-agent", item("r4", .response, "Kept it as a 301 to the new route.", agent: "Codex", harness: "codex",
                                         workspace: "cmux.com", quote: .init("Should I keep the old route as a redirect?", author: .agent)))
        add("response-long-folded", item("r5", .response, longBody, quote: .init("how will the feed render markdown without jank?")))
        var expanded = FeedRowState()
        expanded.expanded = true
        add("response-long-expanded", item("r6", .response, longBody), expanded)
        var replied = item("r7", .response, "The pricing grid now wraps on small screens.", agent: "Codex", harness: "codex", workspace: "cmux.com")
        replied.replies = ["Looks good, ship it", "Also check the iPad mini"]
        add("response-replied", replied)
        var composing = FeedRowState()
        composing.replying = true
        composing.replyDraft = "Can you also check dark mode?"
        add("response-composer", item("r8", .response, "The pricing grid now wraps on small screens."), composing)
        var emptyComposer = FeedRowState()
        emptyComposer.replying = true
        add("response-composer-empty", item("r8b", .response, "The pricing grid now wraps on small screens."), emptyComposer)
        var failedReply = FeedRowState()
        failedReply.replyFailure = "Couldn't send: the Mac is offline."
        var withReply = item("r9", .response, "The pricing grid now wraps on small screens.")
        withReply.replies = ["Ship it"]
        add("response-reply-failed", withReply, failedReply)
        add("response-long-names", item("r10", .response, "Done.", agent: "Claude Opus Research Assistant",
                                        workspace: "cmux-next-ios-feed-row-audit-workspace", tab: "Audit every feed event row on iOS"))
        add("finished", item("f1", .finished, """
        **Finished:** extracted `LinkDialer` into `CmuxMobileTransport`.

        - 3 files changed, +118 −24
        - Swift and Rust link tests pass
        """, quote: .init("Make the transport layer switchable")))
        add("failed", item("x1", .failed, """
        The e2e job failed on `checkout.spec.ts`: the Stripe form never finished loading.

        ```text
        TimeoutError: locator('iframe') exceeded 30000ms
        ```
        """, agent: "Codex", harness: "codex", workspace: "cmux.com", quote: .init("run the e2e suite")))

        // Questions
        add("question-two-items", item("q1", .question(question()), "The release branch is green. I need two decisions."))
        add("question-single", item("q2", .question(question(items: singleItem)), "The old pricing route still gets traffic."))
        add("question-multiselect", item("q3", .question(question(items: multiItem)), "Drafting the changelog."))
        var chosen = FeedRowState()
        var cardState = AgentQuestionCardState(question: question(items: singleItem))
        _ = cardState.send(.click(row: 0))
        chosen.question = cardState
        add("question-single-chosen", item("q2b", .question(question(items: singleItem)), "The old pricing route still gets traffic."), chosen)
        var terminalQuestion = item("q4", .question(question(items: singleItem)), "Codex asks in its terminal.", agent: "Codex", harness: "codex")
        terminalQuestion.opensTerminal = true
        add("question-terminal", terminalQuestion)
        let answer = AgentQuestionAnswer(selections: ["channel": .init(optionIDs: ["rc"]), "notes": .init(optionIDs: ["transport", "feed"])])
        add("question-answered", item("q5", .question(question(.answered(answer))), "The release branch is green. I need two decisions."))
        add("question-cancelled", item("q6", .question(question(.cancelled)), "The release branch is green. I need two decisions."))
        // FeedStore.decline: cancelled, with the resolution "Declined".
        var declined = item("q6b", .question(question(.cancelled)), "The release branch is green. I need two decisions.")
        declined.resolution = "Declined"
        add("question-declined", declined)
        // FeedStore.settleAnsweredElsewhere / resolveElsewhere: answered with no selections.
        var elsewhere = item("q6c", .question(question(.answered(AgentQuestionAnswer(selections: [:])))), "The release branch is green. I need two decisions.")
        elsewhere.resolution = FeedStore.answeredElsewhere
        add("question-answered-elsewhere", elsewhere)
        // An answer that skipped an item (only the first page chosen).
        add("question-answered-partial", item("q6d", .question(question(.answered(AgentQuestionAnswer(selections: ["channel": .init(optionIDs: ["nightly"])])))),
                                              "The release branch is green. I need two decisions."))
        add("question-answered-other", item("q6e", .question(question(.answered(AgentQuestionAnswer(selections: [
            "channel": .init(other: "Ship to the beta group on Friday"), "notes": .init(optionIDs: ["feed"]),
        ])))), "The release branch is green. I need two decisions."))
        var refused = item("q7", .question(question(items: singleItem)), "The old pricing route still gets traffic.")
        refused.error = "The Mac couldn't deliver the answer: the chat closed."
        add("question-error", refused)

        // Permissions
        add("permission-command", item("p1", .permission(permission("bunx wrangler deploy --env staging")),
                                       "Ready to deploy the pricing fix to **staging**.", agent: "Codex", harness: "codex", workspace: "cmux.com"))
        add("permission-no-command", item("p2", .permission(permission(nil)), "I need to edit `Package.swift` to add the new target."))
        add("permission-two-options", item("p2b", .permission(permission("git push origin feat-pricing", options: [
            ACPPermissionOption(id: "allow", name: "Allow once", kind: .allowOnce),
            ACPPermissionOption(id: "deny", name: "Deny", kind: .rejectOnce),
        ])), "Pushing the branch."))
        add("permission-long-command", item("p3", .permission(permission("""
        set -euo pipefail
        bun install --frozen-lockfile
        bun run build
        bunx wrangler deploy --env staging
        curl -fsS https://staging.cmux.com/pricing | grep -q 'auto-fit'
        echo deployed
        """)), "Deploying and checking the page."))
        var sending = item("p4", .permission(permission("bunx wrangler deploy --env staging")), "Ready to deploy to staging.")
        sending.pending = "Sending “Allow once”…"
        add("permission-sending", sending)
        var allowed = item("p5", .permission(permission("bunx wrangler deploy --env staging")), "Ready to deploy to staging.")
        allowed.resolution = "Allowed once"
        add("permission-allowed", allowed)
        var denied = item("p6", .permission(permission("rm -rf build/")), "Cleaning the build folder.")
        denied.resolution = "Denied"
        add("permission-denied", denied)
        var permissionError = item("p7", .permission(permission("bunx wrangler deploy --env staging")), "Ready to deploy to staging.")
        permissionError.error = "The Mac refused the answer: the request expired."
        add("permission-error", permissionError)

        // Terminal agents
        var needsInput = item("n1", .needsInput, "Codex wants to run `cargo test` in the terminal.", agent: "Codex", harness: "codex")
        needsInput.opensTerminal = true
        add("needs-input-terminal", needsInput)
        var needsInputDone = needsInput
        needsInputDone.id = "n2"
        needsInputDone.resolution = "Answered in the terminal"
        add("needs-input-resolved", needsInputDone)
        var macRequest = item("n3", .needsInput, "[PR #53498](https://github.com/manaflow-ai/cmux/pull/53498) is held for you to try.",
                              agent: "cmux", harness: "chief")
        macRequest.link = URL(string: "https://github.com/manaflow-ai/cmux/pull/53498")
        add("needs-input-mac-link", macRequest)
        var terminalDone = item("t1", .finished, "`cargo test` finished: **218 passed**, 0 failed.", agent: "Terminal", harness: "terminal")
        terminalDone.opensTerminal = true
        add("terminal-finished", terminalDone)
        var terminalSent = terminalDone
        terminalSent.id = "t2"
        terminalSent.replies = ["run clippy too"]
        add("terminal-replied", terminalSent)
        var terminalSending = terminalDone
        terminalSending.id = "t3"
        terminalSending.pending = "Typing into the terminal…"
        add("terminal-sending", terminalSending)
        return all
    }

    static let surfaces: [(String, Int, UIContentSizeCategory)] = [
        ("393-default", 393, .large), ("375-default", 375, .large), ("440-xxxl", 440, .extraExtraExtraLarge), ("393-ax3", 393, .accessibilityExtraLarge),
    ]

    static func layout(_ entry: Case, width: Int, category: UIContentSizeCategory) -> FeedRowLayout {
        let key = FeedRowKey(item: entry.item, state: entry.state, width: width, textSize: category.rawValue)
        return FeedRowLayout.make(key, styles: NativeTextStyles(category: category), scale: 3)
    }

    static func render(_ layout: FeedRowLayout, item: FeedItem, width: Int, category: UIContentSizeCategory, dark: Bool) -> UIImage {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: CGFloat(width), height: layout.height))
        window.overrideUserInterfaceStyle = dark ? .dark : .light
        window.traitOverrides.preferredContentSizeCategory = category
        window.backgroundColor = .cmuxMobileBackground
        let view: UIView
        if layout.fold != nil {
            let cell = FeedFoldCell(style: .default, reuseIdentifier: FeedFoldCell.reuseID)
            cell.frame = CGRect(x: 0, y: 0, width: CGFloat(width), height: layout.height)
            window.addSubview(cell)
            cell.apply(layout)
            view = cell
        } else {
            let cell = FeedRowCell(style: .default, reuseIdentifier: FeedRowCell.reuseID)
            cell.frame = CGRect(x: 0, y: 0, width: CGFloat(width), height: layout.height)
            window.addSubview(cell)
            window.isHidden = false
            FeedRowVisualTests.settle(window)
            cell.apply(layout, item: item, settled: true)
            view = cell
        }
        window.isHidden = false
        FeedRowVisualTests.settle(window)
        _ = view
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        let traits = UITraitCollection(traitsFrom: [
            UITraitCollection(userInterfaceStyle: dark ? .dark : .light),
            UITraitCollection(preferredContentSizeCategory: category),
        ])
        var image = UIImage()
        traits.performAsCurrent {
            image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { context in
                UIColor.cmuxMobileBackground.resolvedColor(with: traits).setFill()
                context.fill(window.bounds)
                window.layer.render(in: context.cgContext)
            }
        }
        window.isHidden = true
        return image
    }

    @Test func gallery() throws {
        let directory = ProcessInfo.processInfo.environment["FEED_ROW_GALLERY_DIR"].map { URL(fileURLWithPath: $0) }
        if let directory { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        var entries = Self.cases
        var fold = Self.item("fold", .response, "")
        fold.agentName = "Claude"
        var foldState = FeedRowState()
        foldState.fold = FeedFold(count: 3, expanded: false)
        entries.append(Case(name: "fold-collapsed", item: fold, state: foldState))
        foldState.fold = FeedFold(count: 3, expanded: true)
        entries.append(Case(name: "fold-expanded", item: fold, state: foldState))
        for entry in entries {
            for (surface, width, category) in Self.surfaces {
                let layout = Self.layout(entry, width: width, category: category)
                for dark in [false, true] {
                    let image = Self.render(layout, item: entry.item, width: width, category: category, dark: dark)
                    let name = "\(entry.name)__\(surface)__\(dark ? "dark" : "light").png"
                    guard let png = image.pngData() else { continue }
                    if let directory { try png.write(to: directory.appendingPathComponent(name)) } else { Attachment.record(png, named: name) }
                }
            }
        }
    }
    static func entry(_ name: String) throws -> Case { try #require(cases.first { $0.name == name }, "case \(name)") }

    static func answerText(_ layout: FeedRowLayout) -> String? {
        if case .label(let text, _) = layout.answer { return text.string }
        return nil
    }

    @Test func aQuestionAnsweredOnTheMacSaysSoInsteadOfEmptyBubbles() throws {
        let layout = Self.layout(try Self.entry("question-answered-elsewhere"), width: 393, category: .large)
        #expect(Self.answerText(layout)?.contains(FeedStore.answeredElsewhere) == true, "\(layout.answer)")
    }

    @Test func aDeclinedQuestionSaysDeclined() throws {
        let layout = Self.layout(try Self.entry("question-declined"), width: 393, category: .large)
        #expect(Self.answerText(layout)?.contains("Declined") == true, "\(layout.answer)")
        let cancelled = Self.layout(try Self.entry("question-cancelled"), width: 393, category: .large)
        #expect(Self.answerText(cancelled)?.contains("Question cancelled") == true)
    }

    @Test func anAnswerDrawsNoBubbleForASkippedItem() throws {
        let layout = Self.layout(try Self.entry("question-answered-partial"), width: 393, category: .large)
        guard case .answered(_, _, let items) = layout.answer else { Issue.record("not answered: \(layout.answer)"); return }
        #expect(items.count == 1)
        #expect(items.allSatisfy { !$0.bubble.text.string.isEmpty })
    }

    @Test func permissionButtonsStackWhenTheirTitlesDoNotFit() throws {
        for name in ["permission-command", "permission-no-command"] {
            let side = Self.layout(try Self.entry(name), width: 393, category: .large)
            guard case .permission(_, let buttons) = side.answer else { Issue.record("\(name)"); continue }
            #expect(Set(buttons.map(\.frame.minY)).count == 1, "\(name): side by side at the default size")
            let large = Self.layout(try Self.entry(name), width: 393, category: .accessibilityExtraLarge)
            guard case .permission(_, let stacked) = large.answer else { Issue.record("\(name) ax3"); continue }
            #expect(Set(stacked.map(\.frame.minY)).count == stacked.count, "\(name): stacked at AX3")
            for button in stacked {
                let needed = nativeTextSize(button.title, width: button.frame.width - 24)
                #expect(needed.height + 8 <= button.frame.height, "\(name): \(button.title.string) fits its capsule")
            }
        }
    }

    @Test func everyErrorLineShowsAllItsWords() throws {
        for name in ["question-error", "permission-error"] {
            for (surface, width, category) in Self.surfaces {
                let layout = Self.layout(try Self.entry(name), width: width, category: category)
                let error = try #require(layout.error)
                let label = UILabel()
                label.numberOfLines = 0
                label.attributedText = error.text
                let needed = label.sizeThatFits(CGSize(width: error.frame.width, height: .greatestFiniteMagnitude))
                #expect(needed.height <= error.frame.height + 0.5, "\(name) \(surface): needs \(needed.height), has \(error.frame.height)")
            }
        }
    }

    @Test func theFooterStaysInsideTheRowAtEverySize() throws {
        for (surface, width, category) in Self.surfaces {
            let entry = try Self.entry("response-short-unread")
            let layout = Self.layout(entry, width: width, category: category)
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: CGFloat(width), height: layout.height))
            window.traitOverrides.preferredContentSizeCategory = category
            let cell = FeedRowCell(style: .default, reuseIdentifier: FeedRowCell.reuseID)
            cell.frame = window.bounds
            window.addSubview(cell)
            window.isHidden = false
            FeedRowVisualTests.settle(window)
            cell.apply(layout, item: entry.item, settled: true)
            let share = try #require(Self.buttons(in: cell).first { $0.accessibilityLabel == "Share" && !$0.isHidden })
            #expect(share.convert(share.bounds, to: cell).maxX <= CGFloat(width), "\(surface): Share ends inside the row")
            window.isHidden = true
        }
    }

    @Test func declineShowsItsWholeTitleAtEverySize() throws {
        let entry = try Self.entry("question-error")
        for (surface, width, category) in Self.surfaces {
            let layout = Self.layout(entry, width: width, category: category)
            let frame = try #require(layout.error?.decline)
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: CGFloat(width), height: layout.height))
            window.traitOverrides.preferredContentSizeCategory = category
            let cell = FeedRowCell(style: .default, reuseIdentifier: FeedRowCell.reuseID)
            cell.frame = window.bounds
            window.addSubview(cell)
            window.isHidden = false
            FeedRowVisualTests.settle(window)
            cell.apply(layout, item: entry.item, settled: true)
            FeedRowVisualTests.settle(window)
            let decline = try #require(Self.buttons(in: cell).first { $0.configuration?.title == "Decline" || $0.configuration?.attributedTitle != nil })
            let label = try #require(decline.titleLabel)
            let oneLine = label.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude))
            #expect(label.bounds.height <= oneLine.height + 1, "\(surface): Decline wraps (\(label.bounds) in \(frame))")
            window.isHidden = true
        }
    }

    static func buttons(in view: UIView) -> [UIButton] {
        view.subviews.flatMap { subview -> [UIButton] in (subview as? UIButton).map { [$0] } ?? buttons(in: subview) }
    }
}
#endif
