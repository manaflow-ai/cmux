import AppKit
@testable import CmuxNextHomeEngine
import CmuxNextDesign
import Foundation
import Testing

/// The Chief's profile (Lawrence 2026-11-04, after Grok's bot panel), in the Chief settings popover and
/// the expanded computer page: Details · Settings · Computer, every setting of the card in exactly one
/// tab, the Computer tab's gates, and the control bar that hands the computer between the Chief and the person.
@MainActor @Suite(.serialized) struct HomeChiefProfileTests {
    private static func card() -> HomeChiefSettingsView {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("chief-profile-\(UUID().uuidString)")
        let card = HomeChiefSettingsView(muxHome: home, source: HomeChiefLocalEngine(files: HomeChiefFiles(muxHome: home), connection: { nil }))
        card.addAppearanceRow("Show Chief Pet", control: NSSwitch())
        return card
    }

    private static func subviews(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap { subviews(of: $0) }
    }

    @Test func everySettingIsInExactlyOneTab() throws {
        let card = Self.card()
        let expected: [(String, NSView?, HomeChiefProfileTab)] = [
            ("avatar", card.avatarButton, .details), ("name", card.nameField, .details), ("where it runs", card.place, .details),
            ("Switch to", card.hostSwitch, .details), ("Primary Chief", card.primaryBox, .details),
            ("Connections", card.connections, .details), ("Vault", card.vault, .details), ("Diagnostics", card.diagnosticsToggle, .details),
            ("diagnostics", card.diagnostics, .details),
            ("Harness", card.harness, .settings), ("harness hint", card.harnessHint, .settings), ("Model", card.model, .settings),
            ("Effort", card.effort, .settings), ("Speed", card.speed, .settings), ("Reactions", card.reactionRows, .settings),
            ("Appearance", card.appearanceRows, .settings),
            ("Computer Use", card.computerPicker, .computer), ("Show Desktop", card.computerDesktop, .computer),
        ]
        for (name, view, tab) in expected {
            let view = try #require(view, "\(name) is missing")
            #expect(card.tab(of: view) == tab, "\(name) is in \(String(describing: card.tab(of: view))), not \(tab)")
        }
        // Nothing of the card's is outside the tabs but the note that says why a change failed.
        let outside = card.stack.arrangedSubviews.filter { view in !HomeChiefProfileTab.allCases.contains { card.sections[$0] === view } }
        #expect(outside == [card.failure as NSView])
    }

