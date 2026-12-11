//! Durable OSC 7577 state (docs/program-resume.md, "Records"): the token of
//! each terminal's current pty and the resume records its programs reported.
//!
//! Both tables are additive with no foreign key, like `terminal_resume_command`,
//! so the schema version does not change and an older binary ignores them.
//! Every change is its own registry commit: in the WAL when it returns, so a
//! crash, kill or restart keeps it. A record goes when its program clears it,
//! a report of its owner is rejected, its owner exits on its own, its
//! terminal is closed, or a resume of it was started and nothing reported
//! after it (`state = 'resuming'` at the next restore).

use rusqlite::{OptionalExtension, Transaction, params};

use super::{WorkspaceRegistry, validate_terminal_identity};

pub(super) fn create_program_resume_schema(transaction: &Transaction<'_>) -> anyhow::Result<()> {
    transaction.execute_batch(
        "CREATE TABLE IF NOT EXISTS terminal_program_resume_token (
           public_id TEXT PRIMARY KEY NOT NULL,
           token TEXT NOT NULL,
           created_at_ms INTEGER NOT NULL,
           first_pid INTEGER,
           first_start INTEGER
         );
         CREATE TABLE IF NOT EXISTS terminal_program_resume (
           terminal_id TEXT NOT NULL,
           owner_pid INTEGER NOT NULL,
           owner_start INTEGER,
           owner_ppid INTEGER,
           argv_json TEXT NOT NULL,
           cwd TEXT,
           cwd_from_key INTEGER NOT NULL,
           accepted_at_ms INTEGER NOT NULL,
           last_time INTEGER NOT NULL,
           exited_at_ms INTEGER,
           state TEXT NOT NULL,
           PRIMARY KEY (terminal_id, owner_pid)
         );",
    )?;
    Ok(())
}

/// One kept record.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProgramResumeRecord {
    pub terminal_id: String,
    pub owner_pid: u32,
    /// The owner's start (`process_resources::process_start`) at acceptance:
    /// a later process under the same pid is another owner.
    pub owner_start: Option<u64>,
    /// The nearest process above the owner that owned a record of this
    /// terminal when its report was accepted (or reported later), else its
    /// parent: the restore rule's ancestor (`program_resume_candidate`).
    pub owner_ppid: Option<u32>,
    pub argv: Vec<String>,
    pub cwd: Option<String>,
    /// The cwd came from the report's `cwd` key: a gone directory is not
    /// resumed.
    pub cwd_from_key: bool,
    pub accepted_at_ms: u64,
    /// The report's own `time` (seconds), for the ordering rule.
    pub last_time: u64,
    /// When the daemon saw the owner gone.
    pub exited_at_ms: Option<u64>,
    /// `active` or `resuming`.
    pub state: String,
}

impl ProgramResumeRecord {
    pub fn to_json(&self) -> serde_json::Value {
        serde_json::json!({
            "terminal_id": self.terminal_id,
            "owner_pid": self.owner_pid,
            "argv": self.argv,
            "cwd": self.cwd,
            "cwd_from_key": self.cwd_from_key,
            "accepted_at_ms": self.accepted_at_ms,
            "exited_at_ms": self.exited_at_ms,
            "state": self.state,
        })
    }
}

fn read_record(row: &rusqlite::Row<'_>) -> rusqlite::Result<ProgramResumeRecord> {
    let argv_json: String = row.get(4)?;
    Ok(ProgramResumeRecord {
        terminal_id: row.get(0)?,
        owner_pid: row.get(1)?,
        owner_start: row.get::<_, Option<i64>>(2)?.and_then(|v| u64::try_from(v).ok()),
        owner_ppid: row.get(3)?,
        argv: serde_json::from_str(&argv_json).unwrap_or_default(),
        cwd: row.get(5)?,
        cwd_from_key: row.get(6)?,
        accepted_at_ms: row.get::<_, i64>(7).map(|v| u64::try_from(v).unwrap_or_default())?,
        last_time: row.get::<_, i64>(8).map(|v| u64::try_from(v).unwrap_or_default())?,
        exited_at_ms: row.get::<_, Option<i64>>(9)?.and_then(|v| u64::try_from(v).ok()),
        state: row.get(10)?,
    })
}

