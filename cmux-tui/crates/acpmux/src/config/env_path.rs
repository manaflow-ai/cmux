/// `ACPMUX_HOME` or `ACPMUX_SOCKET` as the environment has it. The lib's unit tests take one
/// only inside the temp folder: every agent shell exports its live daemon's, and a `cargo test`
/// run from a chat must neither write that home nor dial that socket. Elsewhere, as is.
pub(crate) fn env_path(name: &str) -> Option<std::ffi::OsString> {
    let value = std::env::var_os(name)?;
    #[cfg(test)]
    {
        let temp = std::env::temp_dir();
        let inside = |path: &std::path::Path| {
            path.starts_with(&temp) || temp.canonicalize().is_ok_and(|real| path.starts_with(real))
        };
        if !inside(std::path::Path::new(&value)) {
            return None;
        }
    }
    Some(value)
}
