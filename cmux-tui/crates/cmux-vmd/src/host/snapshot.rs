//! Snapshots and forks: a full snapshot of a machine, and a new machine restored from one.

use super::*;

impl Host {
    /// Full snapshot: pause, write vmstate and memory, copy the disk while still paused (so it
    /// matches memory), then resume if it was running.
    pub async fn snapshot(&self, id: &str) -> Result<(SnapshotMeta, serde_json::Value)> {
        let lock = self.machine_lock(id);
        let _g = lock.lock().await;
        let m = self.machine(id)?;
        let mdir = self.machine_dir(id);
        let api = self.api_sock(&mdir);
        let sid = new_id("snap");
        let sdir = self.snapshot_dir(&sid);
        tokio::fs::create_dir_all(&sdir).await?;
        let t = Instant::now();
        if m.state == RunState::Running {
            fc::call(&api, "PATCH", "/vm", Some(&json!({"state": "Paused"}))).await?;
        }
        let pause_ms = ms(t);
        let result = async {
            let t = Instant::now();
            if m.on_disk {
                // No Firecracker to ask: the pause snapshot already is one. Jailed, the copies
                // never follow a link the jail planted (`jail::copy_out`).
                let pause = mdir.join(PAUSE_DIR);
                for f in ["vmstate", "mem"] {
                    match self.cfg.jail {
                        Some(_) => copy_out(pause.join(f), sdir.join(f)).await?,
                        None => copy_disk(&pause.join(f), &sdir.join(f)).await?,
                    }
                }
            } else {
                // A jailed Firecracker writes only inside its chroot: into its out dir, then the
                // files move to the snapshot and go back to root, read only.
                let out = match &self.cfg.jail {
                    Some(j) => {
                        let out = mdir.join(SNAPSHOT_OUT);
                        tokio::fs::create_dir_all(&out).await?;
                        jail::own(&out, j.uid(m.slot))?;
                        out
                    }
                    None => sdir.clone(),
                };
                fc::call(
                    &api,
                    "PUT",
                    "/snapshot/create",
                    Some(&json!({
                        "snapshot_type": "Full",
                        "snapshot_path": self.fc_path(&mdir, &out.join("vmstate")),
                        "mem_file_path": self.fc_path(&mdir, &out.join("mem")),
                    })),
                )
                .await?;
                // The VMM is still alive and may hold the files open, so they are copied to new
                // root-owned inodes (a reflink where it can) rather than moved and sealed.
                if self.cfg.jail.is_some() {
                    for f in ["vmstate", "mem"] {
                        copy_out(out.join(f), sdir.join(f)).await?;
                    }
                }
            }
            if !m.on_disk {
                // Firecracker restarts its dirty-page log at every snapshot, so a diff from here
                // would miss what the guest wrote before this one: the next write-out is full.
                if let Some(mm) = self.lock_state().machines.get_mut(id) {
                    mm.dirty_base = false;
                }
            }
            let snapshot_ms = ms(t);
            let t = Instant::now();
            copy_disk(&mdir.join("rootfs.ext4"), &sdir.join("rootfs.ext4")).await?;
            if m.shared_base {
                link_base(&mdir.join("base.ext4"), &sdir.join("base.ext4")).await?;
            }
            Ok::<_, VmdError>((snapshot_ms, ms(t)))
        }
        .await;
        let clock = if m.state == RunState::Running {
            fc::call(&api, "PATCH", "/vm", Some(&json!({"state": "Resumed"}))).await?;
            // The pause spanned the memory write and the disk copy.
            sync_clock(&self.vsock_path(&mdir)).await
        } else {
            serde_json::Value::Null
        };
        if self.cfg.jail.is_some() {
            let _ = tokio::fs::remove_dir_all(mdir.join(SNAPSHOT_OUT)).await;
        }
        let (snapshot_ms, disk_ms) = match result {
            Ok(r) => r,
            Err(e) => {
                let _ = tokio::fs::remove_dir_all(&sdir).await;
                return Err(e);
            }
        };
        let meta = SnapshotMeta {
            id: sid.clone(),
            source_machine: id.to_owned(),
            image: m.image,
            vcpus: m.vcpus,
            mem_mib: m.mem_mib,
            egress: m.egress,
            created_unix_ms: now_ms(),
            shared_base: m.shared_base,
            last_used_unix_ms: 0,
        };
        write_json(&sdir.join("meta.json"), &meta).await?;
        self.lock_state().snapshots.insert(sid, meta.clone());
        Ok((
            meta,
            json!({"pause_ms": pause_ms, "snapshot_ms": snapshot_ms, "disk_ms": disk_ms, "total_ms": ms(t), "clock": clock}),
        ))
    }

