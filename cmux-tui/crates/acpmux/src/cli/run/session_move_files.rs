//! `acpmux session move` of a chat whose folder is not in a git checkout (RFD 0066 piece 11):
//! the folder's files go with the chat, not only its path.
//!
//! Before, such a folder was only made (empty) at the same path under the target's home. Now
//! it is packed as one `tar.gz` on the source and unpacked on the target, the way
//! `Folder::Bundle` carries a checkout with no origin: into the folder when it is missing or
//! empty, else into a new one beside it (never into anything already there).
//!
//! What stays on the source, named in a note: `.env` files, keys, credential folders, every agent
//! login (`cmux_git::secrets::HARNESS_LOGIN_FILES`: the target signs in on its own), `.npmrc`
//! (a plain folder's has no token check here; a checkout's carry keeps its own rule) and the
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
  --exclude='id_rsa*' --exclude='id_ed25519*' --exclude='.netrc' \
  --exclude='.ssh' --exclude='.aws' --exclude='.gnupg' --exclude='.docker' \
  --exclude='.credentials.json' --exclude='.claude.json' --exclude='.codex/auth.json' \
  --exclude='.gemini/oauth_creds.json' --exclude='.gemini/google_accounts.json' \
  --exclude='.grok/auth.json' --exclude='.config/cursor/auth.json' \
  --exclude='.local/share/opencode/auth.json' --exclude='.config/gh/hosts.yml' \
  --exclude='.git-credentials' --exclude='.gemini/antigravity-acp/acp_token.json' \
  --exclude='.gemini/antigravity-cli/antigravity-oauth-token' \
  --exclude='.local/share/amp/secrets.json' --exclude='.copilot' \
  --exclude='.config/github-copilot' --exclude='.npmrc' \
  --exclude='node_modules' --exclude='.venv' --exclude='.next' --exclude='__pycache__' \
  --exclude='.gradle' --exclude='.cache' --exclude='.wt-mirrors' \
  . 2>"$s/err"; echo $? >"$s/rc"; } | head -c $((max + 1)) >"$s/t"
n=$(wc -c <"$s/t" | tr -d ' ')
if [ "$n" -gt "$max" ]; then echo "big $n"; exit 0; fi
read -r rc <"$s/rc" 2>/dev/null; if [ "${rc:-1}" != 0 ]; then cat -- "$s/err" >&2; exit 3; fi
left=$(find . \( -name '.env' -o -name '.env.*' -o -name '*.pem' -o -name '*.key' -o -name 'id_rsa*' -o -name 'id_ed25519*' -o -name .netrc -o -name .ssh -o -name .aws -o -name .gnupg -o -name .docker -o -name .credentials.json -o -name .claude.json -o -path '*/.codex/auth.json' -o -path '*/.gemini/oauth_creds.json' -o -path '*/.gemini/google_accounts.json' -o -path '*/.grok/auth.json' -o -path '*/.config/cursor/auth.json' -o -path '*/.local/share/opencode/auth.json' -o -path '*/.config/gh/hosts.yml' -o -name .git-credentials -o -path '*/.gemini/antigravity-acp/acp_token.json' -o -path '*/.gemini/antigravity-cli/antigravity-oauth-token' -o -path '*/.local/share/amp/secrets.json' -o -name .copilot -o -path '*/.config/github-copilot' -o -name .npmrc -o -name node_modules -o -name .venv -o -name .next -o -name __pycache__ -o -name .gradle -o -name .cache -o -name .wt-mirrors \) -prune -print 2>/dev/null | head -20 | tr '\n' ' ')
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

/// What [`pack_folder`] read.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Packed {
    /// The folder is not on the source: only its path moves, as before.
    Missing,
    /// The pack is this many bytes, over the bound; nothing is carried.
    TooBig(u64),
    /// The `tar.gz` bytes.
    Files(Vec<u8>),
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
    Ok(Packed::Files(bytes))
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
