//! A movie a phone may play from this Mac outside the shared folders (SECURITY.md, `file`).
//!
//! Lawrence, 2026-12-05: "like if the agent sends me a video". An agent's screen recording lands in
//! /tmp or the home folder, outside the Chat Folders and the workspace folders the `file` service
//! shares, so the phone's Chief showed its path and the preview was refused. The decision of
//! 2026-12-06 lets a paired phone read such a file when all of these hold:
//! - it is a movie by name (`.mov`, `.mp4`, `.m4v`: [`EXTENSIONS`]) and by its first bytes
//!   ([`movie_bytes`]), checked before the size header goes out, so a refusal discloses nothing;
//! - its real path (symlinks resolved) is inside a video root ([`crate::config::ServiceConfig::video_roots`]:
//!   the home folder and /tmp), never `/`;
//! - no folder of the deny list of schemas/web-media/policy.json `local` ([`DENIED_FOLDERS`]) is in
//!   its path, it lies in no credential or settings tree of home
//!   ([`crate::services::SENSITIVE_HOME_TREES`]), and its name is not a secret's ([`is_denied_name`]);
//! - the opened descriptor's real path passes the same rule again (a component swapped for a
//!   symlink between the check and the open cannot escape).
//!
//! The service stays read-only and runs only after pairing, as every service does
//! (`a_token_alone_never_reaches_a_service_and_the_mac_approves_each_phone`). The Mac's own panes
//! decide by the same file: CmuxEgress `WebMedia.localVideo` (Swift) and the page's deny list
//! (webviews `paths.ts`); `the_policy_file_decides_every_local_case` fails when this side differs.

use std::path::{Component, Path, PathBuf};

/// The movies a phone may play (AVFoundation reads them; WebM is not one).
pub const EXTENSIONS: &[&str] = &["mov", "mp4", "m4v"];

/// Folders that hold credentials: a path through one is never served, wherever it is.
pub const DENIED_FOLDERS: &[&str] = &[".ssh", ".gnupg", "Library/Keychains", ".aws", ".config/gh"];

/// Whether a file named `name` is a secret (a key, a certificate, an environment file).
pub fn is_denied_name(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    lower.ends_with(".pem") || lower.ends_with(".key") || lower.starts_with(".env")
}

/// Whether the absolute, normalized `path` may play: a movie's name, inside one of `roots`, through no
/// denied folder or sensitive tree of `home`, not a secret's name. By spelling only; [`resolve`] reads
/// the disk.
pub fn allowed(path: &Path, roots: &[PathBuf], home: &Path) -> bool {
    let Some(name) = path.file_name().and_then(|name| name.to_str()) else { return false };
    let movie = path
        .extension()
        .and_then(|ext| ext.to_str())
        .is_some_and(|ext| EXTENSIONS.contains(&ext.to_ascii_lowercase().as_str()));
    if !movie || is_denied_name(name) {
        return false;
    }
    let components: Vec<&str> = path.iter().filter_map(|part| part.to_str()).collect();
    let through_denied = DENIED_FOLDERS.iter().any(|folder| {
        let folder: Vec<&str> = folder.split('/').collect();
        components.windows(folder.len()).any(|window| window == folder.as_slice())
    });
    if through_denied || crate::services::SENSITIVE_HOME_TREES.iter().any(|tree| path.starts_with(home.join(tree))) {
        return false;
    }
    roots.iter().any(|root| root != Path::new("/") && path.starts_with(root))
}

/// `path` with `.` and `..` removed by spelling (no disk read); None when it is relative or climbs past `/`.
pub fn lexical(path: &Path) -> Option<PathBuf> {
    if !path.is_absolute() {
        return None;
    }
    let mut out = PathBuf::from("/");
    for component in path.components() {
        match component {
            Component::RootDir | Component::CurDir | Component::Prefix(_) => {}
            Component::ParentDir => {
                if !out.pop() {
                    return None;
                }
            }
            Component::Normal(part) => out.push(part),
        }
    }
    Some(out)
}

/// The real path of the movie `requested` names, with the canonical video roots, when [`allowed`] holds
/// for it; None otherwise (missing, relative, not a movie's name, outside the roots, denied).
pub fn resolve(requested: &Path, roots: &[PathBuf], home: &Path) -> Option<(PathBuf, Vec<PathBuf>)> {
    if !requested.is_absolute() {
        return None;
    }
    let resolved = std::fs::canonicalize(requested).ok()?;
    let roots: Vec<PathBuf> = roots.iter().filter_map(|root| std::fs::canonicalize(root).ok()).collect();
    let home = crate::services::stored_spelling(home).unwrap_or_else(|| home.to_path_buf());
    allowed(&resolved, &roots, &home).then_some((resolved, roots))
}

