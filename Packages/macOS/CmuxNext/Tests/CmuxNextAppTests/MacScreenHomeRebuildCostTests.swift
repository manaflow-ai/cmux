import AppKit
@testable import CmuxNextMacScreen
import Foundation
import Testing

/// hang-watch 091ebfd102 (cmuxterm-hq#40963): the NIGHTLY's main thread spent 9-16 s in
/// `-[NSISEngine optimize]` under `NSWindow updateConstraintsIfNeeded`. Every change of what the Screen Sharing
/// page reads (a hub session tick, a permission read, one Mac going offline) tore down and re-added every row
/// of the page, so a long device list re-solved the window's whole constraint system again on each one.
/// A section is now built again only when its own inputs change; this pins that, and the cost of a tick.
@MainActor @Suite(.serialized) struct MacScreenHomeRebuildCostTests {
    static let deviceCount = 300

    static func devices(_ count: Int, offline: Set<Int> = []) -> [MacScreenHomeSnapshot.Device] {
        (0..<count).map { index in
            MacScreenHomeSnapshot.Device(id: "mac-\(index)", name: "Mac \(index)", isPhone: false,
                                         online: !offline.contains(index), access: MacScreenAccess(.ask))
        }
    }

    static func snapshot(devices: [MacScreenHomeSnapshot.Device], busy: Bool) -> MacScreenHomeSnapshot {
        MacScreenHomeSnapshot(
            devices: .list(devices),
            sharing: .init(isSharing: true, busy: busy, screenRecordingGranted: true, accessibilityGranted: true),
            keyboard: .init(enabled: false, needsAccessibility: false),
            sharingLook: .list, devicesLook: .offlineLines)
    }

    struct Rig {
        let window: NSWindow
        let home: MacScreenHomeView

        func flush() {
            window.contentView?.layoutSubtreeIfNeeded()
            window.updateConstraintsIfNeeded()
            window.contentView?.layoutSubtreeIfNeeded()
        }
    }

    static func rig() -> Rig {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 900), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 720, height: 900))
        window.contentView = root
        let home = MacScreenHomeView(host: MacScreenShareHost(), actions: MacScreenHomeActions())
        home.frame = root.bounds
        home.autoresizingMask = [.width, .height]
        root.addSubview(home)
        home.resolveColors()
        return Rig(window: window, home: home)
    }

    static func constraintCount(_ view: NSView) -> Int {
        view.constraints.count + view.subviews.reduce(0) { $0 + constraintCount($1) }
    }

    static func seconds(_ body: () -> Void) -> Double {
        let start = CFAbsoluteTimeGetCurrent()
        body()
        return CFAbsoluteTimeGetCurrent() - start
    }

    /// A change to This Mac's switch (a hub session tick) keeps Your Devices' rows: same views, same constraints.
    @Test func sharingTickKeepsTheDeviceRows() throws {
        let rig = Self.rig()
        defer { rig.window.close() }
        let list = Self.devices(Self.deviceCount)
        let full = Self.seconds {
            rig.home.build(Self.snapshot(devices: list, busy: false))
            rig.flush()
        }
        let devicesView = try #require(rig.home.sections.first { if case .devices = $0.key.part { true } else { false } }?.view)
        let constraints = Self.constraintCount(rig.home)
        var ticks: [Double] = []
        for round in 0..<10 {
            ticks.append(Self.seconds {
                rig.home.build(Self.snapshot(devices: list, busy: round % 2 == 0))
                rig.flush()
            })
        }
        let after = try #require(rig.home.sections.first { if case .devices = $0.key.part { true } else { false } }?.view)
        #expect(after === devicesView, "a sharing tick built Your Devices' \(Self.deviceCount) rows again")
        #expect(Self.constraintCount(rig.home) == constraints)
        let tick = ticks.sorted()[ticks.count / 2]
        print("macscreen-home-rebuild-cost devices=\(Self.deviceCount) constraints=\(constraints) "
              + "full_build_ms=\(String(format: "%.1f", full * 1000)) sharing_tick_p50_ms=\(String(format: "%.1f", tick * 1000))")
        // The old page paid a full build on every tick; a tick now costs a small part of one.
        #expect(tick < max(full / 4, 0.010), "sharing tick \(tick * 1000) ms vs full build \(full * 1000) ms")
    }

    /// The same snapshot again builds nothing; a change to the device list rebuilds that section alone.
    @Test func onlyTheChangedSectionIsBuiltAgain() throws {
        let rig = Self.rig()
        defer { rig.window.close() }
        rig.home.build(Self.snapshot(devices: Self.devices(12), busy: false))
        rig.flush()
        let before = rig.home.sections.map(\.view)
        rig.home.build(Self.snapshot(devices: Self.devices(12), busy: false))
        #expect(zip(before, rig.home.sections.map(\.view)).allSatisfy { $0 === $1 })
        rig.home.build(Self.snapshot(devices: Self.devices(12, offline: [3]), busy: false))
        rig.flush()
        let after = rig.home.sections.map(\.view)
        #expect(after.count == before.count)
        for (index, (old, new)) in zip(before, after).enumerated() {
            if case .devices = rig.home.sections[index].key.part {
                #expect(old !== new, "Your Devices kept its rows after a Mac went offline")
            } else {
                #expect(old === new, "section \(index) was built again for a device change")
            }
        }
        #expect(rig.home.sections.map(\.view) == rig.home.subviewsInColumnOrder())
    }
}

extension MacScreenHomeView {
    /// The column's arranged views, for checking the sections are shown in order.
    func subviewsInColumnOrder() -> [NSView] {
        sections.first?.view.superview.flatMap { ($0 as? NSStackView)?.arrangedSubviews } ?? []
    }
}
