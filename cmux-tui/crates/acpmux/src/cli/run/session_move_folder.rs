//! The chat's folder made on the target, split from `session_move.rs`: the checkout read, its
//! branch pushed (or its bundle or files read), the folder made there, and its safe uncommitted work applied by default.
//!
//! `session_move_steps.rs` runs it twice: [`stage`] before the chat is frozen, which makes the
//! folder and keeps what it was made from (`session_move_prestage.rs`), and [`prepare`] once it
//! is frozen, which reads the source again and makes only what changed since.

use super::prestage::{self, Staged};
use super::*;

/// The chat's folder here and the machine it goes to.
#[derive(Clone, Copy)]
pub(super) struct FolderOf<'a> {
    pub(super) cwd: &'a Path,
    pub(super) home: &'a Path,
    pub(super) target: &'a Target,
    pub(super) remote: &'a RemoteDaemon,
    pub(super) args: &'a MoveArgs,
    pub(super) source: &'a Source,
}

/// What one pass made: the move's record (`movedTo`), whether the folder there is the chat's
/// own (`plan::same_folder`), and (a pass before the freeze) what the folder was made from.
struct Made {
    record: Value,
    same: bool,
    staged: Option<Staged>,
}

/// The chat's folder made on the target before the chat is frozen, or `None`: a folder that is
/// named there (`--cwd`), one on another machine (`--from`), one this pass could not read or
/// make. [`prepare`] then makes it under the freeze, and says why when it cannot. A link to the
/// target that drops while the folder is made ends the move here, the chat never frozen, as a
/// drop during the copy under the freeze does (`place_cancel_matrix.rs` `netdrop`): the copy
/// after the freeze would only meet the same dropped link with the chat stopped.
pub(super) async fn stage(of: &FolderOf<'_>, chat_name: &str) -> Result<Option<Staged>> {
    if of.source.ssh().is_some() || of.args.cwd.is_some() {
        return Ok(None);
    }
    match make(of, chat_name, None, None, true).await {
        Ok(made) => Ok(made.staged),
        Err(e) if crate::server::ssh_carry::not_connected(&format!("{e:#}")) => Err(e),
        // Freezing the chat would only meet the same policy.
        Err(e) if e.is::<crate::hub::managed_transfer::Refused>() => Err(e),
        Err(e) => {
            tracing::debug!("move: the folder was not made before the freeze: {e:#}");
            Ok(None)
        }
    }
}

/// The frozen chat's folder made on the target: the checkout read again (it may have changed
/// before the freeze), its branch pushed, the folder made there. With `staged` (the folder
/// [`stage`] made), only what changed since is made. Returns the move's record
/// (`movedTo`) and whether the folder there is the chat's own (`plan::same_folder`). The client of the target's daemon is `target_ask::open`'s, from before the freeze.
pub(super) async fn prepare(
    of: &FolderOf<'_>,
    o: &mut Outcome,
    staged: Option<&Staged>,
) -> Result<(Value, bool)> {
    let chat_name = o.name.clone();
    let made = make(of, &chat_name, Some(o), staged, false).await?;
    Ok((made.record, made.same))
}

