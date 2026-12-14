import CmuxNextPages
import CmuxNextWakeups
public import Foundation
import os
import WebKit

/// Verified input describing a `webviews_only` nightly candidate ready for zero-restart hot-swap.
nonisolated public struct NightlyWebviewsHotSwapRequest: Sendable, Equatable {
    public var stagedAppBundle: URL
    public var baseAppBuild: String
    public var incomingBuild: String
    public var incomingCommit: String?
    public var webviewsSHA256: String
    public var expectedABI: Int
    /// Must be `true` (Sparkle EdDSA / code-signature verification passed before hot-swap).
    public var signatureVerified: Bool
    /// Must be `true` (native app binary/framework digest matches installed build).
    public var nativeBinaryUnchanged: Bool
    /// Must be `false` for pure `webviews_only` hot-swap without daemon restart.
    public var daemonChanged: Bool

    public init(
        stagedAppBundle: URL,
        baseAppBuild: String,
        incomingBuild: String,
        incomingCommit: String? = nil,
        webviewsSHA256: String,
        expectedABI: Int,
        signatureVerified: Bool,
        nativeBinaryUnchanged: Bool,
        daemonChanged: Bool = false
    ) {
        self.stagedAppBundle = stagedAppBundle
        self.baseAppBuild = baseAppBuild
        self.incomingBuild = incomingBuild
        self.incomingCommit = incomingCommit
        self.webviewsSHA256 = webviewsSHA256
        self.expectedABI = expectedABI
        self.signatureVerified = signatureVerified
        self.nativeBinaryUnchanged = nativeBinaryUnchanged
        self.daemonChanged = daemonChanged
    }
}

/// Outcome of attempting an in-place zero-restart webviews hot-swap.
nonisolated public enum NightlyWebviewsHotSwapOutcome: Sendable, Equatable {
    case applied(NightlyHotSwappedBuildMetadata, reloadedInternalPages: Int)
    case rolledBack(incomingBuild: String, reason: String)
    case refused(reason: String)
}

/// Performs verified in-place webviews hot-swaps for `webviews_only` nightly updates without
/// restarting the macOS app.
///
/// Safety guarantees:
/// - **Signature & binary gate:** strictly refuses any update where `signatureVerified == false`,
///   `nativeBinaryUnchanged == false`, or `daemonChanged == true`.
/// - **Surface isolation:** reloads ONLY internal `cmux-page://` webviews (``isInternalHotSwappableURL(_:)``),
///   leaving all external CEF browser tabs (`http://`/`https://`, e.g. YouTube, GitHub) and all
///   native terminal PTYs 100% untouched.
/// - **Boot-health rollback:** verifies reloaded internal pages boot within ``bootTimeout``; on
///   failure or timeout, automatically rolls back to the bundled webviews (`nil` overlay), reloads
///   internal pages onto the bundled assets, clears active hot-swap metadata, and quarantines the
///   bad build against immediate re-application.
public final class NightlyWebviewsHotSwapEngine {
    public typealias ActivateOverlay = @MainActor (URL?) -> Void
    public typealias ReloadInternalPages = @MainActor (URL?) async -> [URL]
    public typealias VerifyBoot = @MainActor ([URL], Duration) async -> Bool

    private static let log = Logger(subsystem: "com.cmuxterm.app.next", category: "nightly-hotswap")

    public let store: NightlyWebviewsHotSwapStore
    public let bootTimeout: Duration
    public private(set) var activeBuildMetadata: NightlyHotSwappedBuildMetadata?
    public private(set) var quarantinedBuilds: Set<String> = []

    private let activateOverlay: ActivateOverlay
    private let reloadInternalPages: ReloadInternalPages
    private let verifyBoot: VerifyBoot
    private let now: @MainActor () -> Date

    public init(
        store: NightlyWebviewsHotSwapStore,
        bootTimeout: Duration = .seconds(8),
        activateOverlay: ActivateOverlay? = nil,
        reloadInternalPages: ReloadInternalPages? = nil,
        verifyBoot: VerifyBoot? = nil,
        now: @escaping @MainActor () -> Date = Date.init
    ) {
        self.store = store
        self.bootTimeout = bootTimeout
        self.activateOverlay = activateOverlay ?? { WebBundleOverlay.shared.activate($0) }
        self.reloadInternalPages = reloadInternalPages ?? { tree in
            Self.defaultReloadInternalPages(to: tree)
        }
        self.verifyBoot = verifyBoot ?? { _, timeout in
            await Self.defaultVerifyInternalPagesBoot(timeout: timeout)
        }
        self.now = now
    }

    /// Strict surface-isolation filter: returns `true` ONLY for internal `cmux-page://` webviews.
    /// External browser tabs (`https://youtube.com`, `https://github.com`, etc.) and non-page URLs
    /// always return `false` and are never reloaded or disturbed.
    public nonisolated static func isInternalHotSwappableURL(_ url: URL?) -> Bool {
        url?.scheme?.lowercased() == PageDescriptor.scheme
    }

    /// Returns the active hot-swapped build version when one is active, else the bundled base build.
    public func effectiveReportedBuild(bundledBuild: String) -> String {
        activeBuildMetadata?.activeBuild ?? bundledBuild
    }

