use super::*;

/// A machine whose acpmux answers `busy` per look, one entry each (the last repeats).
struct Fake {
    looks: Vec<Result<Vec<String>, String>>,
    slept: Duration,
    restarted: u32,
    pending: Option<String>,
    /// The retry timer is armed.
    armed: bool,
    /// Times a call armed it.
    arms: u32,
    boot: String,
}

impl Fake {
    fn new(looks: Vec<Result<Vec<String>, String>>) -> Self {
        Fake {
            looks,
            slept: Duration::ZERO,
            restarted: 0,
            pending: Some("old".into()),
            armed: false,
            arms: 0,
            boot: "boot-1".into(),
        }
    }
}

impl Machine for Fake {
    fn busy(&mut self) -> Result<Vec<String>, String> {
        if self.looks.len() > 1 { self.looks.remove(0) } else { self.looks[0].clone() }
    }
    fn restart(&mut self) -> Result<Vec<String>, String> {
        self.restarted += 1;
        Ok(vec![HOST_UNIT.to_owned()])
    }
    fn sleep(&mut self, d: Duration) {
        self.slept += d;
    }
    fn elapsed(&self) -> Duration {
        self.slept
    }
    fn write_pending(&mut self, body: &str) -> Result<(), String> {
        self.pending = Some(body.to_owned());
        Ok(())
    }
    fn clear_pending(&mut self) {
        self.pending = None;
    }
    fn read_pending(&self) -> Option<String> {
        self.pending.clone()
    }
    fn boot_id(&self) -> String {
        self.boot.clone()
    }
    fn arm_retry(&mut self) -> Result<bool, String> {
        if self.armed {
            return Ok(false);
        }
        self.armed = true;
        self.arms += 1;
        Ok(true)
    }
    fn cancel_retry(&mut self) {
        self.armed = false;
    }
}

fn marker(m: &Fake) -> cmux_server_core::update_pending::Marker {
    cmux_server_core::update_pending::parse_marker(m.pending.as_deref().unwrap()).unwrap()
}

const BOUND: Duration = Duration::from_secs(60);
const POLL: Duration = Duration::from_secs(15);

#[test]
fn idle_sessions_restart_at_once_and_clear_pending() {
    let mut m = Fake::new(vec![Ok(vec![])]);
    assert_eq!(
        drain(&mut m, BOUND, POLL, 7, Some("2.0")),
        Outcome::Restarted(vec![HOST_UNIT.into()])
    );
    assert_eq!((m.restarted, m.slept, m.pending), (1, Duration::ZERO, None));
}

#[test]
fn a_busy_session_that_ends_restarts_after_the_wait() {
    let mut m = Fake::new(vec![Ok(vec!["cmux/chat".into()]), Ok(vec![])]);
    assert!(matches!(drain(&mut m, BOUND, POLL, 7, Some("2.0")), Outcome::Restarted(_)));
    assert_eq!((m.restarted, m.slept), (1, POLL));
}

#[test]
fn a_busy_session_past_the_bound_defers_and_marks_pending_without_a_restart() {
    let mut m = Fake::new(vec![Ok(vec!["cmux/chat".into()])]);
    assert_eq!(drain(&mut m, BOUND, POLL, 7, Some("2.0")), Outcome::Deferred("cmux/chat".into()));
    assert_eq!(m.restarted, 0, "a busy session is never restarted under");
    let pending: serde_json::Value = serde_json::from_str(m.pending.as_deref().unwrap()).unwrap();
    assert_eq!(pending["since"], 7);
    assert_eq!(pending["version"], "2.0");
    assert_eq!(pending["boot_id"], "boot-1");
    assert_eq!(pending["busy"], "cmux/chat");
    assert!(m.armed, "a deferral arms the retry");
}

