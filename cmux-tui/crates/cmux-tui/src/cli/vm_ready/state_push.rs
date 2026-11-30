//! `cmux vm new … --wait`'s wait for "running" on the machine's pushed state (cmux-platform `MachineState`,
//! `GET /v1/cloud/machines/{id}/state`) instead of the next 3 s `cloud list-machines` read: the daemon's own
//! sockets (cmux-tui-core machine_state_push.rs), here with the CLI's credential and no app server behind them.
//! Off unless `CMUX_VM_READY_STATE_PUSH=1`. Every failure (no credential, no socket, a socket that closed or says
//! nothing) is the same 3 s list read it was before: [`StateWait::wait`] then only waits out the poll.

use std::sync::{Arc, Mutex, mpsc};
use std::time::{Duration, Instant};

use cmux_tui_core::machine_state_push::{EVENT, Host, MachineStatePush, Sink, Watch};
use serde_json::Value;
use zeroize::Zeroizing;

use super::super::GlobalArgs;

/// The flag (`=1`) that turns the pushed wait on; any other value, or none, keeps the poll alone.
pub(in crate::cli) const FLAG: &str = "CMUX_VM_READY_STATE_PUSH";
/// The one watcher of this process (a CLI run waits on one machine at a time).
const CLIENT: u64 = 1;

pub(in crate::cli) fn enabled(read: &dyn Fn(&str) -> Option<String>) -> bool {
    read(FLAG).is_some_and(|value| value == "1")
}

/// The sockets of this process: None until the first wait, `Some(None)` once they could not be had (the flag is
/// off, no credential, a refused watch), so each later wait is the poll alone.
static STATE: Mutex<Option<Option<StateWait>>> = Mutex::new(None);

/// [`super::super::cloud_start_chat::Runner::wait_state`] for this binary: up to `max` for `id` to be pushed as
/// running or gone for good, on the machine's socket when the flag is on; else (and whenever the socket cannot be
/// had) a pause of `max` and None, the 3 s poll it was.
pub(in crate::cli) fn wait(
    global: &GlobalArgs,
    id: &str,
    team: Option<&str>,
    max: Duration,
) -> Option<String> {
    let started = Instant::now();
    if let Ok(mut state) = STATE.lock() {
        if state.is_none() {
            let wanted = enabled(&|key: &str| std::env::var(key).ok());
            *state = Some(wanted.then(|| StateWait::open(global).ok()).flatten());
        }
        if let Some(Some(socket)) = state.as_mut() {
            match socket.wait(id, team, max) {
                Ok(status) => return status,
                Err(_) => *state = Some(None),
            }
        }
    }
    std::thread::sleep(max.saturating_sub(started.elapsed()));
    None
}

/// The CLI behind the sockets: one bearer for the whole wait, nothing to hand a frame to.
struct CliHost(Zeroizing<String>);

impl Host for CliHost {
    fn bearer(&self) -> Result<(Zeroizing<String>, u64), ()> {
        Ok((self.0.clone(), 0))
    }
    // A refused bearer is not renewed here: its socket stays shut and the list read goes on.
    fn unauthenticated(&self, _generation: u64) {}
    // No Cloud app server in the CLI: the record goes straight to the wait.
    fn forward(&self, _data: &Value) -> bool {
        true
    }
    fn current(&self, _generation: u64) -> bool {
        true
    }
}

/// The open sockets and the records they bring.
pub(in crate::cli) struct StateWait {
    push: MachineStatePush,
    host: Arc<dyn Host>,
    platform: String,
    sink: Sink,
    records: mpsc::Receiver<Value>,
}

impl StateWait {
    /// Signed in as `cmux vm` is (`CMUX_CLOUD_ACCESS_TOKEN`, else a token the app mints), at
    /// `CMUX_PLATFORM_URL` or the default platform.
    pub(in crate::cli) fn open(global: &GlobalArgs) -> Result<Self, String> {
        let platform = crate::cli::platform_origin(None, &|key: &str| std::env::var(key).ok())?;
        let credential = match crate::cli::joined_machine_credential(None, false)? {
            Some(credential) => credential,
            None => crate::cli::chat_start::joined::app_token(global)?,
        };
        Ok(Self::with(platform, Zeroizing::new(credential)))
    }

    fn with(platform: String, bearer: Zeroizing<String>) -> Self {
        let (sender, records) = mpsc::channel();
        let sender = Mutex::new(sender);
        let sink: Sink = Arc::new(move |event: &Value| {
            event.get("kind").and_then(Value::as_str) != Some("record")
                || sender.lock().is_ok_and(|sender| sender.send(event.clone()).is_ok())
        });
        Self {
            push: MachineStatePush::default(),
            host: Arc::new(CliHost(bearer)),
            platform,
            sink,
            records,
        }
    }