    /// Loads previously persisted active metadata off the main actor (for startup reporting).
    public func loadPersistedMetadata() async {
        let store = self.store
        let loaded = await Task.detached(priority: .utility) { store.readActiveMetadata() }.value
        activeBuildMetadata = loaded
    }

    /// Executes a verified, zero-restart `webviews_only` hot-swap with automatic rollback on boot failure.
    public func apply(_ request: NightlyWebviewsHotSwapRequest) async -> NightlyWebviewsHotSwapOutcome {
        guard request.signatureVerified else {
            return .refused(reason: "incoming update signature not verified")
        }
        guard request.nativeBinaryUnchanged else {
            return .refused(reason: "native binary changed; full app restart required")
        }
        guard !request.daemonChanged else {
            return .refused(reason: "daemon binary changed; not a webviews-only update")
        }
        guard !quarantinedBuilds.contains(request.incomingBuild) else {
            return .refused(reason: "build \(request.incomingBuild) previously failed boot verification and was rolled back")
        }

        let store = self.store
        let staged: (overlayURL: URL, overlayName: String)
        do {
            staged = try await Task.detached(priority: .utility) {
                try store.stage(
                    fromVerifiedAppBundle: request.stagedAppBundle,
                    incomingBuild: request.incomingBuild,
                    webviewsSHA256: request.webviewsSHA256,
                    expectedABI: request.expectedABI
                )
            }.value
        } catch {
            return .refused(reason: "failed to stage verified webviews: \(error)")
        }

        activateOverlay(staged.overlayURL)
        let reloadedURLs = await reloadInternalPages(staged.overlayURL)
        let internalTargets = reloadedURLs.filter { Self.isInternalHotSwappableURL($0) }

        let booted = await verifyBoot(internalTargets, bootTimeout)
        guard booted else {
            Self.log.error("nightly hot-swap boot check failed for build \(request.incomingBuild, privacy: .public); rolling back to bundled webviews")
            activateOverlay(nil)
            _ = await reloadInternalPages(nil)
            activeBuildMetadata = nil
            quarantinedBuilds.insert(request.incomingBuild)
            await Task.detached(priority: .utility) { store.clearActiveMetadata() }.value
            return .rolledBack(
                incomingBuild: request.incomingBuild,
                reason: "hot-swapped cmux-page:// view failed to boot within timeout; rolled back to bundled webviews"
            )
        }

        let metadata = NightlyHotSwappedBuildMetadata(
            baseAppBuild: request.baseAppBuild,
            activeBuild: request.incomingBuild,
            activeCommit: request.incomingCommit,
            webviewsSHA256: request.webviewsSHA256,
            overlayDirectoryName: staged.overlayName,
            appliedAt: now()
        )
        do {
            try await Task.detached(priority: .utility) {
                try store.writeActiveMetadata(metadata)
                store.prune(keepingOverlayNames: [staged.overlayName])
            }.value
        } catch {
            Self.log.error("nightly hot-swap metadata persist failed: \(error.localizedDescription, privacy: .public)")
        }
        activeBuildMetadata = metadata
        Self.log.notice("nightly webviews hot-swap applied build=\(request.incomingBuild, privacy: .public) reloaded=\(internalTargets.count)")
        return .applied(metadata, reloadedInternalPages: internalTargets.count)
    }

    private static func defaultReloadInternalPages(to tree: URL?) -> [URL] {
        let views = WebBundleServedViews.shared.shown.filter { isInternalHotSwappableURL($0.url) }
        guard !views.isEmpty else { return [] }
        let target = WebBundleOverlay.shared.serving(tree: tree)
        WebBundleServedViews.shared.reload(views, to: target)
        return views.compactMap(\.url)
    }

    private static func defaultVerifyInternalPagesBoot(timeout: Duration) async -> Bool {
        let views = WebBundleServedViews.shared.shown.filter { isInternalHotSwappableURL($0.url) }
        guard !views.isEmpty else { return true }
        let script = """
        return document.readyState === "complete" && !!document.body && document.body.childElementCount > 0;
        """
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let state = BootProbeState(expectedCount: views.count, continuation: continuation)
            let deadline = DemandTimer(owner: "nightly-hotswap.boot-verify")
            state.deadline = deadline
            deadline.schedule(after: timeout) { @MainActor in state.finish(ok: false) }
            for view in views {
                view.callAsyncJavaScript(script, arguments: [:], in: nil, in: .page) { result in
                    switch result {
                    case .success(let value):
                        state.record(ok: (value as? Bool) == true)
                    case .failure:
                        state.record(ok: false)
                    }
                }
            }
        }
    }

    @MainActor private final class BootProbeState {
        private var remaining: Int
        private var continuation: CheckedContinuation<Bool, Never>?
        var deadline: DemandTimer?

        init(expectedCount: Int, continuation: CheckedContinuation<Bool, Never>) {
            self.remaining = expectedCount
            self.continuation = continuation
        }

        func record(ok: Bool) {
            guard continuation != nil else { return }
            if !ok {
                finish(ok: false)
                return
            }
            remaining -= 1
            if remaining == 0 { finish(ok: true) }
        }

        func finish(ok: Bool) {
            deadline?.cancel()
            deadline = nil
            continuation?.resume(returning: ok)
            continuation = nil
        }
    }
}
