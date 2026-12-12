//! A move's bridging steps: the work inside a step that carries the chat's folder across (the
//! folder copy's upload, clone, fetch, checkout or streamed file copy), each with its own progress,
//! drawn under the step on the move card.
//!
//! Leo, 2026-12-01, answering "sync progress shown in the move status": "we ought to do that as the
//! bridging steps i think it should be able to go faster end to end and we need to make sure all the
//! stuff is our non-naive optimized versions of commands and transports and whanot".
//!
//! The app hands each progress line it already reads from `cmux link seed push` (the reader's
//! [`super::super::seed::Progress`], at most four a second) to [`super::reduce`] as
//! [`super::Event::Bridge`]. A new phase closes the last one (its time kept) and opens the next; the
//! same phase replaces its counts. A step's start closes the bridge it left.

use serde::{Deserialize, Serialize};

use super::Step;
use crate::moves::seed;

/// One bridging step as the flow keeps it.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Kept {
    /// The move step it runs inside (`sync` for the folder's bulk copy).
    pub step: Step,
    /// The copy's phase (`upload`, `clone`, `fetch`, `bundle`, `checkout`, `submodules`, `lfs`, `copy`).
    pub phase: String,
    pub started_ms: u64,
    /// Its time once the next phase or step began; none while it runs.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ms: Option<u64>,
    /// Its newest counts.
    pub progress: seed::Progress,
}

/// One bridging step as the card draws it.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Bridge {
    pub step: Step,
    pub phase: String,
    /// `running` or `done`.
    pub state: &'static str,
    /// Its time: so far while it runs, all of it once done.
    pub ms: u64,
    /// What it counts (`files`, `bytes` or `objects`), with how many of how many; none when the
    /// copy said no totals.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub unit: Option<&'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub done: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub total: Option<u64>,
    /// Bytes a second so far, when the phase counts bytes and has run a moment.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub rate: Option<u64>,
    /// The copy went another way (a seed that copied instead): why.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fallback_code: Option<String>,
}

/// Folds a progress line of `step` into `kept` (the flow's bridges), `step` being the running one.
pub(super) fn fold(kept: &mut Vec<Kept>, step: Step, progress: seed::Progress, at_ms: u64) {
    if let Some(last) = kept.last_mut()
        && last.step == step
        && last.ms.is_none()
    {
        if last.phase == progress.phase {
            last.progress = progress;
            return;
        }
        last.ms = Some(at_ms.saturating_sub(last.started_ms));
    }
    kept.push(Kept { step, phase: progress.phase.clone(), started_ms: at_ms, ms: None, progress });
}

/// Closes the running bridge (a new step began at `at_ms`, or the move ended).
pub(super) fn close(kept: &mut [Kept], at_ms: u64) {
    if let Some(last) = kept.last_mut()
        && last.ms.is_none()
    {
        last.ms = Some(at_ms.saturating_sub(last.started_ms));
    }
}

fn count(value: Option<i64>) -> Option<u64> {
    value.and_then(|value| u64::try_from(value).ok())
}

/// What the card draws for `kept`, its running one timed to `now_ms`.
pub(super) fn view(kept: &[Kept], now_ms: u64) -> Vec<Bridge> {
    kept.iter()
        .map(|kept| {
            let progress = &kept.progress;
            let ms = kept.ms.unwrap_or_else(|| now_ms.saturating_sub(kept.started_ms));
            // Files say the most to a person; bytes next; a git transfer's objects last.
            let pairs = [
                ("files", progress.files_done, progress.files_total),
                ("bytes", progress.bytes_done, progress.bytes_total),
                ("objects", progress.objects, progress.objects_total),
            ];
            let counted = pairs.iter().find_map(|(unit, done, total)| {
                let total = count(*total).filter(|total| *total > 0)?;
                Some((*unit, count(*done).unwrap_or(0).min(total), total))
            });
            let rate = count(progress.bytes_done)
                .filter(|_| ms >= 500)
                .map(|bytes| bytes.saturating_mul(1000) / ms.max(1));
            Bridge {
                step: kept.step,
                phase: kept.phase.clone(),
                state: if kept.ms.is_some() { "done" } else { "running" },
                ms,
                unit: counted.map(|(unit, _, _)| unit),
                done: counted.map(|(_, done, _)| done),
                total: counted.map(|(_, _, total)| total),
                rate,
                fallback_code: progress.fallback_code.clone(),
            }
        })
        .collect()
}
