//! The daemon's memory sync across a VM pause (`pause_quiet.rs`): the store's answer to a call left
//! open reaches the frozen machine and wakes it.

use std::future::Future;

use anyhow::Result;

/// The machine is about to pause: the store is not asked now. The pass that asked ends as on any
/// other failed call, its state saved, and the loop runs a full one when the machine is back.
#[derive(Debug)]
pub struct Pausing;

impl std::fmt::Display for Pausing {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("the machine is about to pause")
    }
}

impl std::error::Error for Pausing {}

/// Before an upload or a delete. One already sent is not cut: the store may have taken it, and a
/// file edited again before its version is known here would come back as a conflict.
pub(super) fn not_pausing() -> Result<()> {
    if crate::pause_quiet::quiet() { Err(Pausing.into()) } else { Ok(()) }
}

/// A read's answer, or [`Pausing`] as soon as a pause is announced: its connection closes, and it
/// changed nothing here or there.
pub(super) async fn read<T>(call: impl Future<Output = Result<T>>) -> Result<T> {
    not_pausing()?;
    tokio::select! {
        answer = call => answer,
        () = crate::pause_quiet::entered() => Err(Pausing.into()),
    }
}