    @Test func eachTabShowsOnlyItsSection() {
        let card = Self.card()
        let panel = HomeChiefProfileView(settings: card)
        #expect(panel.tabs.shown == HomeChiefProfileTab.allCases)
        #expect(panel.selectedTab == .details)
        #expect(panel.avatar === card.avatarButton, "the header's avatar is the card's, whose menu changes the picture")
        #expect(panel.avatar.isEnabled)
        for tab in HomeChiefProfileTab.allCases {
            panel.tabs.button(tab)?.performClick(nil)
            #expect(panel.selectedTab == tab)
            for other in HomeChiefProfileTab.allCases { #expect(card.sections[other].isHidden == (other != tab)) }
            #expect(panel.computerPane.isHidden == (tab != .computer))
            #expect(panel.details.isHidden, "the panel's Details are the card's")
        }
        panel.select(.settings)
        #expect(panel.selectedTab == .settings)
    }

    /// Upgrade is the popover's default button only while the Computer tab shows: Return in the name field on
    /// Details must never open the plans page.
    @Test func upgradeTakesReturnOnlyOnTheComputerTab() {
        let panel = HomeChiefProfileView(settings: Self.card())
        panel.paid = { false }
        panel.select(.computer)
        #expect(panel.shownGate == .paywall)
        #expect(panel.gateButton.keyEquivalent == "\r")
        panel.select(.details)
        #expect(panel.gateButton.keyEquivalent.isEmpty)
    }

    /// cmux issue 59902: a plan read that failed showed the upsell. The tab says why the plan could not be read and reads
    /// it again on its own (no Try Again, never Upgrade); once a plan reads, the error goes and the tab follows the plan.
    @Test func aPlanThatCannotBeReadSaysSoInsteadOfUpgrade() {
        let panel = HomeChiefProfileView(settings: Self.card())
        var error: String? = "Cloud isn’t answering right now."
        var reads = 0
        panel.paid = { true }
        panel.cloudChief = { true }
        panel.planError = { error }
        panel.onRetryPlan = { reads += 1 }
        panel.select(.computer)
        #expect(panel.shownGate == .planUnreadable)
        #expect(panel.gateLabel.stringValue.contains("Cloud isn’t answering right now."))
        #expect(panel.gateButton.isHidden, "no Try Again and no Upgrade: the plan is read again on its own")
        #expect(panel.planRetry.isFailing)
        panel.readPlanAgain()
        #expect(reads == 1)
        error = nil
        panel.refresh()
        #expect(panel.shownGate == .notSetUp)
        #expect(!panel.planRetry.isFailing, "a plan that reads ends the reads")
    }

    /// Every picker row puts its picker in one column: Model, Effort and Can Wake the Chief. A switch (Show Chief Pet)
    /// sits at the row's trailing edge on a one-line title, as Messages draws one (cmux issue 74459: the title wrapped
    /// to "Show / Chief Pet" in the label column).
    @Test func settingsRowsShareOneControlColumn() throws {
        let card = Self.card()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: HomeChiefSettingsView.width, height: 1200), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = card
        card.showSection(.settings)
        card.layoutSubtreeIfNeeded()
        let petRow = try #require(card.appearanceRows.arrangedSubviews.first as? NSStackView)
        let pet = try #require(petRow.arrangedSubviews.last as? NSSwitch)
        let title = try #require(petRow.arrangedSubviews.first as? ThemedLabel)
        let controls: [(String, NSView)] = [("Model", card.model), ("Effort", card.effort), ("Can Wake", card.reactionRows.canWake)]
        let column = card.model.convert(card.model.alignmentRect(forFrame: card.model.bounds), to: card).minX
        #expect(column > HomeChiefSettingsView.inset + 40, "the label column is left of the controls")
        for (name, control) in controls {
            let x = control.convert(control.alignmentRect(forFrame: control.bounds), to: card).minX
            #expect(abs(x - column) < 1, "\(name)'s control starts at \(x), not the column's \(column)")
        }
        let wake = card.reactionRows.canWake.convert(card.reactionRows.canWake.bounds, to: card).maxX
        let model = card.model.convert(card.model.bounds, to: card).maxX
        #expect(abs(wake - model) < 1, "Can Wake's picker is as wide as Model's")
        let switchEdge = pet.convert(pet.alignmentRect(forFrame: pet.bounds), to: card).maxX
        let modelEdge = card.model.convert(card.model.alignmentRect(forFrame: card.model.bounds), to: card).maxX
        #expect(abs(switchEdge - modelEdge) < 2, "the switch ends at the pickers' trailing edge (\(switchEdge), \(modelEdge))")
        #expect(title.frame.height < 2 * NSLayoutManager().defaultLineHeight(for: Typography.body), "Show Chief Pet is one line")
    }

    /// cmux issue 74459: Chief computers are off, so the Computer tab says Coming Soon and nothing else: no
    /// upsell, no Set Up Computer, no screen, no control bar, and the computer is never read.
    @Test func theComputerTabSaysComingSoon() {
        let panel = HomeChiefProfileView(settings: Self.card())
        panel.paid = { false }
        panel.computerComingSoon = true
        panel.select(.computer)
        #expect(panel.shownGate == nil)
        #expect(!panel.gateBox.isHidden)
        #expect(panel.gateLabel.stringValue == HomeEngineStrings.computerComingSoon)
        #expect(panel.gateButton.isHidden && panel.gateMoveButton.isHidden)
        #expect(panel.gateButton.keyEquivalent.isEmpty, "Return never opens the plans page")
        #expect(panel.controlBar.isHidden)
        #expect(panel.computer.isHidden)
        #expect(!panel.computer.watchesScreen)
        #expect(!panel.planRetry.isFailing)
        // The page beside Home says the same.
        let page = HomeChiefProfileView()
        page.computerComingSoon = true
        #expect(page.gateLabel.stringValue == HomeEngineStrings.computerComingSoon)
        #expect(page.gateButton.isHidden)
    }

