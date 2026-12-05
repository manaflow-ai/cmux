use super::*;

fn profile(argv: &[&str], env: &[(&str, &str)]) -> HarnessProfile {
    serde_json::from_value(json!({
        "argv": argv,
        "kind": "claude-stdio",
        "env": env.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect::<std::collections::BTreeMap<_, _>>(),
    }))
    .unwrap()
}

const GATEWAY: &str = "http://model-gateway.example.net:4016";
/// The fixture gateway's route env (`model_gateway::fixture`).
const ROUTE_ENV: &str = "GATEWAY_BASE_URL";

fn strings(v: &[&str]) -> Vec<String> {
    v.iter().map(|s| s.to_string()).collect()
}

/// 2026-11-28: a remote chain's gateway launcher slept forever before its main in the
/// sandbox (or exited on an EPERM). It now runs Claude Code itself on the gateway, even when
/// acpmux's own `claude` profile is that same launcher.
#[test]
fn gateway_runs_claude_on_the_gateway_never_the_launcher() {
    let gw = profile(&["/Users/l/bin/gw", "claude2"], &[]);
    assert!(is_gateway(&gw.argv));
    let args = strings(&["claude2", "--autocompact", "149745", "-p"]);
    for claude in [None, Some("/Users/l/bin/gw".to_string()), Some("claude-gw".to_string())] {
        let (program, out, routed) =
            gateway_plan(&gw, args.clone(), claude, Some(GATEWAY.into())).unwrap();
        assert_eq!(program, "claude");
        assert_eq!(out, strings(&["--autocompact", "149745", "-p"]));
        assert_eq!(routed.argv, vec!["claude".to_string()]);
        assert_eq!(routed.env["ANTHROPIC_BASE_URL"], GATEWAY);
        assert_eq!(routed.env["ANTHROPIC_AUTH_TOKEN"], "gateway");
    }
    let (program, _, _) =
        gateway_plan(&gw, args.clone(), Some("/u/.local/bin/claude".into()), Some(GATEWAY.into()))
            .unwrap();
    assert_eq!(program, "/u/.local/bin/claude");
    // The plain `claude` agent word and the `claude-gw` wrapper run the same way.
    let plain = profile(&["gw", "claude"], &[]);
    assert!(gateway_plan(&plain, strings(&["claude", "-p"]), None, Some(GATEWAY.into())).is_ok());
    let wrapper = profile(&["/u/.local/bin/claude-gw"], &[]);
    let (_, out, _) = gateway_plan(&wrapper, strings(&["-p"]), None, Some(GATEWAY.into())).unwrap();
    assert_eq!(out, strings(&["-p"]));
}

/// A shape acpmux cannot run as Claude Code, or no gateway, is refused before any spawn: a
/// reason, never a launch that hangs.
#[test]
fn gateway_without_gateway_or_with_other_words_is_refused() {
    let gw = profile(&["gw", "claude2"], &[]);
    let args = strings(&["claude2", "-p"]);
    let why = gateway_plan(&gw, args.clone(), None, None).unwrap_err();
    assert!(why.contains(ROUTE_ENV), "{why}");
    for argv in [&["gw", "codex"][..], &["gw", "claude2", "--account", "a"], &["gw", "claudex"]]
    {
        let p = profile(argv, &[]);
        let args: Vec<String> = argv[1..].iter().map(|s| s.to_string()).collect();
        assert!(gateway_plan(&p, args, None, Some(GATEWAY.into())).is_err(), "{argv:?}");
    }
    // Args that do not carry the launcher's words are not this profile's plan.
    assert!(gateway_plan(&gw, strings(&["-p"]), None, Some(GATEWAY.into())).is_err());
    assert!(!is_gateway(&strings(&["/u/.local/bin/claude"])));
}

/// The route: the profile's own route env first; only an http(s) URL.
#[test]
fn gateway_route_reads_the_profile_first() {
    let p = profile(&["gw", "claude2"], &[(ROUTE_ENV, " http://g:4016 ")]);
    assert_eq!(route(&p).as_deref(), Some("http://g:4016"));
    let (_, _, routed) = gateway_plan(&p, strings(&["claude2"]), None, route(&p)).unwrap();
    assert!(!routed.env.contains_key(ROUTE_ENV));
    let bad = profile(&["gw", "claude2"], &[(ROUTE_ENV, "g:4016")]);
    if std::env::var(ROUTE_ENV).is_err() {
        assert_eq!(route(&bad), None);
    }
}

