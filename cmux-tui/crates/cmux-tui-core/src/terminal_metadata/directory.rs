//! The host of a directory report can arrive separately from its path.
use super::TerminalMetadata;

#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub(crate) enum DirectoryHost {
    #[default]
    Local,
    Foreign,
    // RemoteHost changed, but the VT still holds the previous host's CurrentDir.
    AwaitingLocal,
}

const FOREIGN: &[u8] = b"\x1b]1337;RemoteHost=remote.invalid\x07";
const RETURNING: &[u8] =
    b"\x1b]1337;RemoteHost=remote.invalid\x07\x1b]1337;RemoteHost=localhost\x07";

impl DirectoryHost {
    pub(super) fn observe(&mut self, code: &[u8], data: &[u8]) {
        match code {
            // A shell can mix OSC 7 and plain CurrentDir. Carry the
            // authority across reports even if the two paths are identical.
            // Decode only here. Publication checks existence outside the lock.
            b"7" if !data.is_empty() => {
                let local_path = if *self == Self::Foreign {
                    crate::platform::terminal_pwd_to_local_path
                } else {
                    crate::platform::local_terminal_pwd_to_local_path
                };
                *self = if std::str::from_utf8(data).ok().and_then(local_path).is_some() {
                    Self::Local
                } else {
                    Self::Foreign
                };
            }
            b"1337" => {
                if let Some(identity) = data.strip_prefix(b"RemoteHost=") {
                    let host = identity.rsplit(|b| *b == b'@').next().unwrap_or_default();
                    if !std::str::from_utf8(host)
                        .is_ok_and(crate::platform::terminal_pwd_host_is_local)
                    {
                        *self = Self::Foreign;
                    } else if *self == Self::Foreign {
                        *self = Self::AwaitingLocal;
                    }
                } else if *self == Self::AwaitingLocal
                    && data.strip_prefix(b"CurrentDir=").is_some_and(|path| !path.is_empty())
                {
                    *self = Self::Local;
                }
            }
            _ => {}
        }
    }

    /// Restore the state after the VT's OSC 7, before any unfinished sequence.
    /// A holder feeds these through the ordinary parser. Neither marker names the user.
    pub(crate) fn marker(self) -> &'static [u8] {
        match self {
            Self::Local => &[],
            Self::Foreign => FOREIGN,
            Self::AwaitingLocal => RETURNING,
        }
    }
}

impl TerminalMetadata {
    pub(crate) fn restore_directory_host(&mut self, replay: &[u8]) {
        // Keep the collector at the same boundary as the VT. The snapshot
        // can end midway through the next host or path report. Replay only
        // directory metadata, without firing notifications or shell marks.
        let host = &mut self.directory_host;
        *host = DirectoryHost::Local;
        self.osc.observe(replay, |body| {
            let mut fields = body.splitn(2, |byte| *byte == b';');
            if let (Some(code), Some(data)) = (fields.next(), fields.next()) {
                host.observe(code, data);
            }
        });
    }

    pub(crate) fn snapshot_directory(
        &mut self,
        replay: &[u8],
        term: &ghostty_vt::Terminal,
    ) -> (Option<String>, bool) {
        self.restore_directory_host(replay);
        if self.directory_host != DirectoryHost::Local {
            return (None, true);
        }
        let pwd = term.pwd();
        let reported = pwd.is_some();
        (pwd, reported)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cmux_next_host_snapshot_completes_the_next_directory_report() {
        let mut metadata = TerminalMetadata::default();
        metadata.restore_directory_host(b"\x1b]1337;RemoteHost=user@other.inv");
        metadata.observe_output(b"alid\x07\x1b]1337;CurrentDir=/usr\x07");
        assert_eq!(metadata.directory_host, DirectoryHost::Foreign);
        metadata.observe_output(b"\x1b]7;file:///usr\x07");
        assert_eq!(metadata.directory_host, DirectoryHost::Foreign);

        let report = b"\x1b]7;file://localhost/tmp\x07";
        for split in 0..report.len() {
            let (head, tail) = report.split_at(split);
            let mut adopted = TerminalMetadata::default();
            adopted.restore_directory_host(&[RETURNING, head].concat());
            assert_eq!(adopted.directory_host, DirectoryHost::AwaitingLocal);
            adopted.observe_output(tail);
            assert_eq!(adopted.directory_host, DirectoryHost::Local);
        }
    }

    #[test]
    fn cmux_next_directory_host_survives_reconnect_between_host_and_path() {
        let mut source = TerminalMetadata::default();
        source.observe_output(
            b"\x1b]1337;RemoteHost=user@other.invalid\x07\x1b]1337;CurrentDir=/usr\x07",
        );
        source.observe_output(b"\x1b]1337;RemoteHost=user@localhost\x07");
        assert_eq!(source.directory_host, DirectoryHost::AwaitingLocal);

        let marker = source.directory_host.marker();
        for split in 0..=marker.len() {
            let mut holder = TerminalMetadata::default();
            let (head, tail) = marker.split_at(split);
            holder.observe_output(head);
            holder.observe_output(tail);
            assert_eq!(holder.directory_host, DirectoryHost::AwaitingLocal);
        }

        let mut adopted = TerminalMetadata::default();
        adopted.restore_directory_host(marker);
        adopted.observe_output(b"prompt\x1b]1337;CurrentDir=\x07");
        assert_eq!(adopted.directory_host, DirectoryHost::AwaitingLocal);
        adopted.observe_output(b"\x1b]1337;CurrentDir=/tmp\x07");
        assert_eq!(adopted.directory_host, DirectoryHost::Local);
    }
}
