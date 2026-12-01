//! Boot from a base snapshot (`--boot-from-base`): a create restores a snapshot of a freshly
//! booted machine of the same image and shape instead of cold-booting the kernel.
//!
//! The first create of a shape cold-boots as before and asks for a base. The daemon then bakes one
//! in the background: it cold-boots a hidden machine, lets it settle, snapshots it and deletes the
//! machine. Later creates of that shape fork the base (snapshot load, then the guest agent's first
//! answer), and fall back to a cold boot if the fork fails. A base belongs to one image build: its
//! key holds the size and mtime of the image's `vmlinux`, `rootfs.ext4` and `boot_args`, plus the
//! DNS server in the boot line, so a new image or DNS gets a new base and the old one is deleted.
//! The bases live in `<root>/bases.json` (shape to snapshot) and are ordinary snapshots otherwise.

use std::collections::BTreeMap;
use std::os::unix::fs::MetadataExt as _;
use std::sync::Arc;
use std::time::Duration;

use serde::{Deserialize, Serialize};
use serde_json::json;

use super::{CreateRequest, Host, MachineMeta, Result, write_json};

/// The label a base's hidden machine carries while it is baked.
pub const BASE_LABEL: &str = "cmux.vmd/boot-base";

/// How long a base machine runs before its snapshot, so the guest's boot work (units starting,
/// first DHCP-free network setup, page cache warmup) is done in the snapshot, not in each fork.
const BASE_SETTLE: Duration = Duration::from_secs(3);

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub(super) struct Base {
    /// The image build and boot line this base was baked from ([`Host::base_key`]).
    pub key: String,
    pub snapshot: String,
}

/// `image@VCPUSxMEM`: one base per image and shape.
pub(super) fn shape(image: &str, vcpus: u8, mem_mib: u32) -> String {
    format!("{image}@{vcpus}x{mem_mib}")
}

impl Host {
    fn bases_path(&self) -> std::path::PathBuf {
        self.cfg.root.join("bases.json")
    }

    /// Read `bases.json` into the state; a missing or unreadable file means no bases yet.
    pub(super) async fn load_bases(&self) {
        let Ok(b) = tokio::fs::read(self.bases_path()).await else { return };
        let Ok(bases) = serde_json::from_slice::<BTreeMap<String, Base>>(&b) else {
            eprintln!("cmux-vmd: ignoring unreadable {}", self.bases_path().display());
            return;
        };
        self.lock_state().bases = bases;
    }

    /// What a base of `image` must match: its kernel, rootfs and extra boot args (size and mtime)
    /// and the DNS server. None when the image is not installed.
    pub(super) fn base_key(&self, image: &str) -> Option<String> {
        let dir = self.cfg.root.join("images").join(image);
        let mut key = String::new();
        for f in ["vmlinux", "rootfs.ext4", "boot_args"] {
            match std::fs::metadata(dir.join(f)) {
                Ok(m) => {
                    key.push_str(&format!("{f}:{}:{}.{};", m.len(), m.mtime(), m.mtime_nsec()));
                }
                Err(_) if f == "boot_args" => key.push_str("boot_args:none;"),
                Err(_) => return None,
            }
        }
        key.push_str(&format!("dns:{}", self.cfg.dns));
        Some(key)
    }

    /// The base snapshot to boot `image` at this shape from, if one is baked, current, and still
    /// listed (a `DELETE /v1/snapshots/{id}` of it just means the next create bakes again).
    pub(super) fn base_for(&self, image: &str, vcpus: u8, mem_mib: u32) -> Option<String> {
        let key = self.base_key(image)?;
        let st = self.lock_state();
        let b = st.bases.get(&shape(image, vcpus, mem_mib))?;
        (b.key == key && st.snapshots.contains_key(&b.snapshot)).then(|| b.snapshot.clone())
    }

