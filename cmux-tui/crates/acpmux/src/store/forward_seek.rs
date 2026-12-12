//! Where a forward read past a cursor starts in the segment that holds the cursor's next record.

use anyhow::Result;
use std::io::{Seek, SeekFrom};

use super::cold_segments::SegmentFile;

#[cfg(test)]
thread_local! {
    /// Tests only: this thread's forward reads read a cold segment from its start, as before
    /// the seek (`events_peer_bench_tests.rs`'s before).
    pub(crate) static COLD_SEEK_OFF: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

fn cold_seek_off() -> bool {
    #[cfg(test)]
    return COLD_SEEK_OFF.with(std::cell::Cell::get);
    #[cfg(not(test))]
    false
}

/// Seeks `file` to a line at or before the one with seq `seq`. A local segment is searched
/// (`log_line::start_of_seq`): a read near the log's end (a settled attach's records since its
/// view) cost the whole segment being written. A cold segment seeks from its index's chunk
/// first seqs: only the chunk that holds `seq` is decoded, not every chunk before it
/// (`ColdFile::offset_of_seq`). Read from its start, a peer's page past a cursor in an older
/// segment decoded up to the whole segment, 8 MiB, per call (`events_peer_bench_tests.rs`).
pub(super) fn seek_to_seq(file: &mut SegmentFile, seq: u64) -> Result<()> {
    let from = match file {
        SegmentFile::Cold(_) if cold_seek_off() => return Ok(()),
        SegmentFile::Cold(cold) => cold.offset_of_seq(seq)?,
        SegmentFile::Local(_) => super::log_line::start_of_seq(file, seq)?,
    };
    file.seek(SeekFrom::Start(from))?;
    Ok(())
}
