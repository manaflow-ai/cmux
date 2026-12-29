//! Where a push's time went, by stage, on stderr as one `{"timings":{...}}` line when
//! `CMUX_SYNC_PUSH_TIMINGS` is set (a bench or a person reading a slow copy; off otherwise):
//! `list` (the folder read and filtered here), `prepare` (the machine asked what it has, and its
//! folders read and made), `hash` (every file hashed on threads of their own, beside `prepare`'s
//! first round trips), `small` (the store's fetch and the small files' writes), `large` (the big
//! files, one at a time), `links` (the store's last writes and the symlinks), `record` (the
//! manifest and the first-pass note on the machine) and `finish` (this Mac's record and
//! snapshot), each in ms.

use std::time::{Duration, Instant};

use serde_json::{Map, Value, json};

pub(super) struct Stages {
    on: bool,
    last: Instant,
    hash: Duration,
    marks: Map<String, Value>,
}

impl Stages {
    pub(super) fn new() -> Self {
        Self {
            on: std::env::var_os("CMUX_SYNC_PUSH_TIMINGS").is_some(),
            last: Instant::now(),
            hash: Duration::ZERO,
            marks: Map::new(),
        }
    }

    /// Ends the stage `name` now.
    pub(super) fn mark(&mut self, name: &str) {
        let now = Instant::now();
        self.marks.insert(name.to_owned(), json!(now.duration_since(self.last).as_millis()));
        self.last = now;
    }

    /// Hashing took `took` (beside the stages, on threads of its own).
    pub(super) fn hashed(&mut self, took: Duration) {
        self.hash += took;
    }

    pub(super) fn print(mut self) {
        if self.on {
            self.marks.insert("hash".to_owned(), json!(self.hash.as_millis()));
            eprintln!("{}", json!({ "timings": self.marks }));
        }
    }
}