    /// Up to `max` for machine `id` to be pushed as running or gone for good (`failed`, `deleting`,
    /// `destroyed`): that status, or None when `max` passed with neither. Err: no socket can be asked for
    /// (the caller waits out `max` and stops asking).
    pub(in crate::cli) fn wait(
        &mut self,
        id: &str,
        team: Option<&str>,
        max: Duration,
    ) -> Result<Option<String>, &'static str> {
        let machine =
            cmux_cloud_machine::record::Machine::new(id, cmux_lifeline::vm::Status::Provisioning);
        self.push.watch(
            CLIENT,
            self.sink.clone(),
            self.host.clone(),
            Watch {
                machines: vec![machine],
                platform: self.platform.clone(),
                team: team.map(str::to_owned),
            },
        )?;
        let end = Instant::now() + max;
        loop {
            let left = end.saturating_duration_since(Instant::now());
            let Ok(event) = self.records.recv_timeout(left) else { return Ok(None) };
            if let Some(status) = settled(&event, id) {
                return Ok(Some(status));
            }
        }
    }
}

impl Drop for StateWait {
    fn drop(&mut self) {
        self.push.stop(CLIENT);
    }
}

/// The status in an `apps-cloud-machine` record event for `id`, when it ends the wait.
fn settled(event: &Value, id: &str) -> Option<String> {
    if event.get("event").and_then(Value::as_str) != Some(EVENT)
        || event.get("machine").and_then(Value::as_str) != Some(id)
    {
        return None;
    }
    let status = event.pointer("/record/status").and_then(Value::as_str)?;
    matches!(status, "running" | "failed" | "deleting" | "destroyed").then(|| status.to_owned())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn the_flag_is_off_unless_it_is_one() {
        assert!(!enabled(&|_| None));
        assert!(!enabled(&|_| Some("true".into())));
        assert!(enabled(&|key| (key == FLAG).then(|| "1".into())));
    }

    #[test]
    fn only_a_record_of_this_machine_that_settles_ends_the_wait() {
        let record = |machine: &str, status: &str| json!({"event": EVENT, "machine": machine, "kind": "record", "record": {"id": machine, "status": status}});
        assert_eq!(settled(&record("m1", "running"), "m1").as_deref(), Some("running"));
        assert_eq!(settled(&record("m1", "failed"), "m1").as_deref(), Some("failed"));
        assert_eq!(settled(&record("m1", "starting"), "m1"), None);
        assert_eq!(settled(&record("m2", "running"), "m1"), None);
    }

    /// The fallback: a platform the sockets refuse (not https) is an Err at once, and one that never answers
    /// (a closed loopback port) waits out `max` with nothing, so the list read goes on either way.
    #[test]
    fn a_socket_that_fails_falls_back_to_the_poll() {
        let mut refused = StateWait::with("ftp://example.com".into(), Zeroizing::new("t".into()));
        assert!(refused.wait("m1", None, Duration::from_millis(50)).is_err());

        let port = std::net::TcpListener::bind("127.0.0.1:0")
            .and_then(|l| l.local_addr())
            .map(|a| a.port());
        let mut silent = StateWait::with(
            format!("http://127.0.0.1:{}", port.unwrap_or(9)),
            Zeroizing::new("t".into()),
        );
        let started = Instant::now();
        assert_eq!(silent.wait("m1", None, Duration::from_millis(200)), Ok(None));
        assert!(started.elapsed() >= Duration::from_millis(200));
    }
    /// The pushed wait, timed: a loopback platform pushes `starting`, then `running` 200 ms later; the wait
    /// returns that long after the push (16 machines, one socket each). The poll it replaces returned up to 3 s
    /// after (1.5 s on average). `--nocapture` prints the 16 times.
    #[test]
    fn a_pushed_running_returns_the_wait_within_milliseconds() {
        use tokio_tungstenite::tungstenite::{Message, accept};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let platform = format!("http://{}", listener.local_addr().unwrap());
        let (pushed, at) = mpsc::channel::<Instant>();
        std::thread::spawn(move || {
            for stream in listener.incoming().flatten() {
                let pushed = pushed.clone();
                std::thread::spawn(move || {
                    let Ok(mut socket) = accept(stream) else { return };
                    let frame = |status: &str| {
                        serde_json::json!({"v": 1, "t": "state", "machine": "m", "revision": 1,
                            "state": {"record": {"id": "m", "status": status, "revision": status}}})
                        .to_string()
                    };
                    let _ = socket.send(Message::text(frame("starting")));
                    std::thread::sleep(Duration::from_millis(200));
                    let _ = pushed.send(Instant::now());
                    let _ = socket.send(Message::text(frame("running")));
                    while socket.read().is_ok() {}
                });
            }
        });
        let mut took = Vec::new();
        for _ in 0..16 {
            let mut state = StateWait::with(platform.clone(), Zeroizing::new("t".into()));
            assert_eq!(state.wait("m", None, Duration::from_secs(3)), Ok(Some("running".into())));
            let returned = Instant::now();
            let sent = at.recv_timeout(Duration::from_secs(1)).unwrap();
            took.push(returned.saturating_duration_since(sent));
        }
        took.sort();
        eprintln!("pushed running -> wait returned, n=16: {took:?}");
        assert!(took[15] < Duration::from_millis(500), "{took:?}");
    }
}
