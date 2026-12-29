use super::*;

impl Inner {
    /// `Store::save` with the journal: the `meta` record and the overlay, no file written
    /// ([module docs](self)). A kept change's record (`keep`, `super::durability`) is a `Stream`
    /// record, except the save that makes the chat's folder: a new chat is shown only once
    /// durable ([`super::new_folders`]).
    /// Returns the image's digest ([`image_digest`]).
    pub(in crate::store::journal_store) fn save_meta(
        &self,
        meta: &SessionMeta,
        keep: ShowAfter,
    ) -> Result<MetaDigest> {
        // A full disk: refused before anything is written (`super::space`).
        self.space.refuse()?;
        let dir = self.local.dir(&meta.id);
        // The large fields go to the parts file, only when they changed (`store/meta_parts.rs`),
        // before the record: the record's image is the rest. A new chat's folder is made below,
        // and its parts file after the record.
        let parts = match crate::home_fs::symlink_metadata(&dir) {
            Ok(_) => {
                let _open = self.local.writable()?;
                Some(self.local.parts.write(&dir, meta)?)
            }
            Err(_) => None,
        };
        let image = match &parts {
            Some(parts) => meta_parts::to_vec(meta, parts)?,
            None => meta_parts::to_vec(meta, &self.local.parts.fingerprint(meta))?,
        };
        // The file there now, stamped before the appends' lock: only the store's own writes
        // change it meanwhile, and a stamp of a file the store wrote is harmless (the replay
        // compares such a file's `journalLsn`, never its stamp).
        let saw = super::open_helpers::saw_file(&dir);
        let fields = raw_fields(&image)?;
        let hashes = field_hashes(&fields);
        let digest = image_digest(&fields, &hashes);
        let mut order = self.order.lock_or_recover();
        drop(self.local.writable()?);
        // Reserved before the folder is made: a refused save makes nothing, and the record is
        // taken once it is (log appends of other chats fill the queue meanwhile, off this lock).
        let room = self
            .journal
            .reserve(meta_payload_len(&meta.id, saw, &image))
            .map_err(JournalStore::journal_error)?;
        let made = folder_id(&dir)?.is_none();
        if made {
            crate::config::private_state_dir(&dir)?;
        }
        let Some(folder) = folder_id(&dir)? else {
            anyhow::bail!("the folder of chat {} is gone", meta.id);
        };
        // A folder made now holds no `session.json`.
        let saw = if made { None } else { saw };
        let kept = keep == ShowAfter::Written && !made;
        let shown = if kept { &self.kept } else { &self.acked };
        // Only the fields that changed since this chat's previous record ([module docs](self)).
        let base = order.images.get(&meta.id).filter(|last| last.base_for(folder, saw));
        let patch = match base {
            Some(last) => patch_body(&fields, &hashes, last)?.map(|body| (last.lsn, body)),
            None => None,
        };
        if let Some(last) = base
            && patch.is_none()
            && saw == last.saw
        {
            // Nothing changed: no record. A reply that waits for this save waits for the record
            // that holds this image; the overlay keeps the fields no image holds.
            shown.fetch_max(last.lsn, std::sync::atomic::Ordering::SeqCst);
            if let Some(pending) = order.metas.get_mut(&meta.id)
                && pending.folder == folder
            {
                pending.meta = meta.clone();
            }
            return Ok(digest);
        }
        let (kind, payload) = match (base, patch) {
            (Some(last), Some((base_lsn, body)))
                if !last.whole_next && body.len().saturating_add(8) < image.len() =>
            {
                let mut part = Vec::with_capacity(body.len().saturating_add(8));
                part.extend_from_slice(&base_lsn.to_le_bytes());
                part.extend_from_slice(&body);
                (KIND_META_PATCH, encode_meta(&meta.id, folder, saw, &part))
            }
            _ => (KIND_META, encode_meta(&meta.id, folder, saw, &image)),
        };
        meta_parts::note_written(payload.len());
        // A kept record is a `Stream` record synced in the journal's idle time, so the next acked
        // change (a prompt) does not sync a burst of drafts in its own turn.
        let append = || {
            if kept {
                room.append_kept(kind, &payload)
            } else {
                room.append(kind, Class::Ack, &payload)
            }
            .map_err(JournalStore::journal_error)
        };
        // A new folder's record is held back from the gate until the folder's entry is synced.
        let lsn = if made { self.new_folders.append_made(append)? } else { append()? };
        shown.fetch_max(lsn, std::sync::atomic::Ordering::SeqCst);
        order.applied = order.applied.max(lsn);
        order.bytes = order.bytes.saturating_add(u64::try_from(payload.len()).unwrap_or(u64::MAX));
        let pending_parts = parts.clone().map_or(PendingParts::RetryWrite, PendingParts::Written);
        order.metas.insert(
            meta.id.clone(),
            Pending { lsn, meta: meta.clone(), folder, parts: pending_parts, evicted: false },
        );
        let (names, hashes) = shape(&fields, &hashes, order.images.get(&meta.id));
        order.images.insert(
            meta.id.clone(),
            LastImage { lsn, folder, names, hashes, saw, whole_next: false },
        );
        let full = order.bytes > CHECKPOINT_BYTES && !order.frozen;
        drop(order);
        if parts.is_none() {
            match self.local.parts.write(&dir, meta) {
                Ok(fp) => {
                    if let Some(pending) = self.order.lock_or_recover().metas.get_mut(&meta.id)
                        && pending.lsn == lsn
                    {
                        pending.parts = PendingParts::Written(fp);
                    }
                }
                Err(error) => {
                    // Its record holds no parts: the next save, or the checkpoint's write of this
                    // image (`ensure`), writes them.
                    self.local.parts.forget(&meta.id);
                    tracing::warn!(session = %meta.id, "write the chat's metadata parts: {error}");
                }
            }
        }
        if full {
            self.want_checkpoint();
        }
        self.touched();
        Ok(digest)
    }

