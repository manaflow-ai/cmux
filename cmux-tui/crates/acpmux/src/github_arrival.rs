//! When git on this cmux Cloud machine cannot reach GitHub, told to the agent that starts or arrives
//! here in plain words with the connect action: the team has no GitHub connection, or the cmux GitHub
//! App is not installed on the create's repository's owner.
//!
//! The machine checks it with the create (`cmux github check`, which the bootstrap runner starts
//! beside the repo step) and keeps the answer, never a token, in the work user's
//! `~/.cmux/github-state.json` (`cmux_host::github_machine_state`). A chat started here gets it as
//! one more first-turn context part, on the user-context channel and once, like
//! [`crate::left_on_mac`]; a chat that arrives (a takeover or handback import, whose first turn was
//! elsewhere) gets it with its next turn (`hub/auto_import.rs`). Nothing is said when GitHub works,
//! when the check could not tell (an outage is not "not connected"), or off a Cloud machine.

use std::path::Path;

use crate::context_inventory::{ContextPart, estimated_tokens};

/// The part's `source`; `context_inventory::append_snapshot` delivers it.
pub const SOURCE: &str = "cmux-github-access";

/// This machine's note, when it is a Cloud machine whose check found GitHub not usable.
pub fn note() -> Option<String> {
    if !crate::cloud_repo_mcp::is_cloud_machine() {
        return None;
    }
    let home = std::env::var_os("HOME").filter(|home| !home.is_empty())?;
    note_in(Path::new(&home))
}

/// [`note`] as a first-turn context part.
pub fn part() -> Option<ContextPart> {
    part_of(note()?)
}

fn part_of(text: String) -> Option<ContextPart> {
    Some(ContextPart {
        id: SOURCE.into(),
        source: SOURCE.into(),
        label: "GitHub on this machine".into(),
        tokens: estimated_tokens(&text),
        included: true,
        editable: false,
        measurement: "estimated".into(),
        source_bytes: Some(text.len() as u64),
        channel: Some(crate::context_inventory::USER_CONTEXT.into()),
        text: Some(text.into()),
    })
}

/// The note the state file under `home` gives, if any.
#[cfg(unix)]
pub(crate) fn note_in(home: &Path) -> Option<String> {
    use cmux_host::github_machine_state::{note, read};
    // The person's own GitHub login carried from their Mac (the Cloud start's carry): git here
    // uses it first, so "not connected" would be wrong.
    if matches!(cmux_host::github_own_login::token(home), Ok(Some(_))) {
        return None;
    }
    read(home).as_ref().and_then(note)
}

#[cfg(not(unix))]
pub(crate) fn note_in(_home: &Path) -> Option<String> {
    None
}

#[cfg(all(test, acpmux_tests_rest, unix))]
mod tests {
    use cmux_host::github_machine_state::{Connection, MachineGitHub, write};

    use super::*;

    fn state(connection: Connection) -> MachineGitHub {
        MachineGitHub {
            connection,
            login: None,
            repo: None,
            repo_access: None,
            reason: None,
            checked_at: 1,
        }
    }

    #[test]
    fn an_agent_here_is_told_when_github_is_not_connected_and_only_then() {
        let home = tempfile::tempdir().unwrap();
        assert_eq!(note_in(home.path()), None, "no check yet: nothing is said");
        write(home.path(), &state(Connection::NotConnected)).unwrap();
        let said = note_in(home.path()).expect("a note");
        assert!(said.contains("GitHub is not connected"), "{said}");
        assert!(said.contains("Connect GitHub"), "the connect action: {said}");
        write(home.path(), &state(Connection::Connected)).unwrap();
        assert_eq!(note_in(home.path()), None);
        write(home.path(), &state(Connection::Unknown)).unwrap();
        assert_eq!(note_in(home.path()), None, "an outage is not 'not connected'");
    }

    #[test]
    fn the_note_goes_with_the_first_message_on_the_user_context_channel() {
        let part = part_of("GitHub is not connected".to_owned()).unwrap();
        assert_eq!(part.channel.as_deref(), Some(crate::context_inventory::USER_CONTEXT));
        let mut blocks = Vec::new();
        crate::context_inventory::append_snapshot(Some(&[part]), &mut blocks);
        assert_eq!(blocks.len(), 1, "delivered once, with the first message");
        assert!(blocks[0]["text"].as_str().unwrap().contains("<cmux-github-access-context>"));
    }
}
