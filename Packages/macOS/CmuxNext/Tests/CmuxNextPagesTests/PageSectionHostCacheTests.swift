import AppKit
@testable import CmuxNextPages
import CmuxNextTestSupport
import Testing

@Suite("PageSectionHost cache", .closesItsWindows)
@MainActor
struct PageSectionHostCacheTests {
    @Test func skipsDuplicateSightRegistrationInSameWindow() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = PageSectionHost(page: nil)
        var registrations = 0
        host.onFollowSightRegistration = { registrations += 1 }

        window.contentView?.addSubview(host)
        #expect(registrations == 1)

        host.viewDidMoveToWindow()
        #expect(registrations == 1)

        host.removeFromSuperview()
        window.contentView?.addSubview(host)
        #expect(registrations == 2)
    }
}