    /// The digest `save_meta` returns for `meta`: its image as a save makes it, hashed the same
    /// way. Only the shutdown's compare of a chat asks (`hub/meta_save.rs`).
    pub(in crate::store::journal_store) fn meta_digest(
        &self,
        meta: &SessionMeta,
    ) -> Result<MetaDigest> {
        let image = meta_parts::to_vec(meta, &self.local.parts.fingerprint(meta))?;
        let fields = raw_fields(&image)?;
        Ok(image_digest(&fields, &field_hashes(&fields)))
    }

    /// The overlay's image of `id`, when its `session.json` does not hold it yet and its folder
    /// is still the one it was saved for.
    pub(in crate::store::journal_store) fn pending_meta(&self, id: &str) -> Option<SessionMeta> {
        let pending = self.order.lock_or_recover().metas.get(id).cloned()?;
        let here = folder_id(&self.local.dir(id)).ok().flatten();
        (here == Some(pending.folder)).then_some(pending.meta)
    }

    /// `Store::list` with the journal: the folders' listing with the overlay's images over it.
    /// The overlay is read first and the files after, with no lock across the two: a checkpoint
    /// writes a file before it drops the file's overlay entry, so either read has the newest
    /// image.
    pub(in crate::store::journal_store) fn list_metas(&self) -> Result<Vec<SessionMeta>> {
        let pending: Vec<Pending> = self.order.lock_or_recover().metas.values().cloned().collect();
        let mut listed = Store::list(&self.local)?;
        let mut at: HashMap<String, usize> =
            listed.iter().enumerate().map(|(index, meta)| (meta.id.clone(), index)).collect();
        for pending in pending {
            let here = folder_id(&self.local.dir(&pending.meta.id)).ok().flatten();
            if here != Some(pending.folder) {
                continue;
            }
            match at.get(&pending.meta.id) {
                Some(&index) => {
                    if let Some(slot) = listed.get_mut(index) {
                        *slot = pending.meta;
                    }
                }
                None => {
                    at.insert(pending.meta.id.clone(), listed.len());
                    listed.push(pending.meta);
                }
            }
        }
        Ok(listed)
    }

    /// Writes `id`'s overlay image to its `session.json` now, once its record is durable: for
    /// `session_dir` and `flush_session`, which hand the folder to code that reads or moves its
    /// files ([module docs](self)). Nothing to do without one.
    pub(in crate::store::journal_store) fn settle_meta(&self, id: &str) -> Result<()> {
        let Some(pending) = self.order.lock_or_recover().metas.get(id).cloned() else {
            return Ok(());
        };
        #[cfg(test)]
        hold_settle(id);
        // Durable first (E13: an image names only lines the journal holds). The journal syncs in
        // write order (macOS `F_BARRIERFSYNC`, a barrier on the drive), and so does the image,
        // after the record's sync: a power loss that keeps the image keeps the record, so an
        // image never holds a `journalLsn` the journal lost (review of #35483, refuted item). A
        // sync of `session.json` that orders nothing must first wait for
        // `Journal::full_durable_lsn`.
        self.journal
            .wait_durable(pending.lsn, SEAL_WAIT)
            .map_err(|error| anyhow::anyhow!("the event journal: {error}"))?;
        self.write_through(id, &pending)
    }

    /// The checkpoint's part: each image the overlay held when the checkpoint read its LSN (all
    /// durable by now) to its `session.json`.
    pub(in crate::store::journal_store) fn project_metas(
        &self,
        metas: BTreeMap<String, Pending>,
    ) -> Result<()> {
        for (id, pending) in metas {
            // The seal began: the images stay in the journal for the next daemon's open, and
            // this checkpoint writes no LSN past them (`checkpoint::SealCut`).
            if self.sealing.load(std::sync::atomic::Ordering::SeqCst) {
                return Err(anyhow::Error::new(super::checkpoint::SealCut));
            }
            self.write_through(&id, &pending)?;
        }
        Ok(())
    }

