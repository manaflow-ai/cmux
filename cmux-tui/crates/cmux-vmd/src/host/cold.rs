//! The cold tier on the host: push a snapshot or a machine paused on disk to the object store
//! ([`crate::tier`]), and pull one back on any host. The hot tier is the host's own
//! `snapshots/` and `machines/` directories; once a snapshot is pushed, losing it locally (the
//! collector under `--snapshot-ttl-secs` or `--disk-budget-gib`, or losing the host) costs a pull,
//! not the snapshot: a fork of a snapshot this host lacks pulls it first.
//!
//! Store keys: `snapshots/<sid>.json` and `machines/<id>.json` (manifests), `chunks/<sha256>`.
//! A pushed snapshot keeps its manifest as `snapshots/<sid>/manifest.json`, a pushed machine as
//! `machines/<id>/cold.json`.

use super::*;
use crate::store::{ObjectStore, S3Config, S3Store};
use crate::tier::{self, Manifest, Ttl};

/// Under the root: pulls in progress, never under `machines/` (where `reattach` would read one
/// as a dead machine) or `snapshots/`.
const STAGING: &str = "cold-staging";
const SNAP_MANIFEST: &str = "manifest.json";
const MACHINE_MANIFEST: &str = "cold.json";

pub struct Cold {
    pub store: Arc<dyn ObjectStore>,
    pub ttl: Ttl,
    /// Chunks in flight per push or pull.
    pub concurrency: usize,
}

impl std::fmt::Debug for Cold {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Cold")
            .field("store", &self.store.describe())
            .field("ttl", &self.ttl)
            .finish()
    }
}

impl Cold {
    /// The cold tier an env file describes ([`crate::store`]); None when the file does not exist.
    pub fn open(env: &Path, ttl: Ttl, concurrency: usize) -> anyhow::Result<Option<Arc<Self>>> {
        let Some(cfg) = S3Config::from_env_file(env)? else { return Ok(None) };
        Ok(Some(Arc::new(Self { store: Arc::new(S3Store::new(cfg)?), ttl, concurrency })))
    }
}

fn snap_key(sid: &str) -> String {
    format!("snapshots/{sid}.json")
}

fn machine_key(id: &str) -> String {
    format!("machines/{id}.json")
}

/// Ids this daemon makes are `<prefix>-<hex>`; refuse anything else before it names a path.
fn check_id(id: &str) -> Result<()> {
    if valid_name(id) && !id.contains("..") {
        Ok(())
    } else {
        Err(VmdError::InvalidInput(format!("{id:?} is not an id")))
    }
}

impl Host {
    fn cold(&self) -> Result<Arc<Cold>> {
        self.cfg.cold.clone().ok_or_else(|| {
            VmdError::InvalidInput("no cold tier on this host (no --r2-env file)".into())
        })
    }

    fn staging(&self, name: &str) -> PathBuf {
        self.cfg.root.join(STAGING).join(name)
    }

    /// Push snapshot `sid` to the cold tier. A fork may read it meanwhile; the collector waits.
    pub async fn push_snapshot(&self, sid: &str) -> Result<serde_json::Value> {
        let cold = self.cold()?;
        check_id(sid)?;
        {
            let mut st = self.lock_state();
            if !st.snapshots.contains_key(sid) {
                return Err(VmdError::SnapshotNotFound);
            }
            *st.snap_readers.entry(sid.to_owned()).or_default() += 1;
        }
        let _reading = SnapReader { host: self, sid };
        let sdir = self.snapshot_dir(sid);
        let (m, moved) = tier::push(
            Arc::clone(&cold.store),
            &sdir,
            &snap_key(sid),
            cold.ttl,
            None,
            cold.concurrency,
        )
        .await?;
        write_json(&sdir.join(SNAP_MANIFEST), &m).await?;
        Ok(
            json!({"key": snap_key(sid), "store": cold.store.describe(), "expires_unix_ms": m.expires_unix_ms, "moved": moved}),
        )
    }

    /// Make snapshot `sid` whole on this host, pulling it from the cold tier when this host lacks
    /// it. None when it was here already, or when there is no cold tier to ask.
    pub async fn ensure_snapshot_local(&self, sid: &str) -> Result<Option<serde_json::Value>> {
        let Some(cold) = self.cfg.cold.clone() else { return Ok(None) };
        check_id(sid)?;
        let lock = self.machine_lock(&format!("pull:{sid}"));
        let _g = lock.lock().await;
        let sdir = self.snapshot_dir(sid);
        if self.lock_state().snapshots.contains_key(sid) && sdir.join("mem").is_file() {
            return Ok(None);
        }
        let m = tier::manifest(&*cold.store, &snap_key(sid))
            .await?
            .ok_or(VmdError::SnapshotNotFound)?;
        let meta: SnapshotMeta = serde_json::from_value(m.meta.clone()).context("snapshot meta")?;
        if meta.id != sid {
            return Err(anyhow!("manifest {} holds snapshot {}", snap_key(sid), meta.id).into());
        }
        let moved = tier::pull(Arc::clone(&cold.store), &m, &sdir, cold.concurrency).await?;
        write_json(&sdir.join(SNAP_MANIFEST), &m).await?;
        self.lock_state().snapshots.insert(sid.to_owned(), meta);
        Ok(Some(json!({"key": snap_key(sid), "moved": moved})))
    }

