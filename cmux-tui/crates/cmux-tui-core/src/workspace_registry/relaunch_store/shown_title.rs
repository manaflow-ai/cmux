//! The title a terminal showed last (`terminal_relaunch.title`), kept so a tab whose terminal a
//! later daemon starts again lists it until the new shell sets its own
//! (mux/terminal_respawn/shown.rs). The column shipped with the table and was never written.

use rusqlite::{OptionalExtension, params};

use super::WorkspaceRegistry;

/// The longest title kept, in bytes: a longer one is cut at a character.
pub(crate) const MAX_SHOWN_TITLE_BYTES: usize = 1024;

/// `title` as it is kept: at most [`MAX_SHOWN_TITLE_BYTES`], none when empty.
pub(crate) fn kept_shown_title(title: &str) -> Option<&str> {
    title.get(..title.floor_char_boundary(MAX_SHOWN_TITLE_BYTES)).filter(|title| !title.is_empty())
}

impl WorkspaceRegistry {
    /// Terminal `terminal_id` shows `title` now. A terminal with no relaunch row keeps none.
    pub(crate) fn record_terminal_shown_title(
        &mut self,
        terminal_id: &str,
        title: &str,
    ) -> anyhow::Result<()> {
        self.connection.get().execute(
            "UPDATE terminal_relaunch SET title = ?2 WHERE terminal_id = ?1",
            params![terminal_id, kept_shown_title(title)],
        )?;
        Ok(())
    }

    /// The title terminal `terminal_id` showed last, if one was kept.
    pub(crate) fn terminal_shown_title(&self, terminal_id: &str) -> anyhow::Result<Option<String>> {
        Ok(self
            .connection
            .get()
            .query_row(
                "SELECT title FROM terminal_relaunch WHERE terminal_id = ?1",
                [terminal_id],
                |row| row.get::<_, Option<String>>(0),
            )
            .optional()?
            .flatten())
    }
}

#[cfg(test)]
mod tests {
    use super::{MAX_SHOWN_TITLE_BYTES, kept_shown_title};

    #[test]
    fn kept_shown_title_cuts_at_a_character_and_drops_empty() {
        assert_eq!(kept_shown_title(""), None);
        assert_eq!(kept_shown_title("vim"), Some("vim"));
        let ascii = "a".repeat(MAX_SHOWN_TITLE_BYTES + 5);
        assert_eq!(kept_shown_title(&ascii).map(str::len), Some(MAX_SHOWN_TITLE_BYTES));
        // A two-byte character straddles the limit: the cut falls before it.
        let straddle = format!("{}é", "a".repeat(MAX_SHOWN_TITLE_BYTES - 1));
        assert_eq!(kept_shown_title(&straddle).map(str::len), Some(MAX_SHOWN_TITLE_BYTES - 1));
    }
}
