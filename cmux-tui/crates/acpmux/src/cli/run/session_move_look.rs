//! Whether git finds the new checkout in the chat's folder, asked once it is made. A move through
//! the hub makes a worktree of the origin's branch, and the branch can hold a folder of plain
//! files that git takes for a repository with settings of its own: it may not be the chat's.
//! What another machine sends itself is put together in `session_move_private.rs`.

use super::*;

/// Runs `script` on the ssh host `host` (this machine when empty): what it printed, or its reason.
fn asked(host: &str, script: &str, input: &str) -> Result<String> {
    let out = if host.is_empty() {
        run_here(script, input.as_bytes())?
    } else {
        crate::hosts::Remote::exec(&crate::hosts::SshRemote(host), script, Some(input.as_bytes()))?
    };
    if !out.ok {
        let last = out.stderr.lines().rfind(|l| !l.trim().is_empty()).unwrap_or("").trim();
        bail!("{}", if last.is_empty() { "the folder was not read" } else { last });
    }
    Ok(out.stdout)
}

/// Refuses the folder on line 1 of stdin unless it is still that folder, and git finds the
/// repository of its checkout in it: the nearest folder with a `.git`, which no checkout and no
/// patch can write. `safe.bareRepository` stops git at a repository of plain files; an older git
/// answers its own git folder, which is another one.
const STILL_THERE_SCRIPT: &str = r#"read -r d || exit 2
if [ "$(cd -- "$d" 2>/dev/null && pwd -P)" != "$d" ]; then
  echo "the chat's subfolder leaves its new folder: pass --cwd" >&2; exit 5
fi
top=$d
while [ "$top" != / ] && [ ! -e "$top/.git" ]; do top=$(dirname -- "$top"); done
[ "$top" != / ] || exit 0
ask() { git -c safe.bareRepository=explicit -C "$1" rev-parse --show-toplevel --absolute-git-dir 2>/dev/null; }
want=$(ask "$top")
if [ -z "$want" ] || [ "$(ask "$d")" != "$want" ]; then
  echo "git takes the chat's subfolder for a repository of its own: pass --cwd" >&2; exit 5
fi"#;

/// Refuses `there` (a real path when the folder was made) once it is no longer that folder, or
/// git takes it for another repository: a commit can put a link or a repository's files in the
/// place of the chat's subfolder.
pub(super) fn still_there(host: &str, there: &str) -> Result<()> {
    asked(host, STILL_THERE_SCRIPT, &format!("{there}\n")).map(drop)
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "session_move_look_tests.rs"]
mod tests;
