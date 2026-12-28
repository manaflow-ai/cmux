import AppKit
import CmuxNextDesign
import CmuxNextMobile
@testable import CmuxNextServer
import CmuxNextWakeupsTestSupport
import Foundation
import Testing

/// Add Device (plans/cmux-next/add-device-DESIGN.md): the card opens on the network way when the
/// network lists computers that are not added, else on "Set up a new device"; a pick hands off to
/// Add Machine with the address, "Enter Code…" to Add Server, Copy Line copies the platform's line,
/// and a late listing never moves a person who chose a way. Settings > Devices merges the CLI's
/// devices and the Mac's phones, removes through one path, and reads again after a remove.
@MainActor @Suite(.serialized) struct AddDeviceFlowTests {
    final class Fake {
        var listing: DeviceListing? = AddDeviceFlowTests.listing(available: [
            DeviceListing.Available(name: "studio", address: "studio.tail1234.ts.net", os: "macOS", mine: true),
        ])
        var hold: CheckedContinuation<Void, Never>?
        var holdNext = false
        var added: [(String, String)] = []
        var byName = 0
        var codes = 0
        var clouds = 0
        var installRequests = 0
        var copied: [String] = []

        func services() -> AddDeviceServices {
            AddDeviceServices(
                list: { [self] in
                    if holdNext {
                        holdNext = false
                        await withCheckedContinuation { hold = $0 }
                    }
                    return listing
                },
                addComputer: { [self] address, name in added.append((address, name)) },
                addByName: { [self] in byName += 1 },
                enterCode: { [self] in codes += 1 },
                newCloudMachine: { [self] in clouds += 1 },
                copy: { [self] in copied.append($0) },
                installTailscale: { [self] in installRequests += 1 })
        }
    }

    static func listing(available: [DeviceListing.Available], up: Bool = true) -> DeviceListing {
        DeviceListing(network: .init(kind: up ? "tailscale" : "none", up: up, this: up ? "lawrence-mbp" : nil,
                                     detail: up ? nil : "Tailscale is not installed on this machine."),
                      devices: [DeviceListing.Device(id: "peer:mini-7", name: "mini-7", roles: ["runs-agents"], state: "connected", os: "macOS")],
                      available: available)
    }

    @Test func opensOnTheNetworkWayWhenTheNetworkListsAComputer() async {
        let fake = Fake()
        let model = AddDeviceModel(services: fake.services())
        await model.begin()
        #expect(model.way == .network)
        #expect(model.available.map(\.name) == ["studio"])
        #expect(model.buttons.map(\.action) == [.cancel, .newCloudMachine, .otherComputer])
    }

    /// The network way's New Cloud VM… runs the app's create flow and closes the card.
    @Test func newCloudVMRunsTheCreateFlowAndCloses() async {
        let fake = Fake()
        let model = AddDeviceModel(services: fake.services())
        await model.begin()
        #expect(model.perform(.newCloudMachine))
        #expect(fake.clouds == 1)
        #expect(AddDeviceStrings.button(.newCloudMachine, copied: false) == "New Cloud VM…")
    }

    /// Without Tailscale the card still lists the computers of ~/.ssh/config, under the reason.
    @Test func sshConfigComputersListWithoutTheNetwork() async throws {
        let fake = Fake()
        fake.listing = Self.listing(available: [DeviceListing.Available(name: "devbox", address: "devbox", os: "", mine: true, fromSSHConfig: true)],
                                    up: false)
        let model = AddDeviceModel(services: fake.services())
        await model.begin()
        #expect(model.way == .network, "an ssh config host is something to add")
        #expect(model.networkProblem != nil)
        let view = try Self.open("cmux.addDevice.row.connectSSH", of: model)
        #expect(Self.texts(in: view).contains(AddDeviceStrings.sshConfig))
        let devbox = try #require(model.available.first)
        #expect(model.perform(.pick(devbox)))
        #expect(fake.added.map(\.0) == ["devbox"])
    }

    /// Clicks a row of the root screen and returns the card drawn on the screen it opens.
    static func open(_ row: String, of model: AddDeviceModel) throws -> AddDeviceView {
        let home = AddDeviceView(model: model)
        #expect(model.screen == .home, "the card opens on its root screen")
        let button = try #require(AddDeviceShotsTests.find(home, id: row) as? NSButton, "\(row) is on the root screen")
        button.performClick(nil)
        return AddDeviceView(model: model)
    }

