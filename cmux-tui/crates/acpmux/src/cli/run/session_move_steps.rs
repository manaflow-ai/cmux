//! The steps of one chat's move (`move_steps`). Split from
//! `session_move.rs`; `move_one_from` there turns its error into the chat's [`Outcome`].

use super::*;

pub(super) async fn move_steps(
    src: &Client,
    source: &Source,
    key: &str,
    args: &MoveArgs,
    home: &Path,
    targets: &mut Targets,
    o: &mut Outcome,
) -> Result<()> {
    let id = resolve_id(src, key).await?;
    o.session = id.clone();
    let info = src.request(method::MUX_INFO, json!({"sessionId": id})).await?;
    o.preflight.running = plan::running(&info);
    o.name = info.get("name").and_then(Value::as_str).unwrap_or(&id).to_owned();
    // What the move would interrupt, said before anything begins (RFD 0063 item 6). A failed
    // ask never stops the move: it is a statement, not a gate.
    if info.get("peer").is_none_or(Value::is_null) {
        o.interrupts = interrupts::ask(src, &id).await.unwrap_or_else(|e| {
            tracing::debug!("move: what {id} interrupts was not read: {e:#}");
            None
        });
        for line in interrupts::text(&o.name, o.interrupts.as_ref(), args.dry_run) {
            tell!("{line}");
        }
    }
    if info.get("peer").is_some_and(|p| !p.is_null()) {
        bail!(
            "it runs on {}, not here: move it from there",
            info.get("peer").unwrap_or(&Value::Null)
        );
    }
    let cwd = PathBuf::from(info.get("cwd").and_then(Value::as_str).unwrap_or_default());
    // With --cwd nothing of the folder here is carried, so it need not exist any more.
    let cwd = if args.cwd.is_some() {
        cwd
    } else if let Source::Peer { name, .. } = source {
        // That machine's own path, as its daemon reports it; its checkout is read there.
        let path = cwd.to_string_lossy();
        if !(path.starts_with('/') && crate::hosts::plain_path(&path)) {
            bail!("its folder {path:?} on {name} is not a plain absolute path: pass --cwd");
        }
        cwd
    } else {
        cwd.canonicalize().map_err(|_| {
            anyhow!("its folder {} is gone here; there is nothing to carry", cwd.display())
        })?
    };
    let checkout = checkout_unless_named(&cwd, args, source).await?;
    o.preflight.dirty = Some(checkout.as_ref().is_some_and(|c| c.dirty));
    // A dry run is the preflight: it names a running turn even with --after-turn, so the caller
    // can offer Move after this turn or Move now. A real move goes on: by default it takes the
    // turn along between its tool calls (`transfer.rs` `begin_move_live`), with --after-turn
    // transfer_begin waits for the turn under its lock.
    let running_ok = args.interrupt || !args.dry_run;
    // A real move of a moving chat goes on to transfer_begin, which arbitrates it: it can safely
    // reclaim a dead driver's incomplete bundle, where refusing here strands the mark until the
    // background lease watcher. A dry run still names the move in progress.
    let arbitrated = !args.dry_run && info.get("moving").and_then(Value::as_bool) == Some(true);
    if !arbitrated && let Some(why) = plan::refusal(&info, running_ok) {
        o.error_code = preflight::session_refusal_code(&info, running_ok);
        bail!("{why}");
    }
    let home = match source {
        Source::Here => home.canonicalize().unwrap_or_else(|_| home.to_path_buf()),
        Source::Peer { .. } => home.to_path_buf(),
    };
    let group = checkout.as_ref().map(|c| c.top.clone()).unwrap_or_else(|| cwd.clone());
    // What the move writes on the target: a fresh checkout of the branch (its tracked tree at
    // HEAD); a plain folder is made empty there.
    let need = match &checkout {
        // Named targets skip auto placement's disk-floor walk, and remote trees are not local.
        Some(_) if args.host != "auto" || source.ssh().is_some() => 0,
        Some(c) => tokio::task::spawn_blocking({
            let top = c.top.clone();
            move || tree_bytes(&top)
        })
        .await?
        .unwrap_or(0),
        None => 0,
    };
    let harness = info.get("harness").and_then(Value::as_str).unwrap_or_default().to_owned();
    // The chat's own history lands there too, and its copy over the link is what takes long.
    let history = info.get("historyBytes").and_then(Value::as_u64).unwrap_or(0);
    let wire = link::wire_bytes(history);
    let stage = std::time::Instant::now();
    let pick = targets.pick(src, &group, need.saturating_add(history), &harness, wire);
    let target = waiting(&o.name, "choosing the machine", pick).await?;
    o.host = Some(target.name.clone());
    // Another machine's files are put together, looked at and put in place by this machine.
    let theirs = match source {
        Source::Peer { name, .. } if args.cwd.is_none() => Some(name.as_str()),
        _ => None,
    };
    if let Some(from) = theirs
        && !target.ssh.is_empty()
    {
        bail!(
            "files of {from} come only to this machine, not to {}: run this move there, or make \
             a folder there yourself and pass --cwd (the chat then comes without files)",
            target.name
        );
    }
    let mut remote = match target.probed.clone() {
        Some(r) => r,
        None => waiting(&o.name, "asking the target about itself", target.remote()).await?,
    };
    if remote.copy_secs.is_none() && wire > link::PROBE_OVER && !target.ssh.is_empty() {
        let ssh = target.ssh.clone();
        remote.rate = tokio::task::spawn_blocking(move || link::probe_rate(&ssh)).await?;
        remote.copy_secs = remote.rate.map(|r| link::copy_secs(wire, r));
    }
    if let (Some(secs), Some(rate)) = (remote.copy_secs, remote.rate) {
        let text = format!(
            "copying its {:.2} GB history to {} takes about {} at {} (the chat keeps running)",
            history as f64 / 1e9,
            target.name,
            super::transfer::live::duration_text(secs),
            link::rate_text(rate)
        );
        if secs > SLOW_COPY.as_secs_f64() && !args.slow_ok {
            o.error_code = Some("slow_link");
            bail!(
                "{text}: over the {} bound; pass --slow-ok, or pick a better-connected machine",
                super::transfer::live::duration_text(SLOW_COPY.as_secs_f64())
            );
        }
        if secs > link::WARN_COPY.as_secs_f64() {
            tell!("move: {text}");
        }
    }
    o.stages.add("target", stage);
    if let Some(why) = remote.lacks(&harness) {
        bail!("{} cannot take it: {why}", target.name);
    }
    let target_cwd = args.cwd.as_deref();
    let planned = plan::plan_folder(
        &cwd,
        &home,
        checkout.as_ref(),
        &remote.home,
        args.leave_dirty || args.carries_changes(),
        target_cwd,
    )
    .map_err(|e| {
        // Only classify a dirty refusal when accepting dirt makes this same plan valid.
        // A detached HEAD or missing origin must never be shown as a proceed button.
        if o.preflight.dirty == Some(true)
            && !args.leave_dirty
            && !args.carries_changes()
            && plan::plan_folder(&cwd, &home, checkout.as_ref(), &remote.home, true, target_cwd)
                .is_ok()
        {
            o.error_code = Some("dirty_worktree");
        }
        anyhow!(e)
    })?;
    // The target is asked what `transfer_receive` will ask, before anything is frozen or copied:
    // a refusal it can give without the bytes ends the move (and the dry run) here, in its words.
    let stage = std::time::Instant::now();
    let opened =
        waiting(&o.name, "opening the target's daemon", target_ask::open(&target, &remote)).await?;
    let ask = target_ask::ask(&opened.dst, &id, &info, args.as_harness.as_deref());
    let asked = waiting(&o.name, "asking the target to take it", ask).await;
    o.stages.add("ask", stage);
    let mut offer = crate::chat_secrets::Offered::default();
    let answer = match asked {
        Ok(answer) => {
            if let target_ask::Answer::Takes { lacking } = &answer {
                if let Some(line) = target_ask::lacking_text(&o.name, &target.name, lacking) {
                    tell!("{line}");
                }
                o.env_lacking = lacking.clone();
                let env = |k: &str| std::env::var(k).ok();
                let (sent, refused) = secret_offer::offered(&args.send_env, Some(lacking), env);
                refused.iter().for_each(|r| tell!("{}: {r}", o.name));
                offer = sent;
            }
            answer
        }
        Err(e) => {
            o.error_code = target_ask::refusal_code(&e);
            opened.close().await;
            return Err(e);
        }
    };
    if args.dry_run {
        opened.close().await;
        if answer == target_ask::Answer::Unasked {
            // An older acpmux there: nothing says the move would land, so the dry run does not.
            o.error_code = Some("target_unasked");
            bail!(
                "{} could not be asked whether it takes this chat: its acpmux is older than \
                 this check (update acpmux there; a move without --dry-run still asks it at \
                 the copy)",
                target.name
            );
        }
        let fresh = source.ssh().is_some() && args.cwd.is_none();
        o.cwd = Some(match &planned {
            Folder::Plain { .. } | Folder::Bundle { .. } if fresh => {
                format!("a new folder in {}", files::FRESH_ROOT)
            }
            Folder::Plain { cwd } => cwd.clone(),
            Folder::Worktree { repo, branch, subdir, snapshot: false, .. } => {
                format!("a worktree of {repo} {branch}{}", sub_text(subdir))
            }
            Folder::Worktree { repo, branch, subdir, snapshot: true, .. } if branch.is_empty() => {
                format!(
                    "a detached checkout of {repo} at HEAD{} (detached HEAD: pushed under \
                     {SNAPSHOT_REFS}, outside refs/heads)",
                    sub_text(subdir)
                )
            }
            Folder::Worktree { repo, branch, subdir, snapshot: true, .. } => format!(
                "a detached checkout of {repo} at this {branch}'s HEAD{} ({branch} is shared: \
                 never pushed; the commit goes under {SNAPSHOT_REFS}, outside refs/heads)",
                sub_text(subdir)
            ),
            Folder::Bundle { top, branch, subdir, .. } if branch.is_empty() => format!(
                "{top} at detached HEAD{} (no owner/name origin to push to: its commits go as a git bundle)",
                sub_text(subdir)
            ),
            Folder::Bundle { top, branch, subdir, .. } => format!(
                "{top} on {branch}{} (no owner/name origin to push to: its branches go as a git bundle)",
                sub_text(subdir)
            ),
        });
        return Ok(());
    }
    // Frozen from here: no prompt, turn or agent write changes the chat while its folder is
    // made, and every failure below gives it back.
    // The peer's name too: a move the watch ends records where it went, for `resolve`.
    // A source on another machine reaches neither this one nor the target by these ssh names:
    // no watch. A move whose client goes away then stays frozen there until it is ended.
    let watch = match source {
        Source::Here => {
            Some(json!({"socket": remote.socket, "ssh": target.ssh, "host": target.name}))
        }
        Source::Peer { .. } => None,
    };
    // The target's daemon: the chat's history is staged there before the freeze when both
    // daemons can (`transfer::precopy`), so the freeze moves only what follows.
    let name = o.name.clone();
    // Its client is the one the target was asked on above, before anything froze.
    let target_ask::Opened { forward, dst: dst_client, init: dst_init } = opened;
    // Both ends come back after a dropped forward or a daemon swap mid-move (`move_end.rs`).
    let dst_reach = if target.ssh.is_empty() {
        Reach::Socket { path: PathBuf::from(&remote.socket) }
    } else {
        Reach::Ssh { host: target.ssh.clone(), socket: remote.socket.clone() }
    };
    let mut src_end = MoveEnd::new("source", src, source.reach());
    let mut dst_end = MoveEnd::new("target", &dst_client, Some(dst_reach));
    // Live (`transfer_live.rs`): rounds while the chat runs, resumed from what the target holds,
    // and stopped once its estimate is past the bound the placement set (`--slow-ok`: none).
    let live = super::transfer::Live {
        max_copy: (!args.slow_ok).then_some(SLOW_COPY),
        target: target.name.clone(),
        verbose: true,
    };
    // All pre-freeze work is independent (history staging over RPC, target folder pre-staging,
    // source/target cleanup-tool probes, and lane-data pre-copy): run them concurrently so we do
    // not pay separate serial SSH handshakes before freezing the chat.
    let of = folder::FolderOf {
        cwd: &cwd,
        home: &home,
        target: &target,
        remote: &remote,
        args,
        source,
        private: None,
    };
    // No ssh name proves a machine is the person's own Mac, so its chat's file is only its word.
    let from_peer = matches!(source, Source::Peer { .. });
    if let (Source::Peer { name, .. }, Some(there)) = (source, &args.cwd) {
        tell!(
            "move: the chat uses {there} as it is. No files come from {name}; they stay there. \
             This folder is not checked and keeps the trust answer that it has."
        );
    }
    let precopy_fut = async {
        let started = std::time::Instant::now();
        let staged =
            super::transfer::precopy(&mut src_end, &mut dst_end, &dst_init, &id, &live, from_peer)
                .await?;
        let elapsed = started.elapsed();
        if staged.is_none() {
            super::transfer::whole_freeze_refusal(&mut src_end, &id).await?;
        }
        Ok::<_, anyhow::Error>((staged, elapsed))
    };
    let prestage_fut = async {
        let started = std::time::Instant::now();
        let ahead = folder::stage(&of, &name).await?;
        Ok::<_, anyhow::Error>((ahead, started.elapsed()))
    };
    let prereqs_fut = async {
        if args.cwd.is_none() && !args.leave_dirty && theirs.is_none() {
            let src_check = async {
                data::output(
                    source.ssh(),
                    "command -v python3 >/dev/null && command -v lsof >/dev/null",
                )
                .await
                .context("source move cleanup requires Python 3 and lsof; source has not frozen")
            };
            let dst_check = async {
                data::output(Some(&target.ssh), "command -v python3 >/dev/null").await.context(
                    "destination checkout readback requires Python 3; source has not frozen",
                )
            };
            tokio::try_join!(src_check, dst_check)?;
        }
        Ok::<_, anyhow::Error>(())
    };
    // Run `lane_data_fut` with cooperative cancellation inside `tokio::join!` so it is never
    // dropped mid-copy: if a sibling fails, `precopy_cancelable` shuts down active rsync/SSH
    // endpoints and removes any remote stage dir before returning.
    let (cancel_lane_tx, cancel_lane_rx) = tokio::sync::watch::channel(false);
    let (cancel_main_tx, mut cancel_main_rx) = tokio::sync::watch::channel(false);
    let main_fut = async {
        let work = async { tokio::try_join!(precopy_fut, prestage_fut, prereqs_fut) };
        tokio::select! {
            biased;
            res = work => {
                if res.is_err() {
                    let _ = cancel_lane_tx.send(true);
                }
                res
            }
            _ = cancel_main_rx.wait_for(|v| *v) => Err(anyhow!("lane-data pre-copy failed")),
        }
    };
    let lane_data_fut = async {
        let started = std::time::Instant::now();
        // Another machine's lane data stays there: nothing is written into its files later.
        let res = if let Some(c) = checkout.as_ref().filter(|_| theirs.is_none()) {
            waiting(
                &name,
                "pre-copying its lane data",
                data::precopy_cancelable(source.ssh(), &target.ssh, &c.top, cancel_lane_rx),
            )
            .await
        } else {
            Ok(None)
        };
        if res.is_err() {
            let _ = cancel_main_tx.send(true);
        }
        res.map(|data| (data, started.elapsed()))
    };
    let (main_res, lane_data_res) = tokio::join!(main_fut, lane_data_fut);
    let (mut lane_data, lane_data_err) = match lane_data_res {
        Ok((data, elapsed)) => {
            o.stages.add_duration("data.precopy", elapsed);
            (data, None)
        }
        Err(e) => (None, Some(e)),
    };
    let ((staged, precopy_elapsed), (ahead, prestage_elapsed), ()) = match main_res {
        Ok(v) => match lane_data_err {
            Some(e) => return Err(e),
            None => v,
        },
        Err(e) => {
            if let Some(data) = lane_data.take()
                && let Err(clean_err) = data.cleanup(&target.ssh).await
            {
                tracing::warn!(error = %clean_err, "lane-data stage cleanup failed");
            }
            return Err(if *cancel_lane_tx.borrow() { e } else { lane_data_err.unwrap_or(e) });
        }
    };
    o.stages.add_duration("precopy", precopy_elapsed);
    if ahead.is_some() {
        o.stages.add_duration("prestage", prestage_elapsed);
    }
    if let Some(data) = &lane_data {
        o.data_bytes = Some((data.bytes_copied, data.bytes_delta));
        o.data_paths = data.paths();
    }
    let stage = std::time::Instant::now();
    let mut begun =
        match begin_waiting(&mut src_end, &id, &name, watch, args, staged.as_ref()).await {
            Ok(begun) => begun,
            Err(e) => {
                if let Some(data) = &mut lane_data
                    && let Err(e) = data.cleanup(&target.ssh).await
                {
                    tracing::warn!(error = %e, "lane-data stage cleanup failed");
                }
                return Err(e);
            }
        };
    o.stages.add("freeze", stage);
    o.stages.froze();
    let stage = std::time::Instant::now();
    begun.as_harness = args.as_harness.clone();
    let making = async {
        let Some(from) = theirs else { return prepare(&of, o, ahead.as_ref()).await };
        let client = dst_end.client();
        let mut private = private::Private::make(client).await?;
        let put = async {
            let tree = private.tree();
            let of = folder::FolderOf { private: Some(&tree), ..of };
            let (mut record, _) = prepare(&of, o, None).await?;
            let there = record.get("cwd").and_then(Value::as_str).context("it has no folder")?;
            let published = private.publish(client, Path::new(there), &cwd).await?;
            tell!("move: {}", published.notice(from, &cwd, checkout.is_some()));
            let there = published.there.display().to_string();
            record.set("cwd", json!(there));
            o.cwd = Some(there);
            // The original stays there: this is never taken for the same folder.
            Ok((record, false))
        }
        .await;
        let left = private.discard(client).await;
        put.map_err(|e| private::refused(&e, &left))
    };
    let making = super::transfer::kept(&src_end, &begun, super::transfer::BEAT, making);
    let prepared = waiting(&name, "making its folder on the target", making).await;
    o.stages.add("folder", stage);
    let record = match prepared {
        Ok(record) => record,
        Err(e) => {
            super::transfer::abort_move(&mut src_end, &id, &begun).await;
            if let Some(data) = &mut lane_data
                && let Err(e) = data.cleanup(&target.ssh).await
            {
                tracing::warn!(error = %e, "lane-data stage cleanup failed");
            }
            o.stages.thawed();
            return Err(e);
        }
    };
    let (mut record, same_folder) = record;
    if let (Some(data), Some(c)) = (&mut lane_data, &checkout) {
        let stage = std::time::Instant::now();
        let finishing = async {
            let there =
                record.get("cwd").and_then(Value::as_str).context("move target has no folder")?;
            let mut top = PathBuf::from(there);
            for _ in cwd
                .strip_prefix(&c.top)
                .context("session folder is outside its checkout")?
                .components()
            {
                if !top.pop() {
                    bail!("target folder is shorter than the source subfolder");
                }
            }
            data.finish(source.ssh(), &target.ssh, &c.top, &top).await
        };
        let finishing = super::transfer::kept(&src_end, &begun, super::transfer::BEAT, finishing);
        let installed = waiting(&name, "finishing its lane data", finishing).await;
        o.data_bytes = Some((data.bytes_copied, data.bytes_delta));
        o.stages.add("data.delta", stage);
        if let Err(e) = data.cleanup(&target.ssh).await {
            tracing::warn!(error = %e, "lane-data stage cleanup failed");
        }
        if let Err(e) = installed {
            super::transfer::abort_move(&mut src_end, &id, &begun).await;
            o.stages.thawed();
            return Err(e);
        }
        record.set("laneData", json!(o.data_paths));
    }
    let source_top = checkout.as_ref().map(|c| c.top.clone()).unwrap_or_else(|| cwd.clone());
    let checking = async {
        let mut destination_top =
            PathBuf::from(record.get("cwd").and_then(Value::as_str).context("target has no cwd")?);
        if let Some(c) = &checkout {
            for _ in cwd.strip_prefix(&c.top)?.components() {
                destination_top.pop();
            }
        }
        // same_folder describes a complete copy for namespace rebinding, not physical
        // path identity. Only a complete copy can retire its source. Explicit folder
        // overrides retain their source, as do checkouts another local session uses.
        let retire_source = args.cwd.is_none()
            && !args.leave_dirty
            && same_folder
            && cleanup::exclusive(src, &id, &source_top).await?;
        if retire_source {
            let stage = std::time::Instant::now();
            o.readback =
                Some(cleanup::readback(source, &target.ssh, &source_top, &destination_top).await?);
            o.stages.add("readback", stage);
        }
        Ok::<_, anyhow::Error>(retire_source)
    };
    let readback = super::transfer::kept(&src_end, &begun, super::transfer::BEAT, checking).await;
    let retire_source = match readback {
        Ok(retire) => retire,
        Err(e) => {
            super::transfer::abort_move(&mut src_end, &id, &begun).await;
            o.stages.thawed();
            return Err(e);
        }
    };
    let there = record.get("cwd").and_then(Value::as_str).map(|cwd| super::transfer::There {
        cwd: cwd.to_owned(),
        same_folder,
        offer,
    });
    begun.vm_boundary = target.vm_boundary;
    begun.from_peer = from_peer;
    let stays = theirs.and(o.cwd.clone());
    let stage = std::time::Instant::now();
    let finished = waiting(
        &name,
        "copying the chat to the target",
        super::transfer::finish_move(
            &mut src_end,
            &mut dst_end,
            &dst_init,
            &id,
            &begun,
            there,
            None,
            record,
        ),
    )
    .await;
    o.stages.add("copy", stage);
    o.stages.thawed();
    src_end.close().await;
    let moved = match finished {
        Ok(moved) => moved,
        Err(e) => {
            dst_end.close().await;
            return Err(match stays {
                Some(cwd) => e.context(format!("its files stay in {cwd}, not trusted")),
                None => e,
            });
        }
    };
    targets.placed(&target.name);
    o.moved = true;
    o.there = moved.get("sessionId").and_then(Value::as_str).map(str::to_owned);
    if let Some(there) = o.there.clone() {
        o.arrival_key = Some(arrival_key(&target, &there));
    }
    let mut target_info: Option<Value> = None;
    if retire_source {
        let stage = std::time::Instant::now();
        let verified = async {
            let there = o.there.as_deref().context("committed target has no session id")?;
            let info =
                dst_end.client().request(method::MUX_INFO, json!({"sessionId": there})).await?;
            target_info = Some(info.clone());
            if info.get("cwd").and_then(Value::as_str) != o.cwd.as_deref() {
                bail!("committed target cwd did not read back; source retained");
            }
            if !cleanup::exclusive(src, &id, &source_top).await? {
                bail!("another source session now uses the checkout; source retained");
            }
            cleanup::retire(source, &source_top, o.readback.as_ref().context("missing readback")?)
                .await
        }
        .await;
        o.stages.add("cleanup", stage);
        match verified {
            Ok(()) => o.source_retained = false,
            Err(e) => {
                o.error = Some(format!("session moved, but source cleanup did not complete: {e:#}"))
            }
        }
    }
    if args.resume_there
        && let Some(there) = o.there.clone()
    {
        // Moved whatever this says: a failed resume leaves the chat there with its queue held.
        let dst = dst_end.client();
        let info = match target_info {
            Some(info) => Ok(info),
            None => dst.request(method::MUX_INFO, json!({"sessionId": there})).await,
        };
        let resumed = match info {
            Ok(info) => super::extra::resume_held(dst, &there, &info).await,
            Err(e) => Err(e),
        };
        o.resumed = resumed.map_err(|e| format!("{e:#}"));
    }
    dst_end.close().await;
    if let Some(forward) = forward {
        forward.close().await;
    }
    if let Some(name) = moved.get("name").and_then(Value::as_str) {
        o.name = name.to_owned();
    }
    Ok(())
}

/// Parses the initiating daemon's `_acpmux/peers` reply into `(name, ssh_destination, vm_boundary)`
/// rows so `--from A --host B` always uses the initiating daemon's `vmBoundary` setting for `B`.
pub(super) fn parse_peer_targets(peers: &Value) -> Vec<(String, String, bool)> {
    peers
        .get("peers")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|p| {
            let name = p.get("name").and_then(Value::as_str)?;
            let url = p.get("url").and_then(Value::as_str)?;
            let t = crate::peer::ssh_target(url).ok()?;
            let vm = p.get("vmBoundary") == Some(&Value::Bool(true))
                || crate::hub::agent_vm::registry_agent_vm(name, url);
            // The daemon's own socket is reached as the ssh login, not another user.
            Some((name.to_owned(), t.destination, vm))
        })
        .collect()
}
