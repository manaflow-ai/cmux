use std::path::Path;

/// Keep the implicit test home for the lifetime of the test process.
pub(crate) fn test_home() -> &'static Path {
    static HOME: std::sync::OnceLock<tempfile::TempDir> = std::sync::OnceLock::new();
    HOME.get_or_init(|| {
        let mut builder = tempfile::Builder::new();
        builder.prefix("acpmux-test-");
        #[cfg(unix)]
        builder.permissions(std::os::unix::fs::PermissionsExt::from_mode(0o700));
        let home = builder.tempdir().expect("create acpmux test home");
        #[cfg(unix)]
        std::fs::set_permissions(home.path(), std::os::unix::fs::PermissionsExt::from_mode(0o700))
            .expect("set acpmux test home permissions");
        #[cfg(windows)]
        crate::owner_only::private_dir(home.path()).expect("set acpmux test home permissions");
        home
    })
    .path()
}
