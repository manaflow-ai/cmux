import Foundation
import Testing
@testable import CmuxNextBrowser

@Suite(.serialized) struct CEFUnexportableKeyGroupTests {
    @Test func selectsExactBundleGroupOverWebAuthnAndShared() {
        let entitlements: [String: Any] = [
            "keychain-access-groups": [
                "7WLXT3NR37.com.cmuxterm.app.next.webauthn",
                "7WLXT3NR37.com.cmuxterm.app.shared",
                "7WLXT3NR37.com.cmuxterm.app.next",
            ],
        ]
        #expect(
            CEFUnexportableKeyGroup.resolve(bundleIdentifier: "com.cmuxterm.app.next", entitlements: entitlements)
                == "7WLXT3NR37.com.cmuxterm.app.next"
        )
    }

    @Test func ignoresWildcardsMultiDotAndPlaceholderPrefixes() {
        let entitlements: [String: Any] = [
            "keychain-access-groups": [
                "7WLXT3NR37.*",
                "7WLXT3NR37.com.cmuxterm.app.nightly.webauthn",
                "7WLXT3NR37.extra.com.cmuxterm.app.nightly",
                "..com.cmuxterm.app.nightly",
                "$(TeamIdentifierPrefix).com.cmuxterm.app.nightly",
                " 7WLXT3NR37.com.cmuxterm.app.nightly",
            ],
        ]
        #expect(CEFUnexportableKeyGroup.resolve(bundleIdentifier: "com.cmuxterm.app.nightly", entitlements: entitlements) == nil)
        #expect(CEFUnexportableKeyGroup.resolve(bundleIdentifier: "", entitlements: entitlements) == nil)
    }

    @Test func fallsBackToApplicationIdentifierWhenMatchingBundle() {
        let entitlements: [String: Any] = [
            "com.apple.application-identifier": "7WLXT3NR37.com.cmuxterm.app",
        ]
        #expect(
            CEFUnexportableKeyGroup.resolve(bundleIdentifier: "com.cmuxterm.app", entitlements: entitlements)
                == "7WLXT3NR37.com.cmuxterm.app"
        )
        #expect(
            CEFUnexportableKeyGroup.resolve(bundleIdentifier: "com.cmuxterm.app.rc", entitlements: entitlements)
                == nil
        )
    }

    @Test func unsignedBinaryReturnsNilToAvoidMissingEntitlementError() {
        #expect(CEFUnexportableKeyGroup.resolve(bundleIdentifier: "com.cmuxterm.app.next", entitlements: nil) == nil)
        #expect(CEFUnexportableKeyGroup.resolve(bundleIdentifier: nil, entitlements: ["keychain-access-groups": ["7WLXT3NR37.com.cmuxterm.app.next"]]) == nil)
    }

    private nonisolated(unsafe) static var recordedGroups: [String] = []
    private static let acceptGroup: @convention(c) (UnsafePointer<CChar>?) -> Int32 = { ptr in
        if let ptr { recordedGroups.append(String(cString: ptr)) }
        return 1
    }
    private static let rejectGroup: @convention(c) (UnsafePointer<CChar>?) -> Int32 = { _ in 0 }

    @Test func appliesBeforeInitializeOnlyWhenSignedAndRealKeychain() {
        Self.recordedGroups = []
        #expect(CEFUnexportableKeyGroup.apply(group: "7WLXT3NR37.com.cmuxterm.app.next", useMockKeychain: false, set: Self.acceptGroup))
        #expect(Self.recordedGroups == ["7WLXT3NR37.com.cmuxterm.app.next"])

        Self.recordedGroups = []
        #expect(!CEFUnexportableKeyGroup.apply(group: "7WLXT3NR37.com.cmuxterm.app.next", useMockKeychain: true, set: Self.acceptGroup))
        #expect(Self.recordedGroups.isEmpty)

        #expect(!CEFUnexportableKeyGroup.apply(group: nil, useMockKeychain: false, set: Self.acceptGroup))
        #expect(!CEFUnexportableKeyGroup.apply(group: "7WLXT3NR37.com.cmuxterm.app.next", useMockKeychain: false, set: Self.rejectGroup))
        #expect(!CEFUnexportableKeyGroup.apply(group: "7WLXT3NR37.com.cmuxterm.app.next", useMockKeychain: false, set: nil))

        // configureIfSupported short-circuits before reading entitlements when API < 44 or mock keychain.
        #expect(!CEFUnexportableKeyGroup.configureIfSupported(useMockKeychain: false, forkAPIVersion: 43, set: Self.acceptGroup))
        #expect(!CEFUnexportableKeyGroup.configureIfSupported(useMockKeychain: true, forkAPIVersion: 44, set: Self.acceptGroup))
    }

    @Test func runtimeConfiguresUnexportableKeyGroupAfterKeychainItemAndBeforeCefInitialize() throws {
        let runtimePath = URL(filePath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources/CmuxNextBrowser/CEF/CEFRuntime.swift")
        let runtime = try String(contentsOf: runtimePath, encoding: .utf8)
        let keychainItem = try #require(runtime.range(of: "Self.applyKeychainItem("))
        let dbsc = try #require(runtime.range(of: "CEFUnexportableKeyGroup.configureIfSupported("))
        let initialize = try #require(runtime.range(of: "shim.initialize("))
        #expect(keychainItem.lowerBound < dbsc.lowerBound)
        #expect(dbsc.lowerBound < initialize.lowerBound)
    }
}