const COLUMNS: &str = "terminal_id, owner_pid, owner_start, owner_ppid, argv_json, cwd, \
                       cwd_from_key, accepted_at_ms, last_time, exited_at_ms, state";

fn as_i64(value: u64) -> i64 {
    i64::try_from(value).unwrap_or(i64::MAX)
}

impl WorkspaceRegistry {
    /// Keep `token` as the token of the current pty of the terminal whose
    /// public id is `public_id`.
    pub fn set_program_resume_token(
        &mut self,
        public_id: &str,
        token: &str,
        now_ms: u64,
    ) -> anyhow::Result<()> {
        anyhow::ensure!(!public_id.is_empty() && public_id.len() <= 128, "bad terminal public id");
        self.connection.get().execute(
            "INSERT INTO terminal_program_resume_token(public_id, token, created_at_ms)
             VALUES(?1, ?2, ?3)
             ON CONFLICT(public_id) DO UPDATE SET
               token = excluded.token, created_at_ms = excluded.created_at_ms,
               first_pid = NULL, first_start = NULL",
            params![public_id, token, as_i64(now_ms)],
        )?;
        Ok(())
    }

    /// The token of the current pty of terminal `public_id`, if it has one.
    pub fn program_resume_token(&self, public_id: &str) -> anyhow::Result<Option<String>> {
        Ok(self
            .connection
            .get()
            .query_row(
                "SELECT token FROM terminal_program_resume_token WHERE public_id = ?1",
                [public_id],
                |row| row.get::<_, String>(0),
            )
            .optional()?)
    }

    /// Keep the first process of terminal `public_id`'s current pty (its
    /// pid and start), for a daemon that adopts the pane without it.
    pub fn set_program_resume_first(
        &mut self,
        public_id: &str,
        pid: u32,
        start: Option<u64>,
    ) -> anyhow::Result<()> {
        self.connection.get().execute(
            "UPDATE terminal_program_resume_token SET first_pid = ?2, first_start = ?3
             WHERE public_id = ?1",
            params![public_id, pid, start.map(as_i64)],
        )?;
        Ok(())
    }

    /// The kept first process of terminal `public_id`'s pty: pid and start.
    pub fn program_resume_first(
        &self,
        public_id: &str,
    ) -> anyhow::Result<Option<(u32, Option<u64>)>> {
        Ok(self
            .connection
            .get()
            .query_row(
                "SELECT first_pid, first_start FROM terminal_program_resume_token
                 WHERE public_id = ?1 AND first_pid IS NOT NULL",
                [public_id],
                |row| {
                    Ok((
                        row.get::<_, u32>(0)?,
                        row.get::<_, Option<i64>>(1)?.and_then(|v| u64::try_from(v).ok()),
                    ))
                },
            )
            .optional()?)
    }

