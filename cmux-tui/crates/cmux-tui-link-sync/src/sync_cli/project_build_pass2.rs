use super::*;

pub(crate) enum Pass2Error {
    CaseCollision { error: anyhow::Error, kept_involved: bool },
    Fatal(anyhow::Error),
}

pub(crate) fn run_pass2(
    folder: &Path,
    mut buckets: DepthBuckets,
    made_bytes: File,
    alt_roots: Vec<std::path::PathBuf>,
) -> Result<(Catalog, Snapshot, Vec<u32>), Pass2Error> {
    let total_entries = buckets.total_entries();
    if total_entries == 0 || total_entries > MAX_ENTRIES as u64 {
        return Err(Pass2Error::Fatal(anyhow::anyhow!(
            "manifest entry count {total_entries} is out of bounds"
        )));
    }
    let total_u32 =
        u32::try_from(total_entries).map_err(|e| Pass2Error::Fatal(anyhow::Error::from(e)))?;
    let max_depth = buckets.max_depth();

    let mut depth_starts = Vec::with_capacity(max_depth.saturating_add(1));
    let mut running = 0u32;
    for d in 0..=max_depth {
        depth_starts.push(running);
        let count = u32::try_from(buckets.count_at(d))
            .map_err(|e| Pass2Error::Fatal(anyhow::Error::from(e)))?;
        running = running
            .checked_add(count)
            .ok_or_else(|| Pass2Error::Fatal(anyhow::anyhow!("entry count overflow")))?;
    }

    let snapshot_file = tempfile::tempfile().map_err(|e| Pass2Error::Fatal(e.into()))?;
    let mut manifest_writer =
        ManifestStreamWriter::new(snapshot_file, total_entries).map_err(Pass2Error::Fatal)?;
    let mut catalog_writer =
        CatalogWriter::new(folder, made_bytes, alt_roots).map_err(Pass2Error::Fatal)?;

    let hot_keep = project_hot::MAX_FILES.saturating_mul(4);
    let mut hot_heap: BinaryHeap<Reverse<(i64, Reverse<u32>)>> =
        BinaryHeap::with_capacity(hot_keep.saturating_add(1));
    let mut kept_entries: Vec<(u32, String)> = Vec::new();
    let mut folded_names: HashMap<String, bool> = HashMap::new();
    let mut first_child_name = String::new();
    let mut p_rec = StagedRecord::empty();
    let mut c_rec = StagedRecord::empty();

    let mut parent_ids_in: Option<BufReader<File>> = None;
    let mut cur_depth_file = buckets.take_depth_file(0).map_err(|e| Pass2Error::Fatal(e.into()))?;

    for d in 0..=max_depth {
        let Some(p_file) = cur_depth_file.take() else {
            break;
        };
        let next_depth_file = if d < max_depth {
            buckets.take_depth_file(d.saturating_add(1)).map_err(|e| Pass2Error::Fatal(e.into()))?
        } else {
            None
        };
        let mut p_reader = BufReader::with_capacity(64 * 1024, p_file);
        let mut c_reader = next_depth_file
            .as_ref()
            .map(|file| {
                // Clone fd to read next depth now while keeping original handle for next iteration.
                file.try_clone().map(|f| BufReader::with_capacity(64 * 1024, f))
            })
            .transpose()
            .map_err(|e| Pass2Error::Fatal(e.into()))?;
        let mut has_c = match c_reader.as_mut() {
            Some(reader) => c_rec.read_into(reader).map_err(|e| Pass2Error::Fatal(e.into()))?,
            None => false,
        };
        let mut parent_ids_out = if d < max_depth {
            Some(BufWriter::with_capacity(
                64 * 1024,
                tempfile::tempfile().map_err(|e| Pass2Error::Fatal(e.into()))?,
            ))
        } else {
            None
        };

        let mut p_idx = depth_starts.get(d).copied().unwrap_or(0);
        let mut c_idx = depth_starts.get(d.saturating_add(1)).copied().unwrap_or(total_u32);

        while p_rec.read_into(&mut p_reader).map_err(|e| Pass2Error::Fatal(e.into()))? {
            let parent = if d == 0 {
                ROOT
            } else {
                let mut buf = [0u8; 4];
                if let Some(reader) = parent_ids_in.as_mut() {
                    reader.read_exact(&mut buf).map_err(|e| Pass2Error::Fatal(e.into()))?;
                }
                u32::from_le_bytes(buf)
            };

            let (first_child, children) = if p_rec.rec_kind == REC_DIR {
                let first = c_idx;
                let mut count = 0u32;
                let mut first_child_kept = false;
                if !folded_names.is_empty() {
                    folded_names.clear();
                }
                while has_c {
                    if parent_nul_key(&c_rec.nul_key) != p_rec.nul_key.as_slice() {
                        break;
                    }
                    let child_name =
                        basename_str(&c_rec.nul_key).map_err(|e| Pass2Error::Fatal(e.into()))?;
                    let child_kept = c_rec.rec_kind == REC_KEPT_FILE;
                    if count == 0 {
                        first_child_name.clear();
                        first_child_name.push_str(child_name);
                        first_child_kept = child_kept;
                    } else {
                        if count == 1 {
                            folded_names
                                .insert(fold_case_name(&first_child_name), first_child_kept);
                        }
                        if let Some(prev_kept) =
                            folded_names.insert(fold_case_name(child_name), child_kept)
                        {
                            let path = display_nul_key(&c_rec.nul_key);
                            return Err(Pass2Error::CaseCollision {
                                error: anyhow::anyhow!("{path} collides by case with another path"),
                                kept_involved: prev_kept || child_kept,
                            });
                        }
                    }
                    if let Some(out) = parent_ids_out.as_mut() {
                        out.write_all(&p_idx.to_le_bytes())
                            .map_err(|e| Pass2Error::Fatal(e.into()))?;
                    }
                    c_idx = c_idx.saturating_add(1);
                    count = count.saturating_add(1);
                    has_c = match c_reader.as_mut() {
                        Some(reader) => {
                            c_rec.read_into(reader).map_err(|e| Pass2Error::Fatal(e.into()))?
                        }
                        None => false,
                    };
                }
                (first, count)
            } else {
                (0, 0)
            };

            let name = if d == 0 {
                String::new()
            } else {
                basename_str(&p_rec.nul_key).map_err(|e| Pass2Error::Fatal(e.into()))?.to_owned()
            };
            let (kind, size, link) = match p_rec.rec_kind {
                REC_DIR => (Kind::Dir, 0, None),
                REC_LINK => {
                    let target = std::str::from_utf8(&p_rec.text_a)
                        .map_err(|e| Pass2Error::Fatal(e.into()))?
                        .to_owned();
                    let len = target.len() as u64;
                    (Kind::Link, len, Some(target))
                }
                _ => (Kind::File, p_rec.size, None),
            };
            let entry = Entry {
                name,
                parent,
                kind,
                mode: p_rec.mode & 0o7777,
                size,
                mtime_ns: p_rec.mtime_ns,
                first_child,
                children,
                link,
            };
            manifest_writer.write_entry(&entry).map_err(Pass2Error::Fatal)?;

            let is_kept = p_rec.rec_kind == REC_KEPT_FILE;
            if is_kept {
                let reason = std::str::from_utf8(&p_rec.text_a)
                    .map_err(|e| Pass2Error::Fatal(e.into()))?
                    .to_owned();
                kept_entries.push((p_idx, reason));
            } else if p_rec.rec_kind == REC_FILE && hot_keep > 0 {
                let cand = Reverse((entry.mtime_ns, Reverse(p_idx)));
                if hot_heap.len() < hot_keep {
                    hot_heap.push(cand);
                } else if let Some(mut worst) = hot_heap.peek_mut()
                    && cand < *worst
                {
                    *worst = cand;
                }
            }

            let origin = if is_kept || kind != Kind::File {
                ServeOrigin::None
            } else {
                match p_rec.origin_kind {
                    ORIGIN_ROOT => {
                        ServeOrigin::Root { dev: p_rec.dev, ino: p_rec.ino, has_id: p_rec.has_id }
                    }
                    ORIGIN_ALT => {
                        let sub_path = std::str::from_utf8(&p_rec.text_a)
                            .map_err(|e| Pass2Error::Fatal(e.into()))?;
                        ServeOrigin::Alt {
                            root_id: u32::try_from(p_rec.aux_a)
                                .map_err(|e| Pass2Error::Fatal(e.into()))?,
                            sub_path,
                            dev: p_rec.dev,
                            ino: p_rec.ino,
                            has_id: p_rec.has_id,
                        }
                    }
                    ORIGIN_MADE => ServeOrigin::MadeBytes { offset: p_rec.aux_a, len: p_rec.aux_b },
                    _ => ServeOrigin::None,
                }
            };
            catalog_writer.push(&entry, is_kept, origin).map_err(Pass2Error::Fatal)?;
            p_idx = p_idx.saturating_add(1);
        }

        drop(c_reader);
        drop(p_reader);
        cur_depth_file = match next_depth_file {
            Some(mut file) => {
                file.seek(SeekFrom::Start(0)).map_err(|e| Pass2Error::Fatal(e.into()))?;
                Some(file)
            }
            None => None,
        };
        parent_ids_in = match parent_ids_out {
            Some(mut writer) => {
                writer.flush().map_err(|e| Pass2Error::Fatal(e.into()))?;
                let mut file =
                    writer.into_inner().map_err(|e| Pass2Error::Fatal(e.into_error().into()))?;
                file.seek(SeekFrom::Start(0)).map_err(|e| Pass2Error::Fatal(e.into()))?;
                Some(BufReader::with_capacity(64 * 1024, file))
            }
            None => None,
        };
    }

    let kept_refs: Vec<(u32, &str)> =
        kept_entries.iter().map(|(idx, reason)| (*idx, reason.as_str())).collect();
    let (snapshot_file, raw_bytes) =
        manifest_writer.finish(&kept_refs, &[]).map_err(Pass2Error::Fatal)?;
    if raw_bytes > MAX_DECODED_BYTES {
        return Err(Pass2Error::Fatal(anyhow::anyhow!(
            "{}'s listing is {raw_bytes} bytes, more than the {MAX_DECODED_BYTES} a Cloud machine takes",
            folder.display()
        )));
    }
    let snapshot = Snapshot::from_file(snapshot_file).map_err(Pass2Error::Fatal)?;
    let catalog = catalog_writer.finish().map_err(Pass2Error::Fatal)?;
    let mut hot_pairs: Vec<(i64, u32)> =
        hot_heap.into_iter().map(|Reverse((mtime, Reverse(idx)))| (mtime, idx)).collect();
    hot_pairs.sort_by_key(|&(mtime, idx)| (Reverse(mtime), idx));
    let hot_newest = hot_pairs.into_iter().map(|(_, idx)| idx).collect();
    Ok((catalog, snapshot, hot_newest))
}

