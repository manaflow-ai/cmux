//! A chat's lifecycle reaching its link shares: closed, listed or moved away.

use std::collections::{BTreeSet, HashSet};

use super::{LinkShare, ShareState};
use crate::mux::Mux;

/// The agent chat `session` was closed or removed: its link shares close (design 4.2, "Closing
/// the chat ends its shares"), their guests' connections end, and each room hears `end
/// {reason: closed}` and its `DELETE`.
pub(crate) fn close_chat_shares(mux: &Mux, session: &str) {
    if mux.agent_transfers.moving_session(session) {
        return;
    }
    let shares = &mux.control_clients().agent_sessions.link_shares;
    let directory = mux.session_state_directory();
    shares.close_chat(directory.as_deref(), session);
    shares.settle(mux);
}

/// Link shares are protected while their chat is in an outgoing transfer. The acpmux list closes
/// its source copy as part of a successful move, which must not close the room share first.
pub(crate) fn detach_transferred_chat_shares(mux: &Mux, session: &str) -> Result<(), &'static str> {
    let shares = &mux.control_clients().agent_sessions.link_shares;
    let directory = mux.session_state_directory();
    shares.detach_for_transfer(directory.as_deref(), session)?;
    shares.settle(mux);
    Ok(())
}

/// A page of acpmux's list named `session` closed: its link shares in `before`
/// ([`open_chat_shares`]) close; one made since, for the chat reopened, stays.
pub(crate) fn close_listed_chat_shares(mux: &Mux, session: &str, before: &HashSet<String>) {
    if mux.agent_transfers.moving_session(session) {
        return;
    }
    let shares = &mux.control_clients().agent_sessions.link_shares;
    let directory = mux.session_state_directory();
    shares.close_where(directory.as_deref(), |s| {
        before.contains(&s.share_id) && s.session == session
    });
    shares.settle(mux);
}

/// The ids of the open link shares now: taken before acpmux is asked for its chat list, so the
/// list's sweep ([`close_unlisted_chat_shares`]) never reaches a share created after it.
pub(crate) fn open_chat_shares(mux: &Mux) -> HashSet<String> {
    let shares = &mux.control_clients().agent_sessions.link_shares;
    let directory = mux.session_state_directory();
    let mut slot = shares.shares.lock().unwrap_or_else(|e| e.into_inner());
    let open = slot.get_or_insert_with(|| shares.load(directory.as_deref())).iter();
    open.filter(|s| matches!(s.state, ShareState::Active | ShareState::Provisioning))
        .map(|s| s.share_id.clone())
        .collect()
}

/// acpmux listed its chats whole: every link share in `before` ([`open_chat_shares`], taken
/// before the list was asked for) of a chat not in `listed` closes (it was closed or purged
/// while nothing watched, or its closure was never written before a restart). A share created
/// since, for a chat newer than the list, stays.
pub(crate) fn close_unlisted_chat_shares(
    mux: &Mux,
    listed: &HashSet<String>,
    before: &HashSet<String>,
) {
    let shares = &mux.control_clients().agent_sessions.link_shares;
    // A moved chat is closed in the source daemon as part of the commit. Its room share is
    // detached only after the target has imported it, so this list sweep must leave it alone.
    let directory = mux.session_state_directory();
    shares.close_where(directory.as_deref(), |s| {
        before.contains(&s.share_id)
            && !listed.contains(&s.session)
            && !mux.agent_transfers.moving_session(&s.session)
    });
    shares.settle(mux);
}

/// The chats whose shares read differently in `now` than in `start` (`-list`'s view at `at`: a
/// share made, ended or dropped, an invite, an uninvite, a join, a kick; a room's own bookkeeping
/// is not shown, so it changes nothing), each once.
pub(super) fn changed_chats(start: &[LinkShare], now: &[LinkShare], at: u64) -> BTreeSet<String> {
    if start == now {
        return BTreeSet::new();
    }
    let same = |a: &LinkShare, others: &[LinkShare]| {
        others.iter().any(|b| b.share_id == a.share_id && b.shown(at) == a.shown(at))
    };
    let made_or_changed = now.iter().filter(|share| !same(share, start));
    let dropped = start.iter().filter(|was| !now.iter().any(|s| s.share_id == was.share_id));
    made_or_changed.chain(dropped).map(|share| share.session.clone()).collect()
}
