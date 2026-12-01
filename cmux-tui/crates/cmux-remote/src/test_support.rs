//! Helpers several of this crate's test modules share.

use std::future::Future;
use std::time::Duration;

use cmux_link::carrier_grant::CarrierGrant;
use cmux_link::token::VmKind;

/// A carrier grant for `team_1`/`user_1` holding `mux-control`, of machine kind `vm_kind`, with
/// `chats` when given.
pub(crate) fn grant(vm_kind: Option<VmKind>, chats: Option<&[&str]>) -> CarrierGrant {
    CarrierGrant {
        team: "team_1".into(),
        subject: "user_1".into(),
        services: vec!["mux-control".into()],
        expires_at: 1,
        vm_kind,
        chats: chats.map(|chats| chats.iter().map(|chat| (*chat).to_owned()).collect()),
        name: None,
    }
}

/// `future`'s output, or a test failure after 10 s instead of a hang.
pub(crate) async fn within<F: Future>(future: F) -> F::Output {
    tokio::time::timeout(Duration::from_secs(10), future).await.expect("timed out")
}
