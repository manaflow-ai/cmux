extension HiddenChatPagesHost {
    /// Whether the host runs chat page hibernation, without building its page map (``hibernationPages()``).
    package func hasHibernationPages() -> Bool { hibernationPages() != nil }
}
