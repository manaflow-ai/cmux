// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
@testable import CmuxRemoteComputerUse
import Foundation
import Testing

/// iPhone Use's mirroring requests as the worker reads them (IPhoneMirroring.swift).
@Suite struct IPhoneMirroringTests {
    @Test func aMirroringLineCarriesItsRequest() throws {
        let line: [String: Any] = ["type": "iphone-mirroring", "id": 4, "request": ["op": "window", "content": true]]
        guard case .iphoneMirroring(let id, let data) = try #require(WorkerControl(line: line)) else {
            Issue.record("not an iphone-mirroring line")
            return
        }
        #expect(id == 4)
        let request = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(request["op"] as? String == "window")
        #expect(WorkerControl(line: ["type": "iphone-mirroring", "id": 5]) == .unknown(id: 5, type: "iphone-mirroring"))
    }

    @Test func stepsReadFromTheAppsFields() {
        #expect(MirroringEventStep(fields: ["kind": "down", "x": 8, "y": 38.5, "clicks": 2]) == .down(CGPoint(x: 8, y: 38.5), clicks: 2))
        #expect(MirroringEventStep(fields: ["kind": "up", "x": 1, "y": 2]) == .up(CGPoint(x: 1, y: 2), clicks: 1))
        #expect(MirroringEventStep(fields: ["kind": "pause", "ms": 40]) == .pause(milliseconds: 40))
        #expect(MirroringEventStep(fields: ["kind": "key", "code": 0, "flags": 0x20000, "text": "A"])
            == .key(code: 0, flags: 0x20000, text: "A"))
        #expect(MirroringEventStep(fields: ["kind": "key", "code": 36, "flags": 0, "text": NSNull()]) == .key(code: 36, flags: 0, text: nil))
        #expect(MirroringEventStep(fields: ["kind": "menu", "key": "1", "flags": 0x100000]) == .menu(key: "1", flags: 0x100000))
        // Malformed or unbounded steps are refused, so a bad request posts nothing.
        #expect(MirroringEventStep(fields: ["kind": "down", "x": 1]) == nil)
        #expect(MirroringEventStep(fields: ["kind": "pause", "ms": 60000]) == nil)
        #expect(MirroringEventStep(fields: ["kind": "key", "code": 999]) == nil)
        #expect(MirroringEventStep(fields: ["kind": "click", "x": 1, "y": 1]) == nil)
    }

    @Test func aBadRequestIsRefusedBeforeAnythingIsPosted() {
        let mirroring = IPhoneMirroring()
        guard case .failure(let failure) = mirroring.handle(["op": "perform", "steps": [["kind": "down"]]]) else {
            Issue.record("a malformed step was accepted")
            return
        }
        #expect(failure.code == "bad_request")
        guard case .failure(let relative) = mirroring.handle(["op": "screenshot", "path": "shot.png"]) else {
            Issue.record("a relative screenshot path was accepted")
            return
        }
        #expect(relative.code == "bad_request")
    }

    @Test func menuShortcutsMatchAccessibilityModifierBits() {
        #expect(MirroringMenu.axModifiers(CGEventFlags.maskCommand.rawValue) == 0)
        #expect(MirroringMenu.axModifiers(CGEventFlags([.maskCommand, .maskShift]).rawValue) == 1)
        #expect(MirroringMenu.axModifiers(0) == 8)
    }

    @Test func theOpaqueBoxIsThePhoneScreen() {
        // A 10 x 12 window, transparent but for a 6 x 8 screen at (2, 3).
        let box = MirroringWindowCapture.opaqueBounds(alpha: { x, y in (2..<8).contains(x) && (3..<11).contains(y) ? 255 : 0 },
                                                      width: 10, height: 12)
        #expect(box == CGRect(x: 2, y: 3, width: 6, height: 8))
        #expect(MirroringWindowCapture.opaqueBounds(alpha: { _, _ in 0 }, width: 4, height: 4) == nil)
    }
}
