import CmuxNextCompat
import Foundation

/// What the keychain and profile step before `CefInitialize` decided (``CEFProfileLifecycle/profileStep(identity:frameworkDirectory:item:switches:useMockKeychain:keychain:ephemeralRoot:)``).
nonisolated struct CEFProfileStep: Sendable {
    /// cmux's own Safe Storage item (nil: the mock keychain, or no login keychain).
    var keychain: CEFKeychainMigration.Outcome?
    /// The root's owner, kept until quit (nil: unmanaged).
    var owner: CEFProfileOwner?
    var launch: CEFProfileLaunch
}

nonisolated extension CEFProfileLifecycle {
    /// The keychain and profile step, before `CefInitialize` and off the main thread: cmux's own Safe Storage item
    /// (``CEFKeyTagMigration/prepareKeychain(item:root:switches:keychain:productDirName:applicationSupport:around:)``),
    /// then the root's owner (``CEFProfileLifecycle/prepare(identity:engine:ephemeralRoot:migrate:)``), which runs the
    /// key-tag re-encryption only where its plan allows it (inside a migration's snapshot, or on a plain open).
    static func profileStep(
        identity: CEFProfileLifecycle.Identity, frameworkDirectory: URL?, item: CEFKeychainItem, switches: [String],
        useMockKeychain: Bool, keychain: (any CEFKeychainAccess)?, ephemeralRoot: URL = CEFProfileLifecycle.ephemeralRoot(),
        productDirName: String? = CEFSafeStorageKeyTag.appProductDirName,
        applicationSupport: URL? = CEFSafeStorageKeyTag.userApplicationSupport
    ) -> CEFProfileStep {
        var step = profileDecision(identity: identity, frameworkDirectory: frameworkDirectory, item: item, switches: switches,
                                   useMockKeychain: useMockKeychain, keychain: keychain, ephemeralRoot: ephemeralRoot,
                                   productDirName: productDirName, applicationSupport: applicationSupport)
        if step.launch.mode == .heldElsewhere {
            do {
                try FileManager.checked.createDirectory(at: step.launch.chromiumRoot, withIntermediateDirectories: true)
            } catch {
                // Chromium makes its root itself; without one here it still never opens the held root.
                CEFProfileLifecycle.logger.error("throwaway root: \(error.localizedDescription, privacy: .public)")
            }
        }
        step.launch.chromiumRoot = step.launch.chromiumRoot.standardizedFileURL
        return step
    }

    private static func profileDecision(
        identity: CEFProfileLifecycle.Identity, frameworkDirectory: URL?, item: CEFKeychainItem, switches: [String],
        useMockKeychain: Bool, keychain: (any CEFKeychainAccess)?, ephemeralRoot: URL,
        productDirName: String?, applicationSupport: URL?
    ) -> CEFProfileStep {
        let versions = engineVersions(frameworkDirectory: frameworkDirectory)
        guard !useMockKeychain, let keychain else {
            // No keychain read at all: the key tag Chromium picks for the root still names the stamp's key.
            let tag = CEFSafeStorageKeyTag.active(root: identity.root, productDirName: productDirName,
                                                  applicationSupport: applicationSupport, switches: switches)
            let engine = tag.flatMap { CEFProfileLifecycle.Engine.from(versions, keyTag: $0.description, keyCheck: "") }
            let (owner, launch) = CEFProfileLifecycle.prepare(identity: identity, engine: engine, ephemeralRoot: ephemeralRoot) { true }
            return CEFProfileStep(keychain: nil, owner: owner, launch: launch)
        }
        var step = CEFProfileStep(keychain: nil, owner: nil, launch: .unmanaged(identity.root))
        step.keychain = CEFKeyTagMigration.prepareKeychain(
            item: item, root: identity.root, switches: switches, keychain: keychain,
            productDirName: productDirName, applicationSupport: applicationSupport
        ) { outcome, target, rekey in
            let readable = outcome == .ownItemExists || outcome == .copiedSharedKey
            let check = target.map { CEFProfileLifecycle.keyCheck(password: readable ? keychain.readWithoutUI(service: item.service, account: item.account) : nil, keyTag: $0) } ?? ""
            let engine = target.flatMap { CEFProfileLifecycle.Engine.from(versions, keyTag: $0.description, keyCheck: check) }
            (step.owner, step.launch) = CEFProfileLifecycle.prepare(identity: identity, engine: engine, ephemeralRoot: ephemeralRoot) {
                switch rekey() {
                case .incomplete: false
                case nil, .done, .freshProfile, .migrated: true
                }
            }
        }
        return step
    }

    /// The engine's versions before it is mapped: the framework's `CFBundleShortVersionString` is the Chromium
    /// version (`159.0.0.0`).
    static func engineVersions(frameworkDirectory: URL?) -> BrowserEngineVersions {
        guard let frameworkDirectory,
              let data = try? Data(blockingContentsOf: frameworkDirectory.appending(path: "Resources/Info.plist", directoryHint: .notDirectory)),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let version = info["CFBundleShortVersionString"] as? String else { return BrowserEngineVersions() }
        return BrowserEngineVersions(cef: version, chromium: version)
    }
}