    /// Writes `pending` (a durable image of chat `id`) to its folder's `session.json` and drops
    /// it from the overlay unless a newer one came. A folder that is gone or replaced is never
    /// made or written: the image goes aside. A chat deleted since (no overlay entry) is passed.
    /// A file that holds this image or a newer one is not written again (F2 of the review of
    /// #35483: a settle that read its image before a checkpoint wrote a newer one). A failed sync
    /// freezes the checkpoint, as a failed log sync does (F3).
    fn write_through(&self, id: &str, pending: &Pending) -> Result<()> {
        // Against a delete's removal of the folder (`Store::delete` drops the entry first), and
        // against the seal (`Inner::last_checkpoint`).
        let _folder = self.folders.lock_or_recover();
        let current = {
            let order = self.order.lock_or_recover();
            // Sealed: the home is the next daemon's, whose open applies the journaled image.
            if order.sealed {
                return Ok(());
            }
            order.metas.get(id).map(|now| now.folder)
        };
        // Deleted since, or deleted and made again in another folder: nothing of this image.
        if current != Some(pending.folder) {
            return Ok(());
        }
        let dir = self.local.dir(id);
        let here = folder_id(&dir).with_context(|| format!("stat {}", dir.display()))?;
        if here == Some(pending.folder) {
            let held = matches!(
                session_file(&dir, self.journal.journal_id()),
                Ok(SessionFile::Journaled(lsn)) if lsn >= pending.lsn
            );
            if !held {
                let parts = match &pending.parts {
                    PendingParts::Written(fp) => fp.clone(),
                    PendingParts::RetryWrite => self
                        .local
                        .parts
                        .ensure_if_missing(&dir, &pending.meta)
                        .with_context(|| format!("write the metadata parts of {id}"))?,
                    PendingParts::UnsplitReplay => {
                        if self
                            .order
                            .lock_or_recover()
                            .metas
                            .get(id)
                            .is_some_and(|now| now.lsn != pending.lsn)
                        {
                            return Ok(());
                        }
                        self.local
                            .parts
                            .ensure(&dir, &pending.meta)
                            .with_context(|| format!("write the metadata parts of {id}"))?
                    }
                };
                // Counted, the checkpoint's own write too: a failed sync freezes the store (F3),
                // and a checkpoint under way never writes an LSN past it.
                self.counted_sync("a chat's metadata failed to sync", || {
                    write_session_json(
                        &dir,
                        &pending.meta,
                        &parts,
                        pending.lsn,
                        self.journal.journal_id(),
                    )
                })
                .with_context(|| format!("write the metadata of {id}"))?;
                // A save that sees this file and changes nothing journals nothing (the file
                // holds this chain's image); one that changes something journals a whole image,
                // so no patch's base is this file ([module docs](self)).
                let stamp = super::open_helpers::saw_file(&dir);
                let mut order = self.order.lock_or_recover();
                if let Some(last) = order.images.get_mut(id)
                    && last.folder == pending.folder
                {
                    if stamp.is_some() {
                        last.saw = stamp;
                    }
                    last.whole_next = true;
                }
            }
        } else {
            let image = serde_json::to_vec(&pending.meta)?;
            // Counted as the image's write is: a failed sync of the kept file or its folder
            // freezes the store, so no checkpoint retires the image's record (#35905).
            let kept = self.counted_sync("a kept-aside chat's metadata failed to sync", || {
                self.keep_aside_meta(id, pending.lsn, &image)
            })?;
            tracing::warn!(session = %id, kept = %kept.display(), "the chat's folder was removed or replaced outside the store: its metadata is kept aside");
            // The folder's `session.json` never got this image, and the folder may come back
            // (a failed transfer renames it back, same identity): no patch may name this record
            // as its base, so the chat's next change journals a whole image.
            if let Some(last) = self.order.lock_or_recover().images.get_mut(id) {
                last.whole_next = true;
            }
        }
        let mut order = self.order.lock_or_recover();
        if order.metas.get(id).is_some_and(|now| now.lsn == pending.lsn)
            && order.metas.remove(id).is_some_and(|p| p.evicted)
        {
            order.images.remove(id);
            drop(order);
            self.local.parts.forget(id);
        }
        Ok(())
    }

