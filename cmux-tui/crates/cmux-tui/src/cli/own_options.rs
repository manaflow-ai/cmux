//! Options a command takes for itself under the name of a global option (`scan_globals` in
//! cli.rs): after the command's first words, the global parser leaves them in the command.

/// The command's first two words and its own option. Cloud repo and chat verbs name a chat with
/// `--session`, not a daemon; `helper open|check --socket` names a helper app's socket, not cmux's
/// (app/helper.rs). The same option before the command's words is still the global one, and
/// `--app-socket` always names the app.
const OWN: &[([&str; 2], &str)] = &[
    (["cloud", "repo"], "--session"),
    (["cloud", "chat"], "--session"),
    (["helper", "open"], "--socket"),
    (["helper", "check"], "--socket"),
];

/// The own option `value` spells (`--flag` or `--flag=VALUE`) after `command`'s words, if any.
pub(super) fn own_option(command: &[String], value: &str) -> Option<&'static str> {
    let first = command.get(..2)?;
    OWN.iter().find_map(|(words, flag)| {
        let named =
            value.strip_prefix(flag).is_some_and(|rest| rest.is_empty() || rest.starts_with('='));
        (first == words.as_slice() && named).then_some(*flag)
    })
}

#[cfg(test)]
mod tests {
    use super::own_option;

    fn words(words: &[&str]) -> Vec<String> {
        words.iter().map(|word| (*word).to_owned()).collect()
    }

    #[test]
    fn an_own_option_is_named_only_after_its_command() {
        let chat = words(&["cloud", "chat", "send"]);
        assert_eq!(own_option(&chat, "--session"), Some("--session"));
        assert_eq!(own_option(&chat, "--session=chat_1"), Some("--session"));
        assert_eq!(own_option(&chat, "--sessions"), None);
        assert_eq!(own_option(&chat, "--socket"), None);
        let helper = words(&["helper", "check"]);
        assert_eq!(own_option(&helper, "--socket=/tmp/h.sock"), Some("--socket"));
        assert_eq!(own_option(&helper, "--session"), None);
        assert_eq!(own_option(&words(&["helper", "list"]), "--socket"), None);
        assert_eq!(own_option(&words(&["helper"]), "--socket"), None);
        assert_eq!(own_option(&[], "--session"), None);
    }

    /// The global parser keeps a Cloud chat's `--session` in the command, and takes the same option
    /// before the command's words as the global one.
    #[test]
    fn the_global_parser_leaves_a_cloud_chat_session_to_the_command() {
        let (global, command) =
            super::super::parse_globals(&words(&["cloud", "repo", "list", "--session", "c1"]))
                .unwrap_or_else(|_| panic!("globals parse"));
        assert_eq!(global.session, None);
        assert_eq!(command, words(&["cloud", "repo", "list", "--session", "c1"]));
        let (global, command) =
            super::super::parse_globals(&words(&["--session", "s1", "cloud", "chat", "list"]))
                .unwrap_or_else(|_| panic!("globals parse"));
        assert_eq!(global.session.as_deref(), Some("s1"));
        assert_eq!(command, words(&["cloud", "chat", "list"]));
    }
}
