use super::*;

impl ConversationStore {
    /// `begin`: validates the declared file for `actor`, a participant of
    /// `conversation`. A hash the conversation already holds adds the
    /// caller as an uploader and needs no bytes.
    pub fn attachment_begin(
        &mut self,
        client: u64,
        actor: &str,
        conversation: &str,
        declaration: &UploadDeclaration,
    ) -> anyhow::Result<BeginReply> {
        require_participant(&self.connection, conversation, actor)?;
        let (record, pieces) = declared_record(declaration)?;
        let now = Instant::now();
        self.attachments.expire_uploads(now);
        self.sweep_unreferenced()?;
        if let Some(row) = load_record(&self.connection, conversation, &declaration.sha256)? {
            self.add_uploader(conversation, &declaration.sha256, row.uploaders, actor)?;
            return Ok(BeginReply { upload: None, needs: Vec::new(), stored: Some(row.stored) });
        }
        if self.attachments.uploads.len() >= MAX_UPLOADS {
            return Err(refused("too_many_uploads"));
        }
        let needed = pieces.iter().fold(0_u64, |sum, (_, _, bytes)| sum.saturating_add(*bytes));
        self.warn_storage_budget(needed)?;
        let id = self.open_upload(client, actor, conversation, record, pieces, None)?;
        let needs = self
            .attachments
            .uploads
            .get(&id)
            .map(|upload| upload.pieces.iter().map(|piece| piece.piece).collect())
            .unwrap_or_default();
        Ok(BeginReply { upload: Some(id), needs, stored: None })
    }

    /// Opens one upload with a sink per piece (the local owner's, or with
    /// `cloud` a cloud conversation's).
    pub(super) fn open_upload(
        &mut self,
        client: u64,
        actor: &str,
        conversation: &str,
        record: StoredAttachment,
        pieces: DeclaredPieces,
        cloud: Option<serde_json::Value>,
    ) -> anyhow::Result<String> {
        let now = Instant::now();
        let id = new_upload_id()?;
        let mut pending = Vec::with_capacity(pieces.len());
        for (piece, hash, byte_count) in pieces {
            let sink = self.attachments.new_sink(&id, piece)?;
            pending.push(PendingPiece {
                piece,
                hash,
                byte_count,
                received: 0,
                hasher: Sha256::new(),
                sink,
            });
        }
        self.attachments.uploads.insert(
            id.clone(),
            Upload {
                client,
                actor: actor.to_string(),
                conversation: conversation.to_string(),
                record,
                pieces: pending,
                deadline: now.checked_add(UPLOAD_TTL).unwrap_or(now),
                cloud,
            },
        );
        Ok(id)
    }

    /// `chunk`: the next bytes of one piece, at exactly the received offset.
    pub fn attachment_chunk(
        &mut self,
        client: u64,
        upload: &str,
        piece: Piece,
        offset: u64,
        data: &[u8],
    ) -> anyhow::Result<u64> {
        if data.len() > MAX_CHUNK_BYTES {
            return Err(refused("chunk_too_large"));
        }
        let upload = self
            .attachments
            .uploads
            .get_mut(upload)
            .filter(|upload| upload.client == client)
            .ok_or_else(|| refused("unknown_upload"))?;
        let pending = upload
            .pieces
            .iter_mut()
            .find(|pending| pending.piece == piece)
            .ok_or_else(|| refused("unknown_piece"))?;
        if offset != pending.received {
            return Err(refused("bad_offset"));
        }
        let received =
            pending.received.saturating_add(u64::try_from(data.len()).unwrap_or(u64::MAX));
        if received > pending.byte_count {
            return Err(refused("too_large"));
        }
        match &mut pending.sink {
            Sink::File { file, .. } => file.write_all(data)?,
            Sink::Memory(bytes) => bytes.extend_from_slice(data),
        }
        pending.hasher.update(data);
        pending.received = received;
        Ok(received)
    }