    /// Insert or replace the record of `record.owner_pid` on its terminal.
    /// An accepted report also ends every `resuming` record of the terminal:
    /// a program reported after the resume started.
    pub fn put_program_resume(&mut self, record: &ProgramResumeRecord) -> anyhow::Result<()> {
        validate_terminal_identity("terminal id", &record.terminal_id)?;
        let db = self.connection.get();
        let tx = db.unchecked_transaction()?;
        tx.execute(
            "DELETE FROM terminal_program_resume WHERE terminal_id = ?1 AND state = 'resuming'",
            [&record.terminal_id],
        )?;
        tx.execute(
            &format!(
                "INSERT OR REPLACE INTO terminal_program_resume({COLUMNS})
                 VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)"
            ),
            params![
                record.terminal_id,
                record.owner_pid,
                record.owner_start.map(as_i64),
                record.owner_ppid,
                serde_json::to_string(&record.argv)?,
                record.cwd,
                record.cwd_from_key,
                as_i64(record.accepted_at_ms),
                as_i64(record.last_time),
                record.exited_at_ms.map(as_i64),
                record.state,
            ],
        )?;
        tx.commit()?;
        Ok(())
    }

    /// Remove the record of `owner_pid` on `terminal_id` (a `clear`, a
    /// rejected report). A verified report also ends `resuming` records.
    pub fn remove_program_resume_owner(
        &mut self,
        terminal_id: &str,
        owner_pid: u32,
    ) -> anyhow::Result<usize> {
        validate_terminal_identity("terminal id", terminal_id)?;
        Ok(self.connection.get().execute(
            "DELETE FROM terminal_program_resume
             WHERE terminal_id = ?1 AND (owner_pid = ?2 OR state = 'resuming')",
            params![terminal_id, owner_pid],
        )?)
    }

    /// Records of one terminal, or of every terminal with `None`.
    pub fn program_resume_records(
        &self,
        terminal_id: Option<&str>,
    ) -> anyhow::Result<Vec<ProgramResumeRecord>> {
        let db = self.connection.get();
        let records = match terminal_id {
            Some(terminal_id) => {
                validate_terminal_identity("terminal id", terminal_id)?;
                let mut statement = db.prepare(&format!(
                    "SELECT {COLUMNS} FROM terminal_program_resume WHERE terminal_id = ?1
                     AND terminal_id IN (
                       SELECT terminal_id FROM terminal_hosts WHERE lifecycle != 'tombstoned')
                     ORDER BY accepted_at_ms"
                ))?;
                statement.query_map([terminal_id], read_record)?.collect::<Result<Vec<_>, _>>()?
            }
            None => {
                let mut statement = db.prepare(&format!(
                    "SELECT {COLUMNS} FROM terminal_program_resume WHERE 1 = 1
                     AND terminal_id IN (
                       SELECT terminal_id FROM terminal_hosts WHERE lifecycle != 'tombstoned')
                     ORDER BY terminal_id, accepted_at_ms"
                ))?;
                statement.query_map([], read_record)?.collect::<Result<Vec<_>, _>>()?
            }
        };
        Ok(records)
    }

    /// Note that the owner of a record was seen gone at `now_ms` (kept for
    /// the grace), unless it was already noted.
    pub fn stamp_program_resume_exit(
        &mut self,
        terminal_id: &str,
        owner_pid: u32,
        now_ms: u64,
    ) -> anyhow::Result<()> {
        self.connection.get().execute(
            "UPDATE terminal_program_resume SET exited_at_ms = ?3
             WHERE terminal_id = ?1 AND owner_pid = ?2 AND exited_at_ms IS NULL",
            params![terminal_id, owner_pid, as_i64(now_ms)],
        )?;
        Ok(())
    }

    /// Mark a record as being resumed now.
    pub fn mark_program_resume_resuming(
        &mut self,
        terminal_id: &str,
        owner_pid: u32,
    ) -> anyhow::Result<()> {
        self.connection.get().execute(
            "UPDATE terminal_program_resume SET state = 'resuming'
             WHERE terminal_id = ?1 AND owner_pid = ?2",
            params![terminal_id, owner_pid],
        )?;
        Ok(())
    }

    /// Remove the given records (owners gone past the grace, failed resumes).
    pub fn drop_program_resume_records(
        &mut self,
        terminal_id: &str,
        owners: &[u32],
    ) -> anyhow::Result<()> {
        let db = self.connection.get();
        let tx = db.unchecked_transaction()?;
        for owner in owners {
            tx.execute(
                "DELETE FROM terminal_program_resume WHERE terminal_id = ?1 AND owner_pid = ?2",
                params![terminal_id, owner],
            )?;
        }
        tx.commit()?;
        Ok(())
    }

    /// Delete records whose terminal is tombstoned or no longer registered
    /// (a closed tab or pane), and tokens of a tombstoned terminal or of a
    /// launch older than a day that never registered. Returns the record
    /// rows removed.
    pub fn prune_program_resume(&mut self, now_ms: u64) -> anyhow::Result<usize> {
        let db = self.connection.get();
        let removed = db.execute(
            "DELETE FROM terminal_program_resume
             WHERE terminal_id NOT IN (
               SELECT terminal_id FROM terminal_hosts WHERE lifecycle != 'tombstoned'
             )",
            [],
        )?;
        db.execute(
            "DELETE FROM terminal_program_resume_token
             WHERE public_id IN (
               SELECT public_id FROM resource_terminals
               WHERE lifecycle = 'tombstoned' OR terminal_id IN (
                 SELECT terminal_id FROM terminal_hosts WHERE lifecycle = 'tombstoned'))
             OR (public_id NOT IN (SELECT public_id FROM resource_terminals)
                 AND created_at_ms < ?1)",
            [as_i64(now_ms.saturating_sub(86_400_000))],
        )?;
        Ok(removed)
    }
}
