//! The checkout with no origin made on the target from its bundle (`Folder::Bundle`), without a
//! full copy beside it on every move.
//!
//! Before, a move into a folder that already held anything made a fresh repository beside it,
//! `NAME.moved.XXXXXX`, each time: a whole checkout and every object again, never removed. A
//! chat that moved back and forth between two machines left one per trip (18 copies of a
//! 2.9 GB checkout on one machine). Now, in order:
//!
//! 1. The folder missing or empty: the repository is made in it, as before.
//! 2. The folder is already this checkout at the commit, on the branch, clean, and no chat on
//!    the target runs in it: the chat runs in it. Nothing is copied.
//! 3. An earlier move's copy beside it (`NAME.moved.*`) that is clean, that no chat runs in, and
//!    whose HEAD and branch are both behind the commit: it is brought forward to the commit and
//!    the chat runs in it. Nothing committed there is lost and nothing is copied.
//! 4. Else one new copy beside it, seeded by a local clone of the folder (or of an earlier
//!    copy), so git hard-links its objects: only the working tree is new. It says so on stderr,
//!    and a move that fails removes it.
//!
//! Which folders chats run in comes from the target's daemon (`busy_folders`); when it cannot
//! say, no folder is reused (step 4). `session move-leftovers` lists, and removes, the copies
//! older versions left.

use super::*;