/// 2026-11-28 23:32Z on: every remote Claude turn on a Mac died with "operation not
/// permitted". Its `claude` profile was `claude-coord-cap COORD DENY ~/bin/gw claude2
/// --autocompact N`, the launcher behind a wrapper, which a first-word test missed, so the
/// launcher ran in the sandbox. The wrapper stays (its coordinator words) and execs Claude
/// Code on the gateway.
#[test]
fn gateway_behind_a_wrapper_runs_claude_through_the_wrapper() {
    let argv = [
        "/Users/l/.local/bin/claude-coord-cap",
        "236663",
        "Workflow,ReportFindings,AskUserQuestion",
        "/Users/l/bin/gw",
        "claude2",
        "--autocompact",
        "150000",
    ];
    let p = profile(&argv, &[(ROUTE_ENV, GATEWAY)]);
    assert!(is_gateway(&p.argv));
    assert_eq!(launcher_at(&p.argv), Some(3));
    let mut args = strings(&argv[1..]);
    args.extend(strings(&["-p", "--input-format", "stream-json"]));
    // acpmux's own `claude` profile is this same wrapper on such a host: never taken as Claude Code.
    for claude in [None, Some("/Users/l/.local/bin/claude-coord-cap".to_string())] {
        let (program, out, routed) = gateway_plan(&p, args.clone(), claude, route(&p)).unwrap();
        assert_eq!(program, "/Users/l/.local/bin/claude-coord-cap");
        assert_eq!(
            out,
            strings(&[
                "236663",
                "Workflow,ReportFindings,AskUserQuestion",
                "claude",
                "--autocompact",
                "150000",
                "-p",
                "--input-format",
                "stream-json",
            ])
        );
        assert_eq!(routed.argv[0], program);
        assert_eq!(routed.env["ANTHROPIC_BASE_URL"], GATEWAY);
        assert!(!routed.env.contains_key(ROUTE_ENV));
        assert!(!out.iter().any(|w| crate::model_gateway::is_launcher(w) || w == "claude2"));
    }
    let (_, out, _) =
        gateway_plan(&p, args, Some("/Users/l/.local/bin/claude".into()), route(&p)).unwrap();
    assert_eq!(out[2], "/Users/l/.local/bin/claude");
    // A flag's value is not a launcher; a wrapper over another launcher agent is still refused.
    assert!(!is_gateway(&strings(&["claude", "--settings", "/x/gw"])));
    let codex = profile(&["/w/claude-coord-cap", "1", "D", "/b/gw", "codex"], &[]);
    assert!(
        gateway_plan(&codex, strings(&["1", "D", "/b/gw", "codex"]), None, Some(GATEWAY.into()))
            .is_err()
    );
}

/// 2026-11-29 21:55Z: both of a Mac's stuck chats, restarted on a build with the wrapper fix,
/// were refused at once (no hang now, but no turn): their profile argv ends with acpmux's own
/// `--disallowedTools AskUserQuestion` (a chat started without that tool), which the gateway plan
/// took for a launcher option. It is Claude Code's and only takes a tool away, so it passes
/// through; a pattern or a flag in its place, or any other word, is still refused.
#[test]
fn gateway_behind_a_wrapper_keeps_acpmux_disallowed_tools() {
    let argv = [
        "/Users/l/.local/bin/claude-coord-cap",
        "209556",
        "Workflow,ReportFindings,AskUserQuestion",
        "/Users/l/bin/gw",
        "claude2",
        "--autocompact",
        "149745",
        "--disallowedTools",
        "AskUserQuestion",
    ];
    let p = profile(&argv, &[(ROUTE_ENV, GATEWAY)]);
    let mut args = strings(&argv[1..]);
    args.extend(strings(&["-p"]));
    let (program, out, routed) = gateway_plan(&p, args, None, route(&p)).unwrap();
    assert_eq!(program, "/Users/l/.local/bin/claude-coord-cap");
    assert_eq!(
        out,
        strings(&[
            "209556",
            "Workflow,ReportFindings,AskUserQuestion",
            "claude",
            "--autocompact",
            "149745",
            "--disallowedTools",
            "AskUserQuestion",
            "-p",
        ])
    );
    assert_eq!(routed.env["ANTHROPIC_BASE_URL"], GATEWAY);
    // The planned argv still passes the chain's own flag check.
    assert_eq!(refused_arg(&routed.argv), None);
    for tail in [
        &["--disallowedTools", "Bash(rm:*)"][..],
        &["--disallowedTools", "--settings"],
        &["--disallowedTools"],
        &["--allowedTools", "Bash"],
        &["--account", "a"],
    ] {
        let mut argv = strings(&["/w/claude-coord-cap", "1", "D", "/b/gw", "claude2"]);
        argv.extend(strings(tail));
        let p = profile(&argv.iter().map(String::as_str).collect::<Vec<_>>(), &[]);
        assert!(gateway_plan(&p, argv[1..].to_vec(), None, Some(GATEWAY.into())).is_err(), "{tail:?}");
    }
}
