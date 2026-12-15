//! Part of `Hub`; see `hub/spawn.rs`. A session's harness state from before its root moved:
//! copied once from `~/.cmux-harness` into the new root, never moved.

use serde_json::Value;
use std::path::{Path, PathBuf};

fn pi_session_for(root: &Path, agent_id: &str) -> std::io::Result<Option<PathBuf>> {
    let Ok(entries) = std::fs::read_dir(root) else { return Ok(None) };
    for entry in entries {
        let entry = entry?;
        let path = entry.path();
        let meta = std::fs::symlink_metadata(&path)?;
        if !meta.file_type().is_file() || path.extension().and_then(|e| e.to_str()) != Some("jsonl")
        {
            continue;
        }
        let bytes = std::fs::read(&path)?;
        let first = bytes.splitn(2, |b| *b == 10).next().unwrap_or_default();
        let Ok(header) = serde_json::from_slice::<Value>(first) else { continue };
        if header.get("type").and_then(Value::as_str) == Some("session")
            && header.get("id").and_then(Value::as_str) == Some(agent_id)
            && header.get("cwd").and_then(Value::as_str).is_some()
        {
            return Ok(Some(path));
        }
    }
    Ok(None)
}

fn copy_legacy_tree(src: &Path, dst: &Path) -> std::io::Result<()> {
    let meta = std::fs::symlink_metadata(src)?;
    if meta.file_type().is_symlink() {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "legacy durable state is symlinked",
        ));
    }
    if meta.file_type().is_dir() {
        crate::home_fs::create_dirs(dst)?;
        for entry in std::fs::read_dir(src)? {
            let entry = entry?;
            copy_legacy_tree(&entry.path(), &dst.join(entry.file_name()))?;
        }
        std::fs::File::open(dst)?.sync_all()?;
    } else if meta.file_type().is_file() {
        if std::fs::symlink_metadata(dst).is_ok() {
            return Err(std::io::Error::new(
                std::io::ErrorKind::AlreadyExists,
                "new durable state is occupied",
            ));
        }
        crate::home_fs::copy(src, dst)?;
        std::fs::File::open(dst)?.sync_all()?;
    } else {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "legacy durable state is not a file or directory",
        ));
    }
    Ok(())
}

fn copy_legacy_atomic(src: &Path, dst: &Path) -> std::io::Result<()> {
    if std::fs::symlink_metadata(dst).is_ok() {
        return Err(std::io::Error::new(
            std::io::ErrorKind::AlreadyExists,
            "migration destination is occupied",
        ));
    }
    let name = dst.file_name().and_then(|n| n.to_str()).unwrap_or("state");
    let tmp = dst.with_file_name(format!(".{name}.migrating"));
    if let Ok(meta) = std::fs::symlink_metadata(&tmp) {
        if meta.file_type().is_dir() {
            crate::home_fs::remove_dir_all(&tmp)?;
        } else {
            crate::home_fs::remove_file(&tmp)?;
        }
    }
    copy_legacy_tree(src, &tmp)?;
    if let Some(parent) = dst.parent() {
        std::fs::File::open(parent)?.sync_all()?;
    }
    crate::home_fs::rename(&tmp, dst)?;
    if let Some(parent) = dst.parent() {
        std::fs::File::open(parent)?.sync_all()?;
    }
    Ok(())
}

pub(super) fn migrate_legacy_harness_state(
    new_root: &Path,
    agent_id: &str,
    home: &Path,
) -> std::io::Result<()> {
    let legacy_root = home.join(".cmux-harness").join("sessions");
    let legacy_store = home.join(".cmux-harness").join("durable").join(agent_id);
    if new_root == legacy_root {
        return Ok(());
    }
    if pi_session_for(new_root, agent_id)?.is_none()
        && let Some(old_pi) = pi_session_for(&legacy_root, agent_id)?
    {
        crate::home_fs::create_dirs(new_root)?;
        let target = new_root.join(old_pi.file_name().ok_or_else(|| {
            std::io::Error::new(std::io::ErrorKind::InvalidData, "legacy Pi filename missing")
        })?);
        copy_legacy_atomic(&old_pi, &target)?;
    }
    let new_store = new_root.join(agent_id);
    if std::fs::symlink_metadata(&new_store).is_err()
        && std::fs::symlink_metadata(&legacy_store).is_ok()
    {
        copy_legacy_atomic(&legacy_store, &new_store)?;
    }
    let legacy_events = home.join(".cmux-harness").join("events");
    let new_events = new_root.parent().unwrap_or(new_root).join("events");
    for suffix in ["continuity.jsonl", "events.jsonl"] {
        let source = legacy_events.join(format!("{agent_id}.{suffix}"));
        if std::fs::symlink_metadata(&source).is_ok() {
            crate::home_fs::create_dirs(&new_events)?;
            let target = new_events.join(format!("{agent_id}.{suffix}"));
            if std::fs::symlink_metadata(&target).is_err() {
                copy_legacy_atomic(&source, &target)?;
            }
        }
    }
    Ok(())
}
