//! `cloud start-chat --chat-name NAME [--force]` (`cmux chat --on cloud --name NAME`): the Cloud
//! chat's own name, apart from its machine's `--name`, set on the machine by `acp session rename`
//! in the settings exec ([`super::settings_exec::settings_script`]) before the first prompt.

use serde_json::{Value, json};

use super::{Outcome, failed, shell_quote};

/// The name a Cloud chat starts with ([`Request::chat_name`]), set on its machine before its first
/// prompt ([`name_script`]).
#[derive(Clone, Debug, PartialEq, Eq)]
pub(in crate::cli) struct ChatName {
    pub name: String,
    /// `--force`: a name another chat on the machine holds takes the first free `NAME-2` to
    /// `NAME-9` instead; without it the start is refused and its new chat archived.
    pub force: bool,
}

/// The names [`name_script`] tries in order: `name`, and with `force` `name-2` to `name-9`.
pub(super) fn name_tries(chat: &ChatName) -> Vec<String> {
    let mut tries = vec![chat.name.clone()];
    if chat.force {
        tries.extend((2..=9).map(|n| format!("{}-{n}", chat.name)));
    }
    tries
}

/// The `acp session rename` part of [`settings_script`](super::settings_exec::settings_script): each of [`name_tries`] until one takes,
/// the refusals' words under `@@name`, the one it took as `@@chat_name`. None taking: the new
/// chat is archived (it never got a prompt, so nothing is lost; `acp unarchive` brings it back),
/// `@@exit 3`, and nothing else runs.
pub(super) fn name_script(chat: &ChatName, session: &str) -> String {
    let tries: Vec<String> = name_tries(chat).iter().map(|name| shell_quote(name)).collect();
    let session = shell_quote(session);
    format!(
        "echo @@name; n=; for m in {}; do if \"$c\" acp session rename {session} \"$m\" 2>&1; \
         then n=$m; break; fi; done; if [ -z \"$n\" ]; then \"$c\" acp archive {session} \
         >/dev/null 2>&1; echo \"@@exit 3\"; exit 0; fi; echo \"@@chat_name $n\"; ",
        tries.join(" ")
    )
}

/// The start's refusal when no name of [`name_tries`] took on the machine: `chat.name_taken` when
/// another chat there holds it (the words acpmux says, `session name "N" is taken`), else
/// `chat.name_refused` with acpmux's words. The new chat was archived and nothing was sent.
pub(super) fn name_refused(chat: &ChatName, session: &str, words: &str, answer: &Value) -> Outcome {
    let taken = words.contains("is taken");
    let (code, why) = if taken {
        let next = if chat.force {
            "give another --chat-name"
        } else {
            "give another --chat-name, or --force for the first free NAME-2 to NAME-9"
        };
        ("chat.name_taken", format!("another chat on the machine is named {:?}; {next}", chat.name))
    } else {
        ("chat.name_refused", format!("the machine did not name it {:?}: {words}", chat.name))
    };
    failed(
        code,
        format!("{why}. Its new chat {session} was archived and nothing was sent"),
        json!({"answer": answer, "chat_name": chat.name, "force": chat.force, "said": words}),
        1,
    )
}
