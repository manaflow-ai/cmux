use super::*;

fn profile(argv: &[&str], env: &[(&str, &str)]) -> HarnessProfile {
    serde_json::from_value(json!({
        "argv": argv,
        "kind": "claude-stdio",
        "env": env.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect::<std::collections::BTreeMap<_, _>>(),
    }))
    .unwrap()
}

const GATEWAY: &str = "http://pool-gateway.example.ts.net:4016";

fn strings(v: &[&str]) -> Vec<String> {
    v.iter().map(|s| s.to_string()).collect()
}

/// 2026-11-28: a remote chain's `the pool launcher` slept forever before its main in the
/// sandbox (or exited on the claude.json.lock EPERM). It now runs Claude Code itself on the pool
/// gateway, even when acpmux's own `claude` profile is that same launcher.
#[test]
fn pool_runs_claude_on_the_gateway_never_the_launcher() {
    let pool =
        profile(&[concat!("/Users/l/bin/", cmux_upstream_error::pool_launcher!()), "claude2"], &[]);
    assert!(is_pool(&pool.argv));
    let args = strings(&["claude2", "--autocompact", "149745", "-p"]);
    for claude in [
        None,
        Some(concat!("/Users/l/bin/", cmux_upstream_error::pool_launcher!()).to_string()),
        Some(cmux_upstream_error::pool_launcher_wrapper!().to_string()),
    ] {
        let (program, out, routed) =
            pool_plan(&pool, args.clone(), claude, Some(GATEWAY.into())).unwrap();
        assert_eq!(program, "claude");
        assert_eq!(out, strings(&["--autocompact", "149745", "-p"]));
        assert_eq!(routed.argv, vec!["claude".to_string()]);
        assert_eq!(routed.env["ANTHROPIC_BASE_URL"], GATEWAY);
        assert_eq!(
            routed.env["ANTHROPIC_AUTH_TOKEN"],
            cmux_upstream_error::pool_wire::LAUNCHER_AUTH_TOKEN
        );
    }
    let (program, _, _) =
        pool_plan(&pool, args.clone(), Some("/u/.local/bin/claude".into()), Some(GATEWAY.into()))
            .unwrap();
    assert_eq!(program, "/u/.local/bin/claude");
    // The plain `claude` agent word and the `claude-pool` wrapper run the same way.
    let plain = profile(&[cmux_upstream_error::pool_launcher!(), "claude"], &[]);
    assert!(pool_plan(&plain, strings(&["claude", "-p"]), None, Some(GATEWAY.into())).is_ok());
    let wrapper =
        profile(&[concat!("/u/.local/bin/", cmux_upstream_error::pool_launcher_wrapper!())], &[]);
    let (_, out, _) = pool_plan(&wrapper, strings(&["-p"]), None, Some(GATEWAY.into())).unwrap();
    assert_eq!(out, strings(&["-p"]));
}

/// A shape acpmux cannot run as Claude Code, or no gateway, is refused before any spawn: a
/// reason, never a launch that hangs.
#[test]
fn pool_without_gateway_or_with_other_words_is_refused() {
    let pool = profile(&[cmux_upstream_error::pool_launcher!(), "claude2"], &[]);
    let args = strings(&["claude2", "-p"]);
    let why = pool_plan(&pool, args.clone(), None, None).unwrap_err();
    assert!(why.contains(ROUTE_ENV), "{why}");
    for argv in [
        &[cmux_upstream_error::pool_launcher!(), "codex"][..],
        &[cmux_upstream_error::pool_launcher!(), "claude2", "--account", "a"],
        &[cmux_upstream_error::pool_launcher!(), "claudex"],
    ] {
        let p = profile(argv, &[]);
        let args: Vec<String> = argv[1..].iter().map(|s| s.to_string()).collect();
        assert!(pool_plan(&p, args, None, Some(GATEWAY.into())).is_err(), "{argv:?}");
    }
    // Args that do not carry the launcher's words are not this profile's plan.
    assert!(pool_plan(&pool, strings(&["-p"]), None, Some(GATEWAY.into())).is_err());
    assert!(!is_pool(&strings(&["/u/.local/bin/claude"])));
}

/// The route: the profile's own `pool_wire::LAUNCHER_BASE_URL_ENV` first; only an http(s) URL.
#[test]
fn pool_route_reads_the_profile_first() {
    let p = profile(
        &[cmux_upstream_error::pool_launcher!(), "claude2"],
        &[(ROUTE_ENV, " http://g:4016 ")],
    );
    assert_eq!(route(&p).as_deref(), Some("http://g:4016"));
    let (_, _, routed) = pool_plan(&p, strings(&["claude2"]), None, route(&p)).unwrap();
    assert!(!routed.env.contains_key(ROUTE_ENV));
    let bad =
        profile(&[cmux_upstream_error::pool_launcher!(), "claude2"], &[(ROUTE_ENV, "g:4016")]);
    if std::env::var(ROUTE_ENV).is_err() {
        assert_eq!(route(&bad), None);
    }
}