    /// Start baking a base for this shape in the background unless one is on its way.
    pub(super) fn want_base(self: &Arc<Self>, image: String, vcpus: u8, mem_mib: u32) {
        let s = shape(&image, vcpus, mem_mib);
        if !self.lock_state().baking.insert(s.clone()) {
            return;
        }
        let host = Arc::clone(self);
        self.scope.spawn_until_cancelled("bake-base", async move {
            match host.bake_base(&image, vcpus, mem_mib).await {
                Ok(sid) => eprintln!("cmux-vmd: base {s} baked as {sid}"),
                Err(e) => eprintln!("cmux-vmd: baking base {s}: {e:#}"),
            }
            host.lock_state().baking.remove(&s);
        });
    }

    /// Cold-boot a hidden machine of this shape, let it settle, snapshot it, delete it, and record
    /// the snapshot as the shape's base (deleting the base it replaces).
    async fn bake_base(&self, image: &str, vcpus: u8, mem_mib: u32) -> Result<String> {
        let key = self.base_key(image).ok_or_else(|| {
            super::VmdError::InvalidInput(format!("image {image:?} is not installed"))
        })?;
        let s = shape(image, vcpus, mem_mib);
        let req = CreateRequest {
            name: format!("cmux-vmd-base-{s}"),
            image: Some(image.to_owned()),
            vcpus: Some(vcpus),
            mem_mib: Some(mem_mib),
            labels: BTreeMap::from([(BASE_LABEL.to_owned(), s.clone())]),
            egress: None,
        };
        let (m, _) = self.create_cold(req).await?;
        tokio::time::sleep(BASE_SETTLE).await;
        let snapped = self.snapshot(&m.id).await;
        if let Err(e) = self.delete(&m.id).await {
            eprintln!("cmux-vmd: deleting base machine {}: {e:#}", m.id);
        }
        let (snap, _) = snapped?;
        let old = {
            let mut st = self.lock_state();
            let old = st.bases.insert(s, Base { key, snapshot: snap.id.clone() });
            (st.bases.clone(), old)
        };
        write_json(&self.bases_path(), &old.0).await?;
        if let Some(prev) = old.1
            && prev.snapshot != snap.id
        {
            let _ = self.delete_snapshot(&prev.snapshot).await;
        }
        Ok(snap.id)
    }

    /// Create through the shape's base when there is one: Some(result) when it forked the base,
    /// None when the caller should cold-boot (no base yet, or the fork failed).
    pub(super) async fn create_from_base(
        self: &Arc<Self>,
        req: &CreateRequest,
        image: &str,
        vcpus: u8,
        mem_mib: u32,
    ) -> Option<(MachineMeta, serde_json::Value)> {
        let Some(sid) = self.base_for(image, vcpus, mem_mib) else {
            self.want_base(image.to_owned(), vcpus, mem_mib);
            return None;
        };
        let mut req = req.clone();
        req.labels.insert(BASE_LABEL.to_owned(), sid.clone());
        match self.fork(&sid, req).await {
            Ok((mut meta, mut timing)) => {
                // A create is not a fork for its caller: it asked for an image, not a snapshot.
                meta.labels.remove("cmux.vmd/forked-from");
                meta.from_snapshot = None;
                if let Err(e) = write_json(&self.meta_path(&meta.id), &meta).await {
                    eprintln!("cmux-vmd: rewriting meta of {}: {e:#}", meta.id);
                }
                if let Some(m) = self.lock_state().machines.get_mut(&meta.id) {
                    *m = meta.clone();
                }
                if let Some(t) = timing.as_object_mut() {
                    t.insert("boot".into(), json!("base"));
                    t.insert("base".into(), json!(sid));
                }
                Some((meta, timing))
            }
            Err(e) => {
                eprintln!("cmux-vmd: booting {image} from base {sid} failed, cold-booting: {e:#}");
                None
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shape_names_image_and_size() {
        assert_eq!(shape("autocloud", 2, 2048), "autocloud@2x2048");
    }
}