/// Whether `head` (a file's first bytes) begins a movie: an ISO base media `ftyp` box that is not an
/// audio-only brand, or a QuickTime file's leading atom (an older or camera `.mov` may begin with
/// `moov`, `mdat`, `wide`, `free`, `skip` or `pnot`). Anything else (text, an image, a key renamed
/// `.mp4`) is never served as a movie.
pub fn movie_bytes(head: &[u8]) -> bool {
    let Some(kind) = head.get(4..8) else { return false };
    if kind == b"ftyp" {
        return !matches!(head.get(8..12), Some(b"M4A ") | Some(b"M4B ") | Some(b"M4P "));
    }
    matches!(kind, b"moov" | b"mdat" | b"wide" | b"free" | b"skip" | b"pnot")
}

/// The video roots of this Mac: the home folder and /tmp.
pub fn default_roots() -> Vec<PathBuf> {
    let mut roots: Vec<PathBuf> = std::env::var_os("HOME").filter(|home| !home.is_empty()).map(PathBuf::from).into_iter().collect();
    roots.push(PathBuf::from("/tmp"));
    roots
}

#[cfg(test)]
mod tests {
    use super::*;

    /// schemas/web-media/policy.json `local`: the rule the Mac's panes follow. A phone gets a path the
    /// Mac wrote, absolute, so the absolute cases are the ones this side decides.
    #[test]
    fn the_policy_file_decides_every_local_case() {
        let text = include_str!(concat!(env!("CARGO_MANIFEST_DIR"), "/../../../../schemas/web-media/policy.json"));
        let policy: serde_json::Value = serde_json::from_str(text).unwrap();
        let local = &policy["local"];
        let strings = |key: &str| -> Vec<String> {
            local[key].as_array().unwrap().iter().map(|value| value.as_str().unwrap().to_owned()).collect()
        };
        assert_eq!(strings("videoExtensions"), EXTENSIONS, "the movie extensions differ from the policy file");
        assert_eq!(strings("deniedFolders"), DENIED_FOLDERS, "the deny list differs from the policy file");
        let home = PathBuf::from(local["home"].as_str().unwrap());
        let roots: Vec<PathBuf> = strings("roots").into_iter().map(PathBuf::from).collect();
        let mut checked = 0;
        for case in local["cases"].as_array().unwrap() {
            let src = case["src"].as_str().unwrap();
            if !src.starts_with('/') {
                continue;
            }
            checked += 1;
            let plays = lexical(Path::new(src)).is_some_and(|path| allowed(&path, &roots, &home));
            assert_eq!(plays, case["plays"].as_bool().unwrap(), "{src}");
            if case["denied"].as_bool().unwrap() {
                assert!(!plays, "{src} is denied");
            }
        }
        assert!(checked >= 10, "only {checked} absolute cases");
    }

    #[test]
    fn a_movie_is_known_by_its_first_bytes() {
        assert!(movie_bytes(b"\0\0\0\x18ftypisom\0\0\0\0"));
        assert!(movie_bytes(b"\0\0\0\x14ftypqt  \0\0\0\0"));
        for atom in [b"moov", b"mdat", b"wide", b"free"] {
            let mut head = b"\0\0\0\x08".to_vec();
            head.extend_from_slice(atom);
            assert!(movie_bytes(&head), "{}", String::from_utf8_lossy(atom));
        }
        assert!(!movie_bytes(b"\0\0\0\x18ftypM4A \0\0\0\0"), "audio only");
        assert!(!movie_bytes(b"-----BEGIN OPENSSH PRIVATE KEY-----"));
        assert!(!movie_bytes(b"# notes\n"));
        assert!(!movie_bytes(b"\x89PNG\r\n\x1a\n"));
        assert!(!movie_bytes(b""));
    }

    #[test]
    fn a_secret_tree_of_home_never_plays() {
        let home = PathBuf::from("/Users/me");
        let roots = [home.clone(), PathBuf::from("/tmp")];
        for path in ["/Users/me/Library/Mail/clip.mp4", "/Users/me/.config/x/clip.mp4", "/tmp/a/.ssh/clip.mov", "/tmp/key.pem"] {
            assert!(!allowed(Path::new(path), &roots, &home), "{path}");
        }
        assert!(allowed(Path::new("/Users/me/Movies/clip.mov"), &roots, &home));
        assert!(!allowed(Path::new("/tmp/clip.mp4"), &[PathBuf::from("/")], &home), "/ is never a root");
    }
}