    /// A new running machine from a snapshot. Memory is mapped from the snapshot file (pages load
    /// on first touch and stay shared until written), so many forks of one snapshot are cheap.
    /// Timing: `restore_ms` is snapshot load plus resume; `ready_ms` adds the agent's first answer.
    pub async fn fork(
        &self,
        sid: &str,
        req: CreateRequest,
    ) -> Result<(MachineMeta, serde_json::Value)> {
        self.ensure_snapshot_local(sid).await?;
        let snap = {
            let mut st = self.lock_state();
            let snap = st.snapshots.get_mut(sid).ok_or(VmdError::SnapshotNotFound)?;
            snap.last_used_unix_ms = now_ms();
            let snap = snap.clone();
            *st.snap_readers.entry(sid.to_owned()).or_default() += 1;
            snap
        };
        let _reading = SnapReader { host: self, sid };
        let _ = write_json(&self.snapshot_dir(sid).join("meta.json"), &snap).await;
        let egress = req.egress.clone().unwrap_or_else(|| snap.egress.clone());
        egress.validate().map_err(|e| VmdError::InvalidInput(format!("{e:#}")))?;
        let _held = self.reserve_evicting(snap.mem_mib).await?;
        let sdir = self.snapshot_dir(sid);
        let id = new_id("vm");
        let t_all = Instant::now();
        let (dir, slot) = self.prepare(&id, &egress).await?;
        let net_ms = ms(t_all);
        let t = Instant::now();
        let disk = async {
            if snap.shared_base {
                link_base(&sdir.join("base.ext4"), &dir.join("base.ext4")).await?;
            }
            self.copy_checked(&sdir.join("rootfs.ext4"), &dir).await
        }
        .await;
        if let Err(e) = disk {
            self.abandon(&dir, &slot, None).await;
            return Err(e);
        }
        let staged = async {
            let vmstate = self.fc_input(&dir, &sdir.join("vmstate"), "snapshot.vmstate").await?;
            let mem = self.fc_input(&dir, &sdir.join("mem"), "snapshot.mem").await?;
            Ok::<_, VmdError>((vmstate, mem))
        };
        let (vmstate, mem) = match staged.await {
            Ok(s) => s,
            Err(e) => {
                self.abandon(&dir, &slot, None).await;
                return Err(e);
            }
        };
        let disk_ms = ms(t);
        let pid = match self.spawn_firecracker(&dir, &slot, snap.vcpus, snap.mem_mib).await {
            Ok(p) => p,
            Err(e) => {
                self.abandon(&dir, &slot, None).await;
                return Err(e);
            }
        };
        let api = self.api_sock(&dir);
        let t = Instant::now();
        let restored = async {
            fc::call(
                &api,
                "PUT",
                "/snapshot/load",
                Some(&json!({
                    "snapshot_path": vmstate,
                    "mem_backend": {"backend_type": "File", "backend_path": mem},
                    "resume_vm": false,
                })),
            )
            .await?;
            // The snapshot keeps the MMDS config but not its data: each clone
            // gets its own instance id before it runs, so cmux-host sees a new
            // machine and makes fresh per-instance keys.
            fc::call(&api, "PUT", "/mmds", Some(&mmds_data(&id))).await?;
            fc::call(&api, "PATCH", "/vm", Some(&json!({"state": "Resumed"}))).await?;
            Ok::<_, anyhow::Error>(ms(t))
        }
        .await;
        let restore_ms = match restored {
            Ok(r) => r,
            Err(e) => {
                let console = tail(&dir.join("console.log"), 2000);
                self.abandon(&dir, &slot, Some(pid)).await;
                return Err(e.context(format!("restore failed; console tail:\n{console}")).into());
            }
        };
        let ready = vsock::wait_ready(&self.vsock_path(&dir), Duration::from_secs(10)).await;
        let ready_ms = ms(t);
        if let Err(e) = ready {
            self.abandon(&dir, &slot, Some(pid)).await;
            return Err(e.context("forked guest agent never answered").into());
        }
        // The snapshot's clock is the bake's: step it to now before cmux-host looks again.
        let clock = sync_clock(&self.vsock_path(&dir)).await;
        let name = if req.name.is_empty() { id.clone() } else { req.name.clone() };
        let mut labels = req.labels;
        labels.entry("cmux.vmd/forked-from".into()).or_insert_with(|| sid.to_owned());
        let meta = MachineMeta {
            id: id.clone(),
            name,
            image: snap.image,
            vcpus: snap.vcpus,
            mem_mib: snap.mem_mib,
            labels,
            egress,
            slot: slot.n,
            pid,
            state: RunState::Running,
            from_snapshot: Some(sid.to_owned()),
            created_unix_ms: now_ms(),
            on_disk: false,
            state_since_ms: now_ms(),
            shared_base: snap.shared_base,
            lost: None,
            dirty_base: false,
            own_mem: false,
        };
        write_json(&self.meta_path(&id), &meta).await?;
        self.lock_state().machines.insert(id, meta.clone());
        Ok((
            meta,
            json!({"net_ms": net_ms, "disk_ms": disk_ms, "restore_ms": restore_ms, "ready_ms": ready_ms, "total_ms": ms(t_all), "clock": clock}),
        ))
    }
}