#[test]
fn retries_keep_one_timer_and_the_first_since_and_an_apply_cancels_it() {
    let mut m = Fake::new(vec![Ok(vec!["cmux/chat".into()])]);
    m.pending = None;
    assert!(matches!(drain(&mut m, BOUND, POLL, 7, Some("2.0")), Outcome::Deferred(_)));
    // The timer's run: one look, no version given, still busy.
    assert!(matches!(drain(&mut m, Duration::ZERO, POLL, 900, None), Outcome::Deferred(_)));
    assert!(matches!(drain(&mut m, Duration::ZERO, POLL, 1800, None), Outcome::Deferred(_)));
    assert_eq!(m.arms, 1, "re-arming an armed timer makes no second one");
    let k = marker(&m);
    assert_eq!((k.pending.version.as_str(), k.pending.since), ("2.0", 7));
    // A newer package while the old one waits starts its own wait.
    assert!(matches!(drain(&mut m, Duration::ZERO, POLL, 2000, Some("3.0")), Outcome::Deferred(_)));
    let k = marker(&m);
    assert_eq!((k.pending.version.as_str(), k.pending.since), ("3.0", 2000));
    // Idle at last: applied, the marker cleared, the timer stopped.
    m.looks = vec![Ok(vec![])];
    assert!(matches!(drain(&mut m, Duration::ZERO, POLL, 2700, None), Outcome::Restarted(_)));
    assert_eq!((m.pending.as_deref(), m.armed, m.restarted), (None, false, 1));
    // A later deferral arms a fresh one.
    m.looks = vec![Ok(vec!["b".into()])];
    assert!(matches!(drain(&mut m, Duration::ZERO, POLL, 3000, Some("4.0")), Outcome::Deferred(_)));
    assert_eq!((m.armed, m.arms), (true, 2));
}

#[test]
fn a_marker_of_an_earlier_boot_starts_a_new_wait() {
    let prior = r#"{"version":"2.0","since":7,"boot_id":"boot-0"}"#;
    let k = pending_marker(Some(prior), None, 99, "boot-1", "a");
    assert_eq!(
        (k.pending.version.as_str(), k.pending.since, k.boot_id.as_str()),
        ("", 99, "boot-1")
    );
    let k = pending_marker(Some(prior), Some("2.0"), 99, "boot-0", "a");
    assert_eq!(k.pending.since, 7);
    assert_eq!(retry_argv(), [PACKAGE_CMUX, "host", "package-upgraded", "--wait-secs", "0"]);
}

#[test]
fn an_unreadable_acpmux_counts_as_busy() {
    let mut m = Fake::new(vec![Err("cmux: acpmux ls is unreadable".into())]);
    assert!(matches!(drain(&mut m, BOUND, POLL, 7, Some("2.0")), Outcome::Deferred(_)));
    assert_eq!(m.restarted, 0);
}

#[test]
fn decide_waits_inside_the_bound() {
    let busy = Ok(vec!["a".to_owned()]);
    assert_eq!(decide(&busy, Duration::ZERO, BOUND), Step::Wait(vec!["a".into()]));
    assert_eq!(decide(&busy, BOUND, BOUND), Step::Defer("a".into()));
    assert_eq!(decide(&Ok(vec![]), BOUND * 9, BOUND), Step::Restart);
}

#[test]
fn the_updaters_busy_rule_reads_a_live_turn_and_a_permission_wait() {
    let ls = r#"{"sessions":[
            {"name":"idle","status":"idle","turn":null,"pendingPermissions":0,"starting":false},
            {"name":"turn","status":"idle","turn":{"id":"t"},"pendingPermissions":0,"starting":false},
            {"name":"perm","status":"idle","turn":null,"pendingPermissions":1,"starting":false}]}"#;
    assert_eq!(crate::updater::busy_sessions_in(ls).unwrap(), vec!["turn", "perm"]);
}

#[test]
fn logins_and_replaced_executables_parse() {
    let out = "1000 leo   no active\n 999 cmux yes active\n";
    assert_eq!(
        logins_in(out),
        vec![Login { uid: 1000, name: "leo".into() }, Login { uid: 999, name: "cmux".into() }]
    );
    let ours = "{ path=/usr/bin/acpmux ; argv[]=/usr/bin/acpmux daemon run ; ignore_errors=no ; start_time=[n/a] ; stop_time=[n/a] ; pid=0 ; code=(null) ; status=0/0 }";
    assert!(runs_package_binary(ours, PACKAGE_ACPMUX));
    let store = "{ path=/opt/cmux/current/bin/acpmux ; argv[]=/opt/cmux/current/bin/acpmux daemon run ; ignore_errors=no }";
    assert!(!runs_package_binary(store, PACKAGE_ACPMUX));
    assert!(!runs_package_binary("", PACKAGE_ACPMUX));
}
