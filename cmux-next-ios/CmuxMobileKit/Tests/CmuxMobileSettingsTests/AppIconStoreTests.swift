import Foundation
import Testing

#if os(iOS)
import UIKit
@testable import CmuxMobileSettings

/// Settings > App Icon (``AppIconStore``): it shows the icon iOS has, applies a new one, and on a failure
/// goes back to the one iOS still shows and says why.
@MainActor @Suite struct AppIconStoreTests {
    @MainActor final class FakeHost: AlternateIconHost {
        var supportsAlternateIcons = true
        var alternateIconName: String?
        var failWith: (any Error)?
        var calls: [String?] = []

        init(_ name: String? = nil) { alternateIconName = name }

        func setAlternateIconName(_ name: String?) async throws {
            calls.append(name)
            if let failWith { throw failWith }
            alternateIconName = name
        }
    }

    @Test func automaticIsThePrimaryIcon() {
        #expect(AppIconChoice.automatic.alternateIconName == nil)
        #expect(AppIconChoice(alternateIconName: nil) == .automatic)
        for choice in AppIconChoice.allCases where choice != .automatic {
            #expect(AppIconChoice(alternateIconName: choice.alternateIconName) == choice)
        }
        // An icon an older build shipped and this one dropped: iOS shows the primary.
        #expect(AppIconChoice(alternateIconName: "AppIcon-Retired") == .automatic)
        #expect(AppIconChoice(alternateIconName: "AppIcon-Nightly") == .automatic)
    }

    @Test func startsFromTheIconIOSKeeps() {
        // iOS keeps the choice across launches; a new store (a relaunch) reads it back.
        #expect(AppIconStore(host: FakeHost("AppIcon-Dark")).choice == .dark)
        #expect(AppIconStore(host: FakeHost()).choice == .automatic)
    }

    @Test func choosingAppliesTheAlternateAndBackToAutomatic() async {
        let host = FakeHost()
        let store = AppIconStore(host: host)
        await store.choose(.mono)
        #expect(host.alternateIconName == "AppIcon-Mono")
        #expect(store.choice == .mono)
        await store.choose(.automatic)
        #expect(host.alternateIconName == nil)
        #expect(store.choice == .automatic)
        #expect(host.calls == ["AppIcon-Mono", nil])
        #expect(AppIconStore(host: host).choice == .automatic)
    }

    @Test func choosingTheCurrentIconAsksNothing() async {
        let host = FakeHost("AppIcon-Light")
        let store = AppIconStore(host: host)
        await store.choose(.light)
        #expect(host.calls.isEmpty)
        #expect(store.failure == nil)
    }

    @Test func aFailureShowsTheIconIOSStillHas() async {
        let host = FakeHost("AppIcon-Clear")
        host.failWith = NSError(domain: NSCocoaErrorDomain, code: 3072,
                                userInfo: [NSLocalizedDescriptionKey: "The operation was cancelled."])
        let store = AppIconStore(host: host)
        await store.choose(.dark)
        #expect(store.choice == .clear)
        #expect(store.failure?.contains("The operation was cancelled.") == true)
        host.failWith = nil
        await store.choose(.dark)
        #expect(store.choice == .dark)
        #expect(store.failure == nil)
    }

    @Test func refreshReadsIOSAgain() {
        let host = FakeHost()
        let store = AppIconStore(host: host)
        host.alternateIconName = "AppIcon-TintedDark"
        store.refresh()
        #expect(store.choice == .tintedDark)
    }

    @Test func everyChoiceHasItsPreview() {
        for choice in AppIconChoice.allCases {
            #expect(UIImage(named: choice.previewName, in: AppIconChoice.previewBundle, compatibleWith: nil) != nil, "\(choice.previewName)")
        }
    }
}
#endif
