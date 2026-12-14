//! A frontend projection a newer build wrote is kept on a rollback.
//!
//! Every frontend reads a projection of another `schema_version` as empty
//! (the Swift stores, `hidden_doc`, `trail`, `window_docks`), so after a
//! rollback an older build's next save would write its empty document over
//! what the newer build kept. The daemon refuses that write instead (RFD
//! persisted-format-migrations, `downgrade = "refuses"`; ask-a2bdf9afb5).

use anyhow::Context as _;
use rusqlite::{Connection, OptionalExtension, params};

/// The stored projection's revision (0 when there is none); fails when it has
/// a higher schema than `schema_version`.
pub(super) fn writable_revision(
    db: &Connection,
    frontend: &str,
    scope: &str,
    subject_key: &str,
    schema_version: u32,
) -> anyhow::Result<u64> {
    let stored: Option<(i64, i64)> = db
        .query_row(
            "SELECT projection_revision, schema_version FROM frontend_projections
             WHERE frontend = ?1 AND scope = ?2 AND subject_key = ?3",
            params![frontend, scope, subject_key],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()?;
    if let Some((_, stored)) = stored
        && stored > i64::from(schema_version)
    {
        anyhow::bail!(
            "frontend projection {frontend}/{scope}/{subject_key} has schema {stored}, newer than \
             this build's {schema_version}: a newer build wrote it, so it is kept as it is"
        );
    }
    stored
        .map(|(revision, _)| u64::try_from(revision))
        .transpose()
        .context("projection revision is negative")
        .map(Option::unwrap_or_default)
}
