import CoreGraphics
import CmuxNextRemoteView
@testable import CmuxNextRemoteViewSessions
import Testing

@MainActor
@Suite struct RemoteWindowPresentationTests {
    @Test func largerWindowFitsPaneAndMapsInputToWindowPixels() throws {
        let record = try #require(RemoteViewTabRecord(host: "local", target: .window(42)))
        let scaling = RemoteViewPageSession.scaling(record)
        #expect(scaling == .fit)
        let geometry = RemoteViewGeometry(framePixels: CGSize(width: 2400, height: 1350),
                                          bounds: CGRect(x: 0, y: 0, width: 800, height: 600),
                                          backingScale: 2, scaling: scaling)
        #expect(geometry.imageRect == CGRect(x: 0, y: 75, width: 800, height: 450))
        let center = try #require(geometry.streamPixel(at: CGPoint(x: 400, y: 300)))
        #expect(center.x == 1200)
        #expect(center.y == 675)
        #expect(geometry.streamPixel(at: CGPoint(x: 400, y: 30)) == nil)
    }

    @Test func smallerWindowUsesAvailablePane() throws {
        let record = try #require(RemoteViewTabRecord(host: "local", target: .window(42)))
        let geometry = RemoteViewGeometry(framePixels: CGSize(width: 800, height: 600),
                                          bounds: CGRect(x: 0, y: 0, width: 1000, height: 750),
                                          backingScale: 2, scaling: RemoteViewPageSession.scaling(record))
        #expect(geometry.imageRect == geometry.bounds)
    }

    @Test func otherDesktopScalingStaysUnchanged() throws {
        let display = try #require(RemoteViewTabRecord(host: "local", target: .display(1)))
        let virtual = try #require(RemoteViewTabRecord(host: "local", target: .virtual))
        let cloud = try #require(RemoteViewTabRecord(host: "vm", target: .virtual,
                                                    cloudDesktop: true, cloudRd: true))
        #expect(RemoteViewPageSession.scaling(display) == .native)
        #expect(RemoteViewPageSession.scaling(virtual) == .native)
        #expect(RemoteViewPageSession.scaling(cloud) == .fit)
    }
}