/// The fixed script that makes a bundled checkout on the target. On stdin: its top folder,
/// branch, the commit it is at and the chat's subfolder, one per line; then the count of folders
/// chats on the target run in (`-`: unknown) and those folders, one per line; then the bundle's
/// bytes. A repository with no remote. Prints the chat's folder; notes go on stderr
/// ([`FOLDER_NOTE`]).
pub(crate) const UNBUNDLE_SCRIPT: &str = r#"read -r d || exit 2; read -r branch || exit 2; read -r at || exit 2; read -r sub; read -r n || exit 2
case "$d" in /*) ;; *) exit 2;; esac
case "$branch" in ""|-*) exit 2;; esac
case "$n" in -|0|[1-9]|[1-9][0-9]*) ;; *) exit 2;; esac
s=$(mktemp -d) || exit 1
fresh=
trap 'rm -rf -- "$s"; if [ -n "$fresh" ]; then rm -rf -- "$fresh"; fi' EXIT
: >"$s/busy"
if [ "$n" != - ]; then
  i=0
  while [ "$i" -lt "$n" ]; do read -r l || exit 2; printf '%s\n' "$l" >>"$s/busy"; i=$((i + 1)); done
fi
cat >"$s/b" || exit 1
g() { git -c core.fsmonitor=false "$@"; }
note() { echo "acpmux move: $*" >&2; }
# `top DIR`: DIR is the top folder of a repository with a commit.
top() {
  t=$(g -C "$1" rev-parse --show-toplevel 2>/dev/null) && r=$(cd -- "$1" && pwd -P) &&
    [ "$t" = "$r" ] && g -C "$1" rev-parse -q --verify HEAD >/dev/null
}
# `clean DIR`: nothing uncommitted or untracked (ignored files may stay).
clean() { o=$(g -C "$1" status --porcelain 2>/dev/null) && [ -z "$o" ]; }
# `busy DIR`: a chat on this machine runs in DIR or under it (unknown: every folder is).
busy() {
  [ "$n" = - ] && return 0
  r=$(cd -- "$1" && pwd -P) || return 0
  while IFS= read -r l; do
    case "$l/" in "$1"/*|"$r"/*) return 0;; esac
  done <"$s/busy"
  return 1
}
# `catch_up DIR`: an earlier move's copy, brought to $branch at $at when that loses nothing:
# its HEAD and its $branch are both behind $at. Its other branches move only forward.
catch_up() {
  g -C "$1" fetch -q "$s/b" '+refs/heads/*:refs/acpmux-move/*' 2>/dev/null || return 1
  ok=1
  h=$(g -C "$1" rev-parse -q --verify HEAD) && g -C "$1" merge-base --is-ancestor "$h" "$at" 2>/dev/null || ok=
  if [ -n "$ok" ] && cur=$(g -C "$1" rev-parse -q --verify "refs/heads/$branch"); then
    g -C "$1" merge-base --is-ancestor "$cur" "$at" 2>/dev/null || ok=
  fi
  if [ -n "$ok" ]; then g -C "$1" checkout -q -B "$branch" "$at" 2>/dev/null || ok=; fi
  g -C "$1" for-each-ref --format='%(refname)' refs/acpmux-move/ | while read -r ref; do
    g -C "$1" update-ref -d "$ref"
  done
  [ -n "$ok" ] || return 1
  g -C "$1" fetch -q --update-head-ok "$s/b" 'refs/heads/*:refs/heads/*' 'refs/tags/*:refs/tags/*' 2>/dev/null
  return 0
}
short=$(printf '%.12s' "$at")
made=
seed=
if [ -e "$d" ] && [ -n "$(ls -A -- "$d" 2>/dev/null)" ]; then
  orig=$d
  if top "$d" && [ "$(g -C "$d" rev-parse HEAD)" = "$at" ] &&
    [ "$(g -C "$d" symbolic-ref -q --short HEAD)" = "$branch" ] && clean "$d" && ! busy "$d"; then
    note "$d is already this checkout at $short, clean and no chat's: the chat runs in it"
    g -C "$d" fetch -q --update-head-ok "$s/b" 'refs/heads/*:refs/heads/*' 'refs/tags/*:refs/tags/*' 2>/dev/null
  else
    d=
    for c in "$orig".moved.*; do
      [ -d "$c" ] && top "$c" && clean "$c" && ! busy "$c" || continue
      if catch_up "$c"; then
        d=$c
        note "$orig holds other work: the chat runs in $c, an earlier move's copy, now at $short"
        break
      fi
    done
    if [ -z "$d" ]; then
      for c in "$orig" "$orig".moved.*; do
        if [ -d "$c" ] && top "$c"; then seed=$c; break; fi
      done
      d=$(mktemp -d "$orig.moved.XXXXXX") || exit 1
      # Removed again if anything below fails: a failed move leaves no copy behind.
      fresh=$d
      made=1
      if [ -n "$seed" ]; then
        note "$orig holds other work or a chat runs there: made $d beside it, its git objects shared with $seed by hard link"
      else
        note "$orig already held files: made $d beside it"
      fi
    fi
  fi
else
  mkdir -p -- "$d" || exit 1
  made=1
fi
if [ -n "$made" ]; then
  # A repository of its own with no remote. Seeded by a local clone (git hard-links its
  # objects, so they cost no disk), then emptied of the seed's refs: only the bundle's stay.
  if [ -n "$seed" ] && g clone -q --local --no-checkout -- "$seed" "$d" >/dev/null 2>&1; then
    g -C "$d" remote remove origin 2>/dev/null
    g -C "$d" for-each-ref --format='%(refname)' refs/heads refs/tags | while read -r ref; do
      g -C "$d" update-ref -d "$ref"
    done
  else
    g init -q -- "$d" >/dev/null || exit 1
  fi
  g -C "$d" symbolic-ref HEAD "refs/heads/$branch" || exit 1
  g -C "$d" fetch -q --update-head-ok "$s/b" '+refs/heads/*:refs/heads/*' '+refs/tags/*:refs/tags/*' || exit 1
  g -C "$d" reset -q --hard || exit 1
fi
head=$(g -C "$d" rev-parse HEAD) || exit 1
if [ "$head" != "$at" ]; then echo "the repository is at $head, not $at" >&2; exit 4; fi
if [ -n "$sub" ]; then mkdir -p -- "$d/$sub" || exit 1; fi
cd -- "$d/$sub" && pwd -P || exit 1
fresh="#;

/// The folders chats on the target run in, from its daemon's list: every chat of its own (no
/// `peer`) that has not moved away. `None` when the daemon did not answer, so nothing is reused.
pub(super) async fn busy_folders(dst: &Client) -> Option<Vec<String>> {
    let list = dst.whole_list(method::MUX_SESSIONS, json!({})).await.ok()?;
    let rows = list.get("sessions").and_then(Value::as_array)?;
    Some(busy_in(rows))
}

/// [`busy_folders`] from the daemon's rows.
pub(super) fn busy_in(rows: &[Value]) -> Vec<String> {
    rows.iter()
        .filter(|s| s.get("peer").is_none_or(Value::is_null))
        .filter(|s| s.get("movedTo").is_none_or(Value::is_null))
        .filter_map(|s| s.get("cwd").and_then(Value::as_str))
        .filter(|cwd| cwd.starts_with('/') && !cwd.contains('\n'))
        .map(str::to_owned)
        .collect()
}

/// [`UNBUNDLE_SCRIPT`]'s stdin before the bundle's bytes.
pub(super) fn unbundle_input(
    top: &str,
    branch: &str,
    subdir: &str,
    commit: &str,
    busy: Option<&[String]>,
) -> Vec<u8> {
    let mut input = format!("{top}\n{branch}\n{commit}\n{subdir}\n");
    match busy {
        None => input.push_str("-\n"),
        Some(busy) => {
            let busy: Vec<&String> = busy.iter().filter(|b| !b.contains('\n')).collect();
            input.push_str(&format!("{}\n", busy.len()));
            for b in busy {
                input.push_str(b);
                input.push('\n');
            }
        }
    }
    input.into_bytes()
}

/// Makes the bundled checkout `top` on `branch` at `commit` on the ssh host `host` (this machine
/// when empty) through [`UNBUNDLE_SCRIPT`]; returns the chat's folder there (`subdir` inside).
/// `busy`: the folders chats there run in ([`busy_folders`]), never reused.
pub(super) fn unbundle_folder(
    host: &str,
    top: &str,
    branch: &str,
    subdir: &str,
    commit: &str,
    bundle: &[u8],
    busy: Option<&[String]>,
) -> Result<String> {
    let mut input = unbundle_input(top, branch, subdir, commit, busy);
    input.extend_from_slice(bundle);
    let out = if host.is_empty() {
        run_here(UNBUNDLE_SCRIPT, &input)?
    } else {
        crate::cli::hosts::Remote::exec(
            &crate::cli::hosts::SshRemote(host),
            UNBUNDLE_SCRIPT,
            Some(&input),
        )?
    };
    let host = if host.is_empty() { "this machine" } else { host };
    if !out.ok {
        return Err(folder_failure(host, &out));
    }
    for note in out.stderr.lines().filter_map(|l| l.strip_prefix(FOLDER_NOTE)) {
        eprintln!("move: {host}: {}", note.trim());
    }
    let path = out.stdout.lines().last().unwrap_or_default().trim().to_owned();
    if !(path.starts_with('/') && crate::cli::hosts::plain_path(&path)) {
        bail!("{host} answered no plain folder path for the chat");
    }
    Ok(path)
}

#[cfg(test)]
#[path = "session_move_unbundle_tests.rs"]
mod tests;
