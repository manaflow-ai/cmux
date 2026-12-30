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
    assert_eq!(command(&v(&["app-server"])), Command::AppServer(vec![]));
    assert_eq!(command(&v(&["-c", "model=x", "app-server"])), Command::AppServer(vec![]));
    assert_eq!(command(&v(&["--enable=foo", "app-server"])), Command::AppServer(vec![]));
    assert_eq!(
        command(&v(&["app-server", "--listen", "unix:///run/x.sock"])),
        Command::AppServer(v(&["--listen", "unix:///run/x.sock"]))
    );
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
    assert!(!cfg.pool, "the shared server is offered only when asked");
    let bad = crate::config::Config::from_lookup(|_| Some("-1".into()));
    assert_eq!(bad.speed, 1.0);
    assert!(!bad.pool);
    for (value, on) in [("1", true), ("true", true), ("on", true), ("0", false), ("", false)] {
        let cfg = crate::config::Config::from_lookup(|k| {
            (k == "CMUX_MOCK_CODEX_POOL").then(|| value.to_owned())
        });
        assert_eq!(cfg.pool, on, "{value:?}");
    }
}

/// acpmux asks `app-server --help` whether a Codex can be shared, then its keeper runs
/// `app-server [-c k=v] --listen unix://PATH` (`codex_pool.rs`).
#[test]
fn app_server_serves_stdio_unless_told_to_listen() {
    use crate::{Serving, serving};
    let v = |a: &[&str]| a.iter().map(|s| (*s).to_owned()).collect::<Vec<_>>();
    // Without the knob nothing changes: the help is not offered, and stdio is served as before.
    assert_eq!(serving(&[], false), Serving::Stdio);
    assert_eq!(serving(&v(&["--help"]), false), Serving::Stdio);
    assert_eq!(serving(&v(&["-c", "a=b"]), true), Serving::Stdio);
    assert_eq!(serving(&v(&["--listen", "stdio://"]), true), Serving::Stdio);
    // With it the help names the socket transport acpmux looks for.
    assert_eq!(serving(&v(&["--help"]), true), Serving::Help);
    assert_eq!(serving(&v(&["-h"]), true), Serving::Help);
    assert!(crate::HELP.contains("unix://"));
    // The keeper's command line, with the unload delay it adds before `--listen`.
    let keeper = v(&["-c", "thread_unload_delay_secs=5", "--listen", "unix:///run/pool/k-0.sock"]);
    for pool in [true, false] {
        assert_eq!(serving(&keeper, pool), Serving::Listen("/run/pool/k-0.sock".into()));
    }
    assert_eq!(serving(&v(&["--listen=unix:///s"]), true), Serving::Listen("/s".into()));
    for url in ["ws://127.0.0.1:1", "unix://", ""] {
        assert!(matches!(serving(&v(&["--listen", url]), true), Serving::Refused(_)), "{url}");
    }
}

#[test]
fn shape_pick_and_edit_differential_parity() {
    fn ref_shape_pick(rng: &mut Rng, prompt: &str) -> Shape {
        let p = prompt.to_lowercase();
        let forced = |w: &str| p.contains(&format!("mock:{w}")) || p.contains("mock:all");
        if p.contains("mock:quick") {
            return Shape { reasoning: true, ..Shape::default() };
        }
        let any_forced = p.contains("mock:");
        let roll = |rng: &mut Rng, pct: u64| !any_forced && rng.chance(pct);
        let mut shape = Shape {
            reasoning: forced("reasoning") || roll(rng, 85),
            execs: if forced("exec") {
                2
            } else if any_forced {
                0
            } else {
                rng.range(0, 3) as usize
            },
            failing_exec: forced("error") || roll(rng, 12),
            edits: if forced("edit") || forced("approval") {
                1
            } else if any_forced {
                0
            } else {
                rng.range(0, 2) as usize
            },
            web: forced("web") || roll(rng, 25),
            plan: forced("plan") || roll(rng, 20),
            approval: None,
            error: forced("error") || roll(rng, 6),
            long_sections: if forced("long") {
                6
            } else if roll(rng, 10) {
                3
            } else {
                0
            },
        };
        if forced("approval") {
            shape.approval = Some(Approval::Command);
            shape.execs = shape.execs.max(1);
        } else if roll(rng, 12) {
            shape.approval = Some(if shape.edits > 0 && rng.chance(50) {
                Approval::FileChange
            } else {
                Approval::Command
            });
            shape.execs = shape.execs.max(1);
        }
        shape
    }

    let prompts = [
        "Fix the flaky test",
        "mock:quick",
        "MoCk:QuIcK with extra",
        "MOCK:ALL",
        "mock:exec mock:edit mock:plan",
        "please mock:approval and mock:web",
        "mock:error mock:long mock:reasoning",
        "mock:unknown_tag only",
        "non-ascii 日本語 moc\u{212a}:quick",
        "prefix mock:mock:exec suffix",
    ];
    for prompt in prompts {
        for seed in 0..25 {
            assert_eq!(
                Shape::pick(&mut Rng::new(seed), prompt),
                ref_shape_pick(&mut Rng::new(seed), prompt),
                "prompt={prompt:?} seed={seed}"
            );
        }
    }
}
