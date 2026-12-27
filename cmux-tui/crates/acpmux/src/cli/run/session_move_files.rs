//! `acpmux session move` of a chat whose folder is not in a git checkout (RFD 0066 piece 11):
//! the folder's files go with the chat, not only its path.
//!
//! Before, such a folder was only made (empty) at the same path under the target's home. Now
//! it is packed as one `tar.gz` on the source and unpacked on the target, the way
//! `Folder::Bundle` carries a checkout with no origin: into the folder when it is missing or
//! empty, else into a new one beside it (never into anything already there).
//!
//! What stays on the source, named in a note: `.env` files, keys, credential folders and the
//! always-heavy folders (`node_modules`, `.venv`, `.next`, `__pycache__`, `.gradle`, caches),
//! the same list `cmux link seed` leaves out. A folder over [`MAX_BYTES`] packed is not sent:
//! the move names `--cwd` and `cmux link seed` instead of copying half of it.

use super::*;

/// The most a packed folder may be (compressed bytes) to travel inside a move.
pub(crate) const MAX_BYTES: u64 = 64 << 20;

/// Reads the folder (line 1) and the byte bound (line 2) from stdin. Prints `missing` when the
/// folder is not there, `big N` when its pack passed the bound (N = max+1, the most it wrote), else `ok N` then the
/// pack in base64. Notes for the person go on stderr with the `acpmux move: ` prefix.
pub(crate) const PACK_SCRIPT: &str = r#"read -r d || exit 2; read -r max || exit 2
case "$d" in /*) ;; *) exit 2;; esac
if [ ! -d "$d" ]; then echo missing; exit 0; fi
cd -- "$d" || exit 2
s=$(mktemp -d) || exit 2
trap 'rm -rf -- "$s"' EXIT
# The pack streams through a byte bound: tar stops (SIGPIPE) once max+1 bytes are written, so an
# over-limit folder never costs more than max+1 bytes of disk. Its exit status goes via a file.
{ tar -czf - \
  --exclude='.env' --exclude='.env.*' --exclude='*.pem' --exclude='*.key' \
  --exclude='*.p12' --exclude='*.pfx' --exclude='id_rsa*' --exclude='id_dsa*' \
  --exclude='id_ecdsa*' --exclude='id_ed25519*' --exclude='.netrc' \
  --exclude='.ssh' --exclude='.aws' --exclude='.gnupg' --exclude='.docker' \
  --exclude='.codex' --exclude='.acpmux' --exclude='.credentials.json' \
  --exclude='.claude.json' --exclude='oauth-token' \
  --exclude='node_modules' --exclude='.venv' --exclude='.next' --exclude='__pycache__' \
  --exclude='.gradle' --exclude='.cache' --exclude='.wt-mirrors' \
  . 2>"$s/err"; echo $? >"$s/rc"; } | head -c $((max + 1)) >"$s/t"
n=$(wc -c <"$s/t" | tr -d ' ')
if [ "$n" -gt "$max" ]; then echo "big $n"; exit 0; fi
read -r rc <"$s/rc" 2>/dev/null; if [ "${rc:-1}" != 0 ]; then cat -- "$s/err" >&2; exit 3; fi
left=$(find . \( -name '.env' -o -name '.env.*' -o -name '*.pem' -o -name '*.key' -o -name '*.p12' -o -name '*.pfx' -o -name 'id_rsa*' -o -name 'id_dsa*' -o -name 'id_ecdsa*' -o -name 'id_ed25519*' -o -name .netrc -o -name .ssh -o -name .aws -o -name .gnupg -o -name .docker -o -name .codex -o -name .acpmux -o -name .credentials.json -o -name .claude.json -o -name oauth-token -o -name node_modules -o -name .venv -o -name .next -o -name __pycache__ -o -name .gradle -o -name .cache -o -name .wt-mirrors \) -prune -print 2>/dev/null | head -20 | tr '\n' ' ')
if [ -n "$left" ]; then echo "acpmux move: left on this machine: $left" >&2; fi
echo "ok $n"
base64 <"$s/t" | tr -d '\n'
echo"#;

/// Unpacks a pack on the target: the folder on line 1, then the `tar.gz` bytes. Prints the
/// folder's real path (a new one beside it when it already holds anything).
pub(crate) const UNPACK_SCRIPT: &str = r#"read -r d || exit 2
case "$d" in /*) ;; *) exit 2;; esac
if [ -e "$d" ] && [ -n "$(ls -A -- "$d" 2>/dev/null)" ]; then
  d=$(mktemp -d "$d.moved.XXXXXX") || exit 1
  echo "acpmux move: $d already held files: the folder's files went into a new folder beside it" >&2
else
  mkdir -p -- "$d" || exit 1
fi
b=$(mktemp) || exit 1
trap 'rm -f -- "$b"' EXIT
cat >"$b" || exit 1
tar -xzf "$b" -C "$d" || exit 1
cd -- "$d" && pwd -P"#;

/// Makes a new folder for a chat read from another machine: its name on stdin, under this
/// machine's `~/Projects/moved`. Prints its real path.
pub(crate) const FRESH_SCRIPT: &str = r#"read -r name || exit 2
case "$name" in ''|.*|-*|*/*) exit 2;; esac
root="$HOME/Projects/moved"
mkdir -p -- "$root" && d=$(mktemp -d "$root/$name.XXXXXX") && cd -- "$d" && pwd -P"#;

