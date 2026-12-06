import XCTest

/// In-action states report, lane `workspaces`: the Workspaces list, its shell toasts and banners,
/// a workspace's page, the team sidebar and the live connection layer's copy, each on the real
/// screen with the failure happening underneath (see `InActionStateCapture.swift`).
///
/// Connection states run the mock account on the real live coordinator (`live=on`, `MockLive` in
/// CmuxMobileShell): the cmux service and the Mac are in-process fakes, and `CMUX_MOBILE_FAULTS`
/// makes them hang, fail or drop, so the real banners and pages appear.
final class InActionWorkspacesCaptureUITests: InActionCaptureCase {
    static let list = ["-cmux-mobile-tab", "workspaces"]

    @MainActor
    func testConnectionBanners() {
        run([
            Scene(id: "banner-connecting", args: Self.list, faults: "live=on,link=hang", expect: "Connecting", timeout: 25),
            Scene(id: "banner-reconnecting", args: Self.list, faults: "live=on,link=drop", expect: "Reconnecting", timeout: 30),
            Scene(id: "banner-offline-phone", args: Self.list, faults: "live=on,net=offline", expect: "Offline", timeout: 25),
            Scene(id: "banner-mac-offline", args: Self.list, faults: "live=on,link=fail,macs=offline", expect: "Offline", timeout: 30),
            Scene(id: "banner-pairing", args: Self.list, faults: "live=on,pair=pending", expect: "Approve this iPhone", timeout: 25),
            Scene(id: "banner-pairing-reset", args: Self.list, faults: "live=on,pair=reset", expect: "again", timeout: 25),
            Scene(id: "banner-pairing-denied", args: Self.list, faults: "live=on,pair=denied", expect: "did not allow", timeout: 25),
            Scene(id: "banner-pairing-failed", args: Self.list, faults: "live=on,pair=timeout", expect: "Pairing failed", timeout: 25),
            Scene(id: "workspaces-load-failed-service", args: Self.list, faults: "live=fresh,svc=fail", expect: "Couldn't load", timeout: 40),
        ])
    }
}
