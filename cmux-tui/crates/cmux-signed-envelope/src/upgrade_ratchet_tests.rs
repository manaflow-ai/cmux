use super::*;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};

struct TempDir(PathBuf);

impl TempDir {
    fn new() -> Self {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let dir = std::env::temp_dir().join(format!(
            "cmux-upgrade-ratchet-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        std::fs::create_dir_all(&dir).unwrap();
        Self(dir)
    }

    fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

#[test]
fn arm_persists_unions_and_isolates_scopes() {
    let dir = TempDir::new();
    let path = dir.path().join("nested/ratchet.json");
    assert_eq!(is_armed(&path, "acpmux-channel:feat-cmux-next"), Ok(false));
    arm(&path, "acpmux-channel:feat-cmux-next").unwrap();
    assert_eq!(is_armed(&path, "acpmux-channel:feat-cmux-next"), Ok(true));
    assert_eq!(is_armed(&path, "acpmux-channel:other"), Ok(false));
    arm(&path, "feature-flags").unwrap();
    assert_eq!(is_armed(&path, "acpmux-channel:feat-cmux-next"), Ok(true));
    assert_eq!(is_armed(&path, "feature-flags"), Ok(true));
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt as _;
        let mode = std::fs::metadata(&path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
    }
}

#[test]
fn corrupt_or_symlinked_ratchet_fails_closed_and_is_not_overwritten() {
    let dir = TempDir::new();
    let corrupt = dir.path().join("corrupt.json");
    std::fs::write(&corrupt, b"{not json").unwrap();
    assert!(is_armed(&corrupt, "feature-flags").is_err());
    assert!(arm(&corrupt, "feature-flags").is_err());
    assert_eq!(std::fs::read(&corrupt).unwrap(), b"{not json");

    let empty = dir.path().join("empty.json");
    std::fs::write(&empty, b"").unwrap();
    assert!(is_armed(&empty, "feature-flags").is_err());

    #[cfg(unix)]
    {
        let target = dir.path().join("real.json");
        std::fs::write(&target, br#"{"schema":1,"armed":[]}"#).unwrap();
        let link = dir.path().join("link.json");
        std::os::unix::fs::symlink(&target, &link).unwrap();
        assert!(is_armed(&link, "feature-flags").is_err());
        assert!(arm(&link, "feature-flags").is_err());
    }
}