    /// The replay's part: each chat's newest image into the overlay (the checkpoint, on its own
    /// thread, writes it to `session.json`: no sync per replayed chat before the daemon serves)
    /// when its folder is the one the image was saved for and the file holds an older image the
    /// journal wrote, a file one of its records saw, or none. The image goes aside when the
    /// folder is gone (removed: never made again, [module docs](self)) or replaced, or when its
    /// `session.json` moved on without the journal (F1 of the review of #35483).
    pub(in crate::store::journal_store) fn apply_metas(
        &self,
        metas: BTreeMap<String, Replayed>,
    ) -> Result<()> {
        let journal = self.journal.journal_id();
        for (chat, replayed) in metas {
            let dir = self.local.dir(&chat);
            // Its `session.json` holds this image or a newer one already (the checkpoint wrote it
            // after this record): nothing to do. Asked first, from the file's two journal keys,
            // and not after rebuilding the image, parsing it and reading its parts file: a clean
            // restart of a 525-chat home replays every chat's metadata record, and that work per
            // chat was 54 ms of its store open idle and 660 ms under load (#67999).
            if folder_id(&dir).ok().flatten() == Some(replayed.folder)
                && matches!(
                    session_file(&dir, journal),
                    Ok(SessionFile::Journaled(lsn)) if lsn >= replayed.lsn
                )
            {
                continue;
            }
            let image = match &replayed.image {
                Image::Whole(image) => image.clone(),
                Image::Chain { base, patches } => {
                    let here = folder_id(&dir).ok().flatten();
                    let held = (here == Some(replayed.folder))
                        .then(|| {
                            super::open_helpers::journaled_image(&dir, self.journal.journal_id())
                        })
                        .flatten();
                    match held {
                        // The file holds the newest image already.
                        Some((lsn, _)) if lsn >= replayed.lsn => continue,
                        // The file holds the chain's base or a newer image of it: the patches
                        // after it, over it.
                        Some((lsn, image)) if lsn >= *base => {
                            let rebuilt = patches
                                .iter()
                                .filter(|(at, _)| *at > lsn)
                                .try_fold(image, |image, (_, body)| apply_patch(&image, body));
                            match rebuilt {
                                Ok(image) => image,
                                Err(why) => {
                                    let kept = self.keep_aside_image(
                                        &chat,
                                        replayed.lsn,
                                        &replayed.image,
                                    )?;
                                    tracing::error!(session = %chat, kept = %kept.display(), "journaled metadata changes of a chat do not apply: {why}");
                                    continue;
                                }
                            }
                        }
                        _ => {
                            let kept =
                                self.keep_aside_image(&chat, replayed.lsn, &replayed.image)?;
                            tracing::error!(session = %chat, kept = %kept.display(), "journaled metadata changes of a chat not written again: its session.json does not hold the image they change (its folder or file changed without this journal since)");
                            continue;
                        }
                    }
                }
                Image::Broken { why, .. } => {
                    let kept = self.keep_aside_image(&chat, replayed.lsn, &replayed.image)?;
                    tracing::error!(session = %chat, kept = %kept.display(), "journaled metadata changes of a chat do not read: {why}");
                    continue;
                }
            };
            let (meta, merged_parts): (SessionMeta, Option<String>) = match serde_json::from_slice(
                &image,
            ) {
                Ok(mut meta) => {
                    // A split image's large fields are in its folder's parts file.
                    let merged = self.local.parts.merge(&dir, &image, &mut meta);
                    (meta, merged)
                }
                Err(error) => {
                    let kept = self.keep_aside_meta(&chat, replayed.lsn, &image)?;
                    tracing::error!(session = %chat, kept = %kept.display(), "a journaled metadata image does not read: {error}");
                    continue;
                }
            };
            let why = match folder_id(&dir) {
                Ok(Some(here)) if here == replayed.folder => {
                    match session_file(&dir, self.journal.journal_id()) {
                        Ok(SessionFile::Journaled(lsn)) if lsn >= replayed.lsn => continue,
                        Ok(SessionFile::Journaled(_) | SessionFile::Missing) => None,
                        Ok(SessionFile::Plain(stamp)) if replayed.saw.contains(&stamp) => None,
                        Ok(SessionFile::Plain(_)) => Some(
                            "its session.json changed without this journal since (an older build, or another journal)",
                        ),
                        Err(_) => Some("its session.json does not read"),
                    }
                }
                Ok(Some(_)) => Some("its folder was replaced since"),
                Ok(None) => Some("its folder is gone"),
                Err(_) => Some("its folder does not read"),
            };
            if let Some(why) = why {
                let kept = self.keep_aside_meta(&chat, replayed.lsn, &image)?;
                tracing::error!(session = %chat, kept = %kept.display(), "journaled metadata of a chat not written again: {why}");
                continue;
            }
            let parts = merged_parts.map_or(PendingParts::UnsplitReplay, PendingParts::Written);
            self.order.lock_or_recover().metas.insert(
                chat,
                Pending { lsn: replayed.lsn, meta, folder: replayed.folder, parts, evicted: false },
            );
        }
        Ok(())
    }
}
