@testable import CmuxNextHostedChief
import AppKit
@testable import CmuxNextHomeEngine
import CmuxNextDesign
import CmuxNextTestSupport
import Foundation
import Testing

/// The Chief's profile (Lawrence 2026-11-04, after Grok's bot panel), in the Chief settings popover and
/// the expanded computer page. The V3 popover is settings only: a pinned header, the Controls section and a
/// pinned footer, every control of the card in exactly one place. The expanded page carries Details · Computer,
/// the Computer tab's gates, and the control bar that hands the computer between the Chief and the person.
@MainActor @Suite(.serialized, .closesItsWindows) struct HomeChiefProfileTests {
    private static func card(sample: NSSwitch = NSSwitch()) -> HomeChiefSettingsView {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("chief-profile-\(UUID().uuidString)")
        let card = HomeChiefSettingsView(muxHome: home, source: HomeChiefLocalEngine(files: HomeChiefFiles(muxHome: home), connection: { nil }))
        card.addAppearanceRow("Sample Switch", control: sample)
        return card
    }

    private enum Place: Equatable { case header, section(HomeChiefProfileTab), footer }

    /// Every control of the popover's card is in exactly one place: the pinned header, one section, or the
    /// pinned footer; nothing else of the card sits outside the sections but the note that says why a change failed.
    @Test func everySettingIsInExactlyOnePlace() throws {
        let sample = NSSwitch()
        let card = Self.card(sample: sample)
        let panel = HomeChiefProfileView(settings: card)
        let expected: [(String, NSView, Place)] = [
            ("avatar", card.avatarButton, .header), ("name", card.nameField, .header), ("where it runs", card.place, .header),
            ("Switch to", card.hostSwitch, .header),
            ("Harness", card.harness, .section(.settings)), ("harness hint", card.harnessHint, .section(.settings)),
            ("Model", card.model, .section(.settings)), ("Effort", card.effort, .section(.settings)), ("Speed", card.speed, .section(.settings)),
            ("Primary Chief", card.primaryBox, .section(.settings)), ("Sample Switch", sample, .section(.settings)),
            ("Connections", card.connections, .section(.settings)), ("Automations", card.automationRows, .section(.settings)),
            ("Computer Use", card.computerPicker, .section(.computer)), ("Show Desktop", card.computerDesktop, .section(.computer)),
            ("All Chief Settings", card.moreSettingsButton, .footer),
        ]
        for (name, view, place) in expected {
            var places: [Place] = HomeChiefProfileTab.allCases.filter { view.isDescendant(of: card.sections[$0]) }.map { .section($0) }
            if view.isDescendant(of: card.headerView) { places.append(.header) }
            if view.isDescendant(of: card.footerBar) { places.append(.footer) }
            #expect(places == [place], "\(name) is in \(places), not \(place)")
            #expect(view.isDescendant(of: panel), "\(name) shows in the popover")
        }
        #expect(card.editChief === card.moreSettingsButton, "Edit Chief is the footer's All Chief Settings")
        #expect(Self.link("cmux.home.chief.allSettings", in: panel) === card.moreSettingsButton)
        // The header and footer are pinned by the popover, outside the card's scrolling stack.
        #expect(panel.popoverHeader === card.headerView && panel.popoverFooter === card.footerBar)
        let outside = card.stack.arrangedSubviews.filter { view in !HomeChiefProfileTab.allCases.contains { card.sections[$0] === view } }
        #expect(outside.count == 1 && outside.first === card.failureContainer)
        #expect(card.failure.isDescendant(of: try #require(card.failureContainer)))
    }

    private static func subviews(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap { subviews(of: $0) }
    }

    private static func link(_ id: String, in view: NSView) -> NSView? {
        subviews(of: view).first { $0.accessibilityIdentifier() == id }
    }

