extension CmuxConfigSnapshot {
    /// `agents.memory.enabled` in the effective settings (the file plus managed
    /// policy): on only when the nested key is `true`, as the index tool
    /// (`optchat-chief agent-memory`, settings.rs) reads it. Any other value, or none, leaves it
    /// off: memory reads the user's memory files.
    public var agentMemoryEnabled: Bool {
        let value = root.value(at: ["agents", "memory", "enabled"])
        return value == .bool(true)
    }
}
