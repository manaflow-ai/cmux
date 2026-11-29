use std::time::Duration;

use super::*;
use crate::cli::chat_start::joined;

/// `cmux chat move|pause|resume` reach the acpmux the app's chats live in when the app names
/// another one than this shell derives (journey run 46241551416: the move dialed its own home's
/// daemon, which never had the chat, started a second one there and failed with EACCES), and
/// leave the shell's own acpmux alone when the app names none.
#[test]
fn a_chat_verb_reaches_the_apps_acpmux() {
    let run = |app: Option<&Path>| {
        let mut shell = Command::new("/bin/sh");
        shell
            .args(["-c", r#"printf '{"socket":"%s"}' "${ACPMUX_SOCKET-unset}""#])
            .env_remove("ACPMUX_SOCKET");
        let command = at_app_acpmux(joined::acp_command(shell, &["session", "place"]), app);
        joined::run_acp(command, &["session", "place"], None, Duration::from_secs(60)).unwrap()
    };
    assert_eq!(
        run(Some(Path::new("/tmp/acpmux-501/app.sock")))["socket"],
        "/tmp/acpmux-501/app.sock"
    );
    assert_eq!(run(None)["socket"], "unset");
}
