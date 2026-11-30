//! Part of `Hub` (a child of `transfer_history.rs`): a whole pack of a chat's log in pieces of
//! about [`whole_piece`] of lines, so its scratch on disk and in memory is a piece's, not the log's.

use super::*;

/// About the most bytes of lines one piece of a whole pack writes and holds in memory
/// ([`Hub::pack_whole_in_pieces`]): 64 of the pack's 4 MiB segments. Small in tests, so a whole
/// pack of a test chat runs in several pieces.
pub(super) fn whole_piece() -> u64 {
    if super::pack_as_it_grows::test_sizes() { 6 << 20 } else { 256 << 20 }
}

/// A writer that counts the bytes written through it.
pub(super) struct Counted<W>(pub(super) W, pub(super) u64);

impl<W: std::io::Write> std::io::Write for Counted<W> {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        let n = self.0.write(buf)?;
        self.1 += n as u64;
        Ok(n)
    }
    fn flush(&mut self) -> std::io::Result<()> {
        self.0.flush()
    }
}

/// A scratch folder removed when dropped, on an error or a panic as on success.
pub(in crate::hub) struct PackScratch(pub PathBuf);

impl Drop for PackScratch {
    fn drop(&mut self) {
        let _ = crate::home_fs::remove_dir_all(&self.0);
    }
}

impl Hub {
    /// A whole pack of chat `session`'s log through `through`, in pieces of about
    /// [`whole_piece`] of lines: each piece is written to `lines`, encoded, and its sealed
    /// segments saved in the manifest; the next piece starts after the last sealed segment
    /// ([`pack::pack_after`]), so the open tail a piece ends with is encoded again with the next.
    /// A segment seals at a fixed count of bytes from its start, so the pack is the one a single
    /// pass makes (`pack_as_it_grows.rs` extends a pack the same way).
    ///
    /// Before, the whole log was written to `lines` and then read into memory at once: an 8 GB
    /// chat's pack took 8 GB of scratch on disk and 8 GB of memory, and saved nothing until it
    /// ended. A daemon killed in it (a NIGHTLY's take-over) kept nothing, so the next daemon's
    /// first seal packed the whole log again: Leo's Mac held five of these folders of one chat,
    /// 3.4 to 7.8 GB each, from 11-26 to 11-27. Now the scratch and the memory are a piece's,
    /// and a pack cut short keeps every piece it finished: the next one checks and keeps them.
    pub(super) fn pack_whole_in_pieces(
        &self,
        session: &Session,
        through: u64,
        store: &pack::Store,
        lines: &Path,
    ) -> anyhow::Result<(pack::Manifest, pack::PackStats, String)> {
        let params = pack::Params::default();
        let files = vec![lines.to_path_buf()];
        let (mut after_seq, mut after_line, mut piece) = (0u64, 0u64, whole_piece());
        let mut total = pack::PackStats::default();
        let mut first = true;
        // Each piece's sealed segments are trusted as it ends, while nothing rewrote the log:
        // a whole pack cut short (a relaunch, a NIGHTLY's take-over) goes on from its last piece
        // in the next daemon, instead of rendering and hashing the log from its start again.
        let stamp = self.store.log_stamp(&session.id)?;
        crate::hub::pack_counters::WHOLE_CHECKS.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        loop {
            let (last, digest, capped) =
                self.write_lines_capped(session, after_seq, through, lines, piece)?;
            if !capped {
                anyhow::ensure!(last == through, "the log here holds no record at seq {through}");
            }
            let (manifest, stats) = if after_line == 0 {
                pack::pack(store, &session.id, &files, &params, false).map_err(pack_error)?
            } else {
                pack::pack_after(store, &session.id, after_line, &files, &params)
                    .map_err(pack_error)?
                    .ok_or_else(|| anyhow::anyhow!("the pack changed under a whole pack"))?
            };
            if first {
                total.kept_segments = stats.kept_segments;
                first = false;
            }
            total.raw_bytes = stats.raw_bytes;
            total.stored_bytes = stats.stored_bytes;
            total.manifest_bytes = stats.manifest_bytes;
            total.encoded_bytes += stats.encoded_bytes;
            total.new_chunks += stats.new_chunks;
            total.new_bytes += stats.new_bytes;
            // The last piece too: a compaction's outline or an export that packed whole is
            // trusted after, as a seal's whole pack is (`seal_pack`); before, the next outline of
            // a chat no seal had trusted checked the whole log again.
            if super::pack_reuse() && self.store.log_stamp(&session.id)? == stamp {
                self.trust_pack(&session.id, store, stamp, &manifest);
            }
            if !capped {
                return Ok((manifest, total, digest));
            }
            let end = manifest.segments.iter().take_while(|s| s.sealed).last();
            match end.and_then(|s| Some((s.line + s.lines, s.seq?.1))) {
                Some((line, seq)) if line > after_line => {
                    (after_line, after_seq, piece) = (line, seq, whole_piece());
                }
                // No segment sealed in the piece (records larger than it): a larger one.
                Some(_) => piece = piece.saturating_mul(2),
                // Segments without seqs cannot be continued from: the rest in one piece.
                None => piece = u64::MAX,
            }
        }
    }

    /// [`Self::write_lines`] that stops after the line that takes it to `cap` bytes; also
    /// whether it stopped there (the records through `through` are then not all written).
    fn write_lines_capped(
        &self,
        session: &Session,
        after: u64,
        through: u64,
        lines: &Path,
        cap: u64,
    ) -> anyhow::Result<(u64, String, bool)> {
        use std::io::Write as _;
        let mut out = Counted(std::io::BufWriter::new(crate::home_fs::create_file(lines)?), 0);
        let (last, digest, capped) =
            self.emit_lines_capped(session, after, through, &mut out, cap)?;
        out.flush()?;
        Ok((last, digest, capped))
    }
}