    /// Every label's text in the card: AppKit fields and the ChromeLabel that ThemedLabel draws with.
    static func texts(in view: NSView) -> [String] {
        let own = (view as? NSTextField)?.stringValue ?? (view as? ChromeLabel)?.stringValue
        return (own.map { [$0] } ?? []) + view.subviews.flatMap { texts(in: $0) }
    }

    @Test func opensOnSetUpANewDeviceWhenNothingIsLeftToAdd() async {
        let fake = Fake()
        fake.listing = Self.listing(available: [])
        let model = AddDeviceModel(services: fake.services())
        await model.begin()
        #expect(model.way == .newDevice)
        #expect(model.buttons.map(\.action) == [.cancel, .newCloudMachine, .copyLine])
        #expect(model.buttons.last?.key == .return)
        #expect(model.perform(.newCloudMachine), "New Cloud VM… is still offered, and closes the card")
        #expect(fake.clouds == 1)
    }

    /// With nothing on the network, the card lands on "Set up a new device"; a computer the person
    /// already reaches with ssh can still be added by name from there (HQ #4877 break 5).
    @Test func setUpANewDeviceStillOffersOtherComputer() async throws {
        let fake = Fake()
        fake.listing = Self.listing(available: [])
        let model = AddDeviceModel(services: fake.services())
        await model.begin()
        #expect(model.way == .newDevice)
        #expect(model.offersOtherComputer)
        let view = try Self.open("cmux.addDevice.row.installNewDevice", of: model)
        #expect(model.screen == .installNewDevice)
        #expect(Self.texts(in: view).contains(AddDeviceStrings.otherComputerHint))
        let other = try #require(AddDeviceShotsTests.find(view, id: "cmux.addDevice.button.otherComputer") as? NSButton)
        other.performClick(nil)
        #expect(fake.byName == 1, "the row's Other Computer… runs the same perform as the network way's")
        model.choose(.windows)
        #expect(model.offersOtherComputer)
        model.choose(.phone)
        #expect(!model.offersOtherComputer, "a phone is not added over ssh")
        #expect(!Self.texts(in: AddDeviceView(model: model)).contains(AddDeviceStrings.otherComputerHint))
        model.choose(.code)
        #expect(!model.offersOtherComputer)
    }

    /// The network way says before Add that enroll signs in with an ssh key, not a password
    /// (HQ #4877 break 6): a password-only computer otherwise fails only on the reach row.
    @Test func theNetworkWaySaysItNeedsAnSSHKeyBeforeAdd() async throws {
        let fake = Fake()
        let model = AddDeviceModel(services: fake.services())
        await model.begin()
        #expect(model.way == .network)
        let view = try Self.open("cmux.addDevice.row.connectSSH", of: model)
        #expect(model.screen == .network, "Connect over SSH opens the ssh way, it does not skip to a blank name")
        #expect(fake.byName == 0)
        #expect(Self.texts(in: view).contains(AddDeviceStrings.sshKeyHint))
        #expect(AddDeviceStrings.sshKeyHint.contains("key"))
    }

    @Test func noCLIShowsTheNetworkAsUnavailableAndStillOffersAName() async {
        let fake = Fake()
        fake.listing = nil
        let model = AddDeviceModel(services: fake.services())
        await model.begin(way: .network)
        #expect(model.candidates == .unavailable)
        #expect(model.perform(.otherComputer))
        #expect(fake.byName == 1)
    }

    @Test func aNetworkThatIsDownSaysWhy() async {
        let fake = Fake()
        fake.listing = Self.listing(available: [], up: false)
        let model = AddDeviceModel(services: fake.services())
        await model.begin(way: .network)
        #expect(model.networkProblem == "Tailscale is not installed on this machine.")
    }

    @Test func missingTailscaleOffersAnExplicitInstallAction() async {
        let fake = Fake()
        fake.listing = Self.listing(available: [], up: false)
        let model = AddDeviceModel(services: fake.services())
        await model.begin(way: .network)
        #expect(model.canInstallTailscale)
        #expect(fake.installRequests == 0)
        #expect(!model.perform(.installTailscale), "keep the card open")
        #expect(fake.installRequests == 1)
        fake.listing = Self.listing(available: [])
        await model.begin(way: .network)
        #expect(!model.canInstallTailscale)
        #expect(!model.perform(.installTailscale))
        #expect(fake.installRequests == 1)
    }

