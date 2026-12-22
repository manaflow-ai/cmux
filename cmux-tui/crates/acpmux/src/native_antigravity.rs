//! Non-secret native state transfer for Antigravity (`agy`) conversations:
//! `<store>/conversations/<sid>.db` (WAL-safe SQLite backup) and allowlisted,
//! size-bounded files under `<store>/brain/<sid>/`. Credentials are never bundled or restored.

use crate::adopt_antigravity as agy;
use crate::home_fs;
use crate::store::SessionMeta;
use anyhow::Result;
use std::fs;
use std::io::Read as _;
use std::path::{Component, Path, PathBuf};

pub const CONVERSATION_LABEL: &str = "antigravity-conversation";
pub const BRAIN_LABEL: &str = "antigravity-brain";
pub const MAX_DB_BYTES: u64 = 256 << 20;
pub const MAX_BRAIN_FILE_BYTES: u64 = 16 << 20;
pub const MAX_BRAIN_TOTAL_BYTES: u64 = 64 << 20;
pub const MAX_BRAIN_FILES: usize = 1024;
pub const MAX_BRAIN_DEPTH: usize = 16;

const SQLITE_HEADER: &[u8; 16] = b"SQLite format 3\0";

pub fn is_antigravity_label(label: &str) -> bool {
    matches!(label, CONVERSATION_LABEL | BRAIN_LABEL)
}

pub fn cli_store_from_gemini_dir(dir: &Path) -> PathBuf {
    if dir.file_name().and_then(|n| n.to_str()) == Some("antigravity-cli") {
        dir.to_path_buf()
    } else {
        dir.join("antigravity-cli")
    }
}

pub(crate) fn is_secret_component(name: &str) -> bool {
    let l = name.to_ascii_lowercase();
    ".env auth.json credentials.json acp_token.json antigravity-oauth-token .claude.json .npmrc .netrc .git-credentials id_rsa id_ed25519 id_ecdsa id_dsa"
        .split(' ').any(|w| l == w)
        || ".env. id_rsa. id_ed25519. id_ecdsa.".split(' ').any(|p| l.starts_with(p))
        || "oauth secret credential keychain api_key apikey private_key access_token refresh_token id_token auth_token"
            .split(' ').any(|s| l.contains(s))
        || ".pem .key .p12 .pfx .jks .kdbx".split(' ').any(|e| l.ends_with(e))
}

fn valid_part(n: &str) -> bool {
    !n.is_empty()
        && !matches!(n, "." | "..")
        && !n.contains(['/', '\\', '\0'])
        && !n.chars().any(char::is_control)
        && !is_secret_component(n)
}

pub fn is_bundle_path(label: &str, rest: &[&str]) -> bool {
    match (label, rest) {
        (CONVERSATION_LABEL, [f]) => {
            f.strip_suffix(".db").is_some_and(|s| super::is_plain_id(s) && !is_secret_component(f))
        }
        (BRAIN_LABEL, [sid, sub @ ..]) => {
            super::is_plain_id(sid)
                && (1..=MAX_BRAIN_DEPTH).contains(&sub.len())
                && sub.iter().all(|c| valid_part(c))
        }
        _ => false,
    }
}

