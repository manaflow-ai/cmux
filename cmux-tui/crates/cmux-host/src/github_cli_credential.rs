//! `cmux github credential get|store|erase` (moved out of `github_cli.rs`, which is past its line
//! budget): git's credential helper on a Cloud machine. Asks the machine's Cloud agent for a
//! short-lived cmux GitHub App token first (`github_cli::ask_retrying`), falling back to the
//! person's carried GitHub login only when the App does not cover the repository
//! (`github_own_login.rs`). Nothing is kept, so `store` and `erase` do nothing.

use std::io::{Read, Write};
use std::path::Path;

use crate::cloud::wire::AGENT_SOCKET;
use crate::github_cli::{ask_retrying, git_op, own_login_token, usage};

pub(crate) fn credential(args: &[String]) -> u8 {
    match args {
        [op] if op == "get" => {}
        // Nothing is kept, so there is nothing to store or erase.
        [op] if op == "store" || op == "erase" => {
            let _ = std::io::copy(&mut std::io::stdin(), &mut std::io::sink());
            return 0;
        }
        _ => return usage("credential takes get, store or erase"),
    }
    let mut input = String::new();
    if std::io::stdin().read_to_string(&mut input).is_err() {
        return 1;
    }
    let workflows = std::env::var("CMUX_GITHUB_WORKFLOWS").is_ok_and(|v| v == "1");
    let socket = Path::new(AGENT_SOCKET);
    // The cmux GitHub App is tried first; the carried personal login is only
    // used as a fallback when the App does not cover the repository (`github_own_login.rs`).
    let own = own_login_token();
    let gh = crate::github_own_login::probe_gh();
    let token: &str = own.as_ref().map_or("", |token| token.as_str());
    let mut probe = |repo: &str| crate::github_own_login::probe(&gh, token, repo);
    let (out, note) = crate::github_own_login::credential_get_own_first(
        &input,
        git_op(),
        workflows,
        own.is_some().then_some((token, &mut probe as &mut dyn FnMut(&str) -> _)),
        &mut |ask| ask_retrying(socket, ask),
    );
    if let Some(note) = note {
        eprintln!("cmux github credential: {note}");
    }
    let _ = std::io::stdout().write_all(out.as_bytes());
    // A token minted now proves a machine state that said "not connected" stale.
    crate::github_machine_state::after_credential(&input, !out.is_empty());
    0
}
