use super::*;

/// A machine whose acpmux answers `busy` per look, one entry each (the last repeats).
struct Fake {
    looks: Vec<Result<Vec<String>, String>>,
    slept: Duration,
    restarted: u32,
    pending: Option<String>,
}

impl Fake {
    fn new(looks: Vec<Result<Vec<String>, String>>) -> Self {
        Fake { looks, slept: Duration::ZERO, restarted: 0, pending: Some("old".into()) }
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
}

const BOUND: Duration = Duration::from_secs(60);
const POLL: Duration = Duration::from_secs(15);

#[test]
fn idle_sessions_restart_at_once_and_clear_pending() {
    let mut m = Fake::new(vec![Ok(vec![])]);
    assert_eq!(drain(&mut m, BOUND, POLL, 7), Outcome::Restarted(vec![HOST_UNIT.into()]));
    assert_eq!((m.restarted, m.slept, m.pending), (1, Duration::ZERO, None));
}

#[test]
fn a_busy_session_that_ends_restarts_after_the_wait() {
    let mut m = Fake::new(vec![Ok(vec!["cmux/chat".into()]), Ok(vec![])]);
    assert!(matches!(drain(&mut m, BOUND, POLL, 7), Outcome::Restarted(_)));
    assert_eq!((m.restarted, m.slept), (1, POLL));
}

#[test]
fn a_busy_session_past_the_bound_defers_and_marks_pending_without_a_restart() {
    let mut m = Fake::new(vec![Ok(vec!["cmux/chat".into()])]);
    assert_eq!(drain(&mut m, BOUND, POLL, 7), Outcome::Deferred("cmux/chat".into()));
    assert_eq!(m.restarted, 0, "a busy session is never restarted under");
    let pending: serde_json::Value = serde_json::from_str(m.pending.as_deref().unwrap()).unwrap();
    assert_eq!(pending["since"], 7);
    assert_eq!(pending["busy"], "cmux/chat");
}

#[test]
fn an_unreadable_acpmux_counts_as_busy() {
    let mut m = Fake::new(vec![Err("cmux: acpmux ls is unreadable".into())]);
    assert!(matches!(drain(&mut m, BOUND, POLL, 7), Outcome::Deferred(_)));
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