    /// The popover shows Controls only, whatever tab a gesture elsewhere asks for: no Details, no Computer
    /// section, no gate, and so no Upgrade for Return in the name field to press.
    @Test func thePopoverShowsOnlyControls() {
        let card = Self.card()
        let panel = HomeChiefProfileView(settings: card)
        panel.paid = { false }
        #expect(panel.tabs.shown == [.settings])
        #expect(panel.selectedTab == .settings)
        #expect(panel.avatar === card.avatarButton, "the header's avatar is the card's, whose menu changes the picture")
        #expect(panel.avatar.isEnabled)
        for tab in HomeChiefProfileTab.allCases {
            panel.select(tab)
            #expect(panel.selectedTab == .settings, "\(tab)")
            for other in HomeChiefProfileTab.allCases { #expect(card.sections[other].isHidden == (other != .settings), "\(tab): \(other)") }
            #expect(panel.computerPane.isHidden && panel.details.isHidden && panel.controlBar.isHidden, "\(tab)")
            #expect(panel.shownGate == nil && panel.gateBox.isHidden, "\(tab): no gate in the popover")
            #expect(panel.gateButton.keyEquivalent.isEmpty, "\(tab): Return never presses Upgrade in the popover")
        }
    }

    /// The expanded page's Upgrade never takes Return: the name and tabs keep the key.
    @Test func upgradeNeverTakesReturnOnTheExpandedPage() {
        let page = HomeChiefProfileView()
        page.paid = { false }
        page.select(.computer)
        #expect(page.shownGate == .paywall)
        #expect(page.gateButton.title == HomeEngineStrings.computerUpgrade)
        #expect(!page.gateButton.isHidden)
        #expect(page.gateButton.keyEquivalent.isEmpty)
        page.select(.details)
        #expect(page.gateButton.keyEquivalent.isEmpty)
    }

    /// cmux issue 59902: a plan read that failed showed the upsell. The tab says why the plan could not be read and reads
    /// it again on its own (no Try Again, never Upgrade); once a plan reads, the error goes and the tab follows the plan.
    @Test func aPlanThatCannotBeReadSaysSoInsteadOfUpgrade() {
        let page = HomeChiefProfileView()
        var error: String? = "Cloud isn’t answering right now."
        var reads = 0
        page.paid = { true }
        page.cloudChief = { true }
        page.planError = { error }
        page.onRetryPlan = { reads += 1 }
        page.select(.computer)
        #expect(page.shownGate == .planUnreadable)
        #expect(page.gateLabel.stringValue.contains("Cloud isn’t answering right now."))
        #expect(page.gateButton.isHidden, "no Try Again and no Upgrade: the plan is read again on its own")
        #expect(page.planRetry.isFailing)
        page.readPlanAgain()
        #expect(reads == 1)
        error = nil
        page.refresh()
        #expect(page.shownGate == .notSetUp)
        #expect(!page.planRetry.isFailing, "a plan that reads ends the reads")
    }

    /// Every Controls row puts its control at one trailing edge, whatever the control: the pickers and a
    /// switch row (the card at its width, laid out).
    @Test func controlsRowsShareOneTrailingControlEdge() throws {
        let sample = NSSwitch()
        let card = Self.card(sample: sample)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: HomeChiefSettingsView.width, height: 1200), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = card
        card.showSection(.settings)
        card.layoutSubtreeIfNeeded()
        func edge(_ control: NSView) -> CGFloat { control.convert(control.alignmentRect(forFrame: control.bounds), to: card).maxX }
        let column = edge(card.model)
        #expect(column > HomeChiefSettingsView.width / 2, "the controls sit at the trailing edge")
        #expect(column <= HomeChiefSettingsView.width - HomeChiefSettingsView.inset, "inside the card's inset")
        for (name, control) in [("Effort", card.effort), ("Sample Switch", sample)] as [(String, NSView)] {
            #expect(abs(edge(control) - column) < 1, "\(name)'s control ends at \(edge(control)), not the column's \(column)")
        }
        let label = card.model.convert(card.model.bounds, to: card).minX
        #expect(label > HomeChiefSettingsView.inset + 40, "the label is left of the controls")
    }

    /// The control bar spans its width: the status at the leading edge, the button at the trailing edge.
    @Test func controlBarPutsItsButtonAtTheTrailingEdge() {
        let bar = HomeChiefComputerControlBar()
        bar.chief = { "mario" }
        bar.source = HomeChiefComputerControlSource(state: { .init(holder: .human) }, observe: { _ in NSObject() },
                                                    takeOver: {}, handBack: {})
        bar.isHidden = false
        bar.frame = NSRect(x: 0, y: 0, width: 300, height: 40)
        bar.layoutSubtreeIfNeeded()
        #expect(abs(bar.button.frame.maxX - (bar.bounds.width - bar.edgeInsets.right)) < 1, "button at \(bar.button.frame.maxX)")
        #expect(bar.status.frame.minX <= bar.edgeInsets.left + 1)
    }

