use rusqlite::{Connection, OptionalExtension, Transaction};

use super::FrontendBrowserRecord;

pub(super) fn migrate(transaction: &Transaction<'_>) -> anyhow::Result<()> {
    add_column(transaction, "owner", "ALTER TABLE frontend_browser_tabs ADD COLUMN owner TEXT;")?;
    add_column(
        transaction,
        "machine",
        "ALTER TABLE frontend_browser_tabs ADD COLUMN machine TEXT;",
    )?;
    Ok(())
}

fn add_column(transaction: &Transaction<'_>, column: &str, alter: &str) -> anyhow::Result<()> {
    let has_column = transaction
        .prepare("PRAGMA table_info(frontend_browser_tabs)")?
        .query_map([], |row| row.get::<_, String>(1))?
        .collect::<Result<Vec<_>, _>>()?
        .iter()
        .any(|name| name == column);
    if !has_column {
        transaction.execute_batch(alter)?;
    }
    Ok(())
}

pub(super) fn validate(value: &str) -> anyhow::Result<()> {
    anyhow::ensure!(
        !value.is_empty()
            && value.len() <= 128
            && value
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-' || byte == b'_'),
        "bad request: machine must be 1-128 ASCII letters, digits, '-' or '_'"
    );
    Ok(())
}

pub(super) fn read(
    connection: &Connection,
    browser_id: &str,
) -> anyhow::Result<Option<FrontendBrowserRecord>> {
    Ok(connection
        .query_row(
            "SELECT engine, url, title, favicon_url, profile_id, owner, machine
             FROM frontend_browser_tabs
             WHERE browser_id = ?1",
            [browser_id],
            |row| {
                Ok(FrontendBrowserRecord {
                    engine: row.get(0)?,
                    url: row.get(1)?,
                    title: row.get(2)?,
                    favicon_url: row.get(3)?,
                    profile_id: row.get(4)?,
                    owner: row.get(5)?,
                    machine: row.get(6)?,
                })
            },
        )
        .optional()?)
}