/// Where [`fresh_folder`] makes them, as a dry run says it.
pub(crate) const FRESH_ROOT: &str = "~/Projects/moved";

/// The name of the new folder for the chat whose folder was `cwd` on the other machine: its last
/// part, plain and never hidden.
fn fresh_name(cwd: &Path) -> String {
    let last = cwd.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let plain: String =
        last.chars().filter(|c| c.is_ascii_alphanumeric() || "._-".contains(*c)).take(40).collect();
    match plain.trim_start_matches(['.', '-']) {
        "" => "chat".to_owned(),
        name => name.to_owned(),
    }
}

/// A new folder on the ssh host `host` (this machine when empty) for a chat whose folder was
/// `cwd` on another machine. That machine names no folder here: its files would land over what
/// is there (`~/.config/git`), so they go into a folder that held nothing, or into `--cwd`.
pub(crate) fn fresh_folder(host: &str, cwd: &Path) -> Result<String> {
    unpack_with(FRESH_SCRIPT, host, &fresh_name(cwd), &[])
}

/// What [`pack_folder`] read.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Packed {
    /// The folder is not on the source: only its path moves, as before.
    Missing,
    /// The pack is this many bytes, over the bound; nothing is carried.
    TooBig(u64),
    /// The `tar.gz` bytes.
    Files(Vec<u8>),
    /// The same without what another machine may not bring (`pack::clean`): no complete copy, so
    /// the folder there is never removed after the move.
    Part(Vec<u8>),
}

/// [`PACK_SCRIPT`] on the source (this machine, or the ssh host `ssh`) for `dir`.
pub(crate) fn pack_folder(ssh: Option<&str>, dir: &Path) -> Result<Packed> {
    use base64::Engine as _;
    let input = format!("{}\n{MAX_BYTES}\n", dir.display());
    let out = match ssh {
        None => run_here(PACK_SCRIPT, input.as_bytes())?,
        Some(ssh) => crate::hosts::Remote::exec(
            &crate::hosts::SshRemote(ssh),
            PACK_SCRIPT,
            Some(input.as_bytes()),
        )?,
    };
    if !out.ok {
        let last = out.stderr.lines().rfind(|l| !l.trim().is_empty()).unwrap_or("").trim();
        bail!("packing {} failed: {last}", dir.display());
    }
    for note in out.stderr.lines().filter_map(|l| l.strip_prefix(FOLDER_NOTE)) {
        eprintln!("move: {note}");
    }
    let mut lines = out.stdout.lines();
    let first = lines.next().unwrap_or_default().trim();
    if first == "missing" {
        return Ok(Packed::Missing);
    }
    if let Some(n) = first.strip_prefix("big ") {
        return Ok(Packed::TooBig(n.parse().unwrap_or(0)));
    }
    if !first.starts_with("ok ") {
        bail!("packing {} answered {first:?}", dir.display());
    }
    let bytes = base64::engine::general_purpose::STANDARD
        .decode(lines.next().unwrap_or_default().trim())?;
    eprintln!(
        "move: the folder's files are packed: {}",
        super::progress::megabytes(bytes.len() as u64)
    );
    // Another machine's pack is its word: only the files in it are taken.
    if ssh.is_none() {
        return Ok(Packed::Files(bytes));
    }
    let (bytes, left) = super::pack::clean(&bytes, super::pack::MAX_UNPACKED)
        .with_context(|| format!("the files of {} were not taken", dir.display()))?;
    let some = |names: &mut dyn Iterator<Item = &String>| {
        names.take(20).map(|n| n.escape_debug().to_string()).collect::<Vec<_>>().join(" ")
    };
    if left == super::pack::LeftOut::default() {
        return Ok(Packed::Files(bytes));
    }
    if !left.repositories.is_empty() {
        eprintln!(
            "move: only files came, no git history or settings, from: {}",
            some(&mut left.repositories.iter())
        );
    }
    if !left.other.is_empty() {
        eprintln!("move: did not come: {}", some(&mut left.other.iter()));
    }
    eprintln!("move: {} stays on the other machine", dir.display());
    Ok(Packed::Part(bytes))
}

