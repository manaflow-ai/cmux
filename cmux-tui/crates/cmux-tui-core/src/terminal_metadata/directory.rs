//! Directory host state accompanies the VT parser's current path.
use super::TerminalMetadata;

pub(super) fn observe(remote: &mut bool, code: &[u8], data: &[u8]) {
    match code {
        b"1337" => {
            if let Some(identity) = data.strip_prefix(b"RemoteHost=") {
                let host = identity.rsplit(|b| *b == b'@').next().unwrap_or_default();
                *remote = !std::str::from_utf8(host)
                    .is_ok_and(crate::platform::terminal_pwd_host_is_local);
            }
        }
        // OSC 7 carries its own authority, including on return from SSH.
        b"7" => *remote = false,
        _ => {}
    }
}

/// VT replay loses the separate iTerm host. Carry only its foreign
/// status, after the replay's directory and before any partial sequence.
pub(crate) const REMOTE_DIRECTORY: &[u8] = b"\x1b]1337;RemoteHost=remote.invalid\x07";

impl TerminalMetadata {
    pub(crate) fn restore_directory_host(&mut self, replay: &[u8]) {
        self.remote_directory = memchr::memmem::find(replay, REMOTE_DIRECTORY).is_some();
    }

    pub(crate) fn snapshot_directory(
        &mut self,
        replay: &[u8],
        term: &ghostty_vt::Terminal,
    ) -> (Option<String>, bool) {
        self.restore_directory_host(replay);
        if self.remote_directory {
            return (None, true);
        }
        let pwd = term.pwd();
        let reported = pwd.is_some();
        (pwd, reported)
    }
}