    /// A pick tells the host: the chat's computer popup follows the expanded page's tab at once, and the
    /// host follows its height (cmux issue 31488).
    @Test func aTabPickTellsTheHost() throws {
        let page = HomeChiefProfileView()
        var changes = 0, resizes = 0
        page.onTab = { changes += 1 }
        page.onResize = { resizes += 1 }
        try #require(page.tabs.button(.details)).performClick(nil)
        #expect(page.selectedTab == .details)
        #expect(changes == 1)
        #expect(resizes >= 1)
    }

    /// The popover's profile has no ✕ (a click outside or Escape closes it); the expanded page has one.
    @Test func onlyTheExpandedPageHasAClose() {
        #expect(HomeChiefProfileView(settings: Self.card()).closeButton.isHidden)
        #expect(!HomeChiefProfileView().closeButton.isHidden)
    }

    /// The control bar follows the Chief's computer: a new source only when the computer changes, none without one.
    @Test func theControlBarFollowsTheChiefsComputer() {
        let profile = HomeChiefProfileView(settings: Self.card())
        let lease = Lease()
        var made = 0
        profile.follow(agent: "agent-1", machine: nil) { _, _ in
            made += 1
            return lease.source(machine: false)
        }
        #expect(profile.control != nil)
        profile.follow(agent: "agent-1", machine: nil) { _, _ in
            made += 1
            return lease.source(machine: false)
        }
        #expect(made == 1)
        profile.follow(agent: nil, machine: nil) { _, _ in nil }
        #expect(profile.control == nil)
    }

    @Test func theExpandedPageHasNoSettingsTab() {
        let page = HomeChiefProfileView()
        #expect(page.isExpanded)
        #expect(page.tabs.shown == [.details, .computer])
        #expect(page.selectedTab == .computer)
        page.select(.settings)
        #expect(page.selectedTab == .computer)
        #expect(page.tabs.button(.settings)?.isHidden == true)
    }

    /// The expanded page uses the whole pane: a wide pane's width, and in a short one the width that
    /// lets the 16:10 note (or screen) fit under the header.
    @Test func theExpandedPageFillsThePane() {
        let page = HomeChiefProfileView()
        page.select(.computer)
        page.frame = NSRect(x: 0, y: 0, width: 1600, height: 1400)
        page.layoutSubtreeIfNeeded()
        #expect(abs(page.gateBox.frame.width - (1600 - 32)) < 1)
        #expect(abs(page.gateBox.frame.height - page.gateBox.frame.width * 10 / 16) < 1)
        page.frame = NSRect(x: 0, y: 0, width: 1600, height: 1000)
        page.layoutSubtreeIfNeeded()
        let fit = (1000 - HomeChiefProfileView.expandedChrome) * 16 / 10
        #expect(abs(page.gateBox.frame.width - fit) < 1)
        #expect(page.gateBox.frame.width > 960)
    }

    @Test func theComputerGates() {
        #expect(HomeChiefProfileView.gate(paid: false, cloudChief: false, hasComputer: false, machine: true) == .paywall)
        #expect(HomeChiefProfileView.gate(paid: true, cloudChief: false, hasComputer: false) == .needsCloudChief)
        #expect(HomeChiefProfileView.gate(paid: true, cloudChief: false, hasComputer: false, machine: true) == .machine)
        #expect(HomeChiefProfileView.gate(paid: true, cloudChief: true, hasComputer: false, machine: true) == .notSetUp)
        #expect(HomeChiefProfileView.gate(paid: true, cloudChief: true, hasComputer: true) == nil)
        // A Chief of this Mac that can have its own computer: Set Up Computer; once it has one, the screen.
        #expect(HomeChiefProfileView.gate(paid: true, cloudChief: false, hasComputer: false, setsUp: true) == .noComputer)
        #expect(HomeChiefProfileView.gate(paid: true, cloudChief: false, hasComputer: true, setsUp: true) == nil)
        #expect(HomeChiefProfileView.gate(paid: false, cloudChief: false, hasComputer: false, setsUp: true) == .paywall)
        #expect(HomeChiefProfileView.gate(paid: true, cloudChief: false, hasComputer: false, machine: true, setsUp: true) == .machine)
        // A Chief of this Mac on the expanded page: the note offers the move.
        let page = HomeChiefProfileView()
        page.name = { "mario" }
        page.paid = { true }
        page.select(.computer)
        #expect(page.shownGate == .needsCloudChief)
        #expect(page.gateLabel.stringValue == HomeEngineStrings.computerNeedsCloudChief("mario"))
        #expect(!page.gateButton.isHidden)
        #expect(page.gateButton.title == HomeEngineStrings.computerMove)
        page.paid = { false }
        #expect(page.gateButton.title == HomeEngineStrings.computerUpgrade)
    }

