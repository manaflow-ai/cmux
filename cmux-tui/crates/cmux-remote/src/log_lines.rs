//! The carrier's log lines: a `tracing` subscriber that hands each event, as one line, to the
//! process's own log (the client log of `cmux-tui remote connect`).
//!
//! Without one, the warnings of this crate went nowhere in the carrier: a lane send that waits
//! (`bridge_lanes.rs`) wrote no line. The line goes only to the writer the process gives, never
//! to stdout or stderr, which carry the carrier's events and protocol bytes. A line holds the
//! event's message and its fields, as every log line of this crate: an event never names a
//! secret, a token or key material.
//!
//! The lowest level written is `warn`; [`LEVEL_ENV`] sets another (`debug` for a proof run).

use std::fmt::{self, Write as _};
use std::sync::Arc;

use tracing::field::{Field, Visit};
use tracing::level_filters::LevelFilter;
use tracing::span::{Attributes, Id, Record};
use tracing::{Event, Level, Metadata, Subscriber};

/// The environment variable with the lowest level written: `error`, `warn` (the default),
/// `info`, `debug`, `trace` or `off`.
pub const LEVEL_ENV: &str = "CMUX_REMOTE_LOG";

/// Takes one line: its level (`ERROR` .. `TRACE`), its target (the module that logged it) and
/// its text (the message, then ` name=value` for each field).
pub type LineWriter = Arc<dyn Fn(&'static str, &str, &str) + Send + Sync>;

/// The subscriber: events at `max` or more severe go to `write`; spans are not kept.
pub struct LogLines {
    max: LevelFilter,
    write: LineWriter,
}

impl LogLines {
    pub fn new(max: LevelFilter, write: LineWriter) -> Self {
        Self { max, write }
    }

    /// At the level [`LEVEL_ENV`] names, or `warn` when it is unset or names none.
    pub fn from_env(write: LineWriter) -> Self {
        let max = std::env::var(LEVEL_ENV)
            .ok()
            .and_then(|level| level.trim().parse::<LevelFilter>().ok())
            .unwrap_or(LevelFilter::WARN);
        Self::new(max, write)
    }
}

/// Installs [`LogLines::from_env`] for the whole process; false when a subscriber is already
/// installed (that one stays).
pub fn install(write: LineWriter) -> bool {
    tracing::subscriber::set_global_default(LogLines::from_env(write)).is_ok()
}

fn level_name(level: &Level) -> &'static str {
    match *level {
        Level::ERROR => "ERROR",
        Level::WARN => "WARN",
        Level::INFO => "INFO",
        Level::DEBUG => "DEBUG",
        Level::TRACE => "TRACE",
    }
}

/// One event's text: the message, then each field.
#[derive(Default)]
struct Line {
    message: String,
    fields: String,
}

impl Visit for Line {
    fn record_str(&mut self, field: &Field, value: &str) {
        if field.name() == "message" {
            self.message.push_str(value);
        } else {
            let _ = write!(self.fields, " {}={value}", field.name());
        }
    }

    fn record_debug(&mut self, field: &Field, value: &dyn fmt::Debug) {
        if field.name() == "message" {
            let _ = write!(self.message, "{value:?}");
        } else {
            let _ = write!(self.fields, " {}={value:?}", field.name());
        }
    }
}

impl Subscriber for LogLines {
    fn enabled(&self, metadata: &Metadata<'_>) -> bool {
        *metadata.level() <= self.max
    }

    fn max_level_hint(&self) -> Option<LevelFilter> {
        Some(self.max)
    }

    fn new_span(&self, _span: &Attributes<'_>) -> Id {
        Id::from_u64(1)
    }

    fn record(&self, _span: &Id, _values: &Record<'_>) {}

    fn record_follows_from(&self, _span: &Id, _follows: &Id) {}

    fn event(&self, event: &Event<'_>) {
        let mut line = Line::default();
        event.record(&mut line);
        let metadata = event.metadata();
        line.message.push_str(&line.fields);
        (self.write)(level_name(metadata.level()), metadata.target(), &line.message);
    }

    fn enter(&self, _span: &Id) {}

    fn exit(&self, _span: &Id) {}
}
