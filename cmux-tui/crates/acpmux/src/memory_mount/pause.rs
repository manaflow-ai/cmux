//! The daemon's memory sync across a VM pause (`pause_quiet.rs`): the store's answer to a call left
//! open reaches the frozen machine and wakes it.

use std::future::Future;
use std::time::{Duration, SystemTime};

use anyhow::Result;
use tokio::time::{Instant, sleep};

use crate::pause_quiet::{LOOK, still_quiet};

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

/// An upload or a delete. One already sent is not cut: the store may have taken it, and a file
/// edited again before its version is known here would come back as a conflict. Its answer can wake
/// the machine once, so the log says when one was open over the pause.
pub(super) async fn write<T>(call: impl Future<Output = Result<T>>) -> Result<T> {
    not_pausing()?;
    let (answer, paused) = over_a_pause(call).await;
    if paused {
        tracing::info!(uploads = 1, "memory sync: an upload was open while the machine was paused");
    }
    answer
}

/// `call`'s answer, and whether the machine was paused before it came (`pause_quiet`'s own rule).
pub(super) async fn over_a_pause<T>(call: impl Future<Output = T>) -> (T, bool) {
    tokio::pin!(call);
    let mut paused = false;
    loop {
        let (mono, wall) = (Instant::now(), SystemTime::now());
        let answer = tokio::select! {
            biased;
            answer = &mut call => Some(answer),
            () = sleep(LOOK) => None,
        };
        let wall = SystemTime::now().duration_since(wall).unwrap_or_default();
        paused |= !still_quiet(LOOK, mono.elapsed(), wall, Duration::ZERO);
        if let Some(answer) = answer {
            return (answer, paused);
        }
    }
}

fn not_pausing() -> Result<()> {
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