    @Test func takeOverAndGiveBackChangeTheLeaseAndTheScreenTakesInputOnlyWhileThePersonDrives() async throws {
        let lease = Lease()
        let panel = HomeChiefProfileView()
        panel.name = { "mario" }
        panel.paid = { true }
        panel.cloudChief = { true }
        let feed = Feed()
        panel.computer.source = feed.source()
        panel.control = lease.source(machine: false)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(panel)
        defer { window.close() }
        await until { panel.computer.frames >= 1 }
        #expect(!panel.controlBar.isHidden)
        #expect(panel.controlBar.status.stringValue == HomeEngineStrings.computerChiefDriving("mario"))
        #expect(panel.controlBar.button.title == HomeEngineStrings.computerTakeOver)
        #expect(panel.computer.screen.input == nil, "the Chief drives: the screen is view only")
        await panel.controlBar.act()?.value
        #expect(lease.calls == ["take_over"])
        #expect(panel.controlBar.button.title == HomeEngineStrings.computerGiveBack("mario"))
        #expect(panel.controlBar.status.stringValue == HomeEngineStrings.computerYouDrive)
        let input = try #require(panel.computer.screen.input)
        input(.click(x: 10, y: 20, button: 1, count: 1))
        input(.type("hi"))
        await until { lease.sent.count == 2 }
        #expect(lease.sent == [.click(x: 10, y: 20, button: 1, count: 1), .type("hi")], "inputs arrive in order")
        await panel.controlBar.act()?.value
        #expect(lease.calls == ["take_over", "hand_back"])
        #expect(panel.computer.screen.input == nil)
        // A refused Take Over says so and keeps the Chief driving.
        lease.refuses = true
        await panel.controlBar.act()?.value
        #expect(panel.controlBar.status.stringValue == HomeEngineStrings.computerControlFailed("mario"))
        #expect(panel.computer.screen.input == nil)
        panel.removeFromSuperview()
        #expect(!panel.isOpen)
    }

    /// A paid owner of a Cloud Chief with no computer gives it one: the Cloud service's own entitled answer
    /// lifts the paywall before the app's plan read does, and Set Up Computer asks for it, then waits on the status.
    @Test func setUpComputerAsksTheCloudServiceAndFollowsTheStatus() async {
        var status = HomeChiefComputer.Status(used: false, computer: nil, entitled: true)
        var asks = 0
        let page = HomeChiefProfileView()
        page.name = { "mario" }
        page.paid = { false }
        page.cloudChief = { true }
        page.onProvision = {
            asks += 1
            status = .init(used: false, computer: nil, entitled: true, provisioning: true)
        }
        page.computer.source = .init(paid: { false }, chief: { "mario" }, status: { status }, screen: { nil })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(page)
        defer { window.close() }
        await until { page.computer.entitled }
        #expect(page.shownGate == .notSetUp, "entitled by the Cloud service: no Upgrade")
        #expect(page.gateButton.title == HomeEngineStrings.computerProvision)
        #expect(!page.gateButton.isHidden)
        page.gateButton.performClick(nil)
        await until { page.computer.provisioning }
        #expect(asks == 1)
        #expect(page.gateLabel.stringValue == HomeEngineStrings.computerProvisioning("mario"))
        #expect(page.gateButton.isHidden, "one ask at a time")
        // The computer arrives: the screen replaces the note.
        status = .init(used: true, computer: ("vm", "running"), entitled: true)
        page.computer.open()
        await until { page.computer.shown != nil }
        #expect(page.shownGate == nil)
    }

