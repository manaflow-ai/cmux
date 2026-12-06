//! A create's own clock (`session/new`): how long it spent in each phase, in ms, so a Cloud
//! start whose `session_new` took 7.5 s with a warm agent (`startPool` `warm`, the
//! 2026-11-29T21:37Z cloud-chat-replies-production row) says which phase took it
//! (goal `cloud-instant-start`). Durations only, never a value the create was given.

use std::time::Instant;

/// The phases a create passed, each with the ms since the one before (the first: since `start`).
#[derive(Debug)]
pub(crate) struct CreatePhases {
    last: Instant,
    marks: Vec<(&'static str, u64)>,
}

impl CreatePhases {
    pub(crate) fn start() -> Self {
        Self { last: Instant::now(), marks: Vec::new() }
    }

    /// The phase `name` ended now.
    pub(crate) fn mark(&mut self, name: &'static str) {
        let now = Instant::now();
        let ms = u64::try_from(now.duration_since(self.last).as_millis()).unwrap_or(u64::MAX);
        self.marks.push((name, ms));
        self.last = now;
    }

    pub(crate) fn into_marks(self) -> Vec<(&'static str, u64)> {
        self.marks
    }

    /// The answer's `startPhasesMs`: these phases, then `inner` (the hub create's own, which
    /// ran inside one of them), as one object.
    pub(crate) fn wire(&self, inner: &[(&'static str, u64)]) -> serde_json::Value {
        let mut out = serde_json::Map::new();
        for (name, ms) in self.marks.iter().chain(inner) {
            out.insert((*name).to_owned(), serde_json::Value::from(*ms));
        }
        serde_json::Value::Object(out)
    }
}

#[cfg(all(test, acpmux_tests_rest))]
mod tests {
    use super::CreatePhases;

    #[test]
    fn marks_each_phase_since_the_last_and_wires_them_with_the_inner() {
        let mut phases = CreatePhases::start();
        phases.mark("prepare");
        std::thread::sleep(std::time::Duration::from_millis(20));
        phases.mark("create");
        let wired = phases.wire(&[("claim", 1), ("spawn", 2)]);
        let mut names: Vec<&str> = wired.as_object().unwrap().keys().map(String::as_str).collect();
        names.sort_unstable();
        assert_eq!(names, ["claim", "create", "prepare", "spawn"]);
        assert!(wired["create"].as_u64().unwrap() >= 20);
        assert_eq!(wired["spawn"], 2);
        assert_eq!(phases.into_marks().len(), 2);
    }
}
