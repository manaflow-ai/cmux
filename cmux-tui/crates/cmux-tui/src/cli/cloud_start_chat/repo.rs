//! `--repo OWNER/NAME [--ref REF]` on a Cloud chat: the ask as parsed, and the chat moved into the
//! machine's clone before its first prompt. Its own file so `cloud_start_chat.rs` does not grow.

use super::*;

/// `--repo` and `--ref` as one ask: `OWNER/NAME` (`@REF` or `--ref REF`), never with another
/// folder flag (`folder`), and `--ref` only with `--repo`.
pub(super) fn repo_ask(
    repo: Option<String>,
    reference: Option<String>,
    folder: bool,
) -> Result<Option<(String, Option<String>)>, UsageError> {
    let Some(repo) = repo else {
        return match reference {
            Some(_) => Err(UsageError::new("--ref goes with --repo")),
            None => Ok(None),
        };
    };
    if folder {
        return Err(UsageError::new(REPO_WITH_FOLDER));
    }
    let (repo, inline) = match repo.split_once('@') {
        Some((repo, at)) => (repo.to_owned(), Some(at.to_owned())),
        None => (repo, None),
    };
    let reference = match (inline, reference) {
        (Some(_), Some(_)) => return Err(UsageError::new("give REPO@REF or --ref REF, not both")),
        (inline, reference) => inline.or(reference).filter(|r| !r.is_empty()),
    };
    if !crate::cli::chat_cd::plain(&repo) || !repo.contains('/') {
        return Err(UsageError::new(format!("--repo {repo:?}: OWNER/NAME")));
    }
    if reference.as_deref().is_some_and(|r| !crate::cli::chat_cd::plain(r)) {
        return Err(UsageError::new("--ref: a branch, tag or commit"));
    }
    Ok(Some((repo, reference)))
}

/// Refused: `--repo` with another folder.
pub(super) const REPO_WITH_FOLDER: &str = "--repo starts the chat in a clone of the repository on the machine; not with --cwd, \
     --from-folder or --no-folder";

/// `--repo` on a chat that just started and has been sent nothing: the machine's Add repository
/// clones it into `~/chats/SESSION/NAME`, and the chat goes on in the clone as a new session
/// (`cmux chat cd SESSION --repo`, chat_cd.rs), so the first prompt runs there. The started session,
/// empty, is stopped when idle (it stays resumable). `answer` becomes the chat in the clone; `Err` is
/// the failure, naming the chat that started and the `cmux chat cd` that tries the clone again.
pub(super) fn in_clone(
    runner: &mut dyn Runner,
    machine_id: &str,
    session: &str,
    (repo, reference): &(String, Option<String>),
    answer: &mut Value,
    deadline: Deadline,
) -> Result<String, Outcome> {
    let cd = crate::cli::chat_cd::Cd {
        session: session.to_owned(),
        folder: crate::cli::chat_cd::Folder::Repo {
            repo: repo.clone(),
            reference: reference.clone(),
        },
        on: Some(format!("vm:{machine_id}")),
        timeout: deadline.bound(runner, crate::cli::chat_cd::DEFAULT_TIMEOUT),
    };
    let moved = match crate::cli::chat_cd::run(runner, &cd, machine_id) {
        Ok(moved) => moved,
        Err(mut error) => {
            let again = format!(
                "cmux chat cd {session} --repo {repo}{} --on vm:{machine_id}",
                reference.as_ref().map_or_else(String::new, |r| format!(" --ref {r}"))
            );
            if let Some(map) = error.as_object_mut() {
                let details = map.entry("details").or_insert_with(|| json!({}));
                if let Some(details) = details.as_object_mut() {
                    details.insert("chat".to_owned(), answer.clone());
                    details.insert("again".to_owned(), json!(again));
                }
            }
            return Err(Outcome::Failed { error, exit: 1 });
        }
    };
    let Some(new) = at(&moved, "session_id").as_str().map(str::to_owned) else {
        return Err(failed(
            "chat_cd.fork_failed",
            "the chat did not go on in the clone",
            json!({"chat": answer, "answer": moved}),
            1,
        ));
    };
    // Best effort: the empty first session is stopped only while idle; a failure changes nothing.
    let _ = exec(
        runner,
        machine_id,
        &format!(
            "{GUEST_PRELUDE}\"$c\" acp session stop {} --if-idle >/dev/null 2>&1; echo \"@@exit $?\"",
            shell_quote(session)
        ),
    );
    answer.set("session_id", json!(new));
    answer.set("started_as", json!(session));
    answer.set("cwd", at(&moved, "cwd").clone());
    answer.set("folder", json!("repo"));
    answer.set("repo", at(&moved, "repo").clone());
    answer.set("follow_up", follow_ups(machine_id, &new));
    Ok(new)
}