    /// A Chief of this Mac is not offered a computer of its own: the popover shows no gate and writes nothing to
    /// its engine, and a Cloud Chief's page offers Set Up Computer with no Move to Cloud.
    @Test func aLocalChiefIsOfferedNoComputerInThePopoverAndACloudChiefNoMove() async throws {
        let brain = OwnComputerChief()
        let card = HomeChiefSettingsView(muxHome: FileManager.default.temporaryDirectory.appendingPathComponent("chief-own-\(UUID().uuidString)"), source: brain)
        await card.refresh().value
        let panel = HomeChiefProfileView(settings: card)
        panel.paid = { true }
        panel.localComputer = { "chief:conv_mario" }
        panel.onProvision = {}
        panel.select(.computer)
        #expect(panel.shownGate == nil && panel.gateBox.isHidden)
        panel.gateButton.performClick(nil)
        for _ in 0..<50 { await Task.yield() }
        #expect(brain.writes.isEmpty, "nothing is picked for Computer Use from the popover")
        let cloud = HomeChiefProfileView()
        cloud.paid = { true }
        cloud.cloudChief = { true }
        cloud.localComputer = { "chief:conv_mario" }
        cloud.onProvision = {}
        cloud.refresh()
        #expect(cloud.shownGate == .notSetUp)
        #expect(cloud.gateButton.title == HomeEngineStrings.computerProvision)
        #expect(cloud.gateMoveButton.isHidden)
    }

    /// Set Up Computer where the server makes no computers says so with no Try again; a full owner says so and
    /// may ask again.
    @Test func setUpComputerTellsANoComputerServerAndAFullOwner() async throws {
        for (refusal, line, button) in [(HomeChiefProfileView.SetUpRefusal.unavailable, HomeEngineStrings.computerNotOnServer, false),
                                         (.localLimit, HomeEngineStrings.computerLocalLimit, true)] {
            var asks = 0
            let page = HomeChiefProfileView()
            page.name = { "mario" }
            page.paid = { true }
            page.cloudChief = { true }
            page.onProvision = {
                asks += 1
                throw refusal
            }
            page.computer.source = .init(paid: { true }, chief: { "mario" }, status: { .init(used: false, computer: nil, entitled: true) }, screen: { nil })
            page.select(.computer)
            #expect(page.shownGate == .notSetUp, "\(refusal)")
            page.gateButton.performClick(nil)
            await until { page.gateLabel.stringValue == line }
            #expect(page.gateLabel.stringValue == line, "\(refusal)")
            #expect(page.gateButton.isHidden == !button, "\(refusal)")
            #expect(asks == 1, "\(refusal)")
        }
    }

    @Test func aCloudMachineOpensItsDesktopOnTakeOverAndTheScreenTakesNoInput() async {
        let lease = Lease()
        let bar = HomeChiefComputerControlBar()
        bar.chief = { "mario" }
        bar.source = lease.source(machine: true)
        await bar.act()?.value
        #expect(lease.calls == ["take_over", "open"])
        #expect(bar.personDrives)
    }

