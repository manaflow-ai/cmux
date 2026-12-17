//! The order of a phone link's streams in the tunnel (Aziz, 2026-12-13, final): keystrokes;
//! the tab on screen, whichever it is; a full read of the Workspaces list; the list's deltas
//! and the other chats; media and files.

use cmux_mobile_link::dial::wireguard::{BODY_PORT, CHAT_PORT, INPUT_RANK, LIST_PORT, STREAM_RANKS};

fn rank(port: u16) -> u8 {
    STREAM_RANKS.iter().find(|(named, _)| *named == port).map_or(cmux_wg::UNRANKED, |(_, rank)| *rank)
}

#[test]
fn the_tab_on_screen_is_ahead_of_the_list_and_the_list_of_everything_else() {
    let (input, focused, list, rest, body) =
        (INPUT_RANK, rank(CHAT_PORT), rank(LIST_PORT), cmux_wg::UNRANKED, rank(BODY_PORT));
    assert!(
        input < focused && focused < list && list < rest && rest < body,
        "{input} {focused} {list} {rest} {body}"
    );
    // Keystrokes wait for nothing and leave nothing a share.
    assert!(input <= cmux_wg::ABSOLUTE_RANKS);
    // The tab on screen and the list are strict over the rest; the tab is past the absolute
    // ranks, so the list keeps its floor under a tab that never stops sending.
    assert!(focused > cmux_wg::ABSOLUTE_RANKS && list <= cmux_wg::STRICT_RANKS);
    // The rest (the other chats, the list's deltas) and the bodies share by weight.
    assert!(rest > cmux_wg::STRICT_RANKS);
}
