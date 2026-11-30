//! Where a machine's files, sockets and meta live, plain or under the jailer, and how its
//! Firecracker is stopped and its files removed.

use std::path::{Path, PathBuf};

use super::{Host, Result};
use crate::{cmd, jail};

impl Host {
    /// Machine `id`'s directory: under the jailer, its chroot (Firecracker's `/`).
    pub(super) fn machine_dir(&self, id: &str) -> PathBuf {
        match self.cfg.jail {
            Some(_) => jail::chroot_dir(&self.cfg.root, &self.cfg.firecracker, id),
            None => self.cfg.root.join("machines").join(id),
        }
    }

    /// The directory each machine's directory (or, jailed, its chroot's parent) is made in.
    pub(super) fn machines_base(&self) -> PathBuf {
        match self.cfg.jail {
            Some(_) => jail::machines_base(&self.cfg.root, &self.cfg.firecracker),
            None => self.cfg.root.join("machines"),
        }
    }

    /// Firecracker's API socket for machine directory `dir`. Jailed it sits in the chroot's
    /// `run/`, the one directory the jail owns; the chroot's top stays root's.
    pub(super) fn api_sock(&self, dir: &Path) -> PathBuf {
        match self.cfg.jail {
            Some(_) => dir.join(jail::RUN_DIR).join("api.sock"),
            None => dir.join("api.sock"),
        }
    }

    /// The vsock's host socket for machine directory `dir`, beside [`Host::api_sock`].
    pub(super) fn vsock_path(&self, dir: &Path) -> PathBuf {
        match self.cfg.jail {
            Some(_) => dir.join(jail::RUN_DIR).join("v.sock"),
            None => dir.join("v.sock"),
        }
    }

    /// The vsock socket as Firecracker names it (relative to its working directory).
    pub(super) fn vsock_uds(&self) -> &'static str {
        match self.cfg.jail {
            Some(_) => "run/v.sock",
            None => "v.sock",
        }
    }

    /// Where machine `id`'s `meta.json` lives. Jailed, outside its chroot
    /// (`<root>/jail-meta/<id>.json`): the jail can write its own `run/`, never what the
    /// daemon trusts about it (its pid, slot, egress).
    pub(super) fn meta_path(&self, id: &str) -> PathBuf {
        match self.cfg.jail {
            Some(_) => jail::meta_dir(&self.cfg.root).join(format!("{id}.json")),
            None => self.machine_dir(id).join("meta.json"),
        }
    }

    /// Stop machine `id`'s Firecracker. Jailed, its whole cgroup goes (`cgroup.kill`, then the
    /// wait for it to empty), so nothing it forked lives on; else, or on a kernel without
    /// `cgroup.kill`, the pid kill (none for pid 0). A pid that has not exited within the kill's
    /// wait comes back as [`cmd::Exiting`] for the next start in its slot to wait on.
    pub(super) async fn kill_vmm(&self, id: &str, dir: &Path, pid: u32) -> Option<cmd::Exiting> {
        if let Some(j) = &self.cfg.jail
            && j.kill(id).await
        {
            return None;
        }
        if pid != 0 {
            return cmd::kill_firecracker(&self.api_sock(dir), pid).await;
        }
        None
    }

    /// A host path in machine directory `dir` as its Firecracker names it: the same path, or
    /// under the jailer the path inside its chroot. Every path handed to Firecracker's API (a
    /// snapshot it writes or loads, a pause image) goes through this; a file from outside the
    /// directory has to be put in it first ([`Host::fc_input`]).
    pub fn fc_path(&self, dir: &Path, host_path: &Path) -> PathBuf {
        match self.cfg.jail {
            Some(_) => jail::fc_path(dir, host_path),
            None => host_path.to_path_buf(),
        }
    }

    /// A read-only file from outside machine directory `dir` (a kernel, a snapshot's state and
    /// memory) as Firecracker can open it: as it is, or under the jailer hard-linked into the
    /// chroot as `name`, still root's and read only, so forks of one snapshot share its pages.
    pub(super) async fn fc_input(&self, dir: &Path, src: &Path, name: &str) -> Result<PathBuf> {
        if self.cfg.jail.is_none() {
            return Ok(src.to_path_buf());
        }
        let (src, dst) = (src.to_path_buf(), dir.join(name));
        tokio::task::spawn_blocking(move || jail::link_in(&src, &dst))
            .await
            .map_err(anyhow::Error::from)??;
        Ok(PathBuf::from(name))
    }

    /// Remove a machine's directory and, jailed, its chroot, cgroup (the jailer leaves both) and
    /// meta. False while its cgroup is still there: its slot (its uid) must stay taken, and
    /// `<root>/jail-meta/<id>.held` keeps it taken across a restart.
    pub(super) async fn remove_machine_files(&self, dir: &Path, slot: Option<u16>) -> bool {
        match &self.cfg.jail {
            Some(j) => {
                let Some(top) = dir.parent() else { return true };
                let mut gone = true;
                if let Some(id) = top.file_name().and_then(|n| n.to_str()) {
                    gone = j.remove_cgroup(id).await;
                    let _ = tokio::fs::remove_file(self.meta_path(id)).await;
                    if !gone && let Some(slot) = slot {
                        jail::write_hold(&self.cfg.root, id, slot);
                    }
                }
                let _ = tokio::fs::remove_dir_all(top).await;
                gone
            }
            None => {
                let _ = tokio::fs::remove_dir_all(dir).await;
                true
            }
        }
    }
}
