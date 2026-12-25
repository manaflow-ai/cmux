//! Where one chat's move spent its time, for `session move --json` (`stagesMs`, `frozenMs`).
//! Leo, 2026-12-01: "do we have a build or whatever ready for move to cloud and back and whatnot
//! and the speed for that?" A move printed only that it moved; which step took the time, and how
//! long the chat was frozen (no prompt, no turn), had to be guessed from the progress lines.
//!
//! The stages, in order: `target` (choosing and asking the machine about itself), `ask` (opening
//! its daemon and asking whether it takes the chat), `precopy` (history staged before the
//! freeze), `freeze` (`transfer_begin`), `folder` (the folder made there, with its parts
//! `folder.read`, `folder.make` and `folder.carry`), `copy` (the chat's own state and the
//! commit). `frozenMs` runs from the end of `freeze` to the end of `copy`, or to the abort.

use serde_json::{Map, Value, json};
use std::time::Instant;

/// One move's stage times.
#[derive(Default)]
pub(super) struct Stages {
    rows: Vec<(&'static str, u64)>,
    frozen: Option<Instant>,
    frozen_ms: Option<u64>,
}

impl Stages {
    /// Stage `name` ran from `since` until now. A stage that runs twice is summed.
    pub(super) fn add(&mut self, name: &'static str, since: Instant) {
        self.add_duration(name, since.elapsed());
    }

    /// Stage `name` ran for `elapsed`. A stage that runs twice is summed.
    pub(super) fn add_duration(&mut self, name: &'static str, elapsed: std::time::Duration) {
        let ms = u64::try_from(elapsed.as_millis()).unwrap_or(u64::MAX);
        match self.rows.iter_mut().find(|(n, _)| *n == name) {
            Some((_, total)) => *total = total.saturating_add(ms),
            None => self.rows.push((name, ms)),
        }
    }

    /// The chat is frozen from now.
    pub(super) fn froze(&mut self) {
        self.frozen = Some(Instant::now());
    }

    /// The chat runs again (there, or here after an abort): the freeze ends now.
    pub(super) fn thawed(&mut self) {
        if let Some(at) = self.frozen.take() {
            self.frozen_ms = Some(u64::try_from(at.elapsed().as_millis()).unwrap_or(u64::MAX));
        }
    }

    /// `{stage: ms}`; null when no stage ran (a refusal up front).
    pub(super) fn json(&self) -> Value {
        if self.rows.is_empty() {
            return Value::Null;
        }
        let mut out = Map::new();
        for (name, ms) in &self.rows {
            out.insert((*name).to_owned(), json!(ms));
        }
        Value::Object(out)
    }

    /// How long the chat was frozen, once it no longer is.
    pub(super) fn frozen_ms(&self) -> Option<u64> {
        self.frozen_ms
    }
}

#[cfg(all(test, acpmux_tests_cli))]
mod tests {
    use super::*;
    use std::time::Duration;

    #[test]
    fn stages_sum_repeats_and_time_the_freeze() {
        let mut stages = Stages::default();
        assert_eq!(stages.json(), Value::Null);
        assert_eq!(stages.frozen_ms(), None);
        let long_ago = Instant::now().checked_sub(Duration::from_millis(40)).unwrap();
        stages.add("target", long_ago);
        stages.add("folder", Instant::now());
        stages.add("target", long_ago);
        let said = stages.json();
        assert!(said["target"].as_u64().unwrap() >= 80, "{said}");
        assert!(said["folder"].as_u64().unwrap() < 40, "{said}");
        assert_eq!(said.as_object().map(|o| o.len()), Some(2), "{said}");
        // Not frozen: thawing records nothing.
        stages.thawed();
        assert_eq!(stages.frozen_ms(), None);
        stages.froze();
        assert_eq!(stages.frozen_ms(), None, "still frozen");
        stages.thawed();
        assert!(stages.frozen_ms().is_some());
    }
}
