//! The chat's folder made on the target (`prepare`), split from `session_move.rs`: the checkout
//! read, its branch pushed (or its bundle or files read), the folder made there, and its safe uncommitted work applied by default. `session_move_steps.rs` runs it once the chat
//! is frozen.

use super::*;

/// The frozen chat's folder made on the target: the checkout read again (it may have changed
/// before the freeze), its branch pushed, the folder made there. Returns the move's record
/// (`movedTo`) and whether the folder there is the chat's own (`plan::same_folder`). The client of the target's daemon is `target_ask::open`'s, from before the freeze.
pub(super) async fn prepare(
    cwd: &Path,
    home: &Path,
    target: &Target,
    remote: &RemoteDaemon,
    args: &MoveArgs,
    source: &Source,
    o: &mut Outcome,
) -> Result<(Value, bool)> {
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
    if let (Folder::Bundle { branch, dirty, .. }, Some(c)) = (&folder, &checkout) {
        // No origin: the repository goes itself, read after the freeze.
        let read = tokio::task::spawn_blocking({
            let (top, ssh) = (c.top.clone(), source.ssh().map(str::to_owned));
            move || read_bundle(ssh.as_deref(), &top)
        })
        .await??;
        record.set("branch", json!(branch));
        record.set("commit", json!(read.0));
        record.set("bundled", json!(true));
        base = Some((read.0.clone(), *dirty, c.top.clone()));
        bundle = Some(read);
    }
    if let (Folder::Plain { .. }, None) = (&folder, &checkout) {
        // Not in a git checkout: its files go too (never the home folder itself), into the
        // folder named on the target (`--cwd`, as Move to Cloud names its seeded copy) when one
        // is. Before, a named folder got none of them, so a plain folder's uncommitted work
        // stayed behind on every move that named one.
        let named = args.cwd.is_some();
        let outside_git = !named || (source.ssh().is_none() && !in_git(cwd).await);
        if cwd != home && outside_git {
            let read = tokio::task::spawn_blocking({
                let (dir, ssh) = (cwd.to_path_buf(), source.ssh().map(str::to_owned));
                move || files::pack_folder(ssh.as_deref(), &dir)
            })
            .await??;
            match read {
                files::Packed::Files(bytes) => {
                    record.set("filesCopied", json!(bytes.len()));
                    packed_files = true;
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
    if let (Folder::Worktree { branch, dirty, snapshot, .. }, Some(c)) = (&mut folder, &checkout) {
        // A shared branch (main, master, origin's HEAD) is never pushed: its HEAD goes under a ref
        // of this move's own, and the target checks that commit out detached.
        let dest = if *snapshot { snapshot_ref() } else { format!("refs/heads/{branch}") };
        let (dest, commit) = tokio::task::spawn_blocking({
            let (top, dest, ssh) = (c.top.clone(), dest.clone(), source.ssh().map(str::to_owned));
            let lane = lane_of(&o.name);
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
        record.set("branch", json!(branch));
        record.set("commit", json!(commit));
        if *snapshot {
            record.set("snapshotRef", json!(dest));
            record.set("detached", json!(true));
            at = Some((dest, commit.clone(), c.top.clone()));
        }
        base = Some((commit, *dirty, c.top.clone()));
    }
    if let Some((commit, dirty, top)) = base {
        if args.carries_changes() {
            // Read after the freeze and push even when display status looks clean:
            // submodule.<name>.ignore can hide work the carry must refuse.
            let read = tokio::task::spawn_blocking({
                let (top, ssh) = (top.clone(), source.ssh().map(str::to_owned));
                let roots = o.data_paths.clone();
                move || match ssh {
                    None => carry::snapshot_excluding(
                        &|script, input| run_here(script, input),
                        &top,
                        true,
                        &roots,
                    ),
                    Some(ssh) => carry::snapshot_excluding(
                        &|script, input| {
                            crate::cli::hosts::Remote::exec(
                                &crate::cli::hosts::SshRemote(&ssh),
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
            o.carried = Some(read.record());
            carry = Some(read);
        } else if dirty {
            let left_on = match source {
                Source::Here => crate::pairing::machine_name(),
                Source::Peer { name, .. } => name.clone(),
            };
            record.set("uncommittedLeftOn", json!(left_on));
        }
    }
    o.stages.add("folder.read", reading);
    let making = std::time::Instant::now();
    let there = tokio::task::spawn_blocking({
        let (host, folder) = (target.ssh.clone(), folder.clone());
        let named = args.cwd.is_some();
        let pin = at.as_ref().map(|(r, c, _)| (r.clone(), c.clone()));
        move || match (&folder, bundle) {
            (Folder::Plain { cwd }, None) if packed.is_some() && named => {
                files::unpack_into(&host, cwd, packed.as_deref().unwrap_or_default())
            }
            (Folder::Plain { cwd }, None) if packed.is_some() => {
                files::unpack_folder(&host, cwd, packed.as_deref().unwrap_or_default())
            }
            (Folder::Bundle { top, branch, subdir, .. }, Some((commit, bytes))) => {
                unbundle_folder(&host, top, branch, subdir, &commit, &bytes)
            }
            _ => {
                prepare_folder(&host, &folder, pin.as_ref().map(|(r, c)| (r.as_str(), c.as_str())))
            }
        }
    })
    .await;
    if let Some((dest, _, top)) = at {
        // The target has the commit (or failed to): the move's own ref is not left on origin.
        let (ssh, lane) = (source.ssh().map(str::to_owned), lane_of(&o.name));
        let _ = tokio::task::spawn_blocking(move || match ssh {
            None => drop_ref(&top, &dest, lane.as_deref()),
            Some(ssh) => drop_ref_on(&ssh, &top, &dest, lane.as_deref()),
        })
        .await;
    }
    let there = there??;
    o.stages.add("folder.make", making);
    let carrying = std::time::Instant::now();
    if let Some(carry) = carry.filter(|c| {
        !c.patch.is_empty() || !c.staged_patch.is_empty() || !c.intent_to_add.is_empty()
    }) {
        tokio::task::spawn_blocking({
            let (host, there) = (target.ssh.clone(), there.clone());
            move || apply_carry(&host, &there, &carry)
        })
        .await??;
        o.stages.add("folder.carry", carrying);
    }
    o.cwd = Some(there.clone());
    record.set("cwd", json!(there));
    let same = plan::same_folder(&folder, args.cwd.is_some(), packed_files, args.carries_changes());
    Ok((record, same))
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