/// Prints where the folder on line 1 of stdin really is.
const WHERE_SCRIPT: &str = r#"read -r d || exit 2; cd -- "$d" && pwd -P"#;

/// Refuses `there` (a real path when the folder was made) once it is no longer that folder:
/// uncommitted work from another machine can put a link in the place of the chat's subfolder.
pub(crate) fn still_there(host: &str, there: &str) -> Result<()> {
    if unpack_with(WHERE_SCRIPT, host, there, &[]).is_ok_and(|now| now == there) {
        return Ok(());
    }
    bail!("the chat's subfolder leaves its new folder: pass --cwd")
}

/// [`UNPACK_SCRIPT`] on the ssh host `host` (this machine when empty); the folder there.
pub(crate) fn unpack_folder(host: &str, cwd: &str, pack: &[u8]) -> Result<String> {
    unpack_with(UNPACK_SCRIPT, host, cwd, pack)
}

/// Unpacks a pack into the folder the move was told to use (`--cwd`): the chat's files and
/// their uncommitted edits land in it, over what a seed or an earlier, cancelled try put there.
/// Nothing in it is deleted.
pub(crate) const UNPACK_INTO_SCRIPT: &str = r#"read -r d || exit 2
case "$d" in /*) ;; *) exit 2;; esac
mkdir -p -- "$d" || exit 1
b=$(mktemp) || exit 1
trap 'rm -f -- "$b"' EXIT
cat >"$b" || exit 1
tar -xzf "$b" -C "$d" || exit 1
cd -- "$d" && pwd -P"#;

/// [`unpack_folder`] into the named folder `cwd` itself ([`UNPACK_INTO_SCRIPT`]).
pub(crate) fn unpack_into(host: &str, cwd: &str, pack: &[u8]) -> Result<String> {
    unpack_with(UNPACK_INTO_SCRIPT, host, cwd, pack)
}

fn unpack_with(script: &str, host: &str, cwd: &str, pack: &[u8]) -> Result<String> {
    let mut input = format!("{cwd}\n").into_bytes();
    input.extend_from_slice(pack);
    let out = if host.is_empty() {
        run_here(script, &input)?
    } else {
        super::progress::begin("the folder's files", input.len() as u64);
        let out = crate::hosts::Remote::exec(&crate::hosts::SshRemote(host), script, Some(&input));
        super::progress::end();
        out?
    };
    let host = if host.is_empty() { "this machine" } else { host };
    if !out.ok {
        return Err(folder_failure(host, &out));
    }
    for note in out.stderr.lines().filter_map(|l| l.strip_prefix(FOLDER_NOTE)) {
        eprintln!("move: {host}: {}", note.trim());
    }
    let path = out.stdout.lines().last().unwrap_or_default().trim().to_owned();
    if !(path.starts_with('/') && crate::hosts::plain_path(&path)) {
        bail!("{host} answered no plain folder path for the chat");
    }
    Ok(path)
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "session_move_files_tests.rs"]
mod tests;
