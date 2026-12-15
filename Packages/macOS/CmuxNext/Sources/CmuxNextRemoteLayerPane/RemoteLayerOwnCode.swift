import CmuxNextCompat
public import Foundation

/// cmux's own code, which needs no adding (PROTOCOL.md, "Which helpers cmux shows"): this app (another cmux as this
/// one's helper, ``RemoteLayerEmbeddedApp``) and the sample a DEV build carries. Known by its code signature, never by
/// its path, by the rule the person's list keeps (``RemoteLayerAddedHelper``): the same identifier and the same team
/// from Apple's certificate, or for code signed on this Mac, the same identifier and one of its builds, each confirmed
/// against the code itself. A file swapped in at the sample's path is any other code: shown only once the person adds it.
///
/// Code with the hardened runtime is cmux's own only while its files are all as its signature seals them
/// (``RemoteLayerCode/filesAreIntact()``): the check of a running process covers its executable alone, and cmux's
/// Release and Nightly builds turn library validation off, so a copy of one with a framework swapped for other code ran
/// that code under cmux's signature and was shown without the card. The files are checked as they are when cmux checks:
/// a framework put back once the copy runs is not seen, which only library validation (the kernel's check as each
/// library loads) would close. Without the hardened runtime (a DEV build) dyld takes `DYLD_INSERT_LIBRARIES` with every
/// file intact, so checking them stops nothing and costs seconds: they are not checked.
///
/// The signers are read once, on first use, off the main thread (the launcher's and the checks' `@concurrent` paths):
/// reading a signature hashes the code, so making one at launch reads nothing.
public nonisolated final class RemoteLayerOwnCode: Sendable {
    nonisolated struct Signers: Sendable {
        /// This app's: code that is cmux itself.
        var app: [RemoteLayerHelperSigner]
        /// The helpers it carries (a DEV build's sample).
        var helpers: [RemoteLayerHelperSigner]
    }

    private let read: @Sendable () -> Signers
    private let known = Mutex<Signers?>(nil)

    init(read: @escaping @Sendable () -> Signers) {
        self.read = read
    }

    /// Code signed as these signers (tests).
    convenience init(app: [RemoteLayerHelperSigner] = [], helpers: [RemoteLayerHelperSigner] = []) {
        self.init { Signers(app: app, helpers: helpers) }
    }

    /// No code is cmux's own: every helper is checked against the person's list.
    public static var none: RemoteLayerOwnCode { RemoteLayerOwnCode(app: [], helpers: []) }

    /// The running app, by its process (the build the kernel runs, and each build of its universal file), and the
    /// sample in `bundle`, by its file.
    public static func of(_ bundle: Bundle) -> RemoteLayerOwnCode {
        let sample = RemoteLayerPanes.sample(in: bundle.bundleURL).path
        return RemoteLayerOwnCode {
            let app = (try? RemoteLayerCode.process(getpid()).get()).map { [$0.withFileBuilds().signer] } ?? []
            let helpers = (try? RemoteLayerCode.file(sample).get()).map { [$0.signer] } ?? []
            return Signers(app: app, helpers: helpers)
        }
    }

    /// Whether `code` is cmux's own: this app or a helper it carries, whole.
    func owns(_ code: RemoteLayerCode) -> Bool {
        let signers = loaded()
        return Self.matches(code, signers.app + signers.helpers) && Self.isWhole(code)
    }

    /// Whether `code` is this app, wherever its file is: launched, it would start as a whole second cmux, never as
    /// this one's helper.
    func isThisApp(_ code: RemoteLayerCode) -> Bool {
        Self.matches(code, loaded().app)
    }

    /// Whether `code`, a process that connected to this cmux where it listens as another cmux's helper
    /// (``RemoteLayerEmbeddedApp``), may show it: this app, as ``owns(_:)`` takes it. Only a cmux shows panes, so a helper
    /// it carries never may.
    func admitsHost(_ code: RemoteLayerCode) -> Bool {
        Self.matches(code, loaded().app) && Self.isWhole(code)
    }

    /// Own code with the hardened runtime, its files all as its signature seals them; any without it.
    private static func isWhole(_ code: RemoteLayerCode) -> Bool {
        !code.hardenedRuntime || code.filesAreIntact()
    }

    /// The signer `code` claims, then the code checked against the requirement that signer makes.
    private static func matches(_ code: RemoteLayerCode, _ signers: [RemoteLayerHelperSigner]) -> Bool {
        signers.contains { own in
            let entry = RemoteLayerAddedHelper(signer: own, name: "")
            return entry.covers(code.signer) && code.satisfies(entry.requirement)
        }
    }

    private func loaded() -> Signers {
        if let signers = known.withLock({ $0 }) { return signers }
        let signers = read()
        return known.withLock { stored in
            let kept = stored ?? signers
            stored = kept
            return kept
        }
    }
}
