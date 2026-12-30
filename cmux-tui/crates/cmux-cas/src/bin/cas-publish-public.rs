//! `cas-publish-public`: opt-in, local, offline. Publishes content that a public source's own
//! checksum proves (hq `docs/design/cold-storage-and-shared-tier.md`, P1) into a public-tier
//! directory (`--dir`): chunks named by plain BLAKE3, one manifest per artifact, an index. It
//! uploads nothing and nothing runs it by default; private data has no route in, because every
//! command checks the bytes against a checksum first and refuses a mismatch.
//!
//! ```text
//! cas-publish-public archive --dir D --kind K --name N --version V (--sha256 H | --sha512 H) [--strip N] FILE
//! cas-publish-public cargo-lock --dir D --lock Cargo.lock [--lock ...] --crates DIR   # DIR of NAME-VERSION.crate
//! cas-publish-public npm-lock --dir D --lock package-lock.json [--lock ...] (--cacache DIR | --tarballs DIR)...
//!     # DIR: npm's ~/.npm/_cacache, or a folder of `npm pack` NAME-VERSION.tgz files
//! cas-publish-public list --dir D
//! ```

use cmux_cas::public::{
    Algo, Checksum, Kind, Public, Source, cargo_lock_checksums, npm_cacache_path,
    npm_lock_integrities, npm_pack_name,
};
use std::path::PathBuf;
use std::process::ExitCode;

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("cas-publish-public: {e}");
            ExitCode::from(2)
        }
    }
}

fn run() -> Result<(), String> {
    let mut args = std::env::args().skip(1);
    let cmd = args.next().ok_or("a command: archive, cargo-lock, npm-lock or list")?;
    let (mut dir, mut kind, mut name, mut version) = (None, None, None, None);
    let (mut sum, mut strip, mut file, mut lock, mut crates) =
        (None, 0usize, None, Vec::new(), None);
    let (mut cacache, mut tarballs) = (Vec::new(), Vec::new());
    while let Some(a) = args.next() {
        let mut val = || args.next().ok_or_else(|| format!("{a} needs a value"));
        match a.as_str() {
            "--dir" => dir = Some(PathBuf::from(val()?)),
            "--kind" => kind = Some(val()?.parse::<Kind>()?),
            "--name" => name = Some(val()?),
            "--version" => version = Some(val()?),
            "--sha256" => {
                sum = Some(Checksum::new(Algo::Sha256, &val()?).map_err(|e| e.to_string())?);
            }
            "--sha512" => {
                sum = Some(Checksum::new(Algo::Sha512, &val()?).map_err(|e| e.to_string())?);
            }
            "--strip" => strip = val()?.parse().map_err(|_| "--strip needs a number")?,
            "--lock" => lock.push(PathBuf::from(val()?)),
            "--crates" => crates = Some(PathBuf::from(val()?)),
            "--cacache" => cacache.push(PathBuf::from(val()?)),
            "--tarballs" => tarballs.push(PathBuf::from(val()?)),
            _ if !a.starts_with("--") => file = Some(PathBuf::from(a)),
            _ => return Err(format!("unknown option {a}")),
        }
    }
    let public = Public::new(dir.ok_or("--dir is required")?);
    match cmd.as_str() {
        "list" => {
            for e in public.entries().map_err(|e| e.to_string())? {
                println!(
                    "{:?}\t{}\t{}\t{}",
                    e.source.kind, e.source.name, e.source.version, e.manifest
                );
            }
        }
        "archive" => {
            let file = file.ok_or("an archive FILE")?;
            let source = Source {
                kind: kind.ok_or("--kind")?,
                name: name.ok_or("--name")?,
                version: version.ok_or("--version")?,
                checksum: sum.ok_or("--sha256 or --sha512: nothing is published unchecked")?,
            };
            let bytes = std::fs::read(&file).map_err(|e| format!("{}: {e}", file.display()))?;
            let p = public.publish_archive(&source, &bytes, strip).map_err(|e| e.to_string())?;
            println!("{}", serde_json::to_string(&p).map_err(|e| e.to_string())?);
        }
        "cargo-lock" => {
            if lock.is_empty() {
                return Err("--lock".into());
            }
            let crates = crates.ok_or("--crates")?;
            // One crate version appears in many lock files; publish each once.
            let mut sums = std::collections::BTreeSet::new();
            for l in &lock {
                let text =
                    std::fs::read_to_string(l).map_err(|e| format!("{}: {e}", l.display()))?;
                sums.extend(cargo_lock_checksums(&text));
            }
            let (mut published, mut missing, mut refused) = (0u64, 0u64, 0u64);
            for (n, v, c) in sums {
                let path = crates.join(format!("{n}-{v}.crate"));
                let Ok(bytes) = std::fs::read(&path) else {
                    missing = missing.saturating_add(1);
                    continue;
                };
                let source = Source {
                    kind: Kind::Crate,
                    name: n.clone(),
                    version: v,
                    checksum: Checksum::new(Algo::Sha256, &c).map_err(|e| e.to_string())?,
                };
                match public.publish_archive(&source, &bytes, 0) {
                    Ok(_) => published = published.saturating_add(1),
                    Err(e) => {
                        refused = refused.saturating_add(1);
                        eprintln!("refused {n}: {e}");
                    }
                }
            }
            println!("{{\"published\":{published},\"missing\":{missing},\"refused\":{refused}}}");
        }
        "npm-lock" => {
            if lock.is_empty() {
                return Err("--lock".into());
            }
            if cacache.is_empty() && tarballs.is_empty() {
                return Err("--cacache or --tarballs: where the tarballs are".into());
            }
            // One package version appears in many lock files; publish each once.
            let mut pins = std::collections::BTreeSet::new();
            for l in &lock {
                let text =
                    std::fs::read_to_string(l).map_err(|e| format!("{}: {e}", l.display()))?;
                let found =
                    npm_lock_integrities(&text).map_err(|e| format!("{}: {e}", l.display()))?;
                pins.extend(found.into_iter().map(|(n, v, c)| (n, v, c.hex)));
            }
            let (mut published, mut missing, mut refused, mut files, mut bytes) =
                (0u64, 0u64, 0u64, 0u64, 0u64);
            for (n, v, hex) in pins {
                let candidates = cacache
                    .iter()
                    .filter_map(|d| npm_cacache_path(d, &hex))
                    .chain(tarballs.iter().map(|d| d.join(npm_pack_name(&n, &v))));
                let Some(tgz) = candidates.filter_map(|p| std::fs::read(p).ok()).next() else {
                    missing = missing.saturating_add(1);
                    continue;
                };
                let source = Source {
                    kind: Kind::Npm,
                    name: n.clone(),
                    version: v,
                    checksum: Checksum::new(Algo::Sha512, &hex).map_err(|e| e.to_string())?,
                };
                // An npm tarball's one top folder (`package/`) is dropped: the files land as
                // they do under node_modules/NAME/.
                match public.publish_archive(&source, &tgz, 1) {
                    Ok(p) => {
                        published = published.saturating_add(1);
                        files = files.saturating_add(p.files);
                        bytes = bytes.saturating_add(p.bytes);
                    }
                    Err(e) => {
                        refused = refused.saturating_add(1);
                        eprintln!("refused {n}: {e}");
                    }
                }
            }
            println!(
                "{{\"published\":{published},\"missing\":{missing},\"refused\":{refused},\"files\":{files},\"bytes\":{bytes}}}"
            );
        }
        other => return Err(format!("unknown command {other}")),
    }
    Ok(())
}
