//! This host's name as the person sees it (`hub/start_gate.rs` refusals, `protected_folders.rs`).
//! In base so code below the hub names it (RFD 0280); `hub::host_label` re-exports it.

/// The name of this host the refusal names (module docs, (d)): the host
/// name without a trailing `.local`, as the person sees it in cmux NEXT.
pub fn host_label() -> &'static str {
    static HOST: std::sync::OnceLock<String> = std::sync::OnceLock::new();
    HOST.get_or_init(|| {
        let name = read_host_name().unwrap_or_default();
        let name = name.trim();
        let name = name.strip_suffix(".local").unwrap_or(name);
        if name.is_empty() { "this machine".to_owned() } else { name.to_owned() }
    })
}

#[cfg(unix)]
fn read_host_name() -> Option<String> {
    let mut buf = [0u8; 256];
    // SAFETY: a writable buffer of the length passed; gethostname writes at
    // most that many bytes.
    let rc = unsafe { libc::gethostname(buf.as_mut_ptr().cast(), buf.len()) };
    if rc != 0 {
        return None;
    }
    let end = buf.iter().position(|b| *b == 0).unwrap_or(buf.len());
    Some(String::from_utf8_lossy(buf.get(..end).unwrap_or_default()).into_owned())
}

#[cfg(not(unix))]
fn read_host_name() -> Option<String> {
    std::env::var("COMPUTERNAME").ok()
}