    @Test func pickingAComputerHandsItToAddMachineAndCloses() async throws {
        let fake = Fake()
        let model = AddDeviceModel(services: fake.services())
        await model.begin()
        let studio = try #require(model.available.first)
        #expect(model.perform(.pick(studio)))
        #expect(fake.added.map(\.0) == ["studio.tail1234.ts.net"])
        #expect(fake.added.map(\.1) == ["studio"])
    }

    @Test func enterCodeOpensAddServerAndCopyLineCopiesThePlatformsLine() async {
        let fake = Fake()
        let model = AddDeviceModel(services: fake.services())
        await model.begin(way: .code)
        #expect(model.buttons.map(\.action) == [.cancel, .enterCode])
        #expect(model.perform(.enterCode))
        #expect(fake.codes == 1)
        model.choose(.newDevice)
        model.choose(.windows)
        #expect(!model.perform(.copyLine), "the card stays open after a copy")
        #expect(fake.copied == [AddDevicePlatform.windows.setupLine!])
        #expect(model.copied)
        model.choose(.phone)
        #expect(!model.copied)
        #expect(model.buttons.map(\.action) == [.done])
    }

    @Test func aLateListingNeverMovesAPersonWhoChoseAWay() async {
        let fake = Fake()
        fake.listing = Self.listing(available: [])
        fake.holdNext = true
        let model = AddDeviceModel(services: fake.services())
        let begin = Task { await model.begin() }
        while fake.hold == nil { await Task.yield() }
        model.choose(.code)
        fake.hold?.resume()
        await begin.value
        #expect(model.way == .code, "an empty list would have moved it to newDevice")
    }

