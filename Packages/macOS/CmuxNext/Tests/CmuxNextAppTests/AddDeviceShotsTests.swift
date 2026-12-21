import AppKit
import CmuxNextDesign
@testable import CmuxNextServer
import Foundation
import Testing

/// Renders every state of the Add Device card (the network list, loading, no network, the code
/// way, a new Mac or Linux computer, a new iPhone, a copied line) into one contact sheet, so a
/// fleet run returns the card's look as an artifact: `Packages/macOS/CmuxNext/.build/add-device-shots.png`.
/// It also checks that every state draws something at a sane size, with no SwiftUI host.
@MainActor @Suite(.serialized) struct AddDeviceShotsTests {
    enum Shot: String, CaseIterable {
        case network = "1 on your network"
        case loading = "2 looking"
        case noNetwork = "3 no Tailscale"
        case code = "4 it shows a code"
        case newMac = "5 new Mac or Linux"
        case copied = "6 line copied"
        case phone = "7 new iPhone"

        func drive(_ fake: AddDeviceFlowTests.Fake) async -> AddDeviceModel {
            let model = AddDeviceModel(services: fake.services())
            switch self {
            case .network:
                fake.listing = AddDeviceFlowTests.listing(available: [
                    .init(name: "studio", address: "studio.tail1234.ts.net", os: "macOS", mine: true),
                    .init(name: "build-box", address: "build-box.tail1234.ts.net", os: "linux", mine: false),
                    .init(name: "aws-m4pro-3", address: "aws-m4pro-3.tail1234.ts.net", os: "macOS", mine: false),
                ])
                await model.begin()
            case .loading:
                fake.holdNext = true
                Task { await model.begin() }
                let waitDeadline34 = ContinuousClock.now + .seconds(60)
                while fake.hold == nil, ContinuousClock.now < waitDeadline34 { await Task.yield() }
                if fake.hold == nil { Issue.record("timed out after 60 s waiting for: fake.hold == nil") }
            case .noNetwork:
                fake.listing = AddDeviceFlowTests.listing(available: [], up: false)
                await model.begin(way: .network)
            case .code:
                await model.begin(way: .code)
            case .newMac:
                await model.begin(way: .newDevice)
            case .copied:
                await model.begin(way: .newDevice)
                model.perform(.copyLine)
            case .phone:
                await model.begin(way: .newDevice)
                model.choose(.phone)
            }
            return model
        }
    }

    @Test func everyStateRendersToTheContactSheet() async throws {
        _ = NSApplication.shared
        var shots: [(String, NSImage)] = []
        for shot in Shot.allCases {
            let fake = AddDeviceFlowTests.Fake()
            let model = await shot.drive(fake)
            let view = AddDeviceView(model: model)
            #expect(!Self.hostsSwiftUI(view), "\(shot) hosts SwiftUI")
            let image = try AddMachineShotsTests.render(view)
            #expect(image.size.width >= 400, "\(shot) is \(image.size.width) pt wide")
            #expect(image.size.height >= 160, "\(shot) is \(image.size.height) pt tall")
            shots.append((shot.rawValue, image))
            fake.hold?.resume()
        }
        let sheet = AddServerShotsTests.contactSheet(shots)
        let out = AddServerShotsTests.packageRoot.appending(path: ".build/add-device-shots.png")
        try FileManager.default.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
        try AddServerShotsTests.png(sheet).write(to: out)
        print("add-device-shots: wrote \(out.path)")
    }

