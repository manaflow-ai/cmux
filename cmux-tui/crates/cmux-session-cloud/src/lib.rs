//! Cloud-hosted agent session histories.
//!
//! Leo, 2026-11-22: "i honestly am tempted to say 'cmux can now host session histories in the cloud to
//! save space for you as a service' ... given our projectionfs work", then "WE MOST DEF WANT THAT. ...
//! IT'S THE INTERMINGLING AND BREAKING OF BARRIERS BETWEEN LOCAL AND CLOUD."
//!
//! A cold chat's archive (acpmux `store/cold.rs`, `<session>/cold.zst`) is encrypted on this machine with a
//! key the server never sees and stored in the person's `/v1/sync` blob store (`offload::upload`). A small
//! stub (`cold.zst.cloud`, [`stub::Stub`]) replaces it (`offload::commit`). The first read of the chat
//! fetches the archive back (`fetch::fetch_file`) and acpmux thaws it as before.
//!
//! A packed offload (`offload::upload_pack`) stores a session-pack tail bundle and the older
//! chunks separately. `fetch::open_pack` opens the tail, and `fetch::backfill` adds verified
//! chunks to the same cache as the caller requests them.
//!
//! Opt-in: with no config file (`config::Config`) `Cloud::get_in` answers None, nothing is offloaded and
//! nothing leaves the machine.

#[cfg(feature = "local")]
pub mod config;
#[cfg(feature = "local")]
pub mod fetch;
#[cfg(feature = "local")]
pub mod offload;
#[cfg(feature = "local")]
pub mod seal;
#[cfg(feature = "local")]
pub mod store;
pub mod stub;
#[cfg(feature = "local")]
pub mod transcripts;

#[cfg(feature = "local")]
use sha2::{Digest, Sha256};
#[cfg(feature = "local")]
use std::sync::{Arc, Mutex};

/// A store and the key that seals what goes in it.
#[cfg(feature = "local")]
pub struct Cloud {
    pub store: Box<dyn store::BlobStore>,
    pub key: seal::Key,
    /// Put before the GC root's pair id: empty for a person token; a Cloud machine's token may
    /// only register roots under its own prefix (config `rootPrefix`).
    pub root_prefix: String,
}

#[cfg(feature = "local")]
static OVERRIDE: Mutex<Option<Arc<Cloud>>> = Mutex::new(None);

#[cfg(feature = "local")]
impl Cloud {
    /// The cloud this process uses: one set with [`Cloud::set`] (tests, benches), else the config in the
    /// caller's state folder, else None (cloud history is off).
    pub fn get_in(state: &std::path::Path) -> anyhow::Result<Option<Arc<Cloud>>> {
        if let Some(cloud) = OVERRIDE.lock().unwrap_or_else(|e| e.into_inner()).clone() {
            return Ok(Some(cloud));
        }
        let Some(config) = config::Config::load_in(state)? else { return Ok(None) };
        Ok(Some(Arc::new(Cloud {
            store: config.open_store()?,
            key: config.key()?,
            root_prefix: config.root_prefix.clone().unwrap_or_default(),
        })))
    }

    /// The GC root this machine's history registers under (`POST /v1/sync/roots`): stable for the
    /// key, opaque (a hash, never a path or host name), and distinct per machine since each key is.
    pub fn root_pair(&self) -> String {
        root_pair_with_label(
            &self.root_prefix,
            b"cmux-session-cloud root\0",
            self.key.id_material(),
        )
    }

    /// Makes `cloud` the one [`Cloud::get_in`] answers, for this process.
    pub fn set(cloud: Option<Arc<Cloud>>) {
        *OVERRIDE.lock().unwrap_or_else(|e| e.into_inner()) = cloud;
    }
}

/// Lowercase hex SHA-256 of `bytes`.
#[cfg(feature = "local")]
pub fn sha256_hex(bytes: &[u8]) -> String {
    hex::encode(Sha256::digest(bytes))
}

#[cfg(feature = "local")]
pub(crate) fn root_pair_with_label(root_prefix: &str, label: &[u8], id_material: &[u8]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(label);
    hasher.update(id_material);
    let digest = hasher.finalize();
    let mut hex_prefix = [0u8; 32];
    if let Some(first_16) = digest.get(..16) {
        let _ = hex::encode_to_slice(first_16, &mut hex_prefix);
    }
    let mut out = String::with_capacity(root_prefix.len().saturating_add(36));
    out.push_str(root_prefix);
    out.push_str("csh.");
    if let Ok(s) = std::str::from_utf8(&hex_prefix) {
        out.push_str(s);
    }
    out
}

/// Writes `bytes` to `path` through a temporary sibling, fsyncs it, renames it in place and fsyncs the folder.
pub fn write_durable(path: &std::path::Path, bytes: &[u8]) -> std::io::Result<()> {
    use std::io::Write;
    let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let tmp = path.with_file_name(format!("{name}.tmp-{}", std::process::id()));
    {
        // Owner-only, like every file in an agent's home (acpmux refuses a group-writable one).
        let mut options = std::fs::OpenOptions::new();
        options.write(true).create(true).truncate(true);
        #[cfg(unix)]
        std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
        let mut file = options.open(&tmp)?;
        file.write_all(bytes)?;
        file.sync_all()?;
    }
    std::fs::rename(&tmp, path)?;
    sync_dir(path.parent().unwrap_or(std::path::Path::new(".")))
}

/// fsyncs a folder so a rename or unlink in it is durable.
pub fn sync_dir(dir: &std::path::Path) -> std::io::Result<()> {
    std::fs::File::open(dir)?.sync_all()
}

#[cfg(test)]
mod feature_gate_tests {
    #[test]
    fn local_and_http_features_gate_heavy_deps() {
        let manifest = include_str!("../Cargo.toml");
        let deps =
            manifest.split_once("[dependencies]").expect("Cargo.toml missing [dependencies]").1;
        for dep in [
            "cmux-egress",
            "reqwest",
            "rustls",
            "tokio",
            "cmux-session-pack",
            "chacha20poly1305",
            "zstd",
        ] {
            let needle = format!("\"dep:{dep}\"");
            assert!(manifest.contains(&needle), "Cargo.toml must gate {dep} via {needle}");
            let line = deps
                .lines()
                .find(|l| l.trim().starts_with(&format!("{dep} =")))
                .unwrap_or_else(|| panic!("Cargo.toml missing {dep}"));
            assert!(
                line.contains("optional = true"),
                "Cargo.toml {dep} must be optional = true so lean callers skip it: {line}"
            );
        }
    }
}
