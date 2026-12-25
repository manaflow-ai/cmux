import Foundation
import Testing
@testable import CmuxNextDaemon

@Suite(.timeLimit(.minutes(1))) struct TerminalCellPixelsWireTests {
    private let grid = CellSize(cols: 80, rows: 24)

    @Test func onlyWholePositiveCellPairsFitTheWire() throws {
        let pixels = try #require(TerminalCellPixels(width: 8, height: 16))
        #expect(TerminalSizeReport(grid: grid, pixelWidth: 640, pixelHeight: 384).cellPixels == pixels)
        #expect(TerminalCellPixels(width: 1, height: 65535) != nil)
        for (width, height) in [(0, 384), (640, -1), (641, 384), (640, 385), (65536 * 80, 384), (640, 65536 * 24)] {
            #expect(TerminalSizeReport(grid: grid, pixelWidth: width, pixelHeight: height).cellPixels == nil)
        }
        let invalid = CellSize(cols: 0, rows: 24)
        let unknown = TerminalSizeReport(grid: invalid, pixelWidth: 640, pixelHeight: 384)
        #expect(unknown.grid == invalid && unknown.cellPixels == nil)
        #expect(TerminalSizeReport(grid: invalid, cellPixels: pixels) == unknown)
    }

    @Test func attachAndTakeOverReportBeforeClaimAndQueuedInput() async throws {
        let daemon = try AttachmentStubDaemon(capabilities: ["terminal-cell-pixels-v1", "shared-sizing-v1"])
        defer { daemon.stop() }
        let first = TerminalSizeReport(grid: grid, pixelWidth: 640, pixelHeight: 384)
        let zoom = TerminalSizeReport(grid: grid, pixelWidth: 1040, pixelHeight: 480)
        let attachment = try await TerminalAttachment.attach(
            endpoint: DaemonEndpoint(socketPath: daemon.path), target: .init(surface: SurfaceID(rawValue: 7)),
            report: first, claimGeometry: true)
        defer { attachment.detachNow() }
        attachment.sendResize(first)
        await attachment.resize(cols: 80, rows: 24, pixelWidth: 1040, pixelHeight: 480)
        attachment.sendResize(zoom)
        attachment.takeOver(reporting: zoom, setLatest: true)
        attachment.enqueueInput(Data("a".utf8))
        let seen = try await daemon.waitFor(count: 9)
        #expect(seen == [
            "resize-attached-view 7 l1 80 24 8 16", "set-client-sizing", "resize-attached-view 7 l1 80 24 8 16",
            "resize-attached-view 7 l1 80 24 13 20",
            "set-size-policy", "resize-attached-view 7 l1 80 24 13 20", "set-client-sizing",
            "resize-attached-view 7 l1 80 24 13 20", "send",
        ])
    }

    @Test func showingAViewDoesNotResendAnOutdatedScaleBeforeTheNewMeasurement() async throws {
        let daemon = try AttachmentStubDaemon(capabilities: ["terminal-cell-pixels-v1", "shared-sizing-v1"])
        defer { daemon.stop() }
        let measured = TerminalSizeReport(grid: grid, pixelWidth: 1040, pixelHeight: 480)
        let attachment = try await TerminalAttachment.attach(
            endpoint: DaemonEndpoint(socketPath: daemon.path), target: .init(surface: SurfaceID(rawValue: 7)),
            report: measured, claimGeometry: false)
        defer { attachment.detachNow() }
        attachment.sendHidden(true)
        attachment.sendHidden(false)
        attachment.sendResize(TerminalSizeReport(grid: grid, pixelWidth: 640, pixelHeight: 384))
        attachment.enqueueInput(Data("a".utf8))
        let seen = try await daemon.waitFor(count: 5)
        #expect(seen == [
            "resize-attached-view 7 l1 80 24 13 20", "set-size-counts", "set-size-counts",
            "resize-attached-view 7 l1 80 24 8 16", "send",
        ])
    }

    @Test func oldDaemonGetsOnlyGridChangesAndClaims() async throws {
        let daemon = try AttachmentStubDaemon(capabilities: [])
        defer { daemon.stop() }
        let attachment = try await TerminalAttachment.attach(
            endpoint: DaemonEndpoint(socketPath: daemon.path), target: .init(surface: SurfaceID(rawValue: 7)),
            report: TerminalSizeReport(grid: grid, pixelWidth: 640, pixelHeight: 384), claimGeometry: false)
        defer { attachment.detachNow() }
        attachment.sendResize(TerminalSizeReport(grid: grid, pixelWidth: 1040, pixelHeight: 480))
        await attachment.resize(cols: 90, rows: 24, pixelWidth: 720, pixelHeight: 384)
        let previousSize: CellSize? = nil
        attachment.claimGeometry(reporting: previousSize)
        attachment.enqueueInput(Data("a".utf8))
        let seen = try await daemon.waitFor(count: 4)
        #expect(seen == [
            "resize-attached-view 7 l1 90 24 - -", "resize-attached-view 7 l1 90 24 - -", "set-client-sizing", "send",
        ])
    }

    @Test func unleasedRemoteAttachmentOnlySendsGridChangesDespiteCapability() async throws {
        let daemon = try AttachmentStubDaemon(capabilities: ["terminal-cell-pixels-v1"], leased: false)
        defer { daemon.stop() }
        let attachment = try await TerminalAttachment.attach(
            endpoint: DaemonEndpoint(socketPath: daemon.path, isRemote: true),
            target: .init(surface: SurfaceID(rawValue: 7)),
            report: TerminalSizeReport(grid: grid, pixelWidth: 640, pixelHeight: 384), claimGeometry: false)
        defer { attachment.detachNow() }
        attachment.sendResize(TerminalSizeReport(grid: grid, pixelWidth: 1040, pixelHeight: 480))
        await attachment.resize(cols: 90, rows: 24, pixelWidth: 720, pixelHeight: 384)
        attachment.resendCellPixels()
        await attachment.claimGeometry()
        attachment.enqueueInput(Data("a".utf8))
        let seen = try await daemon.waitFor(count: 3)
        #expect(seen == ["resize-surface 7 - 90 24 - -", "set-client-sizing", "send"])
    }
}