/// 2026-11-28 23:32Z on: every remote Claude turn on a Mac died with "model pool: mkdir
/// /tmp/pool-claude2-N: operation not permitted". Its `claude` profile is the fleet's
/// (leo-workspace machines/harnesses/claude.toml): `claude-coord-cap COORD DENY ~/bin/the pool launcher
/// --autocompact N`, pool behind a wrapper, which a first-word test missed, so pool ran in the
/// sandbox. The wrapper stays (its coordinator words) and execs Claude Code on the gateway.
#[test]
fn pool_behind_a_wrapper_runs_claude_through_the_wrapper() {
    let argv = [
        "/Users/l/.local/bin/claude-coord-cap",
        "236663",
        "Workflow,ReportFindings,AskUserQuestion",
        concat!("/Users/l/bin/", cmux_upstream_error::pool_launcher!()),
        "claude2",
        "--autocompact",
        "150000",
    ];
    let p = profile(&argv, &[(ROUTE_ENV, GATEWAY)]);
    assert!(is_pool(&p.argv));
    assert_eq!(launcher_at(&p.argv), Some(3));
    let mut args = strings(&argv[1..]);
    args.extend(strings(&["-p", "--input-format", "stream-json"]));
    // acpmux's own `claude` profile is this same wrapper on such a host: never taken as Claude Code.
    for claude in [None, Some("/Users/l/.local/bin/claude-coord-cap".to_string())] {
        let (program, out, routed) = pool_plan(&p, args.clone(), claude, route(&p)).unwrap();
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
        assert!(!out.iter().any(|w| crate::pool_person::is_pool_launcher(w) || w == "claude2"));
    }
    let (_, out, _) =
        pool_plan(&p, args, Some("/Users/l/.local/bin/claude".into()), route(&p)).unwrap();
    assert_eq!(out[2], "/Users/l/.local/bin/claude");
    // A flag's value is not a launcher; a wrapper over another pool agent is still refused.
    assert!(!is_pool(&strings(&[
        "claude",
        "--settings",
        concat!("/x/", cmux_upstream_error::pool_launcher!())
    ])));
    let codex = profile(
        &[
            "/w/claude-coord-cap",
            "1",
            "D",
            concat!("/b/", cmux_upstream_error::pool_launcher!()),
            "codex",
        ],
        &[],
    );
    assert!(
        pool_plan(
            &codex,
            strings(&["1", "D", concat!("/b/", cmux_upstream_error::pool_launcher!()), "codex"]),
            None,
            Some(GATEWAY.into())
        )
        .is_err()
    );
}

/// 2026-11-29 21:55Z: both of a Mac's stuck chats, restarted on a build with the wrapper fix,
/// were refused at once (no hang now, but no turn): their profile argv ends with acpmux's own
/// `--disallowedTools AskUserQuestion` (a chat started without that tool), which the pool plan
/// took for a pool option. It is Claude Code's and only takes a tool away, so it passes
/// through; a pattern or a flag in its place, or any other word, is still refused.
#[test]
fn pool_behind_a_wrapper_keeps_acpmux_disallowed_tools() {
    let argv = [
        "/Users/l/.local/bin/claude-coord-cap",
        "209556",
        "Workflow,ReportFindings,AskUserQuestion",
        concat!("/Users/l/bin/", cmux_upstream_error::pool_launcher!()),
        "claude2",
        "--autocompact",
        "149745",
        "--disallowedTools",
        "AskUserQuestion",
    ];
    let p = profile(&argv, &[(ROUTE_ENV, GATEWAY)]);
    let mut args = strings(&argv[1..]);
    args.extend(strings(&["-p"]));
    let (program, out, routed) = pool_plan(&p, args, None, route(&p)).unwrap();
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
        let mut argv = strings(&[
            "/w/claude-coord-cap",
            "1",
            "D",
            concat!("/b/", cmux_upstream_error::pool_launcher!()),
            "claude2",
        ]);
        argv.extend(strings(tail));
        let p = profile(&argv.iter().map(String::as_str).collect::<Vec<_>>(), &[]);
        assert!(pool_plan(&p, argv[1..].to_vec(), None, Some(GATEWAY.into())).is_err(), "{tail:?}");
    }
}
