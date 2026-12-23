import CmuxNextCompat
public import Foundation

/// cmux's own code, which needs no adding (PROTOCOL.md, "Which helpers cmux shows"): this app (another cmux as this
/// one's helper, ``RemoteLayerEmbeddedApp``) and the sample every build carries. Known by its code signature, by the rule
/// the person's list keeps (``RemoteLayerAddedHelper``): the same identifier and the same team from Apple's certificate,
/// or for code signed on this Mac, the same identifier and one of its builds, each confirmed against the code itself. A
/// file swapped in at the sample's path is any other code: shown only once the person adds it.
///
/// Code with the hardened runtime is cmux's own only where cmux itself runs from: this app's bundle, as the kernel
/// names the running process's file (``Signers/home``), and with its files all as its signature seals them
/// (``RemoteLayerCode/filesAreIntact()``). The check of a running process covers its executable alone, and cmux's
/// Release and Nightly builds turn library validation off, so a copy of one at another path runs whatever its
/// frameworks hold under cmux's signature; a framework put back once such a copy runs is not seen by a check of the
/// files. A copy anywhere else is code like any other, and the card asks. The bundle cmux runs from is one macOS keeps
/// other apps from changing once it has run (App Management); a program that may change it may change cmux itself.
/// Without the hardened runtime (a DEV build) dyld takes `DYLD_INSERT_LIBRARIES` with every file intact, so a check
/// of a running process's files says nothing about what runs in it. Such code is cmux's own only when cmux itself
/// starts it from inside this app's bundle (the sample): cmux picks the file and passes an environment of its own, with
/// no `DYLD_*` in it. One that already runs (another cmux reached by its socket) or a copy at another path is code
/// like any other, and the card asks. It was once own wherever it ran, so any running copy of a DEV build's code,
/// whatever it had loaded, was shown with no card.
///
/// The signers are read once, on first use, off the main thread (the launcher's and the checks' `@concurrent` paths):
/// reading a signature hashes the code, so making one at launch reads nothing.
public nonisolated final class RemoteLayerOwnCode: Sendable {
    nonisolated struct Signers: Sendable {
        /// This app's: code that is cmux itself.
        var app: [RemoteLayerHelperSigner]
        /// The helpers it carries (the sample).
        var helpers: [RemoteLayerHelperSigner]
        /// Where this app runs from: its bundle, as the kernel names this process's file. Own code with the hardened
        /// runtime runs from inside it. Nil: from nowhere, so none does.
        var home: String?
    }

    private let read: @Sendable () -> Signers
    private let known = Mutex<Signers?>(nil)

    init(read: @escaping @Sendable () -> Signers) {
        self.read = read
    }

    /// Code signed as these signers (tests); it runs from `home`, by default the first signer's file (the app's, else a
    /// helper's), in the form the kernel names a process's file (no symbolic link in it: `/private/var`, never `/var`).
    convenience init(app: [RemoteLayerHelperSigner] = [], helpers: [RemoteLayerHelperSigner] = [], home: String? = nil) {
        self.init { Signers(app: app, helpers: helpers, home: home ?? (app.first ?? helpers.first).map { Self.resolved($0.path) }) }
    }

    /// `path` with every symbolic link in it resolved, as `realpath(3)` gives it; itself when it does not resolve.
    static func resolved(_ path: String) -> String {
        guard let real = realpath(path, nil) else { return path }
        defer { free(real) }
        return String(cString: real)
    }

    /// No code is cmux's own: every helper is checked against the person's list.
    public static var none: RemoteLayerOwnCode { RemoteLayerOwnCode(app: [], helpers: [], home: nil) }

    /// The running app, by its process (the build the kernel runs, and each build of its universal file, and the
    /// bundle the kernel names its file in), and the sample in `bundle`, by its file.
    public static func of(_ bundle: Bundle) -> RemoteLayerOwnCode {
        let sample = RemoteLayerPanes.sample(in: bundle.bundleURL).path
        return RemoteLayerOwnCode {
            let me = try? RemoteLayerCode.process(getpid()).get()
            let app = me.map { [$0.withFileBuilds().signer] } ?? []
            return Signers(app: app, helpers: sampleHelpers(at: sample, app: me?.signer), home: me?.signer.path)
        }
    }

    /// The sample at `path`, read off its file, when it is signed as the sample cmux ships (``sampleSigner(_:app:)``);
    /// nothing otherwise.
    static func sampleHelpers(at path: String, app: RemoteLayerHelperSigner?) -> [RemoteLayerHelperSigner] {
        [(try? RemoteLayerCode.file(path).get())?.signer].compactMap { $0 }.filter { sampleSigner($0, app: app) }
    }

    /// The identifier release signing gives the sample helper (scripts/sign-cmux-bundle-helpers.sh).
    static let sampleIdentifier = "cmux-remote-layer-sample"

    /// Whether `signer`, read off the file at the sample's path, is the sample cmux ships: its identifier, and the app's
    /// own team. Every build carries the sample now, so a file at that path signed by anyone else is never cmux's own.
    /// With no signer read for this app, nothing is the sample: a missing team on both sides is not a match then. Own
    /// code is only an exemption from the person's list; the helper source policy (``RemoteLayerHelperSourcePolicy``)
    /// is checked before it, so under Developer ID a sample that is not distribution signed is refused like any other.
    static func sampleSigner(_ signer: RemoteLayerHelperSigner, app: RemoteLayerHelperSigner?) -> Bool {
        guard let app else { return false }
        return signer.identifier == sampleIdentifier && signer.teamID == app.teamID
    }

    /// Whether `code` is cmux's own: this app or a helper it carries, run from this app's bundle and whole. `launched`:
    /// cmux itself starts it (the file it is about to start, or the process it started), not one it reaches running.
    func owns(_ code: RemoteLayerCode, launched: Bool = false) -> Bool {
        let signers = loaded()
        guard Self.matches(code, signers.app + signers.helpers) else { return false }
        if code.hardenedRuntime { return Self.isWhole(code, home: signers.home) }
        return launched && Self.runs(Self.resolved(code.signer.path), from: signers.home)
    }

    /// Whether `code` is this app, wherever its file is: launched, it would start as a whole second cmux, never as
    /// this one's helper.
    func isThisApp(_ code: RemoteLayerCode) -> Bool {
        Self.matches(code, loaded().app)
    }

    /// Whether `code`, a process that connected to this cmux where it listens as another cmux's helper
    /// (``RemoteLayerEmbeddedApp``), may show it: this app, with the hardened runtime as ``owns(_:launched:)`` takes it,
    /// without it (a DEV build) by its signature alone, since a cmux shown in a pane has no card to ask on. Only a cmux
    /// shows panes, so a helper it carries never may.
    func admitsHost(_ code: RemoteLayerCode) -> Bool {
        let signers = loaded()
        return Self.matches(code, signers.app) && Self.isWhole(code, home: signers.home)
    }

    /// Own code with the hardened runtime: run from inside `home`, its files all as its signature seals them. Any
    /// without it.
    private static func isWhole(_ code: RemoteLayerCode, home: String?) -> Bool {
        !code.hardenedRuntime || (runs(code.signer.path, from: home) && code.filesAreIntact())
    }

    /// Whether code at `path` is `home` or inside it. A process's path is the kernel's name for its file, the form
    /// ``of(_:)`` reads this app's own in; the files at `home` are ones macOS keeps other apps from changing or
    /// linking elsewhere once the app has run (App Management).
    static func runs(_ path: String, from home: String?) -> Bool {
        guard let home, home.hasPrefix("/"), home.count > 1 else { return false }
        return path == home || path.hasPrefix(home.hasSuffix("/") ? home : home + "/")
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