    /// `commit`: every piece complete and matching its hash, then the
    /// record (the first record of a hash wins; a later one only adds the
    /// uploader and answers the kept record).
    pub fn attachment_commit(
        &mut self,
        client: u64,
        upload: &str,
    ) -> anyhow::Result<StoredAttachment> {
        let upload = match self.attachments.uploads.remove(upload) {
            Some(found) if found.client == client && found.cloud.is_none() => found,
            Some(other) => {
                // Another connection's upload stays where it was.
                self.attachments.uploads.insert(upload.to_string(), other);
                return Err(refused("unknown_upload"));
            }
            None => return Err(refused("unknown_upload")),
        };
        let complete = upload.pieces.iter().all(|piece| piece.received == piece.byte_count);
        let matches =
            upload.pieces.iter().all(|piece| hex_digest(piece.hasher.clone()) == piece.hash);
        if !complete || !matches {
            let reason = if complete { "hash_mismatch" } else { "incomplete" };
            Attachments::drop_upload(upload);
            return Err(refused(reason));
        }
        let Upload { actor, conversation, record, pieces, .. } = upload;
        if let Some(row) = load_record(&self.connection, &conversation, &record.hash)? {
            for piece in pieces {
                Attachments::drop_upload_piece(piece);
            }
            self.add_uploader(&conversation, &record.hash, row.uploaders, &actor)?;
            return Ok(row.stored);
        }
        for piece in pieces {
            self.attachments.store_piece(piece)?;
        }
        let (variant, derived) = match (&record.poster, &record.preview) {
            (Some(poster), _) => (Some("poster"), Some(poster)),
            (None, Some(preview)) => (Some("preview"), Some(preview)),
            (None, None) => (None, None),
        };
        let now_ms = crate::sqlite_open::unix_epoch_ms()?;
        self.connection.execute(
            "INSERT INTO attachment_record(conversation, hash, mime_type, byte_count,
                 derived_variant, derived_hash, derived_mime_type, derived_byte_count,
                 uploaders_json, created_at_ms)
             VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
            params![
                conversation,
                record.hash,
                record.mime_type,
                i64::try_from(record.byte_count)?,
                variant,
                derived.map(|image| image.hash.clone()),
                derived.map(|image| image.mime_type.clone()),
                derived.map(|image| i64::try_from(image.byte_count)).transpose()?,
                serde_json::to_string(&[actor])?,
                i64::try_from(now_ms)?,
            ],
        )?;
        Ok(record)
    }

    /// `cancel`: drops the caller's upload and its partial bytes.
    pub fn attachment_cancel(&mut self, client: u64, upload: &str) -> anyhow::Result<()> {
        let owned = self.attachments.uploads.get(upload).is_some_and(|u| u.client == client);
        if owned && let Some(upload) = self.attachments.uploads.remove(upload) {
            Attachments::drop_upload(upload);
        }
        Ok(())
    }

    /// Up to `length` bytes of `variant` of `hash` from `offset`, for a
    /// participant that may use the record.
    pub fn attachment_read(
        &self,
        actor: &str,
        conversation: &str,
        hash: &str,
        piece: Piece,
        offset: u64,
        length: usize,
    ) -> anyhow::Result<ReadReply> {
        require_participant(&self.connection, conversation, actor)?;
        let record = usable_record(&self.connection, conversation, hash, actor)?
            .ok_or_else(|| refused(Reject::UnknownAttachment.code()))?;
        let (hash, mime_type, byte_count) = match piece.variant() {
            None => (record.hash, record.mime_type, record.byte_count),
            Some(variant) => {
                let image = match variant {
                    DerivedVariant::Poster => record.poster,
                    DerivedVariant::Preview => record.preview,
                };
                let image = image.ok_or_else(|| {
                    refused(match variant {
                        DerivedVariant::Poster => "no_poster",
                        DerivedVariant::Preview => "no_preview",
                    })
                })?;
                (image.hash, image.mime_type, image.byte_count)
            }
        };
        if offset > byte_count {
            return Err(refused("bad_offset"));
        }
        let length = length.min(MAX_CHUNK_BYTES);
        let data = self.attachments.read_blob(&hash, offset, length)?;
        let eof =
            offset.saturating_add(u64::try_from(data.len()).unwrap_or(u64::MAX)) >= byte_count;
        Ok(ReadReply { hash, mime_type, byte_count, offset, data, eof })
    }

    /// Ends the uploads of a closed connection.
    pub fn attachments_client_closed(&mut self, client: u64) {
        self.attachments.client_closed(client);
    }

    pub(super) fn add_uploader(
        &self,
        conversation: &str,
        hash: &str,
        mut uploaders: Vec<String>,
        actor: &str,
    ) -> anyhow::Result<()> {
        if uploaders.iter().any(|uploader| uploader == actor) {
            return Ok(());
        }
        uploaders.push(actor.to_string());
        self.connection.execute(
            "UPDATE attachment_record SET uploaders_json = ?3 WHERE conversation = ?1 AND hash = ?2",
            params![conversation, hash, serde_json::to_string(&uploaders)?],
        )?;
        Ok(())
    }

    /// Drops records nothing references after the grace period, then the
    /// bytes no record names any more. Bounded per call.
    pub(super) fn sweep_unreferenced(&mut self) -> anyhow::Result<()> {
        let cutoff = crate::sqlite_open::unix_epoch_ms()?.saturating_sub(UNREFERENCED_GRACE_MS);
        let mut statement = self.connection.prepare(
            "SELECT conversation, hash, derived_hash FROM attachment_record AS record
             WHERE created_at_ms < ?1 AND NOT EXISTS (
               SELECT 1 FROM attachment_ref AS ref
               WHERE ref.conversation = record.conversation AND ref.hash = record.hash)
             LIMIT ?2",
        )?;
        let stale = statement
            .query_map(params![i64::try_from(cutoff)?, SWEEP_BATCH], |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    row.get::<_, String>(1)?,
                    row.get::<_, Option<String>>(2)?,
                ))
            })?
            .collect::<Result<Vec<_>, _>>()?;
        drop(statement);
        for (conversation, hash, derived) in stale {
            self.drop_record(&conversation, &hash, derived)?;
        }
        Ok(())
    }

    /// Deletes one record, then the bytes no record names any more.
    pub(super) fn drop_record(
        &mut self,
        conversation: &str,
        hash: &str,
        derived: Option<String>,
    ) -> anyhow::Result<()> {
        self.connection.execute(
            "DELETE FROM attachment_record WHERE conversation = ?1 AND hash = ?2",
            params![conversation, hash],
        )?;
        for blob in std::iter::once(hash.to_string()).chain(derived) {
            let named: bool = self.connection.query_row(
                "SELECT EXISTS(SELECT 1 FROM attachment_record WHERE hash = ?1)
                     OR EXISTS(SELECT 1 FROM attachment_record WHERE derived_hash = ?1)",
                params![blob],
                |row| row.get(0),
            )?;
            if !named {
                self.attachments.remove_blob(&blob);
            }
        }
        Ok(())
    }

    /// Bytes the records name (each hash once) plus the uploads in flight.
    pub(super) fn used_bytes(&self) -> anyhow::Result<u64> {
        let stored: i64 = self.connection.query_row(
            "SELECT COALESCE(SUM(n), 0) FROM (
               SELECT hash AS h, MAX(byte_count) AS n FROM attachment_record GROUP BY hash
               UNION
               SELECT derived_hash, MAX(derived_byte_count) FROM attachment_record
               WHERE derived_hash IS NOT NULL GROUP BY derived_hash)",
            [],
            |row| row.get(0),
        )?;
        let in_flight: u64 = self
            .attachments
            .uploads
            .values()
            // A cloud upload's bytes leave at its commit; they never take local room.
            .filter(|upload| upload.cloud.is_none())
            .flat_map(|upload| upload.pieces.iter().map(|piece| piece.byte_count))
            .fold(0_u64, u64::saturating_add);
        Ok(u64::try_from(stored).unwrap_or(0).saturating_add(in_flight))
    }

    /// Warn after the normal grace-period sweep. A local disk budget is not a
    /// file-size limit, and a fresh unsent attachment may still be in a composer.
    /// Filesystem write/sync failures remain errors on the upload that encounters them.
    pub(super) fn warn_storage_budget(&self, needed: u64) -> anyhow::Result<()> {
        let projected = self.used_bytes()?.saturating_add(needed);
        if projected > self.attachments.storage_budget {
            eprintln!(
                "cmux-tui: attachment storage exceeds advisory budget ({} bytes, budget {}); retaining live and recent attachments",
                projected, self.attachments.storage_budget
            );
        }
        Ok(())
    }
}