    @Test func theSetupLinesInstallCmuxAndShowAPairingCode() {
        let pin = AddDevicePlatform.installStaticSHA256
        #expect(pin.count == 64 && pin.allSatisfy { $0.isHexDigit && !$0.isUppercase })
        #expect(AddDevicePlatform.macOrLinux.setupLine == "(d=\"$(mktemp -d)\" && curl -fsSL https://cmux.com/tui/install-static/\(pin).sh"
            + " -o \"$d/install.sh\" && echo \"\(pin)  $d/install.sh\" | $(command -v sha256sum || echo shasum -a 256) -c -"
            + " && sh \"$d/install.sh\" --with-acpmux $([ \"$(uname)\" = Darwin ] && echo --nightly); s=$?; rm -rf \"$d\"; exit \"$s\") && ~/.cmux/bin/cmux server pair",
                "the line runs only the script whose sha256 it pins, never curl | sh")
        #expect(AddDevicePlatform.macOrLinux.setupLine?.contains("| sh") == false)
        #expect(AddDevicePlatform.macOrLinux.setupLine?.hasSuffix("cmux server pair") == true)
        #expect(AddDevicePlatform.windows.setupLine?.contains("install-static.ps1") == true)
        #expect(AddDevicePlatform.phone.setupLine == nil)
    }

    @Test func theCLIsListingParses() throws {
        let json = """
        {"network":{"kind":"tailscale","up":true,"this":"lawrence-mbp"},
         "devices":[{"id":"peer:mini-7","name":"mini-7","kind":"computer","roles":["runs-agents"],"state":"connected",
                     "os":"macOS","reach":{"network":"tailscale","address":"mini-7.ts.net","ips":[],"online":true},
                     "via":[{"store":"peer","name":"mini-7"}],"added_at":"2026-10-22T07:12:00Z"}],
         "available":[{"name":"studio","address":"studio.ts.net","os":"macOS","mine":true},
                      {"name":"devbox","address":"devbox","os":"","mine":true,"found":"ssh-config"}],
         "invites":[{"id":"tk_1","role":"client","label":null,"expires_at":"2026-10-22T08:00:00Z"}],
         "notes":[]}
        """
        let listing = try DeviceListing.parse(Data(json.utf8))
        #expect(listing.devices.first?.addedAt == "2026-10-22T07:12:00Z")
        #expect(listing.available.first?.mine == true)
        #expect(listing.available.map(\.fromSSHConfig) == [false, true])
        #expect(listing.invites.map(\.id) == ["tk_1"])
    }

    /// The CLI's newer fields (`pools`, a parked peer's `parked`) are not read here, and a listing
    /// that carries them still parses.
    @Test func aListingWithPoolsAndAParkedPeerParses() throws {
        let json = """
        {"network":{"kind":"tailscale","up":true},
         "devices":[{"id":"peer:old-box","name":"old-box","kind":"computer","roles":["runs-agents"],"state":"offline",
                     "via":[{"store":"peer","name":"old-box"}],"parked":true,
                     "detail":"Not reachable for over a day; tried again hourly."}],
         "available":[{"name":"studio","address":"studio.ts.net","os":"macOS","mine":true}],
         "pools":[{"stem":"ci-linux-pool","count":3}],
         "invites":[]}
        """
        let listing = try DeviceListing.parse(Data(json.utf8))
        #expect(listing.devices.map(\.state) == ["offline"])
        #expect(listing.devices.first?.detail == "Not reachable for over a day; tried again hourly.")
        #expect(listing.available.map(\.name) == ["studio"])
    }

    // MARK: - Settings > Devices

    final class FakeCLI {
        var calls: [[String]] = []
        var removeFails = false
        var listing = """
        {"network":{"kind":"tailscale","up":true},"devices":[
          {"id":"peer:mini-7","name":"mini-7","kind":"computer","roles":["runs-agents"],"state":"connected"},
          {"id":"grant:new@manaflow.ai","name":"new@manaflow.ai","kind":"computer","roles":["uses-this"],"state":"pending",
           "detail":"new@manaflow.ai has not approved this access on their computer yet."}],
         "available":[],"invites":[]}
        """
        var removedPhones: [String] = []
        var fullAccessSets: [String] = []
        var pairSetFails = false

        func pairSet(_ id: String, _ on: Bool) -> Bool {
            fullAccessSets.append("\(id) \(on)")
            return !pairSetFails
        }

        func run(_ args: [String]) -> Data? {
            calls.append(args)
            switch args.prefix(2).joined(separator: " ") {
            case "device list": return Data(listing.utf8)
            case "device audit": return Data(#"{"path":"/x","entries":[{"ts":"2026-10-22T07:12:00Z","event":"device.added","device":"peer:mini-7"}]}"#.utf8)
            case "device remove": return removeFails ? nil : Data("{}".utf8)
            default: return nil
            }
        }
    }

    @Test func devicesMergesTheCLIsDevicesAndThePhonesInWords() async throws {
        let cli = FakeCLI()
        let directory = DeviceDirectory(run: { cli.run($0) }, removePhone: { cli.removedPhones.append($0) })
        await directory.refresh()
        let rows = directory.rows(phones: [(id: "p1", name: "Lawrence's iPhone", connected: false)])
        #expect(rows.map(\.id) == ["peer:mini-7", "grant:new@manaflow.ai", "phone:p1"])
        #expect(rows[0].subtitle == "Runs your agents · Connected")
        #expect(rows[1].state == "pending")
        #expect(rows[1].detail?.contains("has not approved") == true)
        // T45: the row no longer says a phone is limited to approvals and terminals.
        #expect(rows[2].subtitle == "Phone · Offline")
        #expect(directory.activityRows.first?.what == "Added")
        #expect(directory.activityRows.first?.subject == "mini-7")
        let page = try #require(try JSONSerialization.jsonObject(with: directory.pageData(phones: [])) as? [String: Any])
        #expect(page["remove_confirm_title"] as? String == "Remove for Good")
        #expect((page["rows"] as? [[String: Any]])?.count == 2)
    }

    /// The window runs on a manual clock, so a loaded runner's wall clock never decides the count.
    @Test func peerChangesShareOneSpacedReadAndEndOnTheLastState() async throws {
        let cli = FakeCLI()
        let clock = ManualClock()
        let directory = DeviceDirectory(run: { cli.run($0) }, removePhone: { cli.removedPhones.append($0) },
                                        peerReadClock: clock)
        directory.peerReadEvery = .milliseconds(300)
        let lists = { cli.calls.filter { $0 == ["device", "list", "--json"] }.count }
        for _ in 0..<20 { directory.refreshForPeerChange() }
        let first = try #require(directory.peerRead)
        await first.value
        #expect(lists() == 1, "a burst of peer changes starts one read")
        for _ in 0..<20 { directory.refreshForPeerChange() }
        #expect(directory.peerRead == first, "changes inside the window start no read of their own")
        try await clock.waitForSleeper()
        clock.advance(by: .milliseconds(299))
        #expect(clock.sleeperCount == 1, "the window is still open")
        #expect(lists() == 1, "changes inside the window wait for the trailing read")
        clock.advance(by: .milliseconds(1))
        // The trailing read opens the next window, so its timer sleeping on the clock means the read started.
        try await clock.waitForSleeper()
        let trailing = try #require(directory.peerRead)
        #expect(trailing != first)
        await trailing.value
        #expect(lists() == 2, "the trailing read runs once the window ends")
        await directory.refresh()
        #expect(lists() == 3, "a person's own refresh reads at once")
    }

    @Test func peerChangesSkipSubprocessesWhileUnobservedAndReadOnDemand() async throws {
        let cli = FakeCLI()
        let clock = ManualClock()
        var observed = false
        let directory = DeviceDirectory(run: { cli.run($0) }, removePhone: { cli.removedPhones.append($0) },
                                        peerReadClock: clock, shouldRefreshForPeerChange: { observed })
        directory.peerReadEvery = .milliseconds(300)
        let lists = { cli.calls.filter { $0 == ["device", "list", "--json"] }.count }
        let audits = { cli.calls.filter { $0 == ["device", "audit", "--json", "--limit", "8"] }.count }

        // Background peer churn while Settings is closed spawns zero subprocesses and arms zero timers.
        for _ in 0..<20 { directory.refreshForPeerChange() }
        #expect(directory.peerRead == nil, "unobserved peer churn must not spawn a refresh task")
        #expect(lists() == 0 && audits() == 0, "unobserved peer churn spawned CLI processes")
        #expect(clock.sleeperCount == 0, "unobserved peer churn must not arm a DemandTimer")
        #expect(directory.peerChangePending, "unobserved peer churn marks a read owed on demand")

        // On-demand consumer (e.g. Move to…) reads `device list` once and skips `device audit`.
        let loaded = await directory.readDevicesIfNeeded()
        #expect(loaded != nil)
        #expect(lists() == 1 && audits() == 0, "on-demand read runs device list only")
        #expect(!directory.peerChangePending)
        _ = await directory.readDevicesIfNeeded()
        #expect(lists() == 1, "clean on-demand read is a no-op")

        // While Settings is open, peer churn refreshes spaced; closing Settings mid-window stops the trailing read.
        observed = true
        directory.refreshForPeerChange()
        let live = try #require(directory.peerRead)
        await live.value
        #expect(lists() == 2 && audits() == 1)
        directory.refreshForPeerChange() // inside window -> marks peerChangedInWindow
        try await clock.waitForSleeper()
        observed = false // Settings closed before window ends
        clock.advance(by: .milliseconds(300))
        for _ in 0..<6 { await Task.yield() }
        #expect(lists() == 2 && audits() == 1, "closing Settings before window end must not run trailing subprocesses")
        #expect(directory.peerChangePending)
    }

    @Test func removeGoesThroughOnePathAndReadsAgain() async {
        let cli = FakeCLI()
        let directory = DeviceDirectory(run: { cli.run($0) }, removePhone: { cli.removedPhones.append($0) })
        #expect(await directory.remove(id: "peer:mini-7") == nil)
        #expect(cli.calls.first == ["device", "remove", "peer:mini-7", "--yes", "--json"])
        #expect(cli.calls.dropFirst().first == ["device", "list", "--json"], "the list is read again after a remove")
        #expect(await directory.remove(id: "phone:p1") == nil)
        #expect(cli.removedPhones == ["p1"], "a phone is removed by the Mac's phone pairing, not the CLI")
        cli.removeFails = true
        #expect(await directory.remove(id: "peer:mini-7") != nil)
        #expect(directory.lastError != nil)
    }

    @Test func fullAccessIsAPairedClientsSwitchSetThroughAcpmux() async throws {
        let cli = FakeCLI()
        cli.listing = """
        {"network":{"kind":"tailscale","up":true},"devices":[
          {"id":"peer:mini-7","name":"mini-7","kind":"computer","roles":["runs-agents"],"state":"connected"},
          {"id":"paired:dv_leo","name":"leo-mbp","kind":"computer","roles":["uses-this"],"state":"offline","full_access":false}],
         "available":[],"invites":[]}
        """
        let directory = DeviceDirectory(run: { cli.run($0) }, removePhone: { cli.removedPhones.append($0) },
                                        setFullAccess: { cli.pairSet($0, $1) })
        await directory.refresh()
        let rows = directory.rows(phones: [(id: "p1", name: "Lawrence's iPhone", connected: true)])
        #expect(rows.map(\.fullAccess) == [nil, false, nil], "only a paired client machine has the setting, off by default")
        #expect(rows[1].fullAccessHelp == "Its chats edit files and run commands here without asking")
        #expect(rows[0].fullAccessHelp == nil)
        let page = try #require(try JSONSerialization.jsonObject(with: directory.pageData(phones: [])) as? [String: Any])
        let pageRows = try #require(page["rows"] as? [[String: Any]])
        #expect(page["full_access_title"] as? String == "Full access")
        #expect(pageRows[0]["full_access"] == nil)
        #expect(pageRows[1]["full_access"] as? Bool == false)

        cli.calls = []
        #expect(await directory.setFullAccess(id: "paired:dv_leo", on: true) == nil)
        #expect(cli.fullAccessSets == ["dv_leo true"], "acpmux gets the pairing id")
        #expect(cli.calls.first == ["device", "list", "--json"], "the list is read again after a change")
        #expect(await directory.setFullAccess(id: "peer:mini-7", on: true) == nil)
        #expect(cli.fullAccessSets.count == 1, "a row without the setting never reaches acpmux")
        cli.pairSetFails = true
        #expect(await directory.setFullAccess(id: "paired:dv_leo", on: true) == AddDeviceStrings.fullAccessOnFailed)
        #expect(await directory.setFullAccess(id: "paired:dv_leo", on: false) == AddDeviceStrings.fullAccessOffFailed)
        #expect(directory.lastError == AddDeviceStrings.fullAccessOffFailed)
    }

    /// Leo: "#2 seems reasonable i think... it's a gate that you can enable for your phone, which
    /// is an attack vector you opt in to". A phone paired with this Mac has its own acpmux record
    /// (role `phone`, named for the phone), and its row carries that record's switch: on unless the
    /// person turned it off (acpmux's default for a phone; T45, Aziz 2026-12-06: "everything should be
    /// allowed by default"), and its help says so. The record is never a row of its own, and a phone
    /// without one has no switch.
    @Test func aPairedPhoneHasTheFullAccessSwitchOfItsOwnRecord() async throws {
        let phone = "6A7B8C9D-0000-4000-8000-000000000002"
        let record = DeviceDirectory.phoneRecordName(phone)
        #expect(record == MobileHostPairedDevices.acpmuxRecordName(phone), "the app issues it under the same name")
        #expect(record == "phone-6a7b8c9d-0000-4000-8000-000000000002")
        let cli = FakeCLI()
        cli.listing = """
        {"network":{"kind":"tailscale","up":true},"devices":[
          {"id":"paired:dv_imposter","name":"\(record)","kind":"computer","roles":["uses-this"],"state":"offline","full_access":true},
          {"id":"paired:dv_phone","name":"\(record)","kind":"phone","roles":["uses-this"],"state":"connected","full_access":false},
          {"id":"paired:dv_gone","name":"phone-gone","kind":"phone","roles":["uses-this"],"state":"offline","full_access":true}],
         "available":[],"invites":[]}
        """
        let directory = DeviceDirectory(run: { cli.run($0) }, removePhone: { cli.removedPhones.append($0) },
                                        setFullAccess: { cli.pairSet($0, $1) })
        await directory.refresh()
        let rows = directory.rows(phones: [(id: phone, name: "Leo's iPhone", connected: true),
                                           (id: "not-issued", name: "Old iPhone", connected: false)])
        #expect(rows.map(\.id) == ["paired:dv_imposter", "phone:\(phone)", "phone:not-issued"],
                "a phone's record is not a row of its own")
        #expect(rows[1].fullAccess == false, "the person turned it off")
        #expect(rows[1].fullAccessHelp == AddDeviceStrings.phoneFullAccessHelp)
        #expect(rows[1].fullAccessHelp == "Does anything you can do here. Turn off to have it ask")
        #expect(AddDeviceStrings.phoneFullAccessHelp.count <= 60, "a description line")
        #expect(rows[0].fullAccessHelp == AddDeviceStrings.fullAccessHelp, "a computer keeps its own help")
        #expect(rows[2].fullAccess == nil && rows[2].fullAccessHelp == nil, "no record yet: no switch")

        #expect(await directory.setFullAccess(id: "phone:\(phone)", on: true) == nil)
        #expect(cli.fullAccessSets == ["dv_phone true"], "the phone's own record, never a machine of the same name")
        #expect(await directory.setFullAccess(id: "phone:\(phone)", on: false) == nil)
        #expect(await directory.setFullAccess(id: "phone:not-issued", on: true) == nil)
        #expect(cli.fullAccessSets == ["dv_phone true", "dv_phone false"], "a phone without a record never reaches acpmux")
    }
}
