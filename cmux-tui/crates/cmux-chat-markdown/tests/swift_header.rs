//! The header-only Swift target `CCmuxChatMarkdown` (MessagesLabHome's MarkdownBridge) is a
//! copy of this crate's cbindgen header: it cannot drift from the exports the app links.

#[test]
fn swift_package_header_is_the_crates_header() {
    let canonical = include_str!("../include/cmux_chat_markdown.h");
    let swift = include_str!(
        "../../../../Packages/Shared/CmuxMessagesLab/Sources/CCmuxChatMarkdown/include/cmux_chat_markdown.h"
    );
    assert_eq!(canonical, swift);
}