    /// Before the collector deletes snapshot `sid`: true when the cold tier holds it (pushing it
    /// now if it has never been), or when there is no cold tier. False keeps it for a later round.
    pub(super) async fn cold_keeps(&self, sid: &str) -> bool {
        let Some(cold) = self.cfg.cold.clone() else { return true };
        let pushed = tokio::fs::read(self.snapshot_dir(sid).join(SNAP_MANIFEST))
            .await
            .ok()
            .and_then(|b| serde_json::from_slice::<Manifest>(&b).ok());
        // A day of slack: a fork elsewhere should not race the store's age rule.
        if pushed.is_some_and(|m| m.expires_unix_ms > tier::now_ms() + 86_400_000) {
            return true;
        }
        let _ = cold;
        match self.push_snapshot(sid).await {
            Ok(_) => true,
            Err(e) => {
                eprintln!(
                    "cmux-vmd: gc: kept snapshot {sid}: pushing it to the cold tier failed: {e}"
                );
                false
            }
        }
    }

    /// Push machine `id`, paused on disk, to the cold tier, so another host can restore it
    /// ([`Host::restore_machine`]) if this one is lost. The machine stays here, paused.
    pub async fn push_machine(&self, id: &str) -> Result<serde_json::Value> {
        let cold = self.cold()?;
        let lock = self.machine_lock(id);
        let _g = lock.lock().await;
        let m = self.machine(id)?;
        if !m.on_disk {
            let state = if m.state == RunState::Paused { "paused in memory" } else { "running" };
            return Err(VmdError::InvalidState {
                operation: "push (pause it to disk first)",
                state,
            });
        }
        let dir = self.machine_dir(id);
        let stage = self.staging(&format!("push-{id}"));
        let _ = tokio::fs::remove_dir_all(&stage).await;
        tokio::fs::create_dir_all(&stage).await?;
        let pushed = async {
            // Hard links: the stage costs nothing and the machine is locked while it exists.
            for (src, name) in [
                (dir.join(PAUSE_DIR).join("vmstate"), "vmstate"),
                (dir.join(PAUSE_DIR).join("mem"), "mem"),
                (dir.join("rootfs.ext4"), "rootfs.ext4"),
            ] {
                tokio::fs::hard_link(&src, stage.join(name)).await.with_context(|| format!("link {}", src.display()))?;
            }
            write_json(&stage.join("meta.json"), &m).await?;
            let (man, moved) =
                tier::push(Arc::clone(&cold.store), &stage, &machine_key(id), cold.ttl, None, cold.concurrency)
                    .await?;
            write_json(&dir.join(MACHINE_MANIFEST), &man).await?;
            Ok::<_, VmdError>(json!({"key": machine_key(id), "store": cold.store.describe(), "expires_unix_ms": man.expires_unix_ms, "moved": moved}))
        }
        .await;
        let _ = tokio::fs::remove_dir_all(&stage).await;
        pushed
    }

    /// Restore machine `id` from the cold tier onto this host, paused on disk with its own id;
    /// its next resume (or guest call) starts it. Refused when this host already has it.
    pub async fn restore_machine(&self, id: &str) -> Result<(MachineMeta, serde_json::Value)> {
        let cold = self.cold()?;
        check_id(id)?;
        let lock = self.machine_lock(id);
        let _g = lock.lock().await;
        if self.machine(id).is_ok() || self.machine_dir(id).exists() {
            return Err(VmdError::InvalidState {
                operation: "restore",
                state: "already on this host",
            });
        }
        let t = Instant::now();
        let man = tier::manifest(&*cold.store, &machine_key(id))
            .await?
            .ok_or(VmdError::MachineNotFound)?;
        let mut meta: MachineMeta =
            serde_json::from_value(man.meta.clone()).context("machine meta")?;
        if meta.id != id {
            return Err(anyhow!("manifest {} holds machine {}", machine_key(id), meta.id).into());
        }
        let stage = self.staging(&format!("pull-{id}"));
        let moved = tier::pull(Arc::clone(&cold.store), &man, &stage, cold.concurrency).await?;
        let pull_ms = ms(t);
        let placed = async {
            let (dir, slot) = self.prepare(id, &meta.egress).await?;
            let moved_in = async {
                tokio::fs::create_dir_all(dir.join(PAUSE_DIR)).await?;
                tokio::fs::rename(stage.join("rootfs.ext4"), dir.join("rootfs.ext4")).await?;
                for f in ["vmstate", "mem"] {
                    tokio::fs::rename(stage.join(f), dir.join(PAUSE_DIR).join(f)).await?;
                }
                meta.slot = slot.n;
                meta.pid = 0;
                meta.state = RunState::Paused;
                meta.on_disk = true;
                meta.own_mem = true;
                meta.dirty_base = false;
                meta.state_since_ms = now_ms();
                write_json(&dir.join("meta.json"), &meta).await?;
                write_json(&dir.join(MACHINE_MANIFEST), &man).await
            }
            .await;
            if let Err(e) = moved_in {
                self.abandon(&dir, &slot, None).await;
                return Err(e);
            }
            Ok(())
        }
        .await;
        let _ = tokio::fs::remove_dir_all(&stage).await;
        placed?;
        self.lock_state().machines.insert(id.to_owned(), meta.clone());
        Ok((meta, json!({"pull_ms": pull_ms, "total_ms": ms(t), "moved": moved})))
    }
}
