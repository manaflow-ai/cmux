//! `/proc/self/mountinfo`, parsed (proc(5)). Paths are unescaped: the kernel writes a space, tab,
//! newline and backslash in a mount point as `\040`, `\011`, `\012` and `\134`.

use std::ffi::OsString;
use std::os::unix::ffi::OsStringExt;
use std::path::PathBuf;

/// How a mount propagates mount events (the optional fields of a mountinfo line).
#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Propagation {
    Private,
    Shared,
    /// A slave of a peer group (`master:N`), possibly also shared.
    Slave,
    Unbindable,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Mount {
    pub id: u64,
    pub parent: u64,
    pub mount_point: PathBuf,
    pub propagation: Propagation,
    pub fstype: String,
    pub source: String,
    /// The superblock options (the last field), e.g. an overlay's `lowerdir=...,upperdir=...`.
    pub super_opts: String,
}

impl Mount {
    /// An overlay's directories, each with its option name (`lowerdir`, `upperdir`, `workdir`).
    pub fn overlay_dirs(&self) -> Vec<(&'static str, PathBuf)> {
        if !self.fstype.starts_with("overlay") {
            return Vec::new();
        }
        let mut out = Vec::new();
        // overlayfs escapes a comma in a path as `\,`; split only on bare commas.
        let mut cur = String::new();
        let mut parts = Vec::new();
        let mut esc = false;
        for ch in self.super_opts.chars() {
            match ch {
                ',' if !esc => parts.push(std::mem::take(&mut cur)),
                '\\' if !esc => {
                    esc = true;
                    continue;
                }
                _ => cur.push(ch),
            }
            esc = false;
        }
        parts.push(cur);
        for kv in parts {
            if let Some((k, v)) = kv.split_once('=') {
                match k {
                    "upperdir" => out.push(("upperdir", PathBuf::from(unescape(v)))),
                    "workdir" => out.push(("workdir", PathBuf::from(unescape(v)))),
                    "lowerdir" => out.extend(
                        v.split(':')
                            .filter(|x| !x.is_empty())
                            .map(|x| ("lowerdir", PathBuf::from(unescape(x)))),
                    ),
                    _ => {}
                }
            }
        }
        out
    }
}

#[derive(Debug, PartialEq, Eq)]
pub struct ParseError {
    pub line: usize,
    pub why: &'static str,
}

impl std::fmt::Display for ParseError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "mountinfo line {}: {}", self.line, self.why)
    }
}

impl std::error::Error for ParseError {}

/// Undo the kernel's octal escapes (`\NNN`). Anything else passes through as is.
pub fn unescape(s: &str) -> OsString {
    let b = s.as_bytes();
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0;
    while let Some(&c) = b.get(i) {
        if c == b'\\' {
            if let Some(&[d0, d1, d2]) = b.get(i + 1..i + 4) {
                let oct = |d: u8| (b'0'..=b'7').contains(&d).then(|| u32::from(d - b'0'));
                if let (Some(x), Some(y), Some(z)) = (oct(d0), oct(d1), oct(d2)) {
                    if let Ok(v) = u8::try_from(x * 64 + y * 8 + z) {
                        out.push(v);
                        i += 4;
                        continue;
                    }
                }
            }
        }
        out.push(c);
        i += 1;
    }
    OsString::from_vec(out)
}

pub fn parse(text: &str) -> Result<Vec<Mount>, ParseError> {
    let mut out = Vec::new();
    for (n, line) in text.lines().enumerate() {
        if line.trim().is_empty() {
            continue;
        }
        let err = |why| ParseError { line: n + 1, why };
        let f: Vec<&str> = line.split(' ').collect();
        let sep = f.iter().position(|x| *x == "-").ok_or(err("no '-' separator"))?;
        let field = |i: usize| f.get(i).copied().ok_or(err("too few fields"));
        let id = field(0)?.parse().map_err(|_| err("bad mount id"))?;
        let parent = field(1)?.parse().map_err(|_| err("bad parent id"))?;
        let mount_point = PathBuf::from(unescape(field(4)?));
        let opt = f.get(6..sep).ok_or(err("too few fields"))?;
        let propagation = if opt.iter().any(|o| o.starts_with("master:")) {
            Propagation::Slave
        } else if opt.iter().any(|o| o.starts_with("shared:")) {
            Propagation::Shared
        } else if opt.contains(&"unbindable") {
            Propagation::Unbindable
        } else {
            Propagation::Private
        };
        out.push(Mount {
            id,
            parent,
            mount_point,
            propagation,
            fstype: field(sep + 1)?.to_string(),
            source: unescape(field(sep + 2)?).to_string_lossy().into_owned(),
            super_opts: f
                .get(sep + 3)
                .map(|x| unescape(x).to_string_lossy().into_owned())
                .unwrap_or_default(),
        });
    }
    Ok(out)
}

/// This process's mount table.
pub fn read_self() -> std::io::Result<Vec<Mount>> {
    let text = std::fs::read_to_string("/proc/self/mountinfo")?;
    parse(&text).map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e))
}

#[cfg(test)]
#[path = "mountinfo_tests.rs"]
mod tests;