/// One pass. `staging`: before the freeze, nothing of the chat's uncommitted work is read and
/// the pass ends early when the folder is not one it can stage. `before`: what [`stage`] made.
async fn make(
    of: &FolderOf<'_>,
    chat_name: &str,
    mut outcome: Option<&mut Outcome>,
    before: Option<&Staged>,
    staging: bool,
) -> Result<Made> {
    let FolderOf { cwd, home, target, remote, args, source } = *of;
    let reading = std::time::Instant::now();
    let checkout = checkout_unless_named(cwd, args, source).await?;
    let mut folder = plan::plan_folder(
        cwd,
        home,
        checkout.as_ref(),
        &remote.home,
        args.leave_dirty || args.carries_changes(),
        args.cwd.as_deref(),
    )
    .map_err(|e| anyhow!(e))?;
    // Refused before a branch is pushed for a move that cannot take its uncommitted work.
    let dirty = matches!(
        &folder,
        Folder::Bundle { dirty: true, .. } | Folder::Worktree { dirty: true, .. }
    );
    if dirty && args.carries_changes() {
        crate::hub::managed_transfer::check_copy()?;
    }
    let mut record = json!({"host": target.name});
    let mut carry = None;
    let mut at = None;
    let mut bundle = None;
    let mut packed: Option<Vec<u8>> = None;
    // The folder's files went (`packed` is moved into the unpack below).
    let mut packed_files = false;
    // The commit the target's folder is made at, whether the folder has uncommitted work, and
    // its checkout's top folder on the source.
    let mut base: Option<(String, bool, PathBuf)> = None;
    // The folder made before the freeze: `stands` when the source still is what it was made
    // from, `stale` when it changed since (brought up to date in place below).
    let mut stands: Option<String> = None;
    let mut stale: Option<String> = None;
    // A push this pass made, for a stale checkout's update: its ref and commit.
    let mut pushed: Option<(String, String)> = None;
    // What this pass's folder is made from (a pass before the freeze).
    let mut from: Option<Staged> = None;
    // The source is read for a print only where it is compared or kept, and only on this machine.
    let prints = (staging || before.is_some()) && source.ssh().is_none();
    if let (Folder::Bundle { branch, dirty, .. }, Some(c)) = (&folder, &checkout) {
        // Read before the bundle: a ref that moves after it is a print that no longer matches.
        let print = if prints {
            let top = c.top.clone();
            tokio::task::spawn_blocking(move || prestage::refs_print(&top)).await?
        } else {
            None
        };
        match (before, &print) {
            (Some(Staged::Bundle { commit, print: was, there }), Some(now)) if was == now => {
                if !branch.is_empty() {
                    record.set("branch", json!(branch));
                } else {
                    record.set("detached", json!(true));
                }
                record.set("commit", json!(commit));
                record.set("bundled", json!(true));
                base = Some((commit.clone(), *dirty, c.top.clone()));
                stands = Some(there.clone());
            }
            _ => {
                if staging && print.is_none() {
                    bail!("its branches and tags did not read");
                }
                // No origin: the repository goes itself, read after the freeze.
                crate::hub::managed_transfer::check_copy()?;
                let read = tokio::task::spawn_blocking({
                    let (top, ssh) = (c.top.clone(), source.ssh().map(str::to_owned));
                    move || read_bundle(ssh.as_deref(), &top)
                })
                .await??;
                if !branch.is_empty() {
                    record.set("branch", json!(branch));
                } else {
                    record.set("detached", json!(true));
                }
                record.set("commit", json!(read.0));
                record.set("bundled", json!(true));
                base = Some((read.0.clone(), *dirty, c.top.clone()));
                if let Some(Staged::Bundle { there, .. }) = before {
                    stale = Some(there.clone());
                }
                if let Some(print) = print.filter(|_| staging) {
                    let commit = read.0.clone();
                    from = Some(Staged::Bundle { commit, print, there: String::new() });
                }
                bundle = Some(read);
            }
        }
    }
    if let (Folder::Plain { .. }, None) = (&folder, &checkout) {
        // Not in a git checkout: its files go too (never the home folder itself), into the
        // folder named on the target (`--cwd`, as Move to Cloud names its seeded copy) when one
        // is. Before, a named folder got none of them, so a plain folder's uncommitted work
        // stayed behind on every move that named one. A named folder is never made ahead: it is
        // the chat's folder there as it is, so it goes under the freeze.
        let named = args.cwd.is_some();
        let outside_git = !named || (source.ssh().is_none() && !in_git(cwd).await);
        let copies = cwd != home && outside_git && !(staging && named);
        // The chat can move to a folder that is there already; its files stay here.
        let forbidden =
            if copies && named { crate::hub::managed_transfer::check_copy().err() } else { None };
        if let Some(why) = &forbidden {
            eprintln!("move: {why}");
        }
        if copies && forbidden.is_none() {
            // Read before the pack: a file that changes after it is a print that no longer matches.
            let print = if prints && !named {
                let dir = cwd.to_path_buf();
                tokio::task::spawn_blocking(move || prestage::files_print(&dir)).await?
            } else {
                None
            };
            match (before, &print) {
                (Some(Staged::Plain { print: was, bytes, there }), Some(now)) if was == now => {
                    record.set("filesCopied", json!(bytes));
                    packed_files = true;
                    stands = Some(there.clone());
                }
                _ => {
                    if staging && print.is_none() {
                        bail!("its files did not read");
                    }
                    crate::hub::managed_transfer::check_copy()?;
                    let read = tokio::task::spawn_blocking({
                        let (dir, ssh) = (cwd.to_path_buf(), source.ssh().map(str::to_owned));
                        move || files::pack_folder(ssh.as_deref(), &dir)
                    })
                    .await??;
                    match read {
                        files::Packed::Files(bytes) => {
                            record.set("filesCopied", json!(bytes.len()));
                            packed_files = true;
                            if let Some(Staged::Plain { there, .. }) = before {
                                stale = Some(there.clone());
                            }
                            if let Some(print) = print.filter(|_| staging) {
                                let bytes = bytes.len();
                                from = Some(Staged::Plain { print, bytes, there: String::new() });
                            }
                            packed = Some(bytes);
                        }
                        // The named folder is the chat's folder there as it is: a move that named it
                        // never needed these files, so a folder too big to carry is only said.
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
            }
        }
    }
    if let (Folder::Worktree { branch, dirty, snapshot, .. }, Some(c)) = (&mut folder, &checkout) {
        // The commit the checkout is at now, when a folder was made from an earlier read of it.
        let head = match before {
            Some(Staged::Worktree { .. }) => {
                let top = c.top.clone();
                tokio::task::spawn_blocking(move || prestage::head_of(&top)).await?
            }
            _ => None,
        };
        match (before, head) {
            (
                Some(Staged::Worktree {
                    commit,
                    dest,
                    branch: there_branch,
                    source_branch,
                    snapshot: was_snapshot,
                    there,
                }),
                Some(head),
            ) if *commit == head && *source_branch == *branch && *was_snapshot == *snapshot => {
                // Pushed and checked out there before the freeze, and still where it was.
                if *there_branch != *branch {
                    record.set("pushedAs", json!(there_branch));
                    *branch = there_branch.clone();
                }
                if !branch.is_empty() {
                    record.set("branch", json!(branch));
                }
                record.set("commit", json!(commit));
                if *snapshot {
                    record.set("snapshotRef", json!(dest));
                    record.set("detached", json!(true));
                }
                base = Some((commit.clone(), *dirty, c.top.clone()));
                stands = Some(there.clone());
            }
            _ => {
                let source_branch = branch.clone();
                // A shared branch (main, master, origin's HEAD) is never pushed: its HEAD goes under a ref
                // of this move's own, and the target checks that commit out detached.
                let dest = if *snapshot { snapshot_ref() } else { format!("refs/heads/{branch}") };
                let (dest, commit) = tokio::task::spawn_blocking({
                    let (top, dest, ssh) =
                        (c.top.clone(), dest.clone(), source.ssh().map(str::to_owned));
                    let lane = lane_of(chat_name);
                    let prefix = branch_prefix();
                    move || {
                        push_or_prefixed(&dest, prefix.as_deref(), |to| match &ssh {
                            None => push_branch(&top, to, lane.as_deref()),
                            Some(ssh) => push_branch_on(ssh, &top, to, lane.as_deref()),
                        })
                    }
                })
                .await??;
                if let Some(lane_branch) =
                    dest.strip_prefix("refs/heads/").filter(|b| *b != branch.as_str())
                {
                    record.set("pushedAs", json!(lane_branch));
                    *branch = lane_branch.to_owned();
                }
                if !branch.is_empty() {
                    record.set("branch", json!(branch));
                }
                record.set("commit", json!(commit));
                if *snapshot {
                    record.set("snapshotRef", json!(dest));
                    record.set("detached", json!(true));
                    at = Some((dest.clone(), commit.clone(), c.top.clone()));
                }
                // A checkout made from the same branch the same way takes the new commit in place.
                if let Some(Staged::Worktree {
                    branch: there_branch,
                    snapshot: was_snapshot,
                    there,
                    ..
                }) = before
                    && *there_branch == *branch
                    && *was_snapshot == *snapshot
                {
                    stale = Some(there.clone());
                }
                if staging {
                    from = Some(Staged::Worktree {
                        commit: commit.clone(),
                        dest: dest.clone(),
                        branch: branch.clone(),
                        source_branch,
                        snapshot: *snapshot,
                        there: String::new(),
                    });
                }
                pushed = Some((dest, commit.clone()));
                base = Some((commit, *dirty, c.top.clone()));
            }
        }
    }
    if staging && from.is_none() {
        // A folder that is only named there, or the home folder: one step under the freeze.
        bail!("nothing of this folder is made ahead");
    }
    if let Some((commit, dirty, top)) = base.filter(|_| !staging) {
        if args.carries_changes() {
            // Read after the freeze and push even when display status looks clean:
            // submodule.<name>.ignore can hide work the carry must refuse.
            let read = tokio::task::spawn_blocking({
                let (top, ssh) = (top.clone(), source.ssh().map(str::to_owned));
                let roots = outcome.as_ref().map(|o| o.data_paths.clone()).unwrap_or_default();
                move || match ssh {
                    None => carry::snapshot_excluding(
                        &|script, input| run_here(script, input),
                        &top,
                        true,
                        &roots,
                    ),
                    Some(ssh) => carry::snapshot_excluding(
                        &|script, input| {
                            crate::hosts::Remote::exec(
                                &crate::hosts::SshRemote(&ssh),
                                script,
                                Some(input),
                            )
                        },
                        &top,
                        false,
                        &roots,
                    ),
                }
            })
            .await??;
            carry::check_base(&read, &commit)?;
            record.set("uncommittedCarried", read.record());
            if let Some(o) = outcome.as_mut() {
                o.carried = Some(read.record());
            }
            carry = Some(read);
        } else if dirty {
            let left_on = match source {
                Source::Here => crate::pairing::machine_name(),
                Source::Peer { name, .. } => name.clone(),
            };
            record.set("uncommittedLeftOn", json!(left_on));
        }
    }
    if !staging && let Some(o) = outcome.as_mut() {
        o.stages.add("folder.read", reading);
    }
    let making = std::time::Instant::now();
    let there = match stands {
        Some(there) => Ok(Ok(there)),
        None => {
            tokio::task::spawn_blocking({
                let (host, folder) = (target.ssh.clone(), folder.clone());
                let named = args.cwd.is_some();
                let pin = at.as_ref().map(|(r, c, _)| (r.clone(), c.clone()));
                move || {
                    if let Some(dir) = stale {
                        let updated = match (&folder, &bundle, &pushed) {
                            (Folder::Plain { .. }, None, _) if packed.is_some() => {
                                prestage::refresh_plain(
                                    &host,
                                    &dir,
                                    packed.as_deref().unwrap_or_default(),
                                )
                            }
                            (Folder::Bundle { branch, .. }, Some((commit, bytes)), _) => {
                                prestage::update_bundle(&host, &dir, branch, commit, bytes)
                            }
                            (Folder::Worktree { snapshot, .. }, None, Some((dest, commit))) => {
                                prestage::update_worktree(&host, &dir, dest, commit, *snapshot)
                            }
                            _ => Err(anyhow!("nothing brings it up to date")),
                        };
                        match updated {
                            Ok(there) => return Ok(there),
                            // The folder made ahead stays as it is; the chat gets a fresh one.
                            Err(e) => eprintln!("move: {e:#}; making its folder again"),
                        }
                    }
                    match (&folder, bundle) {
                        (Folder::Plain { cwd }, None) if packed.is_some() && named => {
                            files::unpack_into(&host, cwd, packed.as_deref().unwrap_or_default())
                        }
                        (Folder::Plain { cwd }, None) if packed.is_some() => {
                            files::unpack_folder(&host, cwd, packed.as_deref().unwrap_or_default())
                        }
                        (Folder::Bundle { top, branch, subdir, .. }, Some((commit, bytes))) => {
                            unbundle_folder(&host, top, branch, subdir, &commit, &bytes)
                        }
                        _ => prepare_folder(
                            &host,
                            &folder,
                            pin.as_ref().map(|(r, c)| (r.as_str(), c.as_str())),
                        ),
                    }
                }
            })
            .await
        }
    };
    if let Some((dest, _, top)) = at {
        // The target has the commit (or failed to): the move's own ref is not left on origin.
        let (ssh, lane) = (source.ssh().map(str::to_owned), lane_of(chat_name));
        let _ = tokio::task::spawn_blocking(move || match ssh {
            None => drop_ref(&top, &dest, lane.as_deref()),
            Some(ssh) => drop_ref_on(&ssh, &top, &dest, lane.as_deref()),
        })
        .await;
    }
    let there = there??;
    if !staging && let Some(o) = outcome.as_mut() {
        o.stages.add("folder.make", making);
    }
    let carrying = std::time::Instant::now();
    if let Some(carry) = carry.filter(|c| {
        !c.patch.is_empty() || !c.staged_patch.is_empty() || !c.intent_to_add.is_empty()
    }) {
        crate::hub::managed_transfer::check_copy()?;
        let fresh = args.cwd.is_none();
        tokio::task::spawn_blocking({
            let (host, there) = (target.ssh.clone(), there.clone());
            move || apply_carry_with(&host, &there, &carry, fresh)
        })
        .await??;
        if let Some(o) = outcome.as_mut() {
            o.stages.add("folder.carry", carrying);
        }
    }
    if !staging && let Some(o) = outcome.as_mut() {
        o.cwd = Some(there.clone());
    }
    record.set("cwd", json!(there));
    let same = plan::same_folder(&folder, args.cwd.is_some(), packed_files, args.carries_changes());
    Ok(Made { record, same, staged: from.map(|made| made.at(there)) })
}

/// Whether `dir` (on this machine) is inside a git work tree. A named target folder skips the
/// checkout read (`checkout_unless_named`), so a repo's folder is told from a plain one here:
/// only a plain one's files are packed into it.
async fn in_git(dir: &Path) -> bool {
    tokio::process::Command::new("git")
        .args(["-c", "core.fsmonitor=false", "rev-parse", "--is-inside-work-tree"])
        .current_dir(dir)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .status()
        .await
        // No git here, or no folder: nothing to pack as a plain folder.
        .map_or(true, |s| s.success())
}

#[cfg(all(test, unix))]
#[path = "session_move_folder_tests.rs"]
mod tests;

/// Applies `carry` in `there` on the ssh host `host` (this machine when empty), through the full
/// rollback [`carry::APPLY_SCRIPT`].
#[cfg(test)]
pub(super) fn apply_carry(host: &str, there: &str, carry: &Carry) -> Result<()> {
    apply_carry_with(host, there, carry, false)
}

/// Applies `carry` in `there` on the ssh host `host` (this machine when empty). `fresh`: the
/// target checkout was just created by this move (no pre-existing user files), so the 1-pass
/// [`carry::APPLY_FRESH_SCRIPT`] runs instead of [`carry::APPLY_SCRIPT`].
fn apply_carry_with(host: &str, there: &str, carry: &Carry, fresh: bool) -> Result<()> {
    let script = if fresh { carry::APPLY_FRESH_SCRIPT } else { carry::APPLY_SCRIPT };
    let input = carry::apply_input(there, carry)?;
    let out = if host.is_empty() {
        run_here(script, &input)?
    } else {
        crate::hosts::Remote::exec(&crate::hosts::SshRemote(host), script, Some(&input))?
    };
    if !out.ok {
        let host = if host.is_empty() { "this machine" } else { host };
        let last = out.stderr.lines().rfind(|l| !l.trim().is_empty()).unwrap_or("").trim();
        bail!("its uncommitted changes did not apply in {there} on {host}: {last}");
    }
    Ok(())
}
