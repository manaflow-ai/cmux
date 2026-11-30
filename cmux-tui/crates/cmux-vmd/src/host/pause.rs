//! Pausing and resuming: in memory, or written out to disk (full or diff snapshot) and
//! restored into a new Firecracker in the machine's own slot; the slot waits for a killed
//! Firecracker to exit first.

use super::*;

impl Host {
    /// Kill machine `id`'s Firecracker behind `dir` ([`Host::kill_vmm`]; with no id, the pid
    /// kill); one still exiting is held against `slot`. Out of the reaper's set first: a
    /// Firecracker ended on purpose is not a lost machine.
    pub(super) async fn kill_in_slot(&self, id: Option<&str>, dir: &Path, pid: u32, slot: u16) {
        self.lock_state().children.remove(&pid);
        let exiting = match id {
            Some(id) => self.kill_vmm(id, dir, pid).await,
            None if pid != 0 => cmd::kill_firecracker(&self.api_sock(dir), pid).await,
            None => None,
        };
        if let Some(e) = exiting {
            eprintln!(
                "cmux-vmd: firecracker {pid} in slot {slot} still exiting; the next start there waits"
            );
            self.lock_state().exiting.insert(slot, e);
        }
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

    /// Pause with the host's default: in memory, or to disk when `pause_to_disk` is set.
    pub async fn pause(&self, id: &str) -> Result<serde_json::Value> {
        self.pause_to(id, self.cfg.pause_to_disk).await
    }

    /// Pause a machine. `to_disk` also writes it out (full snapshot into its own directory, then
    /// Firecracker exits), so it holds no RAM and survives a host reboot; a machine already paused
    /// in memory can be written out this way too.
    pub async fn pause_to(&self, id: &str, to_disk: bool) -> Result<serde_json::Value> {
        let lock = self.machine_lock(id);
        let _g = lock.lock().await;
        let m = self.machine(id)?;
        if m.state == RunState::Paused && (m.on_disk || !to_disk) {
            return Err(VmdError::InvalidState { operation: "pause", state: "paused" });
        }
        self.pause_locked(id, to_disk).await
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
    /// Firecracker is stopped only after that, so a failure leaves the machine as it was. A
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
                    "snapshot_type": "Diff",
                    "snapshot_path": self.fc_path(&dir, &next.join("vmstate")),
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
                    "snapshot_type": "Full",
                    "snapshot_path": self.fc_path(&dir, &next.join("vmstate")),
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
        self.kill_in_slot(Some(id), &dir, m.pid, m.slot).await;
        if cmd::firecracker_pid(&api).await.is_some() {
            let _ = tokio::fs::remove_dir_all(&next).await;
            if was_running {
                let _ = fc::call(&api, "PATCH", "/vm", Some(&json!({"state": "Resumed"}))).await;
            }
            return Err(anyhow!("firecracker for {id} would not stop; left it in memory").into());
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
        Ok(json!({
            "pause_ms": pause_ms, "write_ms": write_ms, "merge_ms": merge_ms, "mem_bytes": mem_bytes,
            "snapshot_type": kind, "written_bytes": written_bytes, "on_disk": true,
        }))
    }

    pub async fn resume(&self, id: &str) -> Result<serde_json::Value> {
        let lock = self.machine_lock(id);
        let _g = lock.lock().await;
        let m = self.machine(id)?;
        if m.state == RunState::Running {
            return Err(VmdError::InvalidState { operation: "resume", state: "running" });
        }
        self.refuse_if_draining()?; // even in memory: a draining host is about to reboot
        self.lock_state().model_paused.remove(id);
        self.resume_locked(id).await
    }

    /// Resume a paused machine (from memory, or from disk when it was written out) and mark it
    /// active, so the idle sweep counts from now; the caller holds its machine lock.
    pub(super) async fn resume_locked(&self, id: &str) -> Result<serde_json::Value> {
        let m = self.machine(id)?;
        let resumed = if m.on_disk {
            self.resume_from_disk(id, &m).await
        } else {
            self.resume_in_memory(id).await
        };
        if resumed.is_ok() {
            self.lock_state().last_active.insert(id.to_owned(), Instant::now());
        }
        resumed
    }

    pub(super) async fn resume_in_memory(&self, id: &str) -> Result<serde_json::Value> {
        let t = Instant::now();
        fc::call(
            &self.api_sock(&self.machine_dir(id)),
            "PATCH",
            "/vm",
            Some(&json!({"state": "Resumed"})),
        )
        .await?;
        let resume_ms = ms(t);
        self.set_state(id, RunState::Running).await?;
        let clock = sync_clock(&self.vsock_path(&self.machine_dir(id))).await;
        Ok(json!({"resume_ms": resume_ms, "clock": clock}))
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
                self.kill_in_slot(Some(id), &dir, pid, m.slot).await;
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
