//! Pausing a machine to disk and back (a full or diff write-out under `pause/`), the slot
//! hand-off between one Firecracker and the next, and the snapshot collector.

use super::*;

impl Host {
    /// Kill the Firecracker behind `dir`; one still exiting is held against `slot`. It leaves the
    /// reaper's set first: a Firecracker ended on purpose is not a lost machine (host/lost.rs).
    /// True when a kill was sent: the process is then going and cannot be kept, even if its exit
    /// outlasts the wait here.
    pub(super) async fn kill_in_slot(&self, id: &str, dir: &Path, pid: u32, slot: u16) -> bool {
        self.lock_state().children.remove(&pid);
        if let Some(j) = &self.cfg.jail
            && !id.is_empty()
            && j.kill(id).await
        {
            return true;
        }
        if pid == 0 {
            return false;
        }
        let kill = cmd::kill_firecracker(&self.api_sock(dir), pid).await;
        let sent = kill.sent();
        if let cmd::Kill::Exiting(e) = kill {
            eprintln!(
                "cmux-vmd: firecracker {pid} in slot {slot} still exiting; the next start there waits"
            );
            self.lock_state().exiting.insert(slot, e);
        }
        sent
    }

    /// Wait for the slot's previous Firecracker to exit: until it has, its tap device is busy and
    /// a new Firecracker there fails with EBUSY.
    pub(super) async fn settle_slot(&self, slot: u16) -> Result<()> {
        let Some(e) = self.lock_state().exiting.remove(&slot) else { return Ok(()) };
        if e.wait(SLOT_SETTLE).await {
            return Ok(());
        }
        let pid = e.pid();
        self.lock_state().exiting.insert(slot, e);
        Err(anyhow!(
            "the previous firecracker in slot {slot} (pid {pid}) has not exited after {} s; try again",
            SLOT_SETTLE.as_secs()
        )
        .into())
    }