    /// The gallery of the "Any machine: one line" way (signed out): every look
    /// (``JoinLineLayout``) in every state, one contact sheet:
    /// `Packages/macOS/CmuxNext/.build/add-device-join-line-shots.png`. The app uses ``JoinLineLayout/card``.
    @Test func everyJoinLineLayoutAndStateRendersToTheGallery() async throws {
        _ = NSApplication.shared
        var shots: [(String, NSImage)] = []
        for layout in JoinLineLayout.allCases {
            for state in ["name", "showing", "under a minute", "joined", "expired"] {
                let fake = MachineJoinLineFlowTests.Fake()
                let devices = AddDeviceFlowTests.Fake()
                if state == "joined" { fake.rows = [MachineJoinLineFlowTests.Fake.joined("jt_1", name: "build-box")] }
                let model = fake.deviceModel(MachineJoinLineFlowTests.services(devices, fake))
                await model.begin(way: .joinLine)
                let join = try #require(model.joinLine)
                if state != "name" { await join.mint() }
                if state == "under a minute" { fake.now = fake.now.addingTimeInterval(560); join.tick() }
                if state == "expired" { fake.now = fake.now.addingTimeInterval(601); join.tick() }
                let view = AddDeviceView(model: model, joinLineLayout: layout)
                #expect(!Self.hostsSwiftUI(view), "\(layout) \(state) hosts SwiftUI")
                let image = try AddMachineShotsTests.render(view)
                #expect(image.size.width >= 400, "\(layout) \(state) is \(image.size.width) pt wide")
                shots.append(("\(layout.rawValue): \(state)", image))
                model.closeCard()
            }
        }
        let sheet = AddServerShotsTests.contactSheet(shots)
        let out = AddServerShotsTests.packageRoot.appending(path: ".build/add-device-join-line-shots.png")
        try FileManager.default.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
        try AddServerShotsTests.png(sheet).write(to: out)
        print("add-device-join-line-shots: wrote \(out.path)")
    }