fn open_nofollow_read(path: &Path) -> std::io::Result<fs::File> {
    let mut opts = fs::OpenOptions::new();
    opts.read(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::custom_flags(&mut opts, libc::O_NOFOLLOW);
    let f = opts.open(path)?;
    if !f.metadata()?.is_file() {
        return Err(std::io::Error::new(std::io::ErrorKind::InvalidInput, "not a regular file"));
    }
    Ok(f)
}

fn is_real_dir(p: &Path) -> bool {
    fs::symlink_metadata(p).is_ok_and(|m| m.file_type().is_dir() && !m.file_type().is_symlink())
}

fn walk_files(root: &Path, max: usize, strict: bool) -> Result<Vec<PathBuf>, String> {
    if strict && !is_real_dir(root) {
        return Err(format!("{} is not a directory", root.display()));
    }
    let (mut stack, mut out) = (vec![(root.to_path_buf(), 0usize)], Vec::new());
    while let Some((cur, depth)) = stack.pop() {
        if depth > max {
            if strict {
                return Err(format!("max depth ({max})"));
            } else {
                continue;
            }
        }
        let Ok(rd) = fs::read_dir(&cur) else {
            if strict {
                return Err(format!("read {}", cur.display()));
            } else {
                continue;
            }
        };
        for entry in rd.flatten() {
            let Ok(ft) = entry.file_type() else { continue };
            if ft.is_symlink() || (!ft.is_dir() && !ft.is_file()) {
                if strict {
                    return Err(format!("non-regular: {}", entry.path().display()));
                }
                continue;
            }
            if strict || entry.file_name().to_str().is_some_and(valid_part) {
                if ft.is_dir() {
                    stack.push((entry.path(), depth + 1));
                } else {
                    out.push(entry.path());
                }
            }
        }
    }
    out.sort();
    Ok(out)
}

fn copy_private_bounded(src: &Path, dest: &Path, max: u64) -> Result<u64> {
    let mut r = open_nofollow_read(src)?;
    anyhow::ensure!(r.metadata()?.len() <= max, "exceeds size bound");
    let mut opts = home_fs::OpenOptions::new();
    opts.write(true).create_new(true).mode(0o600);
    #[cfg(unix)]
    opts.custom_flags(libc::O_NOFOLLOW);
    let n = std::io::copy(&mut r.take(max.saturating_add(1)), &mut opts.open(dest)?)?;
    if n > max {
        let _ = home_fs::remove_file(dest);
        anyhow::bail!("grew past size bound");
    }
    Ok(n)
}

pub fn export(
    meta: &SessionMeta,
    stores: &[PathBuf],
    native_dir: &Path,
) -> Result<Vec<(String, String)>> {
    if super::store_kind(meta) != "antigravity" {
        return Ok(vec![]);
    }
    let Some(sid) = super::plain_sid(meta) else {
        return Ok(vec![]);
    };
    let (conv_dir, db_name) = (native_dir.join(CONVERSATION_LABEL), format!("{sid}.db"));
    let db_dest = conv_dir.join(&db_name);
    let mut found = None;
    for store in stores {
        home_fs::create_dirs(&conv_dir)?;
        match agy::backup_conversation_db_to(store, sid, &db_dest, MAX_DB_BYTES) {
            Ok(true) => {
                found = Some(store.as_path());
                break;
            }
            Ok(false) => {}
            Err(e) => {
                let _ = home_fs::remove_file(&db_dest);
                anyhow::bail!("{e}");
            }
        }
    }
    let Some(store) = found else {
        let _ = fs::remove_dir(&conv_dir);
        return Ok(vec![]);
    };
    let mut out = vec![(CONVERSATION_LABEL.to_owned(), format!("{CONVERSATION_LABEL}/{db_name}"))];
    let brain_dir = store.join("brain").join(sid);
    if !is_real_dir(&store.join("brain")) || !is_real_dir(&brain_dir) {
        return Ok(out);
    }
    let mut raw =
        walk_files(&brain_dir, MAX_BRAIN_DEPTH.saturating_sub(1), false).unwrap_or_default();
    raw.sort_by_key(|p| {
        (p.strip_prefix(&brain_dir).is_ok_and(|r| r.starts_with(".system_generated")), p.clone())
    });
    let (mut total, mut count) = (0u64, 0usize);
    for src in raw {
        let Ok(rel) = src.strip_prefix(&brain_dir) else { continue };
        let Ok(sz) = fs::symlink_metadata(&src).map(|m| m.len()) else { continue };
        if sz > MAX_BRAIN_FILE_BYTES
            || count >= MAX_BRAIN_FILES
            || total.saturating_add(sz) > MAX_BRAIN_TOTAL_BYTES
        {
            continue;
        }
        let target = native_dir.join(BRAIN_LABEL).join(sid).join(rel);
        if let Some(p) = target.parent() {
            home_fs::create_dirs(p)?;
        }
        if let Ok(w) = copy_private_bounded(&src, &target, MAX_BRAIN_FILE_BYTES) {
            (total, count) = (total.saturating_add(w), count + 1);
            out.push((
                BRAIN_LABEL.into(),
                format!("{BRAIN_LABEL}/{sid}/{}", rel.to_string_lossy().replace('\\', "/")),
            ));
        }
    }
    Ok(out)
}

pub fn guarded_plan(
    bundle: &Path,
    meta: &SessionMeta,
    store: &Path,
) -> Result<Vec<(PathBuf, PathBuf)>, String> {
    let native = bundle.join("native");
    let (conv_dir, brain_dir) = (native.join(CONVERSATION_LABEL), native.join(BRAIN_LABEL));
    let (has_conv, has_brain) =
        (fs::symlink_metadata(&conv_dir).is_ok(), fs::symlink_metadata(&brain_dir).is_ok());
    if !has_conv && !has_brain {
        return Ok(vec![]);
    }
    if super::store_kind(meta) != "antigravity" {
        return Err("antigravity files are not this chat's".into());
    }
    let sid =
        super::plain_sid(meta).ok_or_else(|| "antigravity session id is not plain".to_owned())?;
    let expected_db = format!("{sid}.db");
    let (mut plan, mut saw_db) = (Vec::new(), false);
    if has_conv {
        for file in walk_files(&conv_dir, 1, true)? {
            let rel = file.strip_prefix(&conv_dir).map_err(|e| e.to_string())?;
            let len = fs::symlink_metadata(&file).map_err(|e| e.to_string())?.len();
            let mut hdr = [0u8; 16];
            let ok = open_nofollow_read(&file).and_then(|mut f| f.read_exact(&mut hdr)).is_ok()
                && &hdr == SQLITE_HEADER;
            if rel.components().count() != 1
                || rel.to_str() != Some(expected_db.as_str())
                || len > MAX_DB_BYTES
                || !ok
            {
                return Err(format!("{CONVERSATION_LABEL}/{} failed validation", rel.display()));
            }
            saw_db = true;
            plan.push((file, store.join("conversations").join(&expected_db)));
        }
    }
    if has_brain {
        let (mut count, mut bytes) = (0usize, 0u64);
        for file in walk_files(&brain_dir, MAX_BRAIN_DEPTH + 1, true)? {
            let rel = file.strip_prefix(&brain_dir).map_err(|e| e.to_string())?.to_path_buf();
            let parts: Vec<&str> = rel
                .components()
                .map(|c| match c {
                    Component::Normal(s) => s.to_str(),
                    _ => None,
                })
                .collect::<Option<_>>()
                .ok_or_else(|| "invalid brain path".to_owned())?;
            let len = fs::symlink_metadata(&file).map_err(|e| e.to_string())?.len();
            (count, bytes) = (count + 1, bytes.saturating_add(len));
            if !is_bundle_path(BRAIN_LABEL, &parts)
                || parts.first().copied() != Some(sid)
                || len > MAX_BRAIN_FILE_BYTES
                || count > MAX_BRAIN_FILES
                || bytes > MAX_BRAIN_TOTAL_BYTES
            {
                return Err(format!("{BRAIN_LABEL}/{} rejected", rel.display()));
            }
            plan.push((file, store.join("brain").join(rel)));
        }
        if count > 0 && !saw_db {
            return Err("antigravity brain requires conversation db".into());
        }
    }
    Ok(plan)
}

fn ensure_safe_dir(store: &Path, dir: &Path) -> Result<()> {
    let rel = dir.strip_prefix(store).map_err(|_| anyhow::anyhow!("target escapes store"))?;
    home_fs::create_dirs(store)?;
    let mut cur = store.to_path_buf();
    for comp in rel.components() {
        let Component::Normal(part) = comp else { anyhow::bail!("invalid path") };
        cur.push(part);
        match fs::symlink_metadata(&cur) {
            Ok(m) if !m.file_type().is_symlink() && m.file_type().is_dir() => {}
            Ok(_) => anyhow::bail!("refusing symlink/non-dir at {}", cur.display()),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => home_fs::create_dirs(&cur)?,
            Err(e) => return Err(e.into()),
        }
    }
    Ok(())
}

pub fn restore_into(
    bundle: &Path,
    meta: &SessionMeta,
    store: &Path,
    replace: bool,
    fail_exists: bool,
) -> Result<usize> {
    let plan = guarded_plan(bundle, meta, store).map_err(anyhow::Error::msg)?;
    let mut created = Vec::new();
    for (src, target) in &plan {
        let step = (|| -> Result<bool> {
            let parent = target.parent().ok_or_else(|| anyhow::anyhow!("no parent"))?;
            ensure_safe_dir(store, parent)?;
            if let Ok(m) = fs::symlink_metadata(target) {
                anyhow::ensure!(
                    !m.file_type().is_symlink() && m.file_type().is_file(),
                    "refusing symlink"
                );
                if !replace {
                    return Ok(false);
                }
            }
            let part = parent.join(format!(".{}.part", uuid::Uuid::now_v7()));
            let is_db = target.extension().is_some_and(|e| e == "db");
            let max = if is_db { MAX_DB_BYTES } else { MAX_BRAIN_FILE_BYTES };
            let res = copy_private_bounded(src, &part, max).and_then(|_| {
                if replace {
                    home_fs::rename(&part, target)?;
                } else {
                    home_fs::hard_link(&part, target)?;
                    home_fs::remove_file(&part)?;
                }
                Ok(())
            });
            if res.is_ok() && is_db {
                agy::remove_sqlite_sidecars(target);
            }
            if res.is_err() {
                let _ = home_fs::remove_file(&part);
            }
            res.map(|()| true)
        })();
        match step {
            Ok(true) => created.push(target.clone()),
            Ok(false) if fail_exists => anyhow::bail!("target {} already exists", target.display()),
            Ok(false) => {}
            Err(e) => {
                if !replace {
                    for done in &created {
                        let _ = fs::remove_file(done);
                    }
                }
                return Err(e.context(format!("restore {}", target.display())));
            }
        }
    }
    Ok(created.len())
}

pub fn unacked(bundle: &Path, meta: &SessionMeta, store: &Path) -> Vec<String> {
    let Ok(plan) = guarded_plan(bundle, meta, store) else {
        return vec!["antigravity: invalid".into()];
    };
    let native = bundle.join("native");
    plan.into_iter()
        .filter(|(_, t)| !fs::symlink_metadata(t).is_ok_and(|m| m.file_type().is_file()))
        .map(|(s, t)| {
            format!("{}: not at {}", s.strip_prefix(&native).unwrap_or(&s).display(), t.display())
        })
        .collect()
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "native_antigravity_tests.rs"]
mod tests;
