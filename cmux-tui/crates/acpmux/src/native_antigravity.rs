//! Non-secret native state transfer for Antigravity (`agy`) conversations:
//! `<store>/conversations/<sid>.db` (WAL-safe SQLite backup) and allowlisted,
//! size-bounded files under `<store>/brain/<sid>/`. Credentials are never bundled or restored.

use crate::{adopt_antigravity as agy, home_fs, store::SessionMeta};
use anyhow::Result;
use std::{
    fs,
    io::Read as _,
    path::{Component, Path, PathBuf},
};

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
    if dir.ends_with("antigravity-cli") { dir.to_path_buf() } else { dir.join("antigravity-cli") }
}

pub(crate) fn is_secret_component(name: &str) -> bool {
    let l = name.to_ascii_lowercase();
    let norm = l.replace('-', "_");
    ".env .ssh .aws .gnupg .pypirc .claude.json .npmrc .netrc .git-credentials auth.json credentials.json acp_token.json token.json tokens.json cookies.sqlite cookies.json antigravity-oauth-token id_rsa id_ed25519 id_ecdsa id_dsa"
        .split(' ').any(|w| l == w)
        || ".env. id_rsa. id_ed25519. id_ecdsa. id_dsa.".split(' ').any(|p| l.starts_with(p))
        || "oauth secret credential keychain api_key apikey private_key access_token refresh_token id_token auth_token"
            .split(' ').any(|s| norm.contains(s))
        || ".pem .key .p12 .pfx .p8 .ppk .jks .kdbx".split(' ').any(|e| l.ends_with(e))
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

pub(crate) fn open_nofollow_read(path: &Path) -> std::io::Result<fs::File> {
    let mut opts = fs::OpenOptions::new();
    opts.read(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::custom_flags(&mut opts, libc::O_NOFOLLOW | libc::O_NONBLOCK);
    let f = opts.open(path)?;
    if !f.metadata()?.is_file() {
        return Err(std::io::Error::new(std::io::ErrorKind::InvalidInput, "not a regular file"));
    }
    Ok(f)
}

fn is_real_dir(p: &Path) -> bool {
    fs::symlink_metadata(p).is_ok_and(|m| m.file_type().is_dir() && !m.file_type().is_symlink())
}

fn rm(p: &Path) {
    let _ = home_fs::remove_file(p);
}

fn walk_files(root: &Path, max: usize, strict: bool) -> Result<Vec<PathBuf>, String> {
    if strict && !is_real_dir(root) {
        return Err(format!("{} is not a directory", root.display()));
    }
    let (mut stack, mut out) = (vec![(root.to_path_buf(), 0usize)], Vec::new());
    let fail = |m| if strict { Err(m) } else { Ok(()) };
    while let Some((cur, depth)) = stack.pop() {
        if depth > max {
            fail(format!("max depth ({max})"))?;
            continue;
        }
        let Ok(rd) = fs::read_dir(&cur) else {
            fail(format!("read {}", cur.display()))?;
            continue;
        };
        for e in rd.flatten() {
            let Ok(ft) = e.file_type() else { continue };
            if ft.is_symlink() || (!ft.is_dir() && !ft.is_file()) {
                fail(format!("non-regular: {}", e.path().display()))?;
                continue;
            }
            if !strict && !e.file_name().to_str().is_some_and(valid_part) {
                continue;
            }
            if ft.is_dir() {
                stack.push((e.path(), depth + 1));
            } else {
                out.push(e.path());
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
        rm(dest);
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
    let Some(sid) = super::plain_sid(meta) else { return Ok(vec![]) };
    let (conv_dir, db_name) = (native_dir.join(CONVERSATION_LABEL), format!("{sid}.db"));
    let db_dest = conv_dir.join(&db_name);
    let mut found = None;
    for s in stores {
        home_fs::create_dirs(&conv_dir)?;
        match agy::backup_conversation_db_to(s, sid, &db_dest, MAX_DB_BYTES) {
            Ok(true) => {
                found = Some(s.as_path());
                break;
            }
            Ok(false) => {}
            Err(e) => {
                rm(&db_dest);
                anyhow::bail!("{e}");
            }
        }
    }
    let Some(store) = found else {
        let _ = fs::remove_dir(&conv_dir);
        return Ok(vec![]);
    };
    let mut out = vec![(CONVERSATION_LABEL.into(), format!("{CONVERSATION_LABEL}/{db_name}"))];
    let brain_dir = store.join("brain").join(sid);
    if !is_real_dir(&store.join("brain")) || !is_real_dir(&brain_dir) {
        return Ok(out);
    }
    let mut raw = walk_files(&brain_dir, MAX_BRAIN_DEPTH - 1, false).unwrap_or_default();
    raw.sort_by_key(|p| {
        (p.strip_prefix(&brain_dir).is_ok_and(|r| r.starts_with(".system_generated")), p.clone())
    });
    let (dst_brain, mut total, mut count) = (native_dir.join(BRAIN_LABEL).join(sid), 0u64, 0usize);
    for src in raw {
        let (Ok(rel), Ok(m)) = (src.strip_prefix(&brain_dir), fs::symlink_metadata(&src)) else {
            continue;
        };
        if m.len() > MAX_BRAIN_FILE_BYTES
            || count >= MAX_BRAIN_FILES
            || total.saturating_add(m.len()) > MAX_BRAIN_TOTAL_BYTES
        {
            continue;
        }
        let target = dst_brain.join(rel);
        if let Some(p) = target.parent() {
            home_fs::create_dirs(p)?;
        }
        if let Ok(w) = copy_private_bounded(&src, &target, MAX_BRAIN_FILE_BYTES) {
            (total, count) = (total.saturating_add(w), count + 1);
            let s = rel.to_string_lossy().replace('\\', "/");
            out.push((BRAIN_LABEL.into(), format!("{BRAIN_LABEL}/{sid}/{s}")));
        }
    }
    Ok(out)
}

pub fn guarded_plan(
    bundle: &Path,
    meta: &SessionMeta,
    store: &Path,
) -> Result<Vec<(PathBuf, PathBuf, bool)>, String> {
    let nat = bundle.join("native");
    let (conv_dir, brain_dir) = (nat.join(CONVERSATION_LABEL), nat.join(BRAIN_LABEL));
    let (has_conv, has_brain) =
        (conv_dir.symlink_metadata().is_ok(), brain_dir.symlink_metadata().is_ok());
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
            plan.push((file, store.join("conversations").join(&expected_db), true));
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
            plan.push((file, store.join("brain").join(rel), false));
        }
        if count > 0 && !saw_db {
            return Err("antigravity brain requires conversation db".into());
        }
    }
    Ok(plan)
}

fn ensure_safe_dir(store: &Path, dir: &Path) -> Result<()> {
    let rel = dir.strip_prefix(store).map_err(|_| anyhow::anyhow!("target escapes store"))?;
    let mut cur = store.to_path_buf();
    for step in std::iter::once(None).chain(rel.components().map(Some)) {
        if let Some(comp) = step {
            let Component::Normal(part) = comp else { anyhow::bail!("invalid path") };
            cur.push(part);
        }
        match fs::symlink_metadata(&cur) {
            Ok(m) if m.is_dir() => {}
            Ok(_) => anyhow::bail!("refusing symlink/non-dir at {}", cur.display()),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => home_fs::create_dirs(&cur)?,
            Err(e) => return Err(e.into()),
        }
    }
    Ok(())
}

fn hardlink_unsupported(e: &std::io::Error) -> bool {
    #[cfg(unix)]
    if matches!(e.raw_os_error(), Some(libc::EOPNOTSUPP | libc::EPERM | libc::EXDEV)) {
        return true;
    }
    e.kind() == std::io::ErrorKind::Unsupported
}

fn stage_one(
    item: &(PathBuf, PathBuf, bool),
    store: &Path,
    mode: (bool, bool),
) -> Result<Option<PathBuf>> {
    let (src, dst, is_db) = item;
    let parent = dst.parent().ok_or_else(|| anyhow::anyhow!("no parent"))?;
    ensure_safe_dir(store, parent)?;
    if let Ok(m) = fs::symlink_metadata(dst) {
        anyhow::ensure!(m.is_file(), "refusing symlink");
        if !mode.0 {
            anyhow::ensure!(!mode.1, "target {} already exists", dst.display());
            return Ok(None);
        }
    }
    let max = if *is_db { MAX_DB_BYTES } else { MAX_BRAIN_FILE_BYTES };
    let part = parent.join(format!(".{}.part", uuid::Uuid::now_v7()));
    copy_private_bounded(src, &part, max).inspect_err(|_| rm(&part))?;
    Ok(Some(part))
}

pub fn restore_into(
    b: &Path,
    m: &SessionMeta,
    store: &Path,
    replace: bool,
    fail_exists: bool,
) -> Result<usize> {
    let mut plan = guarded_plan(b, m, store).map_err(anyhow::Error::msg)?;
    plan.sort_by_key(|(_, _, is_db)| *is_db);
    let mut staged: Vec<(&Path, PathBuf, bool)> = Vec::new();
    for item in &plan {
        match stage_one(item, store, (replace, fail_exists)) {
            Ok(Some(part)) => staged.push((item.1.as_path(), part, item.2)),
            Ok(None) => {}
            Err(e) => {
                staged.iter().for_each(|(_, p, _)| rm(p));
                return Err(e.context(format!("restore {}", item.1.display())));
            }
        }
    }
    let (mut created, mut dbs) = (Vec::new(), Vec::new());
    for (idx, (dst, part, is_db)) in staged.iter().enumerate() {
        let max = if *is_db { MAX_DB_BYTES } else { MAX_BRAIN_FILE_BYTES };
        let commit: Result<()> = if replace {
            home_fs::rename(part, dst).map_err(Into::into)
        } else {
            match home_fs::hard_link(part, dst) {
                Ok(()) => home_fs::remove_file(part).map_err(Into::into),
                Err(e) if hardlink_unsupported(&e) => {
                    copy_private_bounded(part, dst, max).map(|_| rm(part))
                }
                Err(e) => Err(e.into()),
            }
        };
        match commit {
            Ok(()) => {
                created.push((*dst).to_path_buf());
                is_db.then(|| dbs.push(*dst));
            }
            Err(e)
                if !replace
                    && !fail_exists
                    && e.downcast_ref::<std::io::Error>()
                        .is_some_and(|i| i.kind() == std::io::ErrorKind::AlreadyExists) =>
            {
                rm(part)
            }
            Err(e) => {
                staged.iter().skip(idx).for_each(|(_, p, _)| rm(p));
                if !replace {
                    created.iter().for_each(|d| rm(d));
                }
                return Err(e.context(format!("restore {}", dst.display())));
            }
        }
    }
    dbs.into_iter().for_each(agy::remove_sqlite_sidecars);
    Ok(created.len())
}

pub fn unacked(b: &Path, m: &SessionMeta, store: &Path) -> Vec<String> {
    let Ok(plan) = guarded_plan(b, m, store) else { return vec!["antigravity: invalid".into()] };
    let native = b.join("native");
    plan.into_iter()
        .filter(|(_, t, _)| !fs::symlink_metadata(t).is_ok_and(|m| m.file_type().is_file()))
        .map(|(s, t, _)| {
            format!("{}: not at {}", s.strip_prefix(&native).unwrap_or(&s).display(), t.display())
        })
        .collect()
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "native_antigravity_tests.rs"]
mod tests;
