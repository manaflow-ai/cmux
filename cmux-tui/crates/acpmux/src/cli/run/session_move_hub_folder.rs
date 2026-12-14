//! Part of `session_move_hub.rs`: what of the chat's folder a hub move carries, read here as the
//! ssh move reads it (`session_move_folder.rs`): a plain folder's files (`files::pack_folder`),
//! a checkout with no origin as its bundle ([`read_bundle`]), and a checkout's uncommitted work
//! as its carry (`session_move_carry.rs`). The payload goes to this machine's daemon as a file,
//! which the target pulls over the move's circuit (`hub/transfer_folder_pull.rs`). Leo,
//! 2026-12-09: "do we want to eb able to do mac to mac transfers? i kinda almost feel like we
//! should."

use super::*;
use crate::hub::transfer_pull::folder_pull::{CARRY_MEMBERS, archive, carry_parts};
use crate::hub::transfer_pull::{MAX_FOLDER_PULL, PAYLOAD_PREFIX};

/// The payload file this client wrote, removed when it goes out of scope: the daemon took it
/// (renamed into the move's directory) or the move ended before it did.
pub(super) struct Handed(pub PathBuf);

impl Drop for Handed {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.0);
    }
}

/// What [`read`] found to carry.
pub(super) struct Read {
    pub handed: Handed,
    /// The body's `folderPull` before the daemon adds the size and hash.
    pub meta: Value,
    /// What the move's record says of it (`filesCopied`, `bundled`, `commit`, `uncommittedCarried`).
    pub sent: Vec<(&'static str, Value)>,
}

/// What the source's checkout is, for [`read`]: its top folder and whether it is dirty.
pub(super) struct Source<'a> {
    pub top: Option<&'a Path>,
    pub dirty: bool,
}

/// The folder's contents for `folder`, planned for the chat in `cwd`: None when nothing goes
/// besides the folder's name (a clean checkout, the home folder, a folder not here).
/// `carries`: uncommitted work goes (`MoveArgs::carries_changes`); `pushed` the commit the move
/// pushed for a worktree, which its carry must be read against.
pub(super) async fn read(
    folder: &Folder,
    cwd: &Path,
    home: &Path,
    source: Source<'_>,
    named: bool,
    carries: bool,
    pushed: Option<&str>,
) -> Result<Option<Read>> {
    let (folder, cwd, home) = (folder.clone(), cwd.to_path_buf(), home.to_path_buf());
    let (top, dirty) = (source.top.map(Path::to_path_buf), source.dirty);
    let pushed = pushed.map(str::to_owned);
    tokio::task::spawn_blocking(move || {
        read_here(&folder, &cwd, &home, top.as_deref(), dirty, named, carries, pushed)
    })
    .await?
}

#[allow(clippy::too_many_arguments)]
fn read_here(
    folder: &Folder,
    cwd: &Path,
    home: &Path,
    top: Option<&Path>,
    dirty: bool,
    named: bool,
    carries: bool,
    pushed: Option<String>,
) -> Result<Option<Read>> {
    let mut members: Vec<(&'static str, Vec<u8>)> = Vec::new();
    // The `folderPull` body (not request `_meta`: protocol tests read `meta.set` as a `_meta` key).
    let mut pull = json!({});
    let mut sent: Vec<(&'static str, Value)> = Vec::new();
    let mut carry_base = None;
    match folder {
        // Not in a git checkout: its files go too, never the home folder itself.
        Folder::Plain { .. } if top.is_none() && cwd != home => {
            match files::pack_folder(None, cwd)? {
                files::Packed::Files(bytes) => {
                    sent.push(("filesCopied", json!(bytes.len())));
                    members.push(("files", bytes));
                    pull.set("files", json!(true));
                }
                files::Packed::TooBig(n) if named => eprintln!(
                    "move: {} is {n} bytes packed, over the {} a move carries: its files stay here",
                    cwd.display(),
                    files::MAX_BYTES
                ),
                files::Packed::TooBig(n) => bail!(
                    "{} is {n} bytes packed, over the {} a move carries: pass --cwd to run the chat in a folder that is already there, or send the folder with `cmux link seed`",
                    cwd.display(),
                    files::MAX_BYTES
                ),
                files::Packed::Missing => {}
            }
        }
        // No origin: the repository goes itself, as over ssh.
        Folder::Bundle { .. } => {
            let top = top.ok_or_else(|| anyhow!("its checkout did not read"))?;
            let (commit, bytes) = read_bundle(None, top)?;
            sent.push(("commit", json!(commit)));
            sent.push(("bundled", json!(true)));
            pull.set("bundle", json!({"commit": commit}));
            members.push(("bundle", bytes));
            if dirty && carries {
                carry_base = Some(commit);
            }
        }
        Folder::Worktree { dirty: true, .. } if carries => carry_base = pushed,
        _ => {}
    }
    if let (Some(base), Some(top)) = (carry_base, top) {
        let read =
            carry::snapshot_excluding(&|script, input| run_here(script, input), top, true, &[])?;
        carry::check_base(&read, &base)?;
        sent.push(("uncommittedCarried", read.record()));
        for (name, part) in CARRY_MEMBERS.iter().copied().zip(carry_parts(&read)) {
            members.push((name, part.to_vec()));
        }
        pull.set("carry", json!({"base": read.base}));
    }
    if members.is_empty() {
        return Ok(None);
    }
    let refs: Vec<(&str, &[u8])> = members.iter().map(|(n, b)| (*n, b.as_slice())).collect();
    let bytes = archive(&refs)?;
    if bytes.len() as u64 > MAX_FOLDER_PULL {
        bail!(
            "{} is {} MiB to carry, over the {} MiB a move over the team hub carries: pass --cwd to a folder the target already has",
            cwd.display(),
            bytes.len() >> 20,
            MAX_FOLDER_PULL >> 20
        );
    }
    let path = std::env::temp_dir().join(format!("{PAYLOAD_PREFIX}{}.tar", uuid::Uuid::now_v7()));
    let handed = Handed(path);
    std::fs::write(&handed.0, &bytes)
        .with_context(|| format!("writing the folder's contents to {}", handed.0.display()))?;
    Ok(Some(Read { handed, meta: pull, sent }))
}

#[cfg(all(test, acpmux_tests_cli, unix))]
#[path = "session_move_hub_folder_tests.rs"]
mod tests;
