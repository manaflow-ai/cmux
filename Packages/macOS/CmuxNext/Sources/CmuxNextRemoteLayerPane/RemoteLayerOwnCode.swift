import CmuxNextCompat
public import Foundation

/// cmux's own code, which needs no adding (PROTOCOL.md, "Which helpers cmux shows"): this app (another cmux as this
/// one's helper, ``RemoteLayerEmbeddedApp``) and the sample a DEV build carries. Known by its code signature, never by
/// its path, by the rule the person's list keeps (``RemoteLayerAddedHelper``): the same identifier and the same team
/// from Apple's certificate, or for code signed on this Mac, the same identifier and one of its builds, each confirmed
/// against the code itself. A file swapped in at the sample's path is any other code: shown only once the person adds it.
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

    /// Whether `code` is cmux's own: this app or a helper it carries.
    func owns(_ code: RemoteLayerCode) -> Bool {
        let signers = loaded()
        return Self.matches(code, signers.app + signers.helpers)
    }

    /// Whether `code` is this app, wherever its file is: launched, it would start as a whole second cmux, never as
    /// this one's helper.
    func isThisApp(_ code: RemoteLayerCode) -> Bool {
        Self.matches(code, loaded().app)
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
