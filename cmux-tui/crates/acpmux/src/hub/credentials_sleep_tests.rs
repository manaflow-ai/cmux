//! A credential resent to a sleeping chat (`update_credential`): kept, not woken.

use super::{CLAUDE_OAUTH, FIRST, SECOND, credential, hub, launched};
use crate::hub::NewRequest;

/// A sleeping chat the owner's Mac sends its credential again (a reattach, a new link, a
/// connection change): with the credential kept in the user keyring it is acknowledged without
/// waking the agent. Waking it made every resend start a hibernated agent that slept again two
/// minutes later. Where the kernel keeps no key (no keyring here) the test says so.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_resend_to_a_sleeping_chat_keeps_it_asleep() {
    let hub = hub();
    let session = hub
        .new_session(NewRequest {
            cwd: Some(std::env::temp_dir()),
            credential: Some(credential(FIRST)),
            ..NewRequest::default()
        })
        .await
        .unwrap();
    hub.child_for(&session).await.unwrap();
    assert!(hub.end_quiet_stale(&session, "test", None).await, "it did not hibernate");
    if crate::kept_credential::read(&session.id).is_none() {
        eprintln!("no user keyring in this sandbox: a resend still wakes the chat");
        hub.shutdown_all().await;
        return;
    }
    for sent in [FIRST, SECOND] {
        let reply = hub.update_credential(&session.id, credential(sent), false).await.unwrap();
        assert_eq!(reply["restart"], "none", "{reply}");
        assert!(session.child.lock().await.is_none(), "the resend woke the chat");
        assert_eq!(crate::kept_credential::read(&session.id), Some(credential(sent)));
    }
    // Its next start runs on the newest one.
    hub.child_for(&session).await.unwrap();
    assert_eq!(launched(&session).get(CLAUDE_OAUTH).map(String::as_str), Some(SECOND));
    hub.kill(&session, false).await.unwrap();
    hub.shutdown_all().await;
}
