//! A start's wait for this home's daemon lock (`run`): the lock, or `None` when another daemon
//! answers for the home and this start's ready line went out (or it leaves the wait to another
//! start), or the refusal its launcher reads.

#[cfg(unix)]
use super::hung_holder;
use super::write_ready;
use super::{
    DaemonLock, LockHeld, acquire_daemon_lock, handover, launchd_standby, take_over_yield,
};
use crate::config::{home, socket_path};
use anyhow::Result;

/// `None`: another daemon answers for this home and its ready line went out; nothing to do.
pub(super) async fn wait(
    lock: &std::path::Path,
    take_over: bool,
    ready_fd: Option<i32>,
) -> Result<Option<DaemonLock>> {
    match acquire_daemon_lock(lock, take_over, ready_fd.is_none()).await {
        Ok(lock) => Ok(Some(lock)),
        Err(e) => {
            // A standby whose build an update replaced exits 0 (`daemon/launchd_standby.rs`).
            if let Some(old) = e.downcast_ref::<launchd_standby::SupersededStandby>() {
                tracing::info!("{old}");
                return Ok(None);
            }
            // A take-over start whose home a daemon of its own build already serves: nothing to
            // hand over; it answers its launcher with that daemon and exits.
            if let Some(served) = e.downcast_ref::<take_over_yield::ServedByThisBuild>() {
                tracing::info!(
                    "{served}; this take-over start exits without asking it to hand over"
                );
                if let Some(fd) = ready_fd {
                    write_ready(fd, &served.ready);
                }
                return Ok(None);
            }
            // The command that started this daemon waits for the holder (`connect`).
            if let Some(fd) = ready_fd.filter(|_| e.downcast_ref::<LockHeld>().is_some()) {
                // The app launches `daemon run` directly, without `start_and_connect`.
                // Its losing launch must report the winner's endpoint once it answers.
                // One waiter a home (`daemon/hung_holder.rs`): it replaces a hung holder;
                // more only pile up behind it. This one answers and exits 0.
                #[cfg(unix)]
                let _standing = match hung_holder::stand(&home()) {
                    Ok(standing) => standing,
                    Err(waiter) => {
                        tracing::info!(
                            "another daemon holds the lock and start {waiter} already waits \
                             for it; this start exits (exit 0) and leaves the wait to that one"
                        );
                        write_ready(
                            fd,
                            &serde_json::json!({
                                "ready": false, "lockHeld": true, "waiterStands": true,
                                "waiter": waiter,
                            }),
                        );
                        return Ok(None);
                    }
                };
                tracing::info!("another daemon holds the lock; waiting for its socket or exit");
                match handover::wait(&home(), &socket_path()).await {
                    Some(handover::Started::Acquired(lock)) => Ok(Some(lock)),
                    Some(handover::Started::Ready(ready)) => {
                        write_ready(fd, &ready);
                        Ok(None)
                    }
                    // Not the owner within the bound: a refusal its launcher reads, then it
                    // exits instead of waiting on beside the home's daemons for hours.
                    Some(handover::Started::GaveUp(why)) => {
                        tracing::warn!("{why}; this start gives up and exits");
                        write_ready(
                            fd,
                            &serde_json::json!({
                                "ready": false, "lockHeld": true, "gaveUp": true,
                                "reason": why,
                            }),
                        );
                        Err(e)
                    }
                    None => {
                        write_ready(fd, &serde_json::json!({"ready": false, "lockHeld": true}));
                        Err(e)
                    }
                }
            } else {
                Err(e)
            }
        }
    }
}
