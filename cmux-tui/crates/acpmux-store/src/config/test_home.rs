use std::path::{Path, PathBuf};

enum TestHome {
    Temp(tempfile::TempDir),
    Fallback(PathBuf),
}

impl TestHome {
    fn path(&self) -> &Path {
        match self {
            Self::Temp(dir) => dir.path(),
            Self::Fallback(path) => path.as_path(),
        }
    }
}

/// Keep the implicit test home for the lifetime of the test process.
pub fn test_home() -> &'static Path {
    static HOME: std::sync::OnceLock<TestHome> = std::sync::OnceLock::new();
    HOME.get_or_init(|| {
        let mut builder = tempfile::Builder::new();
        builder.prefix("acpmux-test-");
        #[cfg(unix)]
        builder.permissions(std::os::unix::fs::PermissionsExt::from_mode(0o700));
        match builder.tempdir() {
            Ok(home) => {
                #[cfg(unix)]
                let _ = std::fs::set_permissions(
                    home.path(),
                    std::os::unix::fs::PermissionsExt::from_mode(0o700),
                );
                #[cfg(windows)]
                let _ = crate::owner_only::private_dir(home.path());
                TestHome::Temp(home)
            }
            Err(_) => TestHome::Fallback(
                std::env::temp_dir().join(format!("acpmux-test-{}", std::process::id())),
            ),
        }
    })
    .path()
}
