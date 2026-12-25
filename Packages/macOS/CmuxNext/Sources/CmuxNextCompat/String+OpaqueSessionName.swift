public nonisolated extension String {
    /// Whether this session name reads as an id or a counter rather than its task (acpmux
    /// `session_name::opaque_reason`, sessionList.ts `isOpaqueName`): its last `/` segment ends in
    /// a counter (`cloud-item-14`) or has a hex run of 6 or more with a digit
    /// (`dispatch-019a3f2e`). Leo 2026-11-02: "that's the agents naming them like that".
    var isOpaqueSessionName: Bool {
        let bare = split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? self
        let parts = bare.split(whereSeparator: { "-_.".contains($0) })
        let digits = { (part: Substring) in part.allSatisfy { ("0"..."9").contains($0) } }
        if parts.count > 1, let last = parts.last, digits(last) { return true }
        return parts.contains { part in
            part.count >= 6 && part.allSatisfy(\.isHexDigit) && part.contains { ("0"..."9").contains($0) }
        }
    }
}