    /// Delete the snapshots [`diskstate::plan_gc`] picks under `snapshot_ttl` and
    /// `disk_budget_bytes`. Held: one a template names, one a machine still maps (forked from it
    /// and never written out), one a fork is reading. Machines are never deleted for space.
    pub async fn gc(&self) -> serde_json::Value {
        let pinned = self.template_snapshots();
        let root = self.cfg.root.clone();
        let (snaps, ids) = {
            let st = self.lock_state();
            let mapped: HashSet<&str> = st
                .machines
                .values()
                .filter(|m| !m.on_disk && !m.own_mem)
                .filter_map(|m| m.from_snapshot.as_deref())
                .collect();
            let snaps: Vec<(String, u64, bool)> = st
                .snapshots
                .values()
                .map(|s| {
                    let held = pinned.contains(&s.id)
                        || mapped.contains(s.id.as_str())
                        || st.snap_readers.contains_key(&s.id);
                    (s.id.clone(), s.last_used_unix_ms.max(s.created_unix_ms), held)
                })
                .collect();
            let ids: Vec<String> = st.machines.keys().cloned().collect();
            (snaps, ids)
        };
        let sizes = tokio::task::spawn_blocking(move || {
            let snaps: Vec<diskstate::SnapUse> = snaps
                .into_iter()
                .map(|(id, used, held)| diskstate::SnapUse {
                    bytes: diskstate::allocated_bytes(&root.join("snapshots").join(&id)),
                    id,
                    last_used_ms: used,
                    held,
                })
                .collect();
            let machines: u64 = ids
                .iter()
                .map(|id| diskstate::allocated_bytes(&root.join("machines").join(id)))
                .sum();
            (snaps, machines)
        })
        .await;
        let Ok((snaps, machine_bytes)) = sizes else { return serde_json::Value::Null };
        let ttl_ms =
            self.cfg.snapshot_ttl.map(|d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX));
        let doomed =
            diskstate::plan_gc(&snaps, now_ms(), ttl_ms, self.cfg.disk_budget_bytes, machine_bytes);
        let mut deleted = Vec::new();
        for sid in doomed {
            // With a cold tier, a snapshot leaves this disk only once the store holds it.
            if !self.cold_keeps(&sid).await {
                continue;
            }
            // Re-check under the lock: a fork may have started reading it since.
            let gone = {
                let mut st = self.lock_state();
                if st.snap_readers.contains_key(&sid) { None } else { st.snapshots.remove(&sid) }
            };
            if gone.is_some() {
                match tokio::fs::remove_dir_all(self.snapshot_dir(&sid)).await {
                    Ok(()) => deleted.push(sid),
                    Err(e) => eprintln!("cmux-vmd: gc: removing snapshot {sid}: {e}"),
                }
            }
        }
        if !deleted.is_empty() {
            eprintln!("cmux-vmd: gc deleted snapshots {}", deleted.join(", "));
        }
        let total: u64 = machine_bytes + snaps.iter().map(|s| s.bytes).sum::<u64>();
        let report = json!({
            "at_unix_ms": now_ms(), "deleted": deleted, "disk_bytes_before": total,
            "held": snaps.iter().filter(|s| s.held).count(),
        });
        self.lock_state().gc_last = report.clone();
        report
    }

    /// Pause a machine, writing it out when `to_disk`; the caller holds its machine lock.
    pub(super) async fn pause_locked(&self, id: &str, to_disk: bool) -> Result<serde_json::Value> {
        let m = self.machine(id)?;
        if to_disk {
            return self.write_out(id, &m).await;
        }
        let t = Instant::now();
        fc::call(
            &self.api_sock(&self.machine_dir(id)),
            "PATCH",
            "/vm",
            Some(&json!({"state": "Paused"})),
        )
        .await?;
        let pause_ms = ms(t);
        self.set_state(id, RunState::Paused).await?;
        Ok(json!({"pause_ms": pause_ms, "on_disk": false}))
    }

    /// Write machine `id` to `<dir>/pause` and stop its Firecracker. The caller holds its lock.
    /// The new snapshot lands in `pause.next` first and replaces `pause` only once complete, and
    /// Firecracker is stopped only after that, so a failure to write leaves the machine as it
    /// was; after the kill there is no way back (see [`Host::stop_and_commit`]). A
    /// machine loaded from `pause/` with dirty pages tracked (`dirty_base`) writes a diff, which
    /// is merged onto `pause/mem` once Firecracker is gone; a refused diff falls back to full.
    pub(super) async fn write_out(&self, id: &str, m: &MachineMeta) -> Result<serde_json::Value> {
        let dir = self.machine_dir(id);
        let api = self.api_sock(&dir);
        let next = dir.join(PAUSE_NEXT_DIR);
        let t = Instant::now();
        let was_running = m.state == RunState::Running;
        if was_running {
            fc::call(&api, "PATCH", "/vm", Some(&json!({"state": "Paused"}))).await?;
        }
        let pause_ms = ms(t);
        let t = Instant::now();
        let pause = dir.join(PAUSE_DIR);
        let diff_ok = self.cfg.diff_pause && m.dirty_base && pause.join("mem").is_file();
        let written = async {
            let _ = tokio::fs::remove_dir_all(&next).await;
            tokio::fs::create_dir_all(&next).await?;
            // Jailed, the VMM writes as its own uid, inside its chroot.
            if let Some(j) = &self.cfg.jail {
                jail::own(&next, j.uid(m.slot))?;
            }
            let mut kind = "full";
            if diff_ok {
                let diff = fc::call(&api, "PUT", "/snapshot/create", Some(&json!({
                    "snapshot_type": "Diff", "snapshot_path": self.fc_path(&dir, &next.join("vmstate")),
                    "mem_file_path": self.fc_path(&dir, &next.join(diskstate::MEM_DIFF)),
                }))).await;
                match diff {
                    Ok(_) => kind = "diff",
                    Err(e) => {
                        eprintln!("cmux-vmd: machine {id}: diff write-out refused ({e:#}); writing it in full");
                        let _ = tokio::fs::remove_file(next.join(diskstate::MEM_DIFF)).await;
                    }
                }
            }
            if kind == "full" {
                fc::call(&api, "PUT", "/snapshot/create", Some(&json!({
                    "snapshot_type": "Full", "snapshot_path": self.fc_path(&dir, &next.join("vmstate")),
                    "mem_file_path": self.fc_path(&dir, &next.join("mem")),
                }))).await?;
            }
            tokio::fs::write(next.join(diskstate::COMPLETE), b"").await?;
            Ok::<_, VmdError>(kind)
        }
        .await;
        let kind = *written.as_ref().unwrap_or(&"full");
        let written = written.map(|_| ());
        let written_bytes = diskstate::allocated_bytes(&next.join(if kind == "diff" {
            diskstate::MEM_DIFF
        } else {
            "mem"
        }));
        if let Err(e) = written {
            let _ = tokio::fs::remove_dir_all(&next).await;
            if was_running {
                let _ = fc::call(&api, "PATCH", "/vm", Some(&json!({"state": "Resumed"}))).await;
            }
            return Err(e);
        }
        let write_ms = ms(t);
        let (merge_ms, mem_bytes) = self.stop_and_commit(id, m, was_running, VMM_EXIT_WAIT).await?;
        Ok(json!({
            "pause_ms": pause_ms, "write_ms": write_ms, "merge_ms": merge_ms, "mem_bytes": mem_bytes,
            "snapshot_type": kind, "written_bytes": written_bytes, "on_disk": true,
        }))
    }

    /// The second half of [`Host::write_out`]: `pause.next` holds the complete write-out; stop the
    /// Firecracker and make it the machine's `pause`. Once the kill is sent the write-out is the
    /// only copy of the machine, so from there it is committed whatever the process looks like:
    /// a killed VMM with a large guest answers on its socket for seconds after the kill (its
    /// memory is still being freed), and taking that for "would not stop" deleted the write-out
    /// of a machine whose process was gone a moment later. Returns the merge time and the memory
    /// file's size.
    pub(super) async fn stop_and_commit(
        &self,
        id: &str,
        m: &MachineMeta,
        was_running: bool,
        exit_wait: Duration,
    ) -> Result<(f64, u64)> {
        let dir = self.machine_dir(id);
        let api = self.api_sock(&dir);
        let next = dir.join(PAUSE_NEXT_DIR);
        let pause = dir.join(PAUSE_DIR);
        // Its guest is paused and its Firecracker is about to be ended on purpose: from here it
        // is not a running machine, so neither the reaper nor a guest call's watcher takes the
        // exit for a crash and marks it lost.
        if let Some(mm) = self.lock_state().machines.get_mut(id) {
            mm.state = RunState::Paused;
        }
        let killed = self.kill_in_slot(id, &dir, m.pid, m.slot).await;
        if !killed && cmd::firecracker_pid(&api).await.is_some() {
            // No kill was sent (the socket is not this machine's pid): it is intact in memory.
            if let Some(mm) = self.lock_state().machines.get_mut(id) {
                mm.state = m.state;
            }
            let _ = tokio::fs::remove_dir_all(&next).await;
            if was_running {
                let _ = fc::call(&api, "PATCH", "/vm", Some(&json!({"state": "Resumed"}))).await;
            }
            return Err(anyhow!("firecracker for {id} was not killed; left it in memory").into());
        }
        if killed && !cmd::wait_firecracker_gone(&api, exit_wait).await {
            eprintln!(
                "cmux-vmd: ERROR: firecracker for {id} (pid {}) still answers {} s after its kill; \
                 keeping its write-out and taking the machine as paused on disk",
                m.pid,
                exit_wait.as_secs()
            );
        }
        // The jailer leaves the cgroup behind; the resume's jailer makes a fresh one.
        if let Some(j) = &self.cfg.jail {
            j.remove_cgroup(id).await;
        }
        let t = Instant::now();
        let (n2, p2) = (next.clone(), pause.clone());
        tokio::task::spawn_blocking(move || diskstate::finish_write_out(&n2, &p2))
            .await
            .map_err(anyhow::Error::from)?
            .map_err(anyhow::Error::from)?;
        let merge_ms = ms(t);
        for s in [self.api_sock(&dir), self.vsock_path(&dir)] {
            let _ = tokio::fs::remove_file(s).await;
        }
        let mem_bytes = std::fs::metadata(pause.join("mem")).map(|f| f.len()).unwrap_or(0);
        let meta = {
            let mut st = self.lock_state();
            let mm = st.machines.get_mut(id).ok_or(VmdError::MachineNotFound)?;
            mm.state = RunState::Paused;
            mm.on_disk = true;
            mm.own_mem = true;
            mm.dirty_base = false;
            mm.pid = 0;
            mm.state_since_ms = now_ms();
            mm.clone()
        };
        write_json(&self.meta_path(id), &meta).await?;
        // The VMM that wrote it is gone (its whole cgroup): give the image back to root, read
        // only. A refusal (a symlink or hard link it planted) leaves the machine on disk with the
        // image still the jail's: its resume reads it inside the jail, and a snapshot of it goes
        // through `jail::copy_out`, which refuses the same links, so root never reads through one.
        if self.cfg.jail.is_some()
            && let Err(e) = jail::seal_dir(&pause, &["vmstate", "mem"])
        {
            eprintln!("cmux-vmd: sealing the pause image of {id}: {e:#}");
        }
        Ok((merge_ms, mem_bytes))
    }

    /// Start a new Firecracker in the machine's own directory and slot and load `pause/`. On
    /// failure the machine stays paused on disk. The caller holds its lock.
    pub(super) async fn resume_from_disk(
        &self,
        id: &str,
        m: &MachineMeta,
    ) -> Result<serde_json::Value> {
        let _held = self.reserve_evicting(m.mem_mib).await?;
        let dir = self.machine_dir(id);
        let pause = dir.join(PAUSE_DIR);
        let slot = Slot { n: m.slot };
        for s in [self.api_sock(&dir), self.vsock_path(&dir)] {
            let _ = tokio::fs::remove_file(s).await;
        }
        let t = Instant::now();
        let pid = self.spawn_firecracker(&dir, &slot, m.vcpus, m.mem_mib).await?;
        let api = self.api_sock(&dir);
        let restored = async {
            fc::call(
                &api,
                "PUT",
                "/snapshot/load",
                Some(&json!({
                    "snapshot_path": self.fc_path(&dir, &pause.join("vmstate")),
                    "mem_backend": {"backend_type": "File", "backend_path": self.fc_path(&dir, &pause.join("mem"))},
                    "track_dirty_pages": self.cfg.diff_pause,
                    "resume_vm": false,
                })),
            )
            .await?;
            fc::call(&api, "PUT", "/mmds", Some(&mmds_data(id))).await?;
            fc::call(&api, "PATCH", "/vm", Some(&json!({"state": "Resumed"}))).await?;
            let restore_ms = ms(t);
            vsock::wait_ready(&self.vsock_path(&dir), DISK_RESUME_READY)
                .await
                .context("guest agent never answered after resume from disk")?;
            Ok::<_, anyhow::Error>(restore_ms)
        }
        .await;
        let restore_ms = match restored {
            Ok(r) => r,
            Err(e) => {
                let console = tail(&dir.join("console.log"), 2000);
                self.kill_in_slot(id, &dir, pid, m.slot).await;
                if let Some(j) = &self.cfg.jail {
                    j.remove_cgroup(id).await;
                }
                return Err(e
                    .context(format!("resume from disk failed; console tail:\n{console}"))
                    .into());
            }
        };
        let ready_ms = ms(t);
        let clock = sync_clock(&self.vsock_path(&dir)).await;
        let meta = {
            let mut st = self.lock_state();
            let mm = st.machines.get_mut(id).ok_or(VmdError::MachineNotFound)?;
            mm.state = RunState::Running;
            mm.on_disk = false;
            mm.dirty_base = self.cfg.diff_pause;
            mm.pid = pid;
            mm.state_since_ms = now_ms();
            mm.clone()
        };
        write_json(&self.meta_path(id), &meta).await?;
        // The memory file is MAP_PRIVATE-mapped by the new Firecracker; `pause/` stays until the
        // next write-out replaces it or the machine is deleted.
        Ok(
            json!({"resume_ms": restore_ms, "ready_ms": ready_ms, "from_disk": true, "clock": clock}),
        )
    }
}