    @Test func inputsQueuedBehindASendCoalesceAndScrollsAreClamped() async {
        let hold = Hold()
        var sent: [HomeChiefComputerInput] = []
        let queue = HomeChiefComputerInputQueue()
        queue.send = { input in
            await hold.wait()
            sent.append(input)
        }
        queue.enqueue(.scroll(x: 1, y: 1, direction: "down", amount: 100))
        #expect(queue.waiting.isEmpty, "nothing in flight: the first input goes at once")
        queue.enqueue(.scroll(x: 1, y: 1, direction: "down", amount: 5))
        queue.enqueue(.scroll(x: 2, y: 2, direction: "down", amount: 7))
        queue.enqueue(.type("a"))
        queue.enqueue(.type("b"))
        queue.enqueue(.scroll(x: 2, y: 2, direction: "up", amount: 0))
        queue.enqueue(.scroll(x: 2, y: 2, direction: "up", amount: 29))
        queue.enqueue(.scroll(x: 2, y: 2, direction: "up", amount: 29))
        #expect(queue.waiting == [.scroll(x: 2, y: 2, direction: "down", amount: 12), .type("ab"),
                                  .scroll(x: 2, y: 2, direction: "up", amount: 30)])
        hold.open()
        await until { sent.count == 4 }
        #expect(sent == [.scroll(x: 1, y: 1, direction: "down", amount: 30), .scroll(x: 2, y: 2, direction: "down", amount: 12),
                         .type("ab"), .scroll(x: 2, y: 2, direction: "up", amount: 30)])
    }

    @Test func aDoubleClickIsOneClickWithItsCountAndItsFirstPressIsNotCountedTwice() async {
        let hold = Hold()
        var sent: [HomeChiefComputerInput] = []
        let queue = HomeChiefComputerInputQueue()
        queue.send = { input in
            await hold.wait()
            sent.append(input)
        }
        // The first press goes at once (single-click latency); the second sends count 2, a real
        // double-click on the computer (each input is its own round trip, longer than the interval).
        queue.enqueue(.click(x: 5, y: 6, button: 1, count: 1))
        queue.enqueue(.click(x: 5, y: 6, button: 1, count: 2))
        #expect(queue.waiting == [.click(x: 5, y: 6, button: 1, count: 2)])
        // Behind a send, the queued first press is replaced by the double-click, not followed by it.
        queue.enqueue(.type("x"))
        queue.enqueue(.click(x: 9, y: 9, button: 1, count: 1))
        queue.enqueue(.click(x: 9, y: 9, button: 1, count: 2))
        queue.enqueue(.click(x: 9, y: 9, button: 1, count: 3))
        #expect(queue.waiting == [.click(x: 5, y: 6, button: 1, count: 2), .type("x"), .click(x: 9, y: 9, button: 1, count: 3)])
        // Two single clicks in different places stay two.
        #expect(HomeChiefComputerInputQueue.coalesce(.click(x: 1, y: 1, button: 1, count: 1), .click(x: 2, y: 2, button: 1, count: 2)) == nil)
        #expect(HomeChiefComputerInputQueue.coalesce(.click(x: 1, y: 1, button: 1, count: 1), .click(x: 1, y: 1, button: 1, count: 1)) == nil)
        hold.open()
        await until { sent.count == 4 }
        // The screen sends the press's own click count.
        let press = HomeChiefComputerScreenView.press(from: (5, 6), startPoint: .zero, to: (5, 6), endPoint: .zero, button: 1, count: 2)
        #expect(press == .click(x: 5, y: 6, button: 1, count: 2))
        // AppKit's click count keeps growing with quick clicks; the computer's route takes 1 to 3.
        let fifth = HomeChiefComputerScreenView.press(from: (5, 6), startPoint: .zero, to: (5, 6), endPoint: .zero, button: 1, count: 5)
        #expect(fifth == .click(x: 5, y: 6, button: 1, count: 3))
    }

    @Test func dropForgetsEveryQueuedInputAndARefusalAfterItSaysNothing() async {
        let hold = Hold()
        var sent: [HomeChiefComputerInput] = []
        var failures = 0
        let queue = HomeChiefComputerInputQueue()
        queue.failed = { failures += 1 }
        queue.send = { input in
            await hold.wait()
            sent.append(input)
            throw CancellationError()  // computer.not_human
        }
        queue.enqueue(.click(x: 1, y: 1, button: 1, count: 1))
        queue.enqueue(.type("a"))
        queue.enqueue(.key("Return"))
        queue.enqueue(.click(x: 2, y: 2, button: 1, count: 1))
        let inFlight = queue.drop()
        #expect(inFlight != nil)
        #expect(queue.waiting.isEmpty)
        queue.enqueue(.type("late"))
        #expect(queue.waiting.isEmpty, "a dropped queue takes nothing until the person drives again")
        hold.open()
        await inFlight?.value
        #expect(sent == [.click(x: 1, y: 1, button: 1, count: 1)], "only the input already on its way was sent")
        #expect(failures == 0, "a refusal after Give Back is not a failure")
        // Driving again: a refusal says so.
        queue.resume()
        queue.enqueue(.type("b"))
        await until { failures == 1 }
        #expect(sent.last == .type("b"))
    }

    @Test func giveBackDropsQueuedInputsAndWaitsForTheOneInFlight() async throws {
        let lease = Lease()
        let panel = HomeChiefProfileView()
        panel.name = { "mario" }
        panel.paid = { true }
        panel.cloudChief = { true }
        let feed = Feed()
        panel.computer.source = feed.source()
        panel.control = lease.source(machine: false)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(panel)
        defer { window.close() }
        await until { panel.computer.frames >= 1 }
        await panel.controlBar.act()?.value
        let input = try #require(panel.computer.screen.input)
        let hold = Hold()
        lease.hold = hold
        lease.refusesInput = true
        input(.click(x: 1, y: 1, button: 1, count: 1))
        input(.type("one"))
        input(.key("Return"))
        input(.click(x: 2, y: 2, button: 1, count: 1))
        let giveBack = panel.controlBar.act()
        for _ in 0..<50 { await Task.yield() }
        #expect(lease.calls == ["take_over"], "Give Back waits for the input in flight")
        #expect(panel.computer.screen.input == nil, "Give Back detaches the screen at once")
        // Every frame and status read during the wait follows the control again (as here); none reopens the queue.
        panel.followControl()
        #expect(panel.computer.screen.input == nil, "a refresh during Give Back keeps the screen detached")
        input(.type("during"))
        hold.open()
        await giveBack?.value
        #expect(lease.log == ["take_over", "send", "hand_back"], "the in-flight input lands, then Give Back; nothing queued follows")
        #expect(lease.sent == [.click(x: 1, y: 1, button: 1, count: 1)])
        #expect(panel.controlBar.status.stringValue == HomeEngineStrings.computerChiefDriving("mario"), "no failure line after Give Back")
        #expect(panel.computer.screen.input == nil)
    }

    @MainActor final class Hold {
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var isOpen = false

        func wait() async {
            guard !isOpen else { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func open() {
            isOpen = true
            let all = waiters
            waiters = []
            for waiter in all { waiter.resume() }
        }
    }

    @MainActor final class Lease {
        var state = HomeChiefComputerControlState.chief
        var calls: [String] = []
        var sent: [HomeChiefComputerInput] = []
        /// Sends and lease calls in the order they reached the owner.
        var log: [String] = []
        var refuses = false
        /// Sends wait for it to open.
        var hold: Hold?
        /// Sends land, then are refused (computer.not_human).
        var refusesInput = false
        private var watchers: [@MainActor () -> Void] = []

        func source(machine: Bool) -> HomeChiefComputerControlSource {
            let send: (HomeChiefComputerInput) async throws -> Void = { [self] input in
                await hold?.wait()
                sent.append(input)
                log.append("send")
                if refusesInput { throw CancellationError() }
            }
            return HomeChiefComputerControlSource(
                state: { [self] in state },
                observe: { [self] change in watchers.append(change); return NSObject() },
                takeOver: { [self] in try change("take_over", to: .human) },
                handBack: { [self] in try change("hand_back", to: .chief) },
                send: machine ? nil : send,
                openInteractive: machine ? { [self] in calls.append("open") } : nil)
        }

        private func change(_ call: String, to holder: HomeChiefComputerHolder) throws {
            guard !refuses else { throw CancellationError() }
            calls.append(call)
            log.append(call)
            state = .init(holder: holder)
            for watcher in watchers { watcher() }
        }
    }

    @MainActor final class Feed {
        let image = CGContext(data: nil, width: 16, height: 10, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()

        func source() -> HomeChiefComputerSection.Source {
            .init(paid: { true }, chief: { "mario" }, status: { .init(used: true, computer: ("vm", "running")) }, screen: { [image] in image })
        }
    }
}

/// A Chief of this Mac's brain that records each engine write and answers with the computer it last took.
private final class OwnComputerChief: HomeChiefEngineSource, @unchecked Sendable {
    var computer: String?
    var writes: [[String: String?]] = []
    var isLocal: Bool { true }
    var place: String? { nil }

    private var snapshot: HomeChiefSnapshot {
        var snapshot = HomeChiefSnapshot(harness: "claude", model: nil, effort: nil, avatar: nil, turns: [])
        snapshot.computer = computer
        return snapshot
    }

    func read() async throws(HomeChiefEngineError) -> HomeChiefSnapshot { snapshot }

    func set(_ fields: [String: String?]) async throws(HomeChiefEngineError) -> HomeChiefSnapshot {
        if case let value?? = fields["computer"] { computer = value == "none" ? nil : value }
        writes.append(fields)
        return snapshot
    }
}

@MainActor private func until(_ condition: () -> Bool) async {
    for _ in 0..<5000 where !condition() { await Task.yield() }
    #expect(condition())
}