pub(crate) fn is_strict_descendant(key: &[u8], ancestor: &[u8]) -> bool {
    key.len() > ancestor.len() && key.starts_with(ancestor) && key.get(ancestor.len()) == Some(&0)
}

pub(crate) fn parent_nul_key(key: &[u8]) -> &[u8] {
    match key.iter().rposition(|&b| b == 0) {
        Some(pos) => key.get(..pos).unwrap_or_default(),
        None => &[],
    }
}

pub(crate) fn basename_str(key: &[u8]) -> io::Result<&str> {
    let slice = match key.iter().rposition(|&b| b == 0) {
        Some(pos) => key.get(pos.saturating_add(1)..).unwrap_or_default(),
        None => key,
    };
    std::str::from_utf8(slice)
        .map_err(|_| io::Error::new(io::ErrorKind::InvalidData, "non-utf8 path component"))
}

pub(crate) fn display_nul_key(key: &[u8]) -> String {
    let bytes: Vec<u8> = key.iter().map(|&b| if b == 0 { b'/' } else { b }).collect();
    String::from_utf8_lossy(&bytes).into_owned()
}

pub(crate) fn validate_nul_key(key: &[u8]) -> anyhow::Result<()> {
    for part in key.split(|&b| b == 0) {
        let name = std::str::from_utf8(part)
            .with_context(|| format!("non-utf8 path {}", display_nul_key(key)))?;
        anyhow::ensure!(
            !name.is_empty() && name != "." && name != ".." && !name.contains('/'),
            "{}: bad name {name:?}",
            display_nul_key(key)
        );
        anyhow::ensure!(name.len() <= 255, "{}: name longer than 255 bytes", display_nul_key(key));
    }
    Ok(())
}

#[inline]
fn fold_case_name(name: &str) -> String {
    if name.is_ascii() { name.to_ascii_lowercase() } else { name.to_lowercase() }
}
