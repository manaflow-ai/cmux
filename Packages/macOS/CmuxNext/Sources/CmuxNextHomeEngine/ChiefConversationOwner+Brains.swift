import CmuxNextDaemon
import Foundation

extension ChiefConversationOwner {
    /// `CMUX_TUI_CHIEF_BRAINS` for this home's owner daemon (Multi-Chief S6,
    /// cmux-tui-core chief_brains.rs): the daemon starts the brain of each
    /// Chief that is not the default, in `<home>/chiefs/<id>`, and builds
    /// its environment itself. The app gives only what the daemon cannot
    /// know: the brain executable (the same rule as Home's, so Release and
    /// RC give none and start no brain), this home, its bundle `bin`, the
    /// person's name, its login PATH, the localized Chief title and the harness
    /// of its own environment. The default Chief's brain stays with Home
    /// (ChiefBrainKeeper), unchanged. `resources` is the app bundle's `Contents/Resources`.
    ///
    /// Chief engine port pending: the brains ran their turns on acpmux, which is gone, so while
    /// ``HomeBrainHost/canStart(environment:bundledBinDirectory:bundledChiefAllowed:)`` is false this
    /// is nil and the owner starts no named Chief's brain. Lane E re-enables it with the engine's
    /// executable and CLI in `acpmuxBin`/`bundledCli`'s place (the Rust `owner_brains_value` fields).
    nonisolated static func brainsValue(home: ChiefHome, process: [String: String], resources: URL?) -> String? {
        let bin = resources?.appendingPathComponent("bin", isDirectory: true)
        guard HomeBrainHost.canStart(environment: process, bundledBinDirectory: bin) else { return nil }
        guard let host = HomeBrainHost.resolve(daemonSocket: "", controlSocket: "", home: home, environment: process,
                                               bundledBinDirectory: bin) else {
            return nil
        }
        struct Request: Encodable {
            let executable, home, userName, chiefTitle: String
            let binDir, path, acpmuxBin, bundledCli, harness: String?
        }
        struct Reply: Decodable { let value: String }
        // The person's login PATH: a claude outside the fixed tool
        // directories (Homebrew elsewhere, nvm) is found by the brain too.
        let request = Request(executable: host.executable.path, home: home.muxHome.path,
                              userName: HomeChiefName.localUserName, chiefTitle: HomeStrings.chiefName,
                              binDir: bin?.path, path: LoginEnvironment.shared.rememberedPath(),
                              acpmuxBin: nil, bundledCli: nil,
                              harness: process["MUX_HARNESS"])
        let reply: Reply? = try? ChiefHomeRules().call("owner_brains_value", request)
        return reply?.value
    }
}