    /// The default card (the pair code, no ssh) signed in and signed out, and Connect over SSH open on
    /// the ssh way: `Packages/macOS/CmuxNext/.build/add-device-default-shots.png`. When run with
    /// `FAST_CHECKS_OUT` set, the sheet is copied there too, so a fleet run returns it.
    @Test func theDefaultCardAndAdvancedRenderToTheContactSheet() async throws {
        _ = NSApplication.shared
        var shots: [(String, NSImage)] = []
        for state in ["signed in: pair code", "signed out: one line", "Connect over SSH"] {
            let fake = MachineJoinLineFlowTests.Fake()
            let devices = AddDeviceFlowTests.Fake()
            var services = MachineJoinLineFlowTests.services(devices, fake)
            services.pairAnotherMachine = state.hasPrefix("signed out") ? { nil } : { {} }
            let model = fake.deviceModel(services)
            await model.begin()
            #expect(model.way == .joinLine, "\(state): opens on the no-ssh way")
            #expect(Self.identifiers(AddDeviceView(model: model)).contains("cmux.addDevice.row.connectSSH"),
                    "\(state): the ssh way is in reach")
            let view = try state == "Connect over SSH"
                ? AddDeviceFlowTests.open("cmux.addDevice.row.connectSSH", of: model)
                : AddDeviceView(model: model)
            #expect(!Self.hostsSwiftUI(view), "\(state) hosts SwiftUI")
            if state == "Connect over SSH" {
                #expect(Self.identifiers(view).contains("cmux.addDevice.add.studio"),
                        "\(state): lists the network's computers")
            }
            let image = try AddMachineShotsTests.render(view)
            #expect(image.size.width >= 400, "\(state) is \(image.size.width) pt wide")
            shots.append((state, image))
            model.closeCard()
        }
        let sheet = AddServerShotsTests.contactSheet(shots)
        let data = try AddServerShotsTests.png(sheet)
        let out = AddServerShotsTests.packageRoot.appending(path: ".build/add-device-default-shots.png")
        try FileManager.default.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: out)
        if let dir = ProcessInfo.processInfo.environment["FAST_CHECKS_OUT"], !dir.isEmpty {
            try data.write(to: URL(fileURLWithPath: dir).appending(path: "add-device-default-shots.png"))
        }
        print("add-device-default-shots: wrote \(out.path)")
    }

    /// The Connect over SSH row opens the ssh way (as the web sheet's row does), and Back closes it.
    @Test func theConnectOverSSHRowOpensTheSSHWay() async throws {
        let fake = MachineJoinLineFlowTests.Fake()
        let devices = AddDeviceFlowTests.Fake()
        let model = fake.deviceModel(MachineJoinLineFlowTests.services(devices, fake))
        await model.begin()
        let open = try AddDeviceFlowTests.open("cmux.addDevice.row.connectSSH", of: model)
        #expect(model.way == .network)
        #expect(model.screen == .network)
        #expect(devices.byName == 0, "the row opens the list; it does not jump to a blank name")
        #expect(Self.identifiers(open).contains("cmux.addDevice.add.studio"), "the ssh way lists the network's computers")
        let back = try #require(Self.find(open, id: "cmux.addDevice.button.back") as? NSButton)
        back.performClick(nil)
        #expect(model.way == .joinLine)
        #expect(model.screen == .home)
        model.closeCard()
    }

    @Test func theJoinLineControlsAreReachableByAccessibility() async throws {
        let fake = MachineJoinLineFlowTests.Fake()
        let devices = AddDeviceFlowTests.Fake()
        var concealed: [String] = []
        var services = MachineJoinLineFlowTests.services(devices, fake)
        services.copyConcealed = { concealed.append($0) }
        let model = fake.deviceModel(services)
        await model.begin(way: .joinLine)
        let before = Self.identifiers(AddDeviceView(model: model))
        #expect(before.contains("cmux.addDevice.setupLine"), "before a line is made the root shows the setup line")
        #expect(before.contains("cmux.addDevice.button.copyLine"))
        #expect(!before.contains("cmux.addDevice.joinLine.line"), "no join line is shown before one is made")
        await model.joinLine?.mint()
        let view = AddDeviceView(model: model)
        let ids = Self.identifiers(view)
        #expect(ids.contains("cmux.addDevice.joinLine.line"))
        #expect(ids.contains("cmux.addDevice.joinLine.countdown"))
        let copy = try #require(Self.find(view, id: "cmux.addDevice.button.copyJoinLine") as? NSButton)
        copy.performClick(nil)
        #expect(concealed == [fake.line.line], "the footer's Copy Line runs the concealed copy")
        model.closeCard()
    }

    @Test func theButtonsAndTheWaysAreReachableByAccessibility() async throws {
        let fake = AddDeviceFlowTests.Fake()
        let model = AddDeviceModel(services: fake.services())
        await model.begin()
        let home = Self.identifiers(AddDeviceView(model: model))
        #expect(home.contains("cmux.addDevice.row.enterCode"))
        #expect(home.contains("cmux.addDevice.row.installNewDevice"))
        #expect(home.contains("cmux.addDevice.row.connectSSH"))
        #expect(home.contains("cmux.addDevice.header.close"))
        let view = try AddDeviceFlowTests.open("cmux.addDevice.row.connectSSH", of: model)
        let ids = Self.identifiers(view)
        #expect(ids.contains("cmux.addDevice.add.studio"))
        #expect(ids.contains("cmux.addDevice.button.back"))
        #expect(ids.contains("cmux.addDevice.header.close"))
        let add = try #require(Self.find(view, id: "cmux.addDevice.add.studio") as? NSButton)
        add.performClick(nil)
        #expect(fake.added.map(\.0) == ["studio.tail1234.ts.net"], "the row's Add runs the same perform as the model")
    }

    static func hostsSwiftUI(_ view: NSView) -> Bool {
        String(describing: type(of: view)).contains("NSHostingView") || view.subviews.contains(where: hostsSwiftUI)
    }

    static func identifiers(_ view: NSView) -> [String] {
        [view.accessibilityIdentifier()] + view.subviews.flatMap(identifiers)
    }

    static func find(_ view: NSView, id: String) -> NSView? {
        if view.accessibilityIdentifier() == id { return view }
        for sub in view.subviews { if let hit = find(sub, id: id) { return hit } }
        if let scroll = view as? NSScrollView, let doc = scroll.documentView { return find(doc, id: id) }
        return nil
    }
}
