use super::{
    CHECKPOINT_BYTES, Checkpoint, DiskSnapshot, FIRST_ROWS, HEADER_BYTES, Head, MAGIC,
    MAX_ORIGINS_BYTES, PAGE_BYTES, SEEK_BYTES, SnapshotMeta, TRAILER_BYTES,
    kin_table::{self, Builder as KinTableBuilder},
};
use crate::index::{SortKey, Summary, SummaryIndex, codec, is_corrupt_snapshot_row};
use std::fs::{self, File};
use std::io::{self, BufWriter, Seek, SeekFrom, Write};
use std::path::Path;
use std::sync::Arc;

pub struct SortedSnapshot;

#[derive(Default)]
#[cfg_attr(not(test), allow(dead_code))] // Phase diagnostics are consumed by the gate.
pub(in crate::index) struct KinWriteStats {
    pub stream_ns: u128,
    pub closure_ns: u128,
    pub pages_ns: u128,
}

pub(in crate::index) struct StreamGeneration<'a, Rows> {
    pub path: &'a Path,
    pub seq: u64,
    pub log_offset: u64,
    pub log_name: Option<&'a str>,
    pub covered_generation: u64,
    pub meta: SnapshotMeta,
    pub rows: Rows,
    pub table_path: Option<&'a Path>,
}

impl SortedSnapshot {
    pub const VERSION: u32 = 3;

    pub fn write(path: impl AsRef<Path>, index: &SummaryIndex) -> io::Result<()> {
        Self::write_with_offset(path, index, 0)
    }

    pub fn write_with_offset(
        path: impl AsRef<Path>,
        index: &SummaryIndex,
        log_offset: u64,
    ) -> io::Result<()> {
        Self::write_with_offset_and_name(path, index, log_offset, None)
    }

    pub(in crate::index) fn write_with_offset_and_name(
        path: impl AsRef<Path>,
        index: &SummaryIndex,
        log_offset: u64,
        log_name: Option<&str>,
    ) -> io::Result<()> {
        Self::write_stream_generation(
            path,
            index.seq(),
            log_offset,
            log_name,
            0,
            SnapshotMeta {
                origins: index.origins().cloned().collect(),
                marks: index.mirror_marks().collect(),
            },
            index.merged_rows(),
        )
    }

    /// The input is ordered. Records and fixed-size sparse entries go to bounded
    /// buffered streams; only the previous key and first 400 lengths are kept.
    pub fn write_stream(
        path: impl AsRef<Path>,
        seq: u64,
        log_offset: u64,
        log_name: Option<&str>,
        rows: impl IntoIterator<Item = io::Result<Arc<Summary>>>,
    ) -> io::Result<()> {
        Self::write_stream_generation(path, seq, log_offset, log_name, 0, Vec::new(), rows)
    }

    pub fn write_stream_generation(
        path: impl AsRef<Path>,
        seq: u64,
        log_offset: u64,
        log_name: Option<&str>,
        covered_generation: u64,
        meta: impl Into<SnapshotMeta>,
        rows: impl IntoIterator<Item = io::Result<Arc<Summary>>>,
    ) -> io::Result<()> {
        Self::write_stream_generation_with_table(StreamGeneration {
            path: path.as_ref(),
            seq,
            log_offset,
            log_name,
            covered_generation,
            meta: meta.into(),
            rows,
            table_path: None,
        })
        .map(|_| ())
    }

