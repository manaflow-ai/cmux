import AppKit
@testable import CmuxNextSidebar
import QuartzCore
import Testing

@MainActor struct HoverCardFillZeroShiftTests {
    @Test func portRowAndDisclosureFillLayersDisableImplicitActions() throws {
        let expectedKeys = ["bounds", "position", "frame", "cornerRadius", "cornerCurve", "backgroundColor"]

        let portRow = WorkspaceHoverCardPortRow()
        let portFill = try #require(portRow.layer?.sublayers?.first)
        for key in expectedKeys {
            #expect(portFill.actions?[key] is NSNull, "WorkspaceHoverCardPortRow fillLayer must suppress implicit \(key) action")
        }

        let disclosure = WorkspaceHoverCardDisclosure()
        for key in expectedKeys {
            #expect(disclosure.fillLayer.actions?[key] is NSNull, "WorkspaceHoverCardDisclosure fillLayer must suppress implicit \(key) action")
        }
    }
}