    /// cmux issue 74459 follow-up ("it should just look like this ideally", Messages' info pane): the tabs are Messages'
    /// text tabs, not tiles. One height, side by side from the groups' leading edge, the chosen one alone on a fill,
    /// each as wide as its name at the chosen weight (choosing one moves nothing), with the shared button corner.
    @Test func theTabsAreMessagesTextTabsAtTheGroupsEdge() throws {
        let card = Self.card()
        let panel = HomeChiefProfileView(settings: card)
        panel.frame = NSRect(x: 0, y: 0, width: HomeChiefSettingsView.width, height: 800)
        panel.layoutSubtreeIfNeeded()
        let tabs = try HomeChiefProfileTab.allCases.map { try #require(panel.tabs.button($0)) }
        #expect(tabs.allSatisfy { $0.frame.height == HomeChiefInfoPane.tabHeight }, "one text tab's height")
        #expect(tabs.allSatisfy { $0.layer?.cornerRadius == Metrics.buttonCornerRadius }, "every button's corner")
        let widths = tabs.map(\.frame.width)
        for tab in HomeChiefProfileTab.allCases {
            panel.tabs.button(tab)?.performClick(nil)
            panel.layoutSubtreeIfNeeded()
            #expect(tabs.map(\.frame.width) == widths, "choosing \(tab) moves no tab")
            for (other, button) in zip(HomeChiefProfileTab.allCases, tabs) {
                #expect((button.layer?.backgroundColor != nil) == (other == tab), "only the chosen tab has a fill")
            }
        }
        panel.select(.details)
        panel.layoutSubtreeIfNeeded()
        let first = tabs[0].convert(tabs[0].bounds, to: panel)
        let group = try #require(Self.subviews(of: card.sections[.details]).lazy.compactMap { $0 as? HomeChiefFormGroup }.first)
        let groupEdge = group.convert(group.bounds, to: panel).minX
        #expect(abs(first.minX - groupEdge) < 1, "the tabs start at the groups' leading edge (\(first.minX), \(groupEdge))")
        #expect(tabs.map { $0.accessibilityLabel() ?? "" } == HomeChiefProfileTab.allCases.map(\.title))
    }

    /// Messages' info pane has round call, video and mail actions under the name: the popover's are Change Picture,
    /// Show Memory and All Chief Settings, one size, circles, centered under the name, each doing what its name says.
    /// The expanded page has none.
    @Test func theHeaderHasMessagesRoundActions() throws {
        let card = Self.card()
        var memory = 0, settings = 0
        card.onShowMemory = { memory += 1 }
        card.onAllSettings = { settings += 1 }
        let panel = HomeChiefProfileView(settings: card)
        panel.frame = NSRect(x: 0, y: 0, width: HomeChiefSettingsView.width, height: 800)
        panel.layoutSubtreeIfNeeded()
        let circles = panel.actions.arrangedSubviews.compactMap { $0 as? HomeChiefActionCircle }
        #expect(circles.map { $0.accessibilityIdentifier() } == ["cmux.home.chief.changePicture", "cmux.home.chief.showMemory",
                                                               "cmux.home.chief.allSettings"])
        #expect(circles.map { $0.accessibilityLabel() ?? "" } == [HomeEngineStrings.changePicture, HomeEngineStrings.showMemory,
                                                                HomeEngineStrings.allChiefSettings])
        let side = HomeChiefInfoPane.actionSide
        #expect(circles.allSatisfy { $0.frame.size == NSSize(width: side, height: side) && $0.layer?.cornerRadius == side / 2 })
        let row = panel.actions.convert(panel.actions.bounds, to: panel)
        #expect(abs(row.midX - panel.bounds.midX) < 1, "the actions sit centered under the name")
        let name = panel.nameLabel.convert(panel.nameLabel.bounds, to: panel)
        #expect(row.minY > name.maxY, "the actions are under the name")
        circles[1].performClick(nil)
        circles[2].performClick(nil)
        #expect(memory == 1 && settings == 1)
        #expect(panel.nameLabel.font?.pointSize ?? 0 > TypeScale.heading, "the name is a step above the heading, as Messages titles it")
        #expect(panel.avatar.frame.width == HomeChiefInfoPane.avatarSize)
        #expect(HomeChiefProfileView().actions.isHidden, "the expanded page has no actions")
    }

    /// Every group of the profile is one of Messages' inset groups: the pane's corner and padding, a row's hairline
    /// inset as its rows are.
    @Test func everyGroupIsAMessagesInsetGroup() throws {
        let card = Self.card()
        let groups = HomeChiefProfileTab.allCases.flatMap { Self.subviews(of: card.sections[$0]).compactMap { $0 as? HomeChiefFormGroup } }
        #expect(groups.count >= 3, "Details, Agent and Appearance")
        for group in groups {
            #expect(group.layer?.cornerRadius == HomeChiefInfoPane.groupCorner)
            #expect(group.edgeInsets.left == HomeChiefInfoPane.groupPadding && group.edgeInsets.right == HomeChiefInfoPane.groupPadding)
            #expect(group.spacing == HomeChiefInfoPane.groupRowGap)
        }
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

    /// A pick tells the host: the chat's computer popup follows the Computer tab at once, and the
    /// popover follows the tab's height (cmux issue 31488).
    @Test func aTabPickTellsTheHost() {
        let profile = HomeChiefProfileView(settings: Self.card())
        var changes = 0, resizes = 0
        profile.onTab = { changes += 1 }
        profile.onResize = { resizes += 1 }
        profile.tabs.button(.computer)?.performClick(nil)
        #expect(profile.selectedTab == .computer)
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
        // A Chief of this Mac: the note points at the Computer Use picker under it, with the move.
        let panel = HomeChiefProfileView(settings: Self.card())
        panel.name = { "mario" }
        panel.paid = { true }
        panel.select(.computer)
        #expect(panel.shownGate == .needsCloudChief)
        #expect(panel.gateLabel.stringValue == HomeEngineStrings.computerNeedsCloudOrMachine("mario"))
        #expect(!panel.gateButton.isHidden)
        #expect(panel.settings?.sections[.computer].isHidden == false)
        panel.paid = { false }
        #expect(panel.gateButton.title == HomeEngineStrings.computerUpgrade)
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

    /// A paid Chief of this Mac with no computer: Set Up Computer asks the Cloud service for the Chief's own
    /// computer (a new one for this Chief, never a team machine), then picks it for Computer Use
    /// (engine.json `computer` = `chief:<conversation>`), so its `cloud_computer` drives it. Move to Cloud stays beside it.
    @Test func setUpComputerOnALocalChiefMakesItsOwnComputerAndUsesIt() async throws {
        let brain = OwnComputerChief()
        let card = HomeChiefSettingsView(muxHome: FileManager.default.temporaryDirectory.appendingPathComponent("chief-own-\(UUID().uuidString)"), source: brain)
        await card.refresh().value
        var status = HomeChiefComputer.Status(used: false, computer: nil, entitled: true)
        var asks = 0
        let page = HomeChiefProfileView(settings: card)
        page.name = { "mario" }
        page.paid = { true }
        page.localComputer = { "chief:conv_mario" }
        page.onProvision = {
            asks += 1
            status = .init(used: false, computer: nil, entitled: true, provisioning: true)
        }
        page.computer.source = .init(paid: { true }, chief: { "mario" }, status: { status }, screen: { nil })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(page)
        defer { window.close() }
        page.select(.computer)
        #expect(page.shownGate == .noComputer)
        #expect(page.gateButton.title == HomeEngineStrings.computerProvision)
        #expect(!page.gateButton.isHidden)
        #expect(!page.gateMoveButton.isHidden, "Move to Cloud stays a choice")
        #expect(page.gateMoveButton.title == HomeEngineStrings.computerMove)
        page.gateButton.performClick(nil)
        await until { brain.computer != nil }
        #expect(asks == 1)
        #expect(brain.computer == "chief:conv_mario")
        #expect(brain.writes == [["computer": "chief:conv_mario"]])
        // The computer arrives: the screen replaces the note.
        status = .init(used: true, computer: ("sbx", "running"), entitled: true)
        page.computer.open()
        await until { page.computer.shown != nil }
        #expect(page.shownGate == nil)
        // A Cloud Chief is never offered the local path.
        let cloudCard = HomeChiefSettingsView(muxHome: FileManager.default.temporaryDirectory.appendingPathComponent("chief-own-\(UUID().uuidString)"), source: OwnComputerChief())
        await cloudCard.refresh().value
        let cloud = HomeChiefProfileView(settings: cloudCard)
        cloud.paid = { true }
        cloud.cloudChief = { true }
        cloud.localComputer = { "chief:conv_mario" }
        cloud.onProvision = {}
        cloud.refresh()
        #expect(cloud.shownGate == .notSetUp)
        #expect(cloud.gateMoveButton.isHidden)
    }

    /// Set Up Computer where the server makes no computers says so with no Try again; a full owner says so and
    /// may ask again; nothing is picked for Computer Use either way.
    @Test func setUpComputerTellsANoComputerServerAndAFullOwner() async throws {
        for (refusal, line, button) in [(HomeChiefProfileView.SetUpRefusal.unavailable, HomeEngineStrings.computerNotOnServer, false),
                                         (.localLimit, HomeEngineStrings.computerLocalLimit, true)] {
            let brain = OwnComputerChief()
            let card = HomeChiefSettingsView(muxHome: FileManager.default.temporaryDirectory.appendingPathComponent("chief-own-\(UUID().uuidString)"), source: brain)
            await card.refresh().value
            let page = HomeChiefProfileView(settings: card)
            page.name = { "mario" }
            page.paid = { true }
            page.localComputer = { "chief:conv_mario" }
            page.onProvision = { throw refusal }
            page.computer.source = .init(paid: { true }, chief: { "mario" }, status: { .init(used: false, computer: nil, entitled: true) }, screen: { nil })
            page.select(.computer)
            page.gateButton.performClick(nil)
            await until { page.gateLabel.stringValue == line }
            #expect(page.gateLabel.stringValue == line, "\(refusal)")
            #expect(page.gateButton.isHidden == !button, "\(refusal)")
            #expect(brain.writes.isEmpty)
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

    @Test func screenPixelsFollowTheAspectFitFrame() {
        let view = CGSize(width: 320, height: 240)  // a 16:10 frame letterboxed top and bottom
        let image = CGSize(width: 1280, height: 800)
        #expect(HomeChiefComputerScreenView.pixel(at: CGPoint(x: 0, y: 0), in: view, image: image) == nil, "in the letterbox")
        let top = HomeChiefComputerScreenView.pixel(at: CGPoint(x: 0, y: 20), in: view, image: image)
        #expect(top?.x == 0 && top?.y == 0)
        let middle = HomeChiefComputerScreenView.pixel(at: CGPoint(x: 160, y: 120), in: view, image: image)
        #expect(middle?.x == 640 && middle?.y == 400)
        #expect(HomeChiefComputerScreenView.pixel(at: CGPoint(x: 320, y: 120), in: view, image: image) == nil)
        let click = HomeChiefComputerScreenView.press(from: (5, 6), startPoint: .zero, to: (7, 8), endPoint: CGPoint(x: 2, y: 2), button: 1, count: 2)
        #expect(click == .click(x: 5, y: 6, button: 1, count: 2))
        let drag = HomeChiefComputerScreenView.press(from: (5, 6), startPoint: .zero, to: (70, 80), endPoint: CGPoint(x: 20, y: 0), button: 1, count: 1)
        #expect(drag == .drag(fromX: 5, fromY: 6, toX: 70, toY: 80))
        let wheel = HomeChiefComputerScreenView.scrollSteps(delta: 3, carried: 0, precise: false)
        #expect(wheel.steps == 3)
        let first = HomeChiefComputerScreenView.scrollSteps(delta: -10, carried: 0, precise: true)
        #expect(first.steps == 0)
        let second = HomeChiefComputerScreenView.scrollSteps(delta: -20, carried: first.carried, precise: true)
        #expect(second.steps == -1)
    }

    @Test func keysBecomeTextOrXdotoolNames() {
        func key(_ code: UInt16, _ characters: String, _ bare: String? = nil, _ modifiers: NSEvent.ModifierFlags = []) -> HomeChiefComputerInput? {
            HomeChiefComputerKeys.input(keyCode: code, characters: characters, bare: bare ?? characters, modifiers: modifiers)
        }
        #expect(key(0, "a") == .type("a"))
        #expect(key(0, "A", "a", .shift) == .type("A"))
        #expect(key(36, "\r") == .key("Return"))
        #expect(key(123, "\u{F702}", nil, .shift) == .key("shift+Left"))
        #expect(key(37, "l", "l", .command) == .key("ctrl+l"), "Command stands for Control on the computer")
        #expect(key(8, "\u{3}", "c", .control) == .key("ctrl+c"))
        #expect(key(44, "÷", "/", .option) == .type("÷"), "Option-composed text is typed, not a chord")
        #expect(key(37, "@", "l", .option) == .type("@"), "@ on a German layout (Option-L) types @")
        #expect(key(123, "\u{F702}", nil, .option) == .key("alt+Left"), "Option with a named key stays a chord")
        #expect(key(32, "", "u", .option) == nil, "a dead key sends nothing until it composes")
        #expect(key(44, "?", "?", [.command, .shift]) == .key("ctrl+shift+question"), "Shift+punctuation chords have a name")
        #expect(key(18, "!", "!", [.control, .shift]) == .key("ctrl+shift+exclam"))
        #expect(key(37, "¬", "l", [.command, .option]) == .key("ctrl+alt+l"), "Command keeps Option a chord")
        #expect(key(53, "\u{1B}") == .key("Escape"))
        #expect(key(99, "\u{1}") == .key("F3"))
        #expect(key(55, "") == nil, "a bare modifier sends nothing")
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
