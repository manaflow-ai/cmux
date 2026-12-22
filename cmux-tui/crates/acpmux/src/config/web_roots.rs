//! The local CLI replaces the list explicitly. A single path may contain commas and spaces.
//! Resolve links here so a later retarget cannot silently change what the daemon serves.
use anyhow::{Context, Result, ensure};
use std::path::PathBuf;

pub(super) fn parse(value: &str) -> Result<Vec<String>> {
    let paths = match value.trim() {
        "none" | "clear" => return Ok(Vec::new()),
        array if array.starts_with('[') => serde_json::from_str::<Vec<String>>(array)
            .context("webRoots expects a folder or a JSON array of folders")?,
        path => vec![path.to_owned()],
    };
    let home = dirs::home_dir().context("cannot find the home folder")?.canonicalize()?;
    let mut roots = Vec::new();
    for raw in paths {
        let path = raw.strip_prefix("~/").map_or_else(|| PathBuf::from(&raw), |p| home.join(p));
        ensure!(path.is_absolute(), "webRoots needs an absolute path or ~/folder");
        let path = path.canonicalize().with_context(|| format!("cannot open {raw}"))?;
        ensure!(
            path.is_dir() && !home.starts_with(&path),
            "webRoots needs a folder other than home or its ancestors"
        );
        let root = path
            .into_os_string()
            .into_string()
            .map_err(|_| anyhow::anyhow!("webRoots needs UTF-8 paths"))?;
        if !roots.contains(&root) {
            roots.push(root);
        }
    }
    Ok(roots)
}
