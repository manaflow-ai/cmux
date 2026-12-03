//! Automation lease frames on the provider link.

use super::*;

/// The provider's lease table and the signal of each change to it: a call
/// waiting for a hand back sleeps on `changed` (no polling) and wakes at
/// the person's Hand back or Stop, a release, the tab's end or the link's.
#[derive(Default)]
pub(super) struct LeaseCell {
    pub(super) table: Mutex<crate::lease::LeaseTable>,
    pub(super) changed: std::sync::Condvar,
}

pub(super) type Leases = Arc<LeaseCell>;

pub(super) fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX))
}

/// Applies a lease operation and sends a `lease` frame for every target
/// whose rendered lease changed.
pub(super) fn apply_lease(
    leases: &Leases,
    writer: &SharedWriter,
    op: &crate::lease::LeaseOp,
    caller: &crate::lease::LeaseCaller,
) -> Result<(), crate::lease::LeaseError> {
    // The table stays locked until the frames are written, so two changes
    // reach the app in the order the table applied them.
    let mut table = leases.table.lock().unwrap_or_else(PoisonError::into_inner);
    let frames = table.apply(op, caller, now_ms())?;
    write_lease_frames(writer, frames);
    leases.changed.notify_all();
    Ok(())
}

fn write_lease_frames(writer: &SharedWriter, frames: Vec<crate::lease::LeaseFrame>) {
    if frames.is_empty() {
        return;
    }
    let mut writer = writer.lock().unwrap_or_else(PoisonError::into_inner);
    for frame in frames {
        let _ = write_frame(
            &mut *writer,
            &Frame::Lease { target_id: frame.target, lease: frame.lease },
        );
    }
}

/// Blocks the holder's call while the person holds `target` (`paused` or
/// `user_driving`), until the lease changes hands (Hand back, Stop, a
/// release, the tab's end), the link closes or `deadline` passes. While it
/// waits the lease renders `waiting`, so the app shows that the agent asks
/// for the tab. True when the person's hold ended; false at the deadline,
/// when the link closed, or when the caller was not waiting on the person.
pub(super) fn wait_for_hand_back(
    leases: &Leases,
    writer: &SharedWriter,
    closed: &Mutex<Option<String>>,
    target: &str,
    caller: &crate::lease::LeaseCaller,
    deadline: std::time::Instant,
) -> bool {
    use crate::lease::LeaseOp;
    use crate::provider::LeaseState;
    let held = |table: &crate::lease::LeaseTable| {
        table.get(target).is_some_and(|record| {
            record.lease.session == caller.session && record.lease.state != LeaseState::Driving
        })
    };
    let link_closed = || closed.lock().unwrap_or_else(PoisonError::into_inner).is_some();
    let mut table = leases.table.lock().unwrap_or_else(PoisonError::into_inner);
    if !held(&table) || link_closed() || std::time::Instant::now() >= deadline {
        return false;
    }
    if let Ok(frames) =
        table.apply(&LeaseOp::WaitBegin { target: target.to_owned() }, caller, now_ms())
    {
        write_lease_frames(writer, frames);
    }
    let released = loop {
        if !held(&table) {
            break true;
        }
        let now = std::time::Instant::now();
        if now >= deadline || link_closed() {
            break false;
        }
        table = match leases.changed.wait_timeout(table, deadline - now) {
            Ok((table, _)) => table,
            Err(poisoned) => poisoned.into_inner().0,
        };
    };
    if let Ok(frames) =
        table.apply(&LeaseOp::WaitEnd { target: target.to_owned() }, caller, now_ms())
    {
        write_lease_frames(writer, frames);
    }
    released
}

/// A person's lease action from the app (`lease.user`), origin `user`.
pub(super) fn user_lease_op(
    op: &str,
    target_id: Option<String>,
    actor: Option<String>,
) -> Option<crate::lease::LeaseOp> {
    use crate::lease::LeaseOp;
    Some(match (op, target_id, actor) {
        ("take_over", Some(target), _) => LeaseOp::TakeOver { target },
        ("hand_back", Some(target), _) => LeaseOp::HandBack { target },
        ("stop", Some(target), _) => LeaseOp::Stop { target },
        ("allow", _, Some(actor)) => LeaseOp::Allow { actor },
        _ => return None,
    })
}
