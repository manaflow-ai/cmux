import CmuxHomeCore

/// `text` with each ```` ```cmux-card ```` fence as the card's Markdown (CmuxHomeCore ``ChatCardText/fallback``):
/// a Screen Sharing or page card as its link, a compare card as its picture table, a question with its replies.
/// Text without a card comes back as it is, at the cost of one substring search.
func chatCardFallback(_ text: String) -> String {
    text.contains(ChatCard.fence) ? ChatCardText(text).fallback : text
}
