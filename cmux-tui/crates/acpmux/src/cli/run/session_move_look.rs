//! What another machine's files (`acpmux session move --from HOST`) are to the programs of the
//! machine they land on, asked there once they are in place: the disk and git decide, not a
//! list of names read here.
//!
//! - git takes a folder of plain files for a repository when it holds `HEAD`, `objects` and
//!   `refs`, and reads its `config`, which names programs. A pack brings none
//!   ([`no_repository`]). A checkout can hold one, so git asked in the chat's folder must find
//!   the new checkout ([`still_there`]), and the others are named ([`tell`]).
//! - Agents, shells and editors start what a project's files name (`.mcp.json`, `.claude`,
//!   `.envrc`). The folder is held as not trusted until the person answers ([`hold`]).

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
/// git takes it for another repository: a commit, or uncommitted work from another machine, can
/// put a link or a repository's files in the place of the chat's subfolder.
pub(super) fn still_there(host: &str, there: &str) -> Result<()> {
    asked(host, STILL_THERE_SCRIPT, &format!("{there}\n")).map(drop)
}

/// Prints each folder below the one on line 1 of stdin that git can take for a repository, as
/// this disk reads the names. A folder that cannot be read fails it.
const REPOSITORIES_SCRIPT: &str = r#"read -r d || exit 2
find "$d" -type d -exec sh -c 'for p do
  has() { [ -e "$p/$1" ] || [ -L "$p/$1" ]; }
  if has .git || { has HEAD && { has config || has objects || has refs || has commondir; }; }; then
    printf "%s\n" "$p"
  fi
done' sh {} +"#;

/// Refuses `there`, a folder of files that another machine sent, when git takes a folder in it
/// for a repository: [`pack::clean`] takes out each one that it knows by name, so this one is
/// spelled in a way only this disk reads.
pub(super) fn no_repository(host: &str, there: &str) -> Result<()> {
    let found = asked(host, REPOSITORIES_SCRIPT, &format!("{there}\n"))?;
    let Some(first) = found.lines().next() else { return Ok(()) };
    bail!("the other machine's files hold a git repository: {}", first.escape_debug())
}

/// What the folder on line 1 of stdin (its whole checkout, when line 2 says `checkout`) holds:
/// its top (`top PATH`), files that name programs (`runs NAME`), and folders of plain files that
/// git takes for a repository (`git NAME`).
const TELL_SCRIPT: &str = r#"read -r d || exit 2; read -r kind
top=$d
if [ "$kind" = checkout ]; then
  while [ "$top" != / ] && [ ! -e "$top/.git" ]; do top=$(dirname -- "$top"); done
  [ "$top" != / ] || exit 2
fi
printf 'top %s\n' "$top"
cd -- "$top" && find . -name .git -prune -o -type d -exec sh -c 'for p do
  has() { [ -e "$p/$1" ] || [ -L "$p/$1" ]; }
  for n in .mcp.json .claude .codex .cursor .gemini .opencode opencode.json opencode.jsonc \
    .envrc mise.toml .mise.toml .vscode .cmux; do
    if has "$n"; then printf "runs %s\n" "$p/$n"; fi
  done
  if has HEAD && { has config || has objects || has refs || has commondir; }; then
    printf "git %s\n" "$p"
  fi
done' sh {} +"#;

/// [`TELL_SCRIPT`]'s answer.
#[derive(Debug, Default, PartialEq, Eq)]
pub(super) struct Holds {
    /// The top of the folder's checkout, or the folder itself.
    pub(super) top: String,
    runs: Vec<String>,
    repositories: Vec<String>,
}

impl Holds {
    fn parse(text: &str) -> Self {
        let mut holds = Self::default();
        for line in text.lines() {
            let name = |v: &str| v.strip_prefix("./").unwrap_or(v).to_owned();
            match line.split_once(' ') {
                Some(("top", v)) => holds.top = v.to_owned(),
                Some(("runs", v)) => holds.runs.push(name(v)),
                Some(("git", v)) => holds.repositories.push(name(v)),
                _ => {}
            }
        }
        holds
    }

    /// What the person is told.
    pub(super) fn notice(&self) -> String {
        let mut said = format!(
            "{} came from another machine and is not trusted yet: trust it in the app, or with \
             `cmux setup trust`, before the chat goes on there.",
            self.top
        );
        if !self.runs.is_empty() {
            let names = pack::some(self.runs.iter());
            said.push_str(&format!(" These files in it can start programs: {names}."));
        }
        if !self.repositories.is_empty() {
            let names = pack::some(self.repositories.iter());
            said.push_str(&format!(
                " git takes these folders of files for repositories with settings of their own, \
                 so look at them before you run git there: {names}."
            ));
        }
        said
    }
}

/// What the chat's folder `there` on `host` holds that programs read (`checkout`: it is in one).
pub(super) fn tell(host: &str, there: &str, checkout: bool) -> Result<Holds> {
    let kind = if checkout { "checkout" } else { "" };
    asked(host, TELL_SCRIPT, &format!("{there}\n{kind}\n")).map(|text| Holds::parse(&text))
}

/// Records the folder `top` as not trusted at the target's daemon, and reads back that this holds
/// the chat in `there`. The app then asks before the chat goes on, also a chat that had turns,
/// and Claude Code starts without the folder's settings and MCP servers (`hub/restricted.rs`).
pub(super) async fn hold(target: &Client, top: &str, there: &str) -> Result<()> {
    // The checkout's own answer covers its folders; one that git's files do not tie to its
    // checkout (`trust::repository`) gets its own.
    for folder in [top, there] {
        let set = json!({"cwd": folder, "level": "untrusted"});
        target.request(method::ACP_TRUST_SET, set).await?;
        let trust = target.request(method::ACP_TRUST_GET, json!({"cwd": there})).await?;
        if trust.get("level").and_then(Value::as_str) == Some("untrusted") {
            return Ok(());
        }
    }
    bail!("the target did not hold {there} as not trusted")
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "session_move_look_tests.rs"]
mod tests;