    pub(in crate::index) fn write_stream_generation_with_table<Rows>(
        request: StreamGeneration<'_, Rows>,
    ) -> io::Result<KinWriteStats>
    where
        Rows: IntoIterator<Item = io::Result<Arc<Summary>>>,
    {
        let StreamGeneration {
            path,
            seq,
            log_offset,
            log_name,
            covered_generation,
            meta,
            rows,
            table_path,
        } = request;
        let started = std::time::Instant::now();
        let mut stats = KinWriteStats::default();
        let SnapshotMeta { origins, marks } = meta;
        if marks.len() > 256 {
            return Err(codec::invalid("snapshot mark limit"));
        }
        if origins.len() > 256 {
            return Err(codec::invalid("snapshot origin limit"));
        }
        let mut origin_ids = std::collections::HashSet::new();
        for origin in &origins {
            if origin.id == "local" || origin.seq > seq || !origin_ids.insert(origin.id.as_str()) {
                return Err(codec::invalid("snapshot origin record"));
            }
        }
        let mut origin_bytes = Vec::new();
        for origin in &origins {
            let before = origin_bytes.len();
            codec::encode_origin_into(origin.seq, origin, &mut origin_bytes)?;
            let encoded_len = origin_bytes.len().saturating_sub(before);
            if encoded_len > 1024 || origin_bytes.len() > 256 * 1024 {
                return Err(codec::invalid("snapshot origins too large"));
            }
        }
        let mut marked = std::collections::HashSet::new();
        for mark in &marks {
            if mark.mark.is_none()
                || mark.origin == "local"
                || mark.seq > seq
                || !marked.insert(mark.origin.as_str())
            {
                return Err(codec::invalid("snapshot mark record"));
            }
            codec::encode_mark_into(mark, &mut origin_bytes)?;
        }
        if origin_bytes.len() as u64 > MAX_ORIGINS_BYTES {
            return Err(codec::invalid("snapshot origins too large"));
        }
        let mut temp_name = path.as_os_str().to_os_string();
        temp_name.push(".new");
        let temp = std::path::PathBuf::from(temp_name);
        let mut directory_name = path.as_os_str().to_os_string();
        directory_name.push(".directory.new");
        let directory_path = std::path::PathBuf::from(directory_name);
        let mut writer = BufWriter::new(File::create(&temp)?);
        let mut directory = BufWriter::new(File::create(&directory_path)?);
        writer.write_all(&[0; HEADER_BYTES])?;
        let mut offset = HEADER_BYTES as u64;
        let mut count: u64 = 0;
        let mut directory_bytes: usize = 0;
        let mut last_checkpoint: Option<(u64, u64)> = None;
        let mut last_len = 0;
        let mut previous = None;
        let mut first_lengths = Vec::new();
        let workspace = table_path.and_then(|path| match kin_table::WorkDirectory::new(path) {
            Ok(workspace) => Some(workspace),
            Err(error) => {
                kin_table::write_failure(&error);
                None
            }
        });
        let mut table =
            workspace.as_ref().and_then(|workspace| {
                match KinTableBuilder::in_directory(workspace.path()) {
                    Ok(builder) => Some(builder),
                    Err(error) => {
                        kin_table::write_failure(&error);
                        None
                    }
                }
            });
        let mut record_buf = Vec::with_capacity(512);
        for row in rows {
            let row = match row {
                Ok(row) => row,
                Err(error) if is_corrupt_snapshot_row(&error) => continue,
                Err(error) => return Err(error),
            };
            let key = SortKey::of(&row);
            if previous.as_ref().is_some_and(|previous| previous >= &key) {
                return Err(codec::invalid("unsorted snapshot input"));
            }
            record_buf.clear();
            codec::encode_row_into(
                seq,
                &row.origin,
                &row.chat_id,
                Some(row.as_ref()),
                &mut record_buf,
            )?;
            let len = record_buf.len().saturating_add(TRAILER_BYTES);
            if let Some(builder) = table.as_mut()
                && let Err(error) = builder.push(&row, offset, len)
            {
                kin_table::write_failure(&error);
                table = None;
            }
            last_len = len;
            if last_checkpoint.is_none_or(|(start, ordinal)| {
                count.saturating_sub(ordinal) == 256
                    || offset.saturating_add(len as u64).saturating_sub(start) > SEEK_BYTES as u64
            }) {
                let encoded = Checkpoint::encode_parts(&key, offset, count, len)?;
                directory.write_all(&encoded)?;
                directory_bytes = directory_bytes.saturating_add(CHECKPOINT_BYTES);
                last_checkpoint = Some((offset, count));
            }
            if first_lengths.len() < FIRST_ROWS {
                first_lengths.push(u16::try_from(len).map_err(io::Error::other)?);
            }
            let record_len_u32 = u32::try_from(record_buf.len()).map_err(io::Error::other)?;
            writer.write_all(&record_buf)?;
            writer.write_all(&record_len_u32.to_le_bytes())?;
            offset = offset.saturating_add(len as u64);
            count = count.saturating_add(1);
            previous = Some(key);
        }
        // One terminal entry makes a seek at/beyond the final key constant
        // work even when the last regular sparse block is nearly full.
        if let Some(key) = previous
            && last_checkpoint.is_some_and(|(_, ordinal)| ordinal.saturating_add(1) < count)
        {
            let encoded = Checkpoint::encode_parts(
                &key,
                offset.saturating_sub(last_len as u64),
                count.saturating_sub(1),
                last_len,
            )?;
            directory.write_all(&encoded)?;
            directory_bytes = directory_bytes.saturating_add(CHECKPOINT_BYTES);
        }
        let origins_offset = offset;
        if !origin_bytes.is_empty() {
            writer.write_all(&origin_bytes)?;
        }
        directory.flush()?;
        drop(directory);
        let mut directory_file = File::open(&directory_path)?;
        let copied = io::copy(&mut directory_file, &mut writer)?;
        if copied != directory_bytes as u64 {
            return Err(codec::invalid("snapshot directory copy"));
        }
        drop(directory_file);
        fs::remove_file(&directory_path)?;
        let head = Head {
            seq,
            log_offset,
            log_name: log_name.map(str::to_owned),
            covered_generation,
            data_end: origins_offset,
            directory_bytes,
            count,
            first_lengths,
            origins_offset,
            origins_bytes: origin_bytes.len() as u64,
        };
        let json = serde_json::to_vec(&head).map_err(io::Error::other)?;
        if json.len() > HEADER_BYTES - 16 {
            return Err(codec::invalid("snapshot head too large"));
        }
        let mut header = Vec::from(MAGIC.as_slice());
        header.extend_from_slice(&(json.len() as u32).to_le_bytes());
        header.extend_from_slice(&json);
        header.resize(HEADER_BYTES - 4, 0);
        let head_crc = crc32fast::hash(&header);
        header.extend_from_slice(&head_crc.to_le_bytes());
        writer.seek(SeekFrom::Start(0))?;
        writer.write_all(&header)?;
        writer.flush()?;
        writer.get_ref().sync_all()?;
        stats.stream_ns = started.elapsed().as_nanos();
        if let (Some(table), Some(table_path)) = (table, table_path) {
            let binding = kin_table::Binding { head_crc, seq, count, data_end: origins_offset };
            match kin_table::finish_table(table, table_path, binding) {
                Ok((closure_ns, pages_ns)) => {
                    stats.closure_ns = closure_ns;
                    stats.pages_ns = pages_ns;
                }
                Err(error) => kin_table::write_failure(&error),
            }
        }
        fs::rename(&temp, path)?;
        File::open(path.parent().unwrap_or_else(|| Path::new(".")))?.sync_all()?;
        Ok(stats)
    }

    /// Explicit full materialization for tools/tests, never used by the opener.
    pub fn read(path: impl AsRef<Path>) -> io::Result<Option<SummaryIndex>> {
        Ok(Self::read_with_offset(path)?.map(|(index, _)| index))
    }

    pub fn read_with_offset(path: impl AsRef<Path>) -> io::Result<Option<(SummaryIndex, u64)>> {
        let Some(snapshot) = DiskSnapshot::open(path)? else {
            return Ok(None);
        };
        let mut index = SummaryIndex::new();
        index.seq = snapshot.seq();
        for origin in snapshot.origins() {
            index = index.apply_origin(origin.seq, origin.clone());
        }
        let mut offset = HEADER_BYTES as u64;
        let mut ordinal = 0;
        while offset < snapshot.head.data_end {
            let piece = snapshot.piece(offset, ordinal, PAGE_BYTES)?;
            if piece.physical_count == 0 || piece.next_offset <= offset {
                return Err(codec::invalid("snapshot made no progress"));
            }
            ordinal += piece.physical_count as u64;
            for row in piece.rows {
                index = index.apply(snapshot.seq(), row.as_ref().clone());
            }
            offset = piece.next_offset;
        }
        Ok(Some((index, snapshot.head.log_offset)))
    }
}
