//! The `session-start` report `acpmux resume-here` sends for a harness that does not report a
//! resumed conversation itself (`resume_here.rs`). In its own file: the report is the one
//! process this command starts and owns (`cmux_process::Child`), apart from the resume it
//! becomes (`exec`).

use serde_json::Value;

/// A harness hook's `session-start`, sent for the harness: its hook agent and the payload.
#[derive(Debug, PartialEq)]
pub(crate) struct Report {
    pub agent: String,
    pub payload: Value,
}

/// The cmux a terminal runs in: its CLI and its socket, as every harness hook line cmux
/// installs reads them (cmux-tui-hooks).
pub(super) const CMUX_CLI: &str = "CMUX_BUNDLED_CLI_PATH";
pub(super) const CMUX_SOCKET: &str = "CMUX_SOCKET_PATH";
/// How long the report may take. The resume never waits longer for it.
const REPORT_WAIT: std::time::Duration = std::time::Duration::from_secs(2); // timeout: resume reporting must yield when the terminal does not answer

impl Report {
    /// The hook command for this report: `<cli> --socket <socket> hooks enqueue <agent>
    /// session-start`, the line the harness's own start hook runs.
    fn command(&self, cli: &std::ffi::OsStr, socket: &std::ffi::OsStr) -> cmux_process::Command {
        let mut command = cmux_process::Command::new(cli);
        command.arg("--socket").arg(socket);
        command.args(["hooks", "enqueue", &self.agent, "session-start"]);
        command
    }

    /// Sends the report from this terminal, before the harness starts in it. Outside a cmux
    /// terminal (`cli` or `socket` unset) it does nothing, and a report that fails or is slow
    /// changes nothing: the resume runs all the same.
    pub(super) fn send(&self, cli: Option<&std::ffi::OsStr>, socket: Option<&std::ffi::OsStr>) {
        self.send_within(cli, socket, REPORT_WAIT);
    }

    /// [`Self::send`] with the time the report may take.
    pub(super) fn send_within(
        &self,
        cli: Option<&std::ffi::OsStr>,
        socket: Option<&std::ffi::OsStr>,
        wait: std::time::Duration,
    ) {
        use cmux_process::Stdio;
        use std::io::Write as _;
        let (Some(cli), Some(socket)) = (cli, socket) else { return };
        // The person turned this harness's hooks off (the switch every hook line reads first).
        let off = format!("CMUX_{}_HOOKS_DISABLED", self.agent.to_ascii_uppercase());
        if std::env::var_os(off).is_some_and(|value| value == "1") {
            return;
        }
        let mut command = self.command(cli, socket);
        // A hook's payload is piped: a hook line typed at a terminal is not one.
        command.stdin(Stdio::piped()).stdout(Stdio::null()).stderr(Stdio::null());
        // The report ends with its handle (`cmux_process::Child`): one that is slow is ended, never left behind.
        let Ok(mut child) = command.spawn() else { return };
        if let Some(mut stdin) = child.stdin.take() {
            let _ = stdin.write_all(self.payload.to_string().as_bytes());
        }
        if !matches!(child.wait_timeout(wait), Ok(Some(_))) {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}
