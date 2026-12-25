//! The last fingerprint the app imported, one small file per source under
//! the app's state directory: `<state_dir>/<sanitized id>-<hash>.fingerprint`,
//! JSON `{"version": 1, "source": id, "hosts": {host_key: "hex hash"}}`,
//! written whole to a temporary file and renamed over the old one, mode 0600.
//! It holds hashes only: no cookie value, name or path.

use crate::fingerprint::{Fingerprint, create_private_dir};
use crate::hash::Fnv;
use serde::ser::SerializeMap;
use serde::{Deserialize, Serialize};
use std::fmt::Write as _;
use std::io::{self, Write};
use std::path::{Path, PathBuf};

const VERSION: u32 = 1;

#[derive(Deserialize)]
struct LoadFile {
    version: u32,
    source: String,
    #[serde(deserialize_with = "deserialize_hosts")]
    hosts: Fingerprint,
}

#[derive(Serialize)]
struct SaveFile<'a> {
    version: u32,
    source: &'a str,
    hosts: HexHosts<'a>,
}

struct HexHosts<'a>(&'a Fingerprint);

impl Serialize for HexHosts<'_> {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut map = serializer.serialize_map(Some(self.0.len()))?;
        for (host, &hash) in self.0 {
            let hex = format_hex_u64(hash);
            let text = std::str::from_utf8(&hex).unwrap_or("0000000000000000");
            map.serialize_entry(host, text)?;
        }
        map.end()
    }
}

fn format_hex_u64(value: u64) -> [u8; 16] {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = [0u8; 16];
    for (i, slot) in out.iter_mut().enumerate() {
        let shift = 60usize.saturating_sub(i.saturating_mul(4));
        let nibble = ((value >> shift) & 0xf) as usize;
        *slot = HEX.get(nibble).copied().unwrap_or(b'0');
    }
    out
}

struct HexHash(u64);

impl<'de> Deserialize<'de> for HexHash {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct Visitor;

        impl serde::de::Visitor<'_> for Visitor {
            type Value = HexHash;

            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("a hex u64 string")
            }

            fn visit_str<E: serde::de::Error>(self, v: &str) -> Result<HexHash, E> {
                u64::from_str_radix(v, 16).map(HexHash).map_err(|_| E::custom("invalid hex hash"))
            }
        }

        deserializer.deserialize_str(Visitor)
    }
}

fn deserialize_hosts<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> Result<Fingerprint, D::Error> {
    struct HostsVisitor;

    impl<'de> serde::de::Visitor<'de> for HostsVisitor {
        type Value = Fingerprint;

        fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            f.write_str("a map of host keys to hex hashes")
        }

        fn visit_map<A: serde::de::MapAccess<'de>>(
            self,
            mut map: A,
        ) -> Result<Fingerprint, A::Error> {
            let mut out = Fingerprint::new();
            while let Some((host, HexHash(hash))) = map.next_entry::<String, HexHash>()? {
                out.insert(host, hash);
            }
            Ok(out)
        }
    }

    deserializer.deserialize_map(HostsVisitor)
}

/// The baseline file of source `id` (its letters, digits, `.`, `_` and `-`
/// kept, the rest `_`, then a hash of the whole id so two ids never share it).
pub fn path(state_dir: &Path, id: &str) -> PathBuf {
    let mut hash = Fnv::new();
    hash.bytes(id.as_bytes());
    let mut name = String::with_capacity(id.len().min(64).saturating_add(29));
    for c in id.chars().take(64) {
        name.push(if c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-') { c } else { '_' });
    }
    let _ = write!(&mut name, "-{:016x}.fingerprint", hash.finish());
    state_dir.join(name)
}

/// The saved baseline of `id`; none when there is none, or it is not one
/// this version wrote (then the current fingerprint becomes the baseline).
pub fn load(state_dir: &Path, id: &str) -> Option<Fingerprint> {
    let bytes = std::fs::read(path(state_dir, id)).ok()?;
    let file: LoadFile = serde_json::from_slice(&bytes).ok()?;
    if file.version != VERSION || file.source != id {
        return None;
    }
    Some(file.hosts)
}

/// Saves `fingerprint` as the baseline of `id`.
pub fn save(state_dir: &Path, id: &str, fingerprint: &Fingerprint) -> io::Result<()> {
    create_private_dir(state_dir)?;
    let file = SaveFile { version: VERSION, source: id, hosts: HexHosts(fingerprint) };
    let mut bytes = Vec::with_capacity(fingerprint.len().saturating_mul(48).saturating_add(64));
    serde_json::to_writer(&mut bytes, &file).map_err(io::Error::other)?;
    let target = path(state_dir, id);
    let mut temp = target.clone().into_os_string();
    temp.push(format!(".tmp-{}", std::process::id()));
    let temp = PathBuf::from(temp);
    let _ = std::fs::remove_file(&temp);
    let written = write_private(&temp, &bytes).and_then(|()| std::fs::rename(&temp, &target));
    if written.is_err() {
        let _ = std::fs::remove_file(&temp);
    }
    written
}

fn write_private(path: &Path, bytes: &[u8]) -> io::Result<()> {
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create(true).truncate(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    let mut file = options.open(path)?;
    file.write_all(bytes)?;
    file.sync_all()
}
