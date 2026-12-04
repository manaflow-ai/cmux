use super::*;
use crate::{Command, command};

fn methods(steps: &[Step]) -> Vec<String> {
    let mut out = Vec::new();
    for s in steps {
        match s {
            Step::Emit(v) => {
                let m = v["method"].as_str().unwrap_or_default();
                let t = v["params"]["item"]["type"].as_str();
                out.push(t.map_or_else(|| m.to_owned(), |t| format!("{m}:{t}")));
            }
            Step::Ask { method, on_accept, .. } => {
                out.push((*method).to_owned());
                out.extend(methods(on_accept));
            }
            _ => {}
        }
    }
    out
}

fn build(prompt: &str, seed: u64) -> (Vec<Step>, bool) {
    let mut rng = Rng::new(seed);
    let shape = Shape::pick(&mut rng, prompt);
    Builder::new("th", "tu", "/w", "/tmp/s", rng).build(&shape)
}

#[test]
fn mock_all_has_every_event_kind() {
    let (steps, fails) = build("mock:all", 3);
    assert!(fails, "mock:all includes the error");
    let m = methods(&steps);
    for want in [
        "item/started:reasoning",
        "item/reasoning/summaryTextDelta",
        "item/agentMessage/delta",
        "item/started:commandExecution",
        "item/commandExecution/outputDelta",
        "item/started:fileChange",
        "item/completed:webSearch",
        "turn/plan/updated",
        "item/completed:plan",
        "item/commandExecution/requestApproval",
        "thread/tokenUsage/updated",
    ] {
        assert!(m.iter().any(|x| x == want), "no {want} in {m:?}");
    }
}

#[test]
fn the_same_seed_makes_the_same_turn() {
    assert_eq!(build("Fix it", 9), build("Fix it", 9));
    assert_ne!(build("Fix it", 9), build("Fix it", 10));
}

#[test]
fn random_turns_vary_across_seeds() {
    let shapes: Vec<Shape> =
        (0..200).map(|s| Shape::pick(&mut Rng::new(s), "Fix the flaky test")).collect();
    assert!(shapes.iter().any(|s| s.approval.is_some()), "no approvals in 200 turns");
    assert!(shapes.iter().any(|s| s.error), "no errors in 200 turns");
    assert!(shapes.iter().any(|s| s.web), "no web searches in 200 turns");
    assert!(shapes.iter().any(|s| s.edits > 0), "no edits in 200 turns");
    assert!(shapes.iter().any(|s| !s.error && s.approval.is_none()), "no plain turns");
}

#[test]
fn quick_turns_are_short() {
    let (steps, fails) = build("mock:quick", 1);
    assert!(!fails);
    let m = methods(&steps);
    assert!(!m.iter().any(|x| x.contains("requestApproval") || x.contains("fileChange")));
}

#[test]
fn the_edit_diff_matches_its_before_text() {
    let mut rng = Rng::new(5);
    let (before, after, diff) = content::edit(&mut rng, "src/a.rs");
    // Every context and removed line of the hunk is in the before text, in order.
    let old: Vec<&str> =
        diff.lines().skip(1).filter(|l| !l.starts_with('+')).map(|l| &l[1..]).collect();
    let b: Vec<&str> = before.lines().collect();
    assert!(b.windows(old.len()).any(|w| w == old.as_slice()), "{diff}\n---\n{before}");
    assert_eq!(after.lines().count(), before.lines().count() + 1);
}

#[test]
fn argv_is_parsed_as_codex_parses_it() {
    let v = |a: &[&str]| a.iter().map(|s| (*s).to_owned()).collect::<Vec<_>>();
    assert_eq!(command(&v(&["app-server"])), Command::AppServer);
    assert_eq!(command(&v(&["-c", "model=x", "app-server"])), Command::AppServer);
    assert_eq!(command(&v(&["--enable=foo", "app-server"])), Command::AppServer);
    assert_eq!(command(&v(&["login", "status"])), Command::LoginStatus);
    assert_eq!(command(&v(&["--version"])), Command::Version);
    assert_eq!(command(&v(&["exec", "hi"])), Command::Exec(v(&["hi"])));
    assert_eq!(command(&v(&["mcp", "get", "cmux"])), Command::Usage);
}

#[test]
fn config_reads_its_knobs() {
    let cfg = crate::config::Config::from_lookup(|k| match k {
        "CMUX_MOCK_CODEX_SPEED" => Some("4".into()),
        "CMUX_MOCK_CODEX_APPROVAL_TIMEOUT_S" => Some("90".into()),
        _ => None,
    });
    assert_eq!(cfg.speed, 4.0);
    assert_eq!(cfg.approval_timeout, Some(std::time::Duration::from_secs(90)));
    let bad = crate::config::Config::from_lookup(|_| Some("-1".into()));
    assert_eq!(bad.speed, 1.0);
}
