//! The phone's data counter over FFI ([`cmux_mobile_link::byte_meter`]):
//! bytes every link moved, per stream, direction and path cost, plus a
//! one-line summary for Copy Logs. Measures only.

use cmux_mobile_link::byte_meter::{self, Snapshot};

/// One stream's bytes.
#[derive(Debug, Clone, uniffi::Record)]
pub struct ByteMeterStream {
    /// `terminal`, `chat`, `screen`, `browser`, `files`, `keepalive`, `control`, `other`.
    pub name: String,
    pub cell_in: u64,
    pub cell_out: u64,
    pub other_in: u64,
    pub other_out: u64,
    /// Both directions and paths in the last full minute.
    pub last_minute: u64,
}

/// What the meter counted since launch or the last reset.
#[derive(Debug, Clone, uniffi::Record)]
pub struct ByteMeterSnapshot {
    pub streams: Vec<ByteMeterStream>,
    /// Bytes reliable links replayed after reconnects (also in `streams`).
    pub replay_out: u64,
    pub expensive_now: bool,
    /// One line for Copy Logs.
    pub summary: String,
}

fn convert(snapshot: Snapshot) -> ByteMeterSnapshot {
    let streams = snapshot
        .totals
        .iter()
        .zip(&snapshot.last_minute)
        .map(|((stream, total), (_, minute))| ByteMeterStream {
            name: stream.name().to_owned(),
            cell_in: total.expensive.bytes_in,
            cell_out: total.expensive.bytes_out,
            other_in: total.other.bytes_in,
            other_out: total.other.bytes_out,
            last_minute: minute.total(),
        })
        .collect();
    ByteMeterSnapshot {
        summary: snapshot.summary(),
        streams,
        replay_out: snapshot.replay_out,
        expensive_now: snapshot.expensive_now,
    }
}

/// The app's `NWPathMonitor` saw the path's cost change (`isExpensive`).
#[uniffi::export]
pub fn byte_meter_set_expensive(expensive: bool) {
    byte_meter::global().set_expensive(expensive);
}

#[uniffi::export]
pub fn byte_meter_snapshot() -> ByteMeterSnapshot {
    convert(byte_meter::global().snapshot())
}

/// One log line: totals, cellular, last minute, replay, per stream.
#[uniffi::export]
pub fn byte_meter_summary() -> String {
    byte_meter::global().snapshot().summary()
}

#[uniffi::export]
pub fn byte_meter_reset() {
    byte_meter::reset();
}
