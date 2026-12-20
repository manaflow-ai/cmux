import GhosttyNextKit

extension GhosttyRuntime {
    /// Program output asks before replacing the Mac clipboard unless a user
    /// config file or theme explicitly chose another policy.
    static func loadClipboardWriteDefaultIfUnset(into config: ghostty_config_t) {
        let key = "clipboard-write"
        var source = ghostty_config_source_s()
        let explicitlySet = key.withCString {
            ghostty_config_key_source(config, $0, UInt(key.utf8.count), &source)
        }
        guard !explicitlySet else { return }
        let line = "clipboard-write = ask"
        line.withCString { ghostty_config_load_string(config, $0, UInt(line.utf8.count), "cmux-next") }
    }
}
