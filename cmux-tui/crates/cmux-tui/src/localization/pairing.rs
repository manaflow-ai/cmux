//! `pairing` strings of the CLI catalog (English and Japanese).

#[derive(Debug, PartialEq, Eq)]
pub(crate) struct PairingMessages {
    pub title: &'static str,
    pub confirm: &'static str,
    pub peer_prefix: &'static str,
    pub deny: &'static str,
    pub approve: &'static str,
    /// Shown instead of Approve on a TUI that cannot approve (attached).
    pub approve_elsewhere: &'static str,
}

#[rustfmt::skip]
pub(super) fn english() -> PairingMessages {
    cmux_embed::packed_struct!(PairingMessages {
    title: "Approve browser?",
    confirm: "Confirm this code matches the browser:",
    peer_prefix: "from",
    deny: "[ Deny esc ]",
    approve: "[ Approve y ]",
    approve_elsewhere: "Approve in the cmux app or the host TUI",
})
}

#[rustfmt::skip]
pub(super) fn japanese() -> PairingMessages {
    cmux_embed::packed_struct!(PairingMessages {
    title: "ブラウザを承認しますか？",
    confirm: "ブラウザのコードと一致するか確認:",
    peer_prefix: "接続元:",
    deny: "[ 拒否 esc ]",
    approve: "[ 承認 y ]",
    approve_elsewhere: "cmux アプリかホストの TUI で承認",
})
}
