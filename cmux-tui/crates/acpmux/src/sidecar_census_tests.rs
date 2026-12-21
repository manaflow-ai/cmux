//! Tests of `sidecar_census.rs`.
use super::*;
use crate::agent_host::tree::{Identity, Under};
use serde_json::json;

fn under(pid: u32, ppid: u32, args: &str) -> Under {
    Under { pid, ppid, args: args.into() }
}

/// A process running `argv`, its executable argv[0] (a name as if from `/usr/local/bin`).
fn identity(argv: Vec<String>) -> Identity {
    let first = argv.first().cloned().unwrap_or_default();
    let exe = if first.contains('/') { first } else { format!("/usr/local/bin/{first}") };
    Identity { exe: exe.into(), argv, cwd: None, exec: None }
}

/// [`classify`] with harness 10 run as `claude`, each process's argv its `ps` line split on
/// spaces.
fn census(found: &[Under], servers: &[Sidecar]) -> Census {
    census_of(found, "claude", servers)
}

/// [`census`] with harness 10 run as `leader`; a leader's bare `node` is the one on its
/// `PATH`.
fn census_of(found: &[Under], leader: &str, servers: &[Sidecar]) -> Census {
    let (root, node) = node_on_path();
    let split = |pid| {
        let line =
            if pid == 10 { leader } else { found.iter().find(|p| p.pid == pid)?.args.as_str() };
        let mut who = identity(line.split(' ').map(str::to_owned).collect());
        if pid == 10 && who.argv.first().is_some_and(|w| w == "node") {
            who.exe = node.clone().into();
        }
        Some(who)
    };
    let census = classify(found, 10, servers, Some(&root.to_string_lossy()), split);
    let _ = std::fs::remove_dir_all(root);
    census
}

/// npm's Codex install under `root`: `bin/codex` links to the package's script, and the native
/// program and its helper are in the platform package beside it. The launcher's path, the native
/// programs' folder, and a `codex` outside the install.
fn npm_codex(root: &Path) -> (String, String, String) {
    let modules = root.join("lib/node_modules/@openai");
    let script = modules.join("codex/bin/codex.js");
    let bin = modules.join("codex-linux-x64/vendor/x86_64-unknown-linux-musl/bin");
    let outside = root.join("elsewhere/codex");
    for file in [&script, &bin.join("codex"), &bin.join("codex-code-mode-host"), &outside] {
        std::fs::create_dir_all(file.parent().unwrap()).unwrap();
        std::fs::write(file, "").unwrap();
    }
    std::fs::create_dir_all(root.join("bin")).unwrap();
    std::os::unix::fs::symlink(&script, root.join("bin/codex")).unwrap();
    let text = |p: &Path| p.to_string_lossy().into_owned();
    (text(&root.join("bin/codex")), text(&bin), text(&outside))
}

/// A new folder holding an executable `node`, and that `node`'s path.
fn node_on_path() -> (PathBuf, String) {
    use std::os::unix::fs::PermissionsExt;
    let root = std::env::temp_dir().join(format!("idle-census-{}", uuid::Uuid::now_v7()));
    std::fs::create_dir_all(&root).unwrap();
    let node = root.join("node");
    std::fs::write(&node, "").unwrap();
    std::fs::set_permissions(&node, std::fs::Permissions::from_mode(0o755)).unwrap();
    (root, node.to_string_lossy().into_owned())
}

#[test]
fn mcp_servers_and_what_runs_under_them_let_a_harness_end() {
    let mut servers = from_json(Some(&json!({
        "cmux": {"command": "/Applications/cmux.app/Contents/Resources/bin/cmux", "args": ["mcp", "serve", "--all-tools"]},
        "fetch": {"command": "npx", "args": ["-y", "@example/fetch"]},
        "py": {"command": "python3"},
        "remote": {"type": "http", "url": "https://example.com/mcp"},
    })));
    assert_eq!(servers.len(), 3, "a server with no command spawns nothing");
    servers[1].resolved = Some("/usr/local/bin/npx".into());
    servers[1].interpreter = Some("/usr/local/bin/node".into());
    let found = [
        under(11, 10, "/Applications/cmux.app/Contents/Resources/bin/cmux mcp serve --all-tools"),
        under(12, 10, "node /usr/local/bin/npx -y @example/fetch"),
        under(13, 12, "node /tmp/_npx/fetch/index.js"),
    ];
    assert!(matches!(census(&found, &servers), Census::Clear));
    for same in [
        "npx -y @example/fetch",
        "/usr/local/bin/npx -y @example/fetch",
        "/usr/local/bin/node /usr/local/bin/npx -y @example/fetch",
    ] {
        let found = [under(12, 10, same)];
        assert!(matches!(census(&found, &servers), Census::Clear), "{same}");
    }
    let mut busy = found.to_vec();
    busy.push(under(14, 10, "/usr/bin/python3 -m http.server 8000"));
    assert!(
        matches!(census(&busy, &servers), Census::Busy { pid: 14, ref comm } if comm == "python3")
    );
    for other in [
        "node /usr/local/bin/npx -y @example/other",
        // An interpreter, but not the one the script's `#!` line runs.
        "/usr/bin/python3.12 /usr/local/bin/npx -y @example/fetch",
        "sh -c npx -y @example/fetch",
        "/tmp/other/cmux mcp serve --all-tools",
        "/Applications/cmux.app/Contents/Resources/bin/cmux mcp serve --all-tools --x",
        "python3 notes.py npx -y @example/fetch",
        "cat /usr/local/bin/npx -y @example/fetch",
        "/tmp/npx -y @example/fetch",
        "/opt/bin/npx -y @example/fetch",
        "node /tmp/npx -y @example/fetch",
        "python3",
        "python3 -c print(1)",
    ] {
        let found = [under(12, 10, other)];
        assert!(matches!(census(&found, &servers), Census::Busy { .. }), "{other}");
    }
    // A server's command line under something other than the harness is not its server.
    let nested = [under(15, 10, "bash"), under(16, 15, "npx -y @example/fetch")];
    assert!(matches!(census(&nested, &servers), Census::Busy { pid: 15, .. }));
}

/// npm's Codex launcher (`node .../bin/codex ARGS`) runs the native binary with the same
/// args, and that binary starts the MCP servers and its own helper. An idle Codex session held
/// all of it (about 180 tasks) forever: the native binary was not a server, so the census
/// kept every such harness up.
#[test]
fn a_launchers_relayed_harness_and_its_helpers_let_it_end() {
    let servers = from_json(Some(&json!({
        "acpmux": {"command": "/home/u/.local/bin/acpmux", "args": ["acpmux-mcp"]},
        "forum": {"command": "/home/u/.local/bin/acpmux", "args": ["forum-mcp"]},
    })));
    let (root, _) = node_on_path();
    let (launcher, bin, outside) = npm_codex(&root);
    let leader = &format!("node {launcher} -c agents.max_depth=16 app-server");
    let native = format!("{bin}/codex -c agents.max_depth=16 app-server");
    let helper = format!("{bin}/codex-code-mode-host");
    let idle = vec![
        under(11, 10, &native),
        under(12, 11, "/home/u/.local/bin/acpmux acpmux-mcp"),
        under(13, 11, "/home/u/.local/bin/acpmux forum-mcp"),
        under(14, 12, "/home/u/.local/bin/acpmux helper"),
        under(15, 11, &helper),
    ];
    assert!(matches!(census_of(&idle, leader, &servers), Census::Clear));

    // What the agent left running still keeps it up: under the relayed harness, under its
    // helper, a relay whose args differ, or one with the same args outside the launcher's npm
    // install (`/tmp/codex`).
    for (extra, busy) in [
        (under(16, 10, &format!("{outside} -c agents.max_depth=16 app-server")), 16),
        (under(16, 11, "/usr/bin/python3 -m http.server 8000"), 16),
        (under(16, 15, "/usr/bin/node /tmp/sandbox.js"), 16),
        (under(16, 10, &format!("{bin}/codex exec run-this")), 16),
        (under(16, 10, "/tmp/elsewhere/codex-code-mode-host"), 16),
        (under(16, 11, &format!("{bin}/other-code-mode-host")), 16),
    ] {
        let mut found = idle.clone();
        found.push(extra);
        assert!(
            matches!(census_of(&found, leader, &servers), Census::Busy { pid, .. } if pid == busy),
            "{:?}",
            found.last()
        );
    }

    // No launcher: a same-named child with the same args is not the harness.
    let direct = format!("{bin}/codex -c agents.max_depth=16 app-server");
    let found = [under(11, 10, &native), under(12, 11, "/home/u/.local/bin/acpmux acpmux-mcp")];
    assert!(matches!(census_of(&found, &direct, &servers), Census::Busy { pid: 11, .. }));
    // A launcher run as a bare name (no script path) relays nothing either.
    let bare = "node codex -c agents.max_depth=16 app-server";
    assert!(matches!(census_of(&found, bare, &servers), Census::Busy { pid: 11, .. }));
    // A helper beside the launcher's script, not beside a relayed program, is not the harness's.
    let found = [under(11, 10, &format!("{launcher}-code-mode-host"))];
    assert!(matches!(census_of(&found, leader, &servers), Census::Busy { pid: 11, .. }));
    let _ = std::fs::remove_dir_all(root);
}

/// gemini-cli relaunches itself with interpreter options (`node --max-old-space-size=N
/// .../bin/gemini --experimental-acp`), and that child is the agent. It was refused as other
/// work, so an orphaned Gemini host never ended: 58 ran for days on one Mac and held 504 of its
/// 511 pseudo-terminals (https://github.com/manaflow-ai/cmux/issues/76980).
#[test]
fn a_launcher_relaunched_with_interpreter_options_lets_it_end() {
    let (root, node) = node_on_path();
    let script = root.join("lib/node_modules/@google/gemini-cli/bundle/gemini.js");
    std::fs::create_dir_all(script.parent().unwrap()).unwrap();
    std::fs::write(&script, "").unwrap();
    std::fs::create_dir_all(root.join("bin")).unwrap();
    std::os::unix::fs::symlink(&script, root.join("bin/gemini")).unwrap();
    let gemini = root.join("bin/gemini").to_string_lossy().into_owned();
    let leader = format!("node {gemini} --experimental-acp");
    let relaunch = format!("{node} --max-old-space-size=18432 {gemini} --experimental-acp");
    let run = |found: &[Under], other_node: Option<&str>| {
        let split = |pid: u32| {
            let line = if pid == 10 {
                leader.as_str()
            } else {
                found.iter().find(|p| p.pid == pid)?.args.as_str()
            };
            let mut who = identity(line.split(' ').map(str::to_owned).collect());
            if pid == 10 {
                who.exe = node.clone().into();
            } else if let Some(other) = other_node {
                who.exe = other.into();
            }
            Some(who)
        };
        classify(found, 10, &[], Some(&root.to_string_lossy()), split)
    };
    // The relaunch alone: idle, it ends.
    let idle = [under(11, 10, &relaunch)];
    assert!(matches!(run(&idle, None), Census::Clear));
    // What runs under the relaunched agent is still judged on its own.
    let busy = [under(11, 10, &relaunch), under(12, 11, "/usr/bin/python3 -m http.server 8000")];
    assert!(matches!(run(&busy, None), Census::Busy { pid: 12, .. }));
    // Not a relaunch: other args, another script, no interpreter options, an option whose value
    // stands apart (`-r FILE`), another interpreter file, or a grandchild.
    for other in [
        format!("{node} --max-old-space-size=18432 {gemini} --other"),
        format!("{node} --max-old-space-size=18432 /tmp/gemini --experimental-acp"),
        format!("{node} {gemini} --experimental-acp"),
        format!("{node} -r /tmp/hook.js {gemini} --experimental-acp"),
    ] {
        let found = [under(11, 10, &other)];
        assert!(matches!(run(&found, None), Census::Busy { pid: 11, .. }), "{other}");
    }
    let found = [under(11, 10, &relaunch)];
    assert!(matches!(run(&found, Some("/tmp/elsewhere/node")), Census::Busy { pid: 11, .. }));
    let nested = [under(11, 10, "/bin/sleep 1000"), under(12, 11, &relaunch)];
    assert!(matches!(run(&nested, None), Census::Busy { pid: 11, .. }));
    let _ = std::fs::remove_dir_all(root);
}

/// A Codex session whose leader is the native program itself (npm's launcher gone), with its MCP
/// servers and its `codex-code-mode-host` beside it: idle, it ends. 29 of 42 idle sessions on one
/// lane VM stayed up for hours, each refused for its own `codex-code-mode-host`.
#[test]
fn a_native_leaders_own_helper_lets_it_end() {
    let servers = from_json(Some(&json!({
        "acpmux": {"command": "/home/u/.local/bin/acpmux", "args": ["acpmux-mcp"]},
    })));
    let (root, _) = node_on_path();
    let (_, bin, outside) = npm_codex(&root);
    let leader = format!("{bin}/codex -c agents.max_depth=16 app-server");
    let idle = vec![
        under(11, 10, "/home/u/.local/bin/acpmux acpmux-mcp"),
        under(12, 10, &format!("{bin}/codex-code-mode-host --listen grpc+stdio://")),
    ];
    assert!(matches!(census_of(&idle, &leader, &servers), Census::Clear));

    // What runs under the helper, a helper outside the leader's folder, or another program
    // beside it still keeps it up.
    for extra in [
        under(13, 12, "/usr/bin/node /tmp/sandbox.js"),
        under(13, 10, "/tmp/elsewhere/codex-code-mode-host"),
        under(13, 10, &format!("{bin}/other-code-mode-host")),
        under(13, 10, "/usr/bin/python3 -m http.server 8000"),
    ] {
        let mut found = idle.clone();
        found.push(extra);
        assert!(
            matches!(census_of(&found, &leader, &servers), Census::Busy { pid: 13, .. }),
            "{:?}",
            found.last()
        );
    }

    // A native leader outside an npm install (a shared `bin`) has no helpers.
    let shared = format!("{outside} -c agents.max_depth=16 app-server");
    let helper = format!("{}-code-mode-host", outside);
    std::fs::write(&helper, "").unwrap();
    let found = [under(11, 10, &helper)];
    assert!(matches!(census_of(&found, &shared, &servers), Census::Busy { pid: 11, .. }));
    let _ = std::fs::remove_dir_all(root);
}

/// A Codex session started through the link Codex's own installer leaves on PATH
/// (`~/.local/bin/codex` -> `.../packages/standalone/releases/<version>/bin/codex`): its
/// `codex-code-mode-host` runs from the release folder, not the link's, and is still the
/// harness's own helper, so the idle chat ends with its MCP servers. Another program beside the
/// link, or a helper in a folder that is not a release, still keeps it up.
#[test]
fn a_standalone_installs_helper_lets_a_linked_leader_end() {
    let servers = from_json(Some(&json!({
        "acpmux": {"command": "/home/u/.local/bin/acpmux", "args": ["acpmux-mcp"]},
    })));
    let (root, _) = node_on_path();
    let release = root.join("packages/standalone/releases/0.171.0-aarch64-apple-darwin/bin");
    let shared = root.join("local-bin");
    std::fs::create_dir_all(&release).unwrap();
    std::fs::create_dir_all(&shared).unwrap();
    for name in ["codex", "codex-code-mode-host"] {
        std::fs::write(release.join(name), "").unwrap();
    }
    let link = shared.join("codex");
    std::os::unix::fs::symlink(release.join("codex"), &link).unwrap();
    let release = std::fs::canonicalize(&release).unwrap();
    let helper = format!("{}/codex-code-mode-host --listen grpc+stdio://", release.display());
    let leader = format!("{} -c agents.max_depth=16 app-server", link.display());
    let idle = vec![under(11, 10, "/home/u/.local/bin/acpmux acpmux-mcp"), under(12, 10, &helper)];
    assert!(matches!(census_of(&idle, &leader, &servers), Census::Clear));

    let beside_link = format!("{}/codex-code-mode-host", shared.display());
    std::fs::write(&beside_link, "").unwrap();
    for extra in [under(13, 12, "/usr/bin/node /tmp/sandbox.js"), under(13, 10, &beside_link)] {
        let mut found = idle.clone();
        found.push(extra);
        assert!(
            matches!(census_of(&found, &leader, &servers), Census::Busy { pid: 13, .. }),
            "{:?}",
            found.last()
        );
    }
    assert!(standalone_install(&release.join("codex")));
    assert!(!standalone_install(&shared.join("codex")));
    let _ = std::fs::remove_dir_all(root);
}

/// A Codex session from Homebrew's cask (`/opt/homebrew/bin/codex` ->
/// `.../Caskroom/codex/<version>/bin/codex`, `codex-package.json` beside `bin`), and the same
/// install after a healer renamed the running binary (`bin/codex` -> `codex.heal-<new>`, the
/// leader still running `codex.heal-<old>`): its `codex-code-mode-host` is the harness's own, so
/// the idle session ends. Before, neither was: 17 idle sessions stayed resident on one Mac against
/// a cap of 16, and `session pause` refused each `not_idle` for its helper.
#[test]
fn a_package_installs_helper_lets_a_cask_or_healed_leader_end() {
    let servers = from_json(Some(&json!({
        "acpmux": {"command": "/home/u/.local/bin/acpmux", "args": ["acpmux-mcp"]},
    })));
    let (root, _) = node_on_path();
    let root = std::fs::canonicalize(&root).unwrap();
    let install = root.join("Caskroom/codex/0.175.0");
    let bin = install.join("bin");
    let shared = root.join("homebrew-bin");
    std::fs::create_dir_all(&bin).unwrap();
    std::fs::create_dir_all(&shared).unwrap();
    let (old, new) = ("codex.heal-20261209T191405Z", "codex.heal-20261210T175524Z");
    for name in ["codex-code-mode-host", old, new] {
        std::fs::write(bin.join(name), "").unwrap();
    }
    std::fs::write(install.join("codex-package.json"), r#"{"entrypoint": "bin/codex"}"#).unwrap();
    let link = shared.join("codex");
    std::os::unix::fs::symlink(bin.join("codex"), &link).unwrap();
    let text = |p: &Path| p.to_string_lossy().into_owned();
    let helper = format!("{}/codex-code-mode-host --listen grpc+stdio://", bin.display());
    let idle = vec![under(11, 10, "/home/u/.local/bin/acpmux acpmux-mcp"), under(12, 10, &helper)];
    // The leader by the link it was started from: `exe` the file it runs (`bin/codex`, or the
    // older heal copy the link no longer names), `exec` the link as the kernel recorded it.
    let run = |found: &[Under], exe: &Path| {
        let split = |pid: u32| {
            if pid == 10 {
                return Some(Identity {
                    exe: exe.to_path_buf(),
                    argv: vec![text(&link), "-c".into(), "agents.max_depth=16".into()],
                    cwd: None,
                    exec: Some(link.clone()),
                });
            }
            let line = found.iter().find(|p| p.pid == pid)?.args.as_str();
            Some(identity(line.split(' ').map(str::to_owned).collect()))
        };
        classify(found, 10, &servers, None, split)
    };

    // The cask as installed: `bin/codex` is the program.
    std::fs::write(bin.join("codex"), "").unwrap();
    assert!(matches!(run(&idle, &bin.join("codex")), Census::Clear));
    // Healed: `bin/codex` links to the newer copy while the leader runs the older one.
    std::fs::remove_file(bin.join("codex")).unwrap();
    std::os::unix::fs::symlink(new, bin.join("codex")).unwrap();
    assert!(matches!(run(&idle, &bin.join(old)), Census::Clear));

    // What runs under the helper, a helper beside the link, or another program beside the
    // leader's still keeps it up.
    let beside_link = format!("{}/codex-code-mode-host", shared.display());
    std::fs::write(&beside_link, "").unwrap();
    std::fs::write(bin.join("other-code-mode-host"), "").unwrap();
    for extra in [
        under(13, 12, "/usr/bin/node /tmp/sandbox.js"),
        under(13, 10, &beside_link),
        under(13, 10, &format!("{}/other-code-mode-host", bin.display())),
    ] {
        let mut found = idle.clone();
        found.push(extra);
        assert!(
            matches!(run(&found, &bin.join(old)), Census::Busy { pid: 13, .. }),
            "{:?}",
            found.last()
        );
    }

    // Without the package's manifest the folder is any `bin`: its `codex-*` is not the harness's.
    std::fs::remove_file(install.join("codex-package.json")).unwrap();
    assert!(matches!(run(&idle, &bin.join(old)), Census::Busy { pid: 12, .. }));
    assert!(!package_install(&bin.join(old)));
    assert!(!package_install(&link));
    assert_eq!(program_stem(old), "codex");
    assert_eq!(program_stem("codex"), "codex");
    let _ = std::fs::remove_dir_all(root);
}

/// A Codex chat behind the yield floor (leo-workspace `codex_yield_floor.py`): the leader runs
/// from the floor's folder (`~/.cache/codex-yield-floor/<version>/bin/codex.heal-<stamp>`, its
/// `codex-package.json` a link to the cask's), and its `codex-code-mode-host` there is a script
/// that becomes `node .../codex_yield_floor_grpc.cjs 30000 <cask>/bin/codex-code-mode-host ARGS`,
/// which runs the cask's host with those args; with the tool gone it runs the cask's host
/// itself. The relay and the host it runs are the harness's own, so the idle chat ends. Before,
/// neither was: on one Mac 2026-12-14 34 done Codex chats quiet for over 15 min were each refused
/// `not_idle (process)`, and only killing their hosts by hand let 27 of them pause.
#[test]
fn a_yield_floor_relay_to_the_releases_helper_lets_a_codex_leader_end() {
    let servers = from_json(Some(&json!({
        "acpmux": {"command": "/home/u/.local/bin/acpmux", "args": ["acpmux-mcp"]},
    })));
    let (root, node) = node_on_path();
    let root = std::fs::canonicalize(&root).unwrap();
    let node = root.join(Path::new(&node).file_name().unwrap());
    let cask = root.join("Caskroom/codex/0.177.4");
    let floor = root.join("codex-yield-floor/0.177.4");
    let other = root.join("Caskroom/codex/0.170.0");
    for dir in [&cask, &floor, &other] {
        std::fs::create_dir_all(dir.join("bin")).unwrap();
    }
    std::fs::write(cask.join("codex-package.json"), r#"{"entrypoint": "bin/codex"}"#).unwrap();
    std::fs::write(other.join("codex-package.json"), r#"{"entrypoint": "bin/codex"}"#).unwrap();
    std::os::unix::fs::symlink(cask.join("codex-package.json"), floor.join("codex-package.json"))
        .unwrap();
    let leader = floor.join("bin/codex.heal-20261213T222240Z");
    for file in [
        &leader,
        &floor.join("bin/codex-code-mode-host"),
        &cask.join("bin/codex-code-mode-host"),
        &cask.join("bin/other-code-mode-host"),
        &other.join("bin/codex-code-mode-host"),
    ] {
        std::fs::write(file, "").unwrap();
    }
    let text = |p: &Path| p.to_string_lossy().into_owned();
    let host = text(&cask.join("bin/codex-code-mode-host"));
    let relay_to = |helper: &str| {
        format!(
            "{} /ws/tools/codex_yield_floor_grpc.cjs 30000 {helper} --listen grpc+stdio://",
            node.display()
        )
    };
    let mcp = under(11, 10, "/home/u/.local/bin/acpmux acpmux-mcp");
    let run = |found: &[Under]| {
        let split = |pid: u32| {
            if pid == 10 {
                return Some(Identity {
                    exe: leader.clone(),
                    argv: vec![text(&leader), "-c".into(), "agents.max_depth=16".into()],
                    cwd: None,
                    exec: Some(leader.clone()),
                });
            }
            let line = found.iter().find(|p| p.pid == pid)?.args.as_str();
            Some(identity(line.split(' ').map(str::to_owned).collect()))
        };
        classify(found, 10, &servers, None, split)
    };

    // The relay and the cask's host it runs with its args.
    let floored = vec![
        mcp.clone(),
        under(12, 10, &relay_to(&host)),
        under(13, 12, &format!("{host} --listen grpc+stdio://")),
    ];
    assert!(matches!(run(&floored), Census::Clear));
    // The relay alone (its host not started yet, or gone).
    assert!(matches!(run(&floored[..2]), Census::Clear));
    // The floor's script with the tool gone: the cask's host run by the leader itself.
    let unfloored = vec![mcp.clone(), under(12, 10, &format!("{host} --listen grpc+stdio://"))];
    assert!(matches!(run(&unfloored), Census::Clear));

    // A relay to another release's host, to a program not named after the leader, or by a
    // program that is no interpreter; under the relay, anything but the host with its args; and
    // what runs under the host: each still keeps the chat up.
    let other_host = text(&other.join("bin/codex-code-mode-host"));
    let not_codex = text(&cask.join("bin/other-code-mode-host"));
    let busy = [
        vec![mcp.clone(), under(12, 10, &relay_to(&other_host))],
        vec![mcp.clone(), under(12, 10, &relay_to(&not_codex))],
        vec![mcp.clone(), under(12, 10, &format!("/usr/bin/env /ws/x.cjs {host}"))],
        vec![mcp.clone(), under(12, 10, &relay_to(&host)), under(13, 12, "/usr/bin/make")],
        vec![mcp.clone(), under(12, 10, &relay_to(&host)), under(13, 12, &host)],
        vec![
            mcp.clone(),
            under(12, 10, &relay_to(&host)),
            under(13, 12, &format!("{host} --listen grpc+stdio://")),
            under(14, 13, "/usr/bin/node /tmp/sandbox.js"),
        ],
        vec![mcp.clone(), under(12, 10, &format!("{other_host} --listen grpc+stdio://"))],
    ];
    for found in busy {
        let census = run(&found);
        assert!(
            matches!(census, Census::Busy { pid, .. } if pid == found.last().unwrap().pid),
            "{found:?}"
        );
    }

    // Without the cask's manifest the floor is no release: its relay keeps the chat up.
    std::fs::remove_file(cask.join("codex-package.json")).unwrap();
    assert!(matches!(run(&floored), Census::Busy { pid: 12, .. }));
    let _ = std::fs::remove_dir_all(root);
}

/// The relayed harness and its helpers are told by exact argv and the kernel's executable, as
/// servers are: a child that names itself the native program or a helper (`exec -a`) is
/// neither, a leader is a launcher only when it runs the interpreter its argv names (a bare
/// `node`: the one on the harness's `PATH`), and a launcher whose path has a space in it still
/// relays.
#[test]
fn a_relay_or_helper_is_its_executable_not_its_argv() {
    let (root, node) = node_on_path();
    let path = root.to_string_lossy().into_owned();
    let (launcher, bin, outside) = npm_codex(&root.join("my apps"));
    let acpmux = "/Users/me/my apps/acpmux";
    let servers = from_json(Some(&json!({"forum": {"command": acpmux, "args": ["forum-mcp"]}})));
    let (native, helper) = (format!("{bin}/codex"), format!("{bin}/codex-code-mode-host"));
    let who = |exe: &str, argv: &[&str]| Identity {
        exe: exe.into(),
        argv: argv.iter().map(|w| w.to_string()).collect(),
        cwd: None,
        exec: None,
    };
    let launch = |exe: &str, interp: &str| who(exe, &[interp, &launcher, "app-server"]);
    let relayed = who(&native, &[&native, "app-server"]);
    let server = who(acpmux, &[acpmux, "forum-mcp"]);
    let own_helper = who(&helper, &[&helper]);
    let found = [under(11, 10, "codex"), under(12, 11, "acpmux"), under(13, 11, "helper")];
    let census = |leader: &Identity, relay: &Identity, helper: &Identity, path: Option<&str>| {
        classify(&found, 10, &servers, path, |pid| match pid {
            10 => Some(leader.clone()),
            11 => Some(relay.clone()),
            12 => Some(server.clone()),
            13 => Some(helper.clone()),
            _ => None,
        })
    };
    let leader = launch(&node, "node");
    let at = Some(path.as_str());
    assert!(matches!(census(&leader, &relayed, &own_helper, at), Census::Clear));
    // `exec -a`: a dev server that names itself the native program, or a helper.
    let spoofed = who("/usr/bin/python3", &[&native, "app-server"]);
    assert!(matches!(census(&leader, &spoofed, &own_helper, at), Census::Busy { pid: 11, .. }));
    // The same name and args, run from outside the launcher's npm install.
    let stray = who(&outside, &[&outside, "app-server"]);
    assert!(matches!(census(&leader, &stray, &own_helper, at), Census::Busy { pid: 11, .. }));
    let spoofed = who("/tmp/devserver", &[&helper]);
    assert!(matches!(census(&leader, &relayed, &spoofed, at), Census::Busy { pid: 13, .. }));
    // A name in the helper's folder is not enough: the executable must be that file.
    let elsewhere = who(&format!("{bin}/codex"), &[&format!("{bin}/codex-evil")]);
    assert!(matches!(census(&leader, &relayed, &elsewhere, at), Census::Busy { pid: 13, .. }));
    // A leader that names itself the launcher but runs another program, a `node` not on the
    // harness's `PATH`, or any bare name with no `PATH` known relays nothing: its
    // native-looking child is not the harness.
    for (spoofed, path) in [
        (launch("/usr/bin/python3", "node"), at),
        (launch("/tmp/node-evil", "node"), at),
        (launch("/tmp/elsewhere/node", "node"), at),
        (launch(&node, "node"), None),
        (launch("/usr/local/bin/node", "/usr/bin/python3"), at),
    ] {
        let census = census(&spoofed, &relayed, &own_helper, path);
        assert!(matches!(census, Census::Busy { pid: 11, .. }), "{spoofed:?} {path:?}");
    }
    // A leader run by the interpreter's full path relays when that is its executable.
    let full = launch("/usr/local/bin/node", "/usr/local/bin/node");
    assert!(matches!(census(&full, &relayed, &own_helper, None), Census::Clear));
    let _ = std::fs::remove_dir_all(root);
}

/// A native wrapper harness (`sr2 claude ARGS`, `sr codex ARGS`) runs the agent as its child with
/// the same args plus its own, before them (`claude --settings S ARGS`) or after them
/// (`cmux-codex ARGS -c model_provider=...`), and that agent starts the MCP servers. The census
/// took the agent itself for work the harness left running, so no idle wrapped chat ever ended:
/// 54 `sr2 -> claude` and 40 `sr -> cmux-codex` harnesses on one Mac (2026-10-30), about 180 MB
/// and 12 processes each.
#[test]
fn a_native_wrappers_relayed_agent_and_its_servers_let_it_end() {
    let servers = from_json(Some(&json!({
        "cmux": {"command": "/home/u/cmux", "args": ["mcp", "serve"]},
        "forum": {"command": "/home/u/acpmux", "args": ["forum-mcp"]},
    })));
    let args = "-p --session-id S --mcp-config /home/u/.acpmux/run/mcp/S.json";
    let sr2 = &format!("/home/u/.local/bin/sr2 claude {args}");
    let claude =
        format!("/opt/homebrew/bin/claude --autocompact 402663 --settings /tmp/s.json {args}");
    let idle = vec![
        under(11, 10, &claude),
        under(12, 11, "/home/u/cmux mcp serve"),
        under(13, 12, "/home/u/acpmux secret-mcp"),
        under(14, 11, "/home/u/acpmux forum-mcp"),
    ];
    assert!(matches!(census_of(&idle, sr2, &servers), Census::Clear));

    // `sr codex ARGS` runs `cmux-codex ARGS EXTRA` and its helper beside it.
    let sr = "/home/u/bin/sr codex -c agents.max_depth=16 app-server";
    let codex = "/home/u/libexec/cmux-codex/cmux-codex -c agents.max_depth=16 app-server -c x=y";
    let found = [
        under(11, 10, codex),
        under(12, 11, "/home/u/cmux mcp serve"),
        under(13, 11, "/home/u/libexec/cmux-codex/codex-code-mode-host"),
    ];
    assert!(matches!(census_of(&found, sr, &servers), Census::Clear));

    // What the agent left running still keeps it up, as does a child of the wrapper that is not
    // the agent it names with its args: other args, another program, an interpreter, or the
    // agent run again under the relayed one.
    for extra in [
        under(16, 11, "/usr/bin/python3 -m http.server 8000"),
        under(16, 10, "/opt/homebrew/bin/claude -p --session-id OTHER"),
        under(16, 10, &format!("/tmp/devserver {args}")),
        under(16, 10, &format!("/usr/bin/python3 {args}")),
        under(16, 10, &format!("claude {args}")),
        under(16, 11, &claude),
        under(16, 10, "/home/u/.local/bin/sr2-helper"),
        // An agent under its own name has no helpers: its folder is often a shared `bin`.
        under(16, 11, "/opt/homebrew/bin/claude-code-router start"),
    ] {
        let mut found = idle.clone();
        found.push(extra);
        assert!(
            matches!(census_of(&found, sr2, &servers), Census::Busy { pid: 16, .. }),
            "{:?}",
            found.last()
        );
    }

    // A leader that is no wrapper relays nothing: the agent run directly (its first arg is a
    // flag), a wrapper with no args to pass on, or an interpreter running a script.
    for leader in [
        format!("/opt/homebrew/bin/claude {args}"),
        "/home/u/.local/bin/sr2 claude".to_owned(),
        format!("/usr/bin/python3 /tmp/wrap.py claude {args}"),
    ] {
        let census = census_of(&idle, &leader, &servers);
        assert!(matches!(census, Census::Busy { pid: 11, .. }), "{leader}");
    }
}

/// sr2 names an account's agent with a number (`sr2 claude2 ARGS`) and runs `claude` for it. The
/// census took that `claude` for work the harness left running, so no idle `claude-sr2` chat ever
/// ended: 20 of them up for hours on one Mac (2026-11-03), which with the rest pushed it into swap.
#[test]
fn a_native_wrappers_numbered_agent_name_relays_to_the_agent() {
    let servers =
        from_json(Some(&json!({"cmux": {"command": "/home/u/cmux", "args": ["mcp", "serve"]}})));
    let args = "-p --session-id S --mcp-config /home/u/.acpmux/run/mcp/S.json";
    let sr2 = &format!("/home/u/.local/bin/sr2 claude2 {args}");
    let claude =
        format!("/home/u/.local/bin/claude --autocompact 404061 --settings /tmp/s.json {args}");
    let idle = vec![under(11, 10, &claude), under(12, 11, "/home/u/cmux mcp serve")];
    assert!(matches!(census_of(&idle, sr2, &servers), Census::Clear));
    // An agent really named with the number still relays.
    let claude2 = format!("/home/u/.local/bin/claude2 --settings /tmp/s.json {args}");
    let named = vec![under(11, 10, &claude2), under(12, 11, "/home/u/cmux mcp serve")];
    assert!(matches!(census_of(&named, sr2, &servers), Census::Clear));
    // Only a number after the agent's name: another word names another program.
    for leader in [
        format!("/home/u/.local/bin/sr2 claudex {args}"),
        format!("/home/u/.local/bin/sr2 claude2x {args}"),
    ] {
        let census = census_of(&idle, &leader, &servers);
        assert!(matches!(census, Census::Busy { pid: 11, .. }), "{leader}");
    }
}

/// `sr2 claude2 --autocompact N --app ARGS` consumes its own flags: its `claude` carries ARGS but
/// not that run, and a tree of only that `claude` and its MCP server stayed up for good.
#[test]
fn a_wrappers_own_flags_need_not_reach_its_agent() {
    let servers =
        from_json(Some(&json!({"cmux": {"command": "/home/u/cmux", "args": ["mcp", "serve"]}})));
    let args = "-p --session-id S --mcp-config /home/u/.acpmux/run/mcp/S.json";
    let sr2 = &format!("/home/u/.local/bin/sr2 claude2 --autocompact 157125 --app {args}");
    let claude = format!("/home/u/.local/bin/claude --settings /tmp/s.json {args}");
    let idle = vec![under(11, 10, &claude), under(12, 11, "/home/u/cmux mcp serve")];
    assert!(matches!(census_of(&idle, sr2, &servers), Census::Clear));
    // Another session's claude shares only the wrapper's own flags: still other work.
    let other = "/home/u/.local/bin/claude --autocompact 157125 --app -p --session-id OTHER";
    let found = vec![under(11, 10, other), under(12, 11, "/home/u/cmux mcp serve")];
    assert!(matches!(census_of(&found, sr2, &servers), Census::Busy { pid: 11, .. }));
    // A wrapper whose args are only its own flags has nothing to tell its agent by.
    let bare = "/home/u/.local/bin/sr2 claude2 --autocompact 157125 --app";
    let agent = vec![under(11, 10, "/home/u/.local/bin/claude --settings /tmp/s.json")];
    assert!(matches!(census_of(&agent, bare, &servers), Census::Busy { pid: 11, .. }));
}

/// A `<defunct>` child runs nothing: it never keeps a harness up (`proc_table.rs` skips it).
#[test]
fn a_zombie_child_never_keeps_a_harness_up() {
    let servers =
        from_json(Some(&json!({"cmux": {"command": "/home/u/cmux", "args": ["mcp", "serve"]}})));
    let table = "10 1 10 S claude -p\n11 10 10 S /home/u/cmux mcp serve\n\
                 12 10 10 Z (zsh) <defunct>\n13 12 10 Z (ugrep) <defunct>\n";
    let found = crate::agent_host::tree::under_in(table, 10, 1).unwrap();
    assert!(found.iter().all(|p| p.pid == 11));
    assert!(matches!(census(&found, &servers), Census::Clear));
}

/// Bash-tool shells left by a finished turn (and what runs under them) do not keep a harness up;
/// any other program under the harness still does.
#[test]
fn leftover_bash_tool_shells_let_a_harness_end() {
    let servers =
        from_json(Some(&json!({"cmux": {"command": "/home/u/cmux", "args": ["mcp", "serve"]}})));
    let idle = vec![
        under(11, 10, "/home/u/cmux mcp serve"),
        under(
            12,
            10,
            "/bin/zsh -c source /Users/u/.claude/shell-snapshots/snapshot-zsh-1.sh && eval 'ugrep x' < /dev/null",
        ),
        under(13, 12, "ugrep -r x ."),
        under(14, 10, "/bin/bash -c fifo=$1 out=$2 limit=$3 cat"),
        under(15, 14, "tail -f /tmp/out"),
    ];
    assert!(matches!(census(&idle, &servers), Census::Clear));
    for extra in [
        under(16, 10, "/usr/bin/python3 -m http.server 8000"),
        under(16, 10, "/bin/zsh -c echo hi"),
        under(16, 10, "/bin/zsh -c source /tmp/not-a-snapshot.sh"),
    ] {
        let mut found = idle.clone();
        found.push(extra);
        assert!(matches!(census(&found, &servers), Census::Busy { pid: 16, .. }));
    }
}

/// A Python framework build (Homebrew's, python.org's) runs a script as
/// `.../Python.framework/Versions/X/Resources/Python.app/Contents/MacOS/Python SCRIPT ARGS`, not as
/// the `python3` its `#!` line names. The census took every Python MCP server (agent-memory,
/// repo-tools) for unreported work, so no harness with one ever hibernated (2,659 refusals in a
/// day on one Mac, 2026-11-03).
#[test]
fn a_framework_pythons_app_runs_a_python_server() {
    use std::os::unix::fs::PermissionsExt;
    let root = std::env::temp_dir().join(format!("idle-census-{}", uuid::Uuid::now_v7()));
    let version = root.join("Cellar/python/3.15.2/Frameworks/Python.framework/Versions/3.15");
    let real = version.join("bin/python3.15");
    let app = version.join("Resources/Python.app/Contents/MacOS/Python");
    let other = root
        .join("Other/Python.framework/Versions/3.14/Resources/Python.app/Contents/MacOS/Python");
    for file in [&real, &app, &other] {
        std::fs::create_dir_all(file.parent().unwrap()).unwrap();
        std::fs::write(file, "").unwrap();
        std::fs::set_permissions(file, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    let bin = root.join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    std::os::unix::fs::symlink(&real, bin.join("python3")).unwrap();
    let script = root.join("agent-memory");
    std::fs::write(&script, "#!/usr/bin/env python3\nprint(1)\n").unwrap();
    let (path, script) =
        (bin.to_string_lossy().into_owned(), script.to_string_lossy().into_owned());
    let servers = resolved(vec![sidecar(&script, &["mcp".to_owned()]).unwrap()], &path, &root);
    let text = |p: &Path| p.to_string_lossy().into_owned();
    let found = |python: &str, args: &str| [under(11, 10, &format!("{python} {script} {args}"))];
    assert!(matches!(census(&found(&text(&app), "mcp"), &servers), Census::Clear));
    // Another framework's Python, other args, or a file named like the app is not the server.
    assert!(matches!(census(&found(&text(&other), "mcp"), &servers), Census::Busy { pid: 11, .. }));
    assert!(matches!(census(&found(&text(&app), "serve"), &servers), Census::Busy { pid: 11, .. }));
    let fake = root.join("fake/Python.app/Contents/MacOS/Python");
    std::fs::create_dir_all(fake.parent().unwrap()).unwrap();
    std::fs::write(&fake, "").unwrap();
    assert!(matches!(census(&found(&text(&fake), "mcp"), &servers), Census::Busy { pid: 11, .. }));
    let _ = std::fs::remove_dir_all(root);
}

/// A wrapper and its relayed agent are told by the executable the kernel says each runs, not by
/// argv alone: `exec -a` makes neither.
#[test]
fn a_native_wrapper_or_its_agent_is_its_executable_not_its_argv() {
    let servers = from_json(Some(&json!({"cmux": {"command": "/home/u/cmux", "args": ["mcp"]}})));
    let who = |exe: &str, argv: &[&str]| Identity {
        exe: exe.into(),
        argv: argv.iter().map(|w| w.to_string()).collect(),
        cwd: None,
        exec: None,
    };
    let (sr2, claude) = ("/home/u/.local/bin/sr2", "/opt/homebrew/bin/claude");
    let leader = who(sr2, &[sr2, "claude", "-p", "--session-id", "S"]);
    let agent = who(claude, &[claude, "--settings", "x", "-p", "--session-id", "S"]);
    let server = who("/home/u/cmux", &["/home/u/cmux", "mcp"]);
    let found = [under(11, 10, "claude"), under(12, 11, "cmux")];
    let census = |leader: &Identity, agent: &Identity| {
        classify(&found, 10, &servers, None, |pid| match pid {
            10 => Some(leader.clone()),
            11 => Some(agent.clone()),
            12 => Some(server.clone()),
            _ => None,
        })
    };
    assert!(matches!(census(&leader, &agent), Census::Clear));
    let spoofed = who("/usr/bin/python3", &[claude, "--settings", "x", "-p", "--session-id", "S"]);
    assert!(matches!(census(&leader, &spoofed), Census::Busy { pid: 11, .. }));
    let spoofed = who("/usr/bin/python3", &[sr2, "claude", "-p", "--session-id", "S"]);
    assert!(matches!(census(&spoofed, &agent), Census::Busy { pid: 11, .. }));
}

/// An update moves the file a running wrapper or agent was started from: sr2's own update renames
/// the old binary (`sr2` runs as `sr2.prev`), and Claude Code's relinks its launcher (`claude`, a
/// link to `versions/2.1.334` at the start, is a script now). The executable then no longer is the
/// file argv names, but the kernel's exec path, the path the process was started from, still is.
/// Before, every such harness stayed up idle for good: 1,147 of 2,521 "idle harness stays up" lines
/// on Leo's Mac named the agent itself, and 107 harnesses were resident against a cap of 16
/// (2026-12-06).
#[test]
fn a_wrapper_or_agent_whose_file_an_update_moved_is_still_known_by_its_exec_path() {
    let servers = from_json(Some(&json!({"cmux": {"command": "/home/u/cmux", "args": ["mcp"]}})));
    let who = |exe: &str, argv: &[&str], exec: Option<&str>| Identity {
        exe: exe.into(),
        argv: argv.iter().map(|w| w.to_string()).collect(),
        cwd: None,
        exec: exec.map(Into::into),
    };
    let (sr2, claude) = ("/home/u/bin/sr2", "/home/u/.local/bin/claude");
    let args = ["--settings", "x", "-p", "--session-id", "S"];
    let leader = |exe: &str, exec| who(exe, &[sr2, "claude2", "-p", "--session-id", "S"], exec);
    let agent = |exe: &str, exec| who(exe, &[&[claude][..], &args[..]].concat(), exec);
    let server = who("/home/u/cmux", &["/home/u/cmux", "mcp"], None);
    let found = [under(11, 10, "claude"), under(12, 11, "cmux")];
    let census = |leader: &Identity, agent: &Identity| {
        classify(&found, 10, &servers, None, |pid| match pid {
            10 => Some(leader.clone()),
            11 => Some(agent.clone()),
            12 => Some(server.clone()),
            _ => None,
        })
    };
    let (moved_sr2, old_claude) =
        ("/home/u/bin/sr2.prev", "/home/u/.local/share/claude/versions/2.1.334");
    // Started from the files argv names, which an update moved since: the harness may end.
    assert!(matches!(
        census(&leader(moved_sr2, Some(sr2)), &agent(old_claude, Some(claude))),
        Census::Clear
    ));
    // No exec path read (Linux, an older reader): as before, the moved files are not known.
    assert!(matches!(
        census(&leader(moved_sr2, None), &agent(sr2, Some(sr2))),
        Census::Busy { .. }
    ));
    assert!(matches!(
        census(&leader(sr2, Some(sr2)), &agent(old_claude, None)),
        Census::Busy { pid: 11, .. }
    ));
    // Started from another file: argv only names the agent (`exec -a`), still not the agent.
    assert!(matches!(
        census(&leader(sr2, Some(sr2)), &agent("/usr/bin/python3", Some("/usr/bin/python3"))),
        Census::Busy { pid: 11, .. }
    ));
}

/// The kernel's side of the rule above, with real processes: a program started through a link,
/// which an update then points at a new version (Claude Code's `~/.local/bin/claude`), and one
/// whose file an update renamed (`sr2` to `sr2.prev`). Its executable is no longer the file argv
/// names, and it is still known by the path it was started from.
#[cfg(target_os = "macos")]
#[test]
fn a_running_program_whose_link_or_file_an_update_moved_is_still_the_file_it_started_from() {
    use crate::agent_host::tree;
    let root = std::env::temp_dir().join(format!("census-moved-{}", uuid::Uuid::now_v7()));
    let versions = root.join("versions");
    std::fs::create_dir_all(&versions).unwrap();
    for v in ["1", "2"] {
        std::fs::copy("/bin/sleep", versions.join(v)).unwrap();
    }
    let link = root.join("agent");
    std::os::unix::fs::symlink(versions.join("1"), &link).unwrap();
    let wrapper = root.join("wrapper");
    std::fs::copy("/bin/sleep", &wrapper).unwrap();
    let mut linked = std::process::Command::new(&link).arg("30").spawn().unwrap();
    let mut renamed = std::process::Command::new(&wrapper).arg("30").spawn().unwrap();
    // The process has exec'd once its argv reads as the program's.
    let read = |pid: u32, file: &Path| {
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
        loop {
            if let Some(who) =
                tree::identity(pid).filter(|w| w.argv.first().map(Path::new) == Some(file))
            {
                return who;
            }
            assert!(std::time::Instant::now() < deadline, "no identity for {pid}");
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
    };
    read(linked.id(), &link);
    read(renamed.id(), &wrapper);
    // The updates: the link moves to version 2, the wrapper's file is renamed and replaced.
    std::fs::remove_file(&link).unwrap();
    std::os::unix::fs::symlink(versions.join("2"), &link).unwrap();
    std::fs::rename(&wrapper, root.join("wrapper.prev")).unwrap();
    std::fs::copy("/bin/sleep", &wrapper).unwrap();
    for (child, file) in [(&linked, &link), (&renamed, &wrapper)] {
        let who = read(child.id(), file);
        assert!(
            !same_file(file, &who.exe),
            "{file:?} still is the running file: no update to test"
        );
        assert_eq!(who.exec.as_deref(), Some(file.as_path()), "{who:?}");
        assert!(runs_file(&who, file.to_str().unwrap()), "{who:?}");
        // Another file argv could name is still not it.
        assert!(!runs_file(&who, versions.join("2").to_str().unwrap()), "{who:?}");
    }
    for child in [&mut linked, &mut renamed] {
        let _ = child.kill();
        let _ = child.wait();
    }
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn the_configs_are_the_ones_the_harness_was_started_with() {
    let root = std::env::temp_dir().join(format!("idle-census-{}", uuid::Uuid::now_v7()));
    let (home, dir, cwd) = (root.join("home"), root.join("claude"), root.join("work"));
    for d in [&home, &dir, &cwd] {
        std::fs::create_dir_all(d).unwrap();
    }
    let server = |c: &str| json!({"mcpServers": {"s": {"command": c}}}).to_string();
    std::fs::write(home.join(".claude.json"), server("home-mcp")).unwrap();
    std::fs::write(dir.join(".claude.json"), server("dir-mcp")).unwrap();
    std::fs::write(cwd.join(".mcp.json"), server("project-mcp")).unwrap();
    std::fs::write(cwd.join("extra.json"), server("extra-mcp")).unwrap();
    let launch = |args: &[&str], env: &[(&str, &Path)]| crate::agent::Launch {
        args: args.iter().map(|a| a.to_string()).collect(),
        env: env.iter().map(|(k, v)| (k.to_string(), v.to_string_lossy().into())).collect(),
        cwd: cwd.clone(),
    };
    let names = |l: &crate::agent::Launch| {
        let mut n: Vec<String> = from_launch("claude", l).into_iter().map(|s| s.command).collect();
        n.sort();
        n
    };
    let plain = launch(&["claude", "--mcp-config", "extra.json"], &[("HOME", &home)]);
    assert_eq!(names(&plain), ["extra-mcp", "home-mcp", "project-mcp"]);
    let moved = launch(&["claude"], &[("HOME", &home), ("CLAUDE_CONFIG_DIR", &dir)]);
    assert_eq!(names(&moved), ["dir-mcp", "project-mcp"]);
    let strict = launch(&["claude", "--strict-mcp-config"], &[("HOME", &home)]);
    assert!(names(&strict).is_empty());
    assert!(from_launch("codex", &plain).is_empty());
    let _ = std::fs::remove_dir_all(root);
}

#[test]
fn codex_and_project_entries_are_read_and_a_bad_file_adds_nothing() {
    let codex = from_toml("[mcp_servers.docs]\ncommand = \"docs-mcp\"\nargs = [\"--stdio\"]\n");
    assert_eq!(codex, vec![sidecar("docs-mcp", &["--stdio".into()]).unwrap()]);
    assert!(from_toml("[mcp_servers").is_empty());
    // A server with an arg that is not a string, or no command.
    let unclear = json!({
        "c": {"command": "srv", "args": ["x", 1]},
        "d": {"command": "srv", "args": "x"},
        "e": {"command": "", "args": ["x"]},
    });
    assert!(from_json(Some(&unclear)).is_empty());
    let project = json!({"projects": {"/w/a": {"mcpServers": {"x": {"command": "x-mcp"}}}}});
    let entry = project.pointer(&format!("/projects/{}", escape("/w/a")));
    assert_eq!(from_json(entry), vec![sidecar("x-mcp", &[]).unwrap()]);
    let acp =
        json!([{"name": "cmux", "command": "/bin/cmux", "args": ["mcp", "serve"], "env": []}]);
    assert_eq!(
        from_json(Some(&acp)),
        vec![sidecar("/bin/cmux", &["mcp".into(), "serve".into()]).unwrap()]
    );
}

/// acpmux's own servers run from `/Applications/cmux NIGHTLY.app`: matched on exact argv, a
/// word with a space in it is that server, and the same words split differently are not.
#[test]
fn a_server_whose_path_has_a_space_is_matched_word_for_word() {
    let acpmux = "/Applications/cmux NIGHTLY.app/Contents/Resources/bin/acpmux";
    let socket = "/Users/me/cmux sockets/cua.sock";
    let servers = from_json(Some(&json!([
        {"name": "forum", "command": acpmux, "args": ["forum-mcp"]},
        {"name": "cua", "command": "/opt/cua", "args": ["mcp", "--socket", socket]},
        {"name": "two", "command": "srv", "args": ["foo bar"]},
    ])));
    assert_eq!(servers.len(), 3);
    let mut servers = servers;
    servers[2].resolved = Some("/usr/local/bin/srv".into());
    let argv: &[(u32, &[&str])] = &[
        (11, &[acpmux, "forum-mcp"]),
        (12, &["/opt/cua", "mcp", "--socket", socket]),
        (13, &["srv", "foo bar"]),
        // The same words as 13, split differently: not that server.
        (14, &["srv", "foo", "bar"]),
        (15, &["/Applications/cmux", "NIGHTLY.app/Contents/Resources/bin/acpmux", "forum-mcp"]),
        (16, &[acpmux, "offer-mcp"]),
    ];
    let words = |pid: u32| -> Option<Vec<String>> {
        argv.iter().find(|(p, _)| *p == pid).map(|(_, a)| a.iter().map(|w| w.to_string()).collect())
    };
    let lookup = |pid: u32| words(pid).map(identity);
    let line = |pid: u32| words(pid).map(|a| a.join(" ")).unwrap_or_default();
    let found: Vec<Under> = [11, 12, 13].into_iter().map(|p| under(p, 10, &line(p))).collect();
    assert!(matches!(classify(&found, 10, &servers, None, lookup), Census::Clear));
    for pid in [14, 15, 16] {
        let found = [under(pid, 10, &line(pid))];
        let census = classify(&found, 10, &servers, None, lookup);
        assert!(matches!(census, Census::Busy { pid: p, .. } if p == pid), "{pid}");
    }
    // A child whose argv cannot be read is never a server.
    let found = [under(11, 10, &line(11))];
    assert!(matches!(classify(&found, 10, &servers, None, |_| None), Census::Busy { pid: 11, .. }));
}

/// Argv is the process's own to rewrite: the executable the kernel says it runs must be the
/// server's program, or for a script an interpreter.
#[test]
fn a_rewritten_argv_does_not_make_a_server() {
    let mut servers = from_json(Some(&json!({
        "cmux": {"command": "/opt/cmux/bin/cmux", "args": ["mcp", "serve"]},
        "fetch": {"command": "/opt/fetch/server.js", "args": ["--stdio"]},
    })));
    servers[1].interpreter = Some("/usr/bin/node".into());
    let who = |exe: &str, argv: &[&str]| Identity {
        exe: exe.into(),
        argv: argv.iter().map(|w| w.to_string()).collect(),
        cwd: None,
        exec: None,
    };
    let cases = [
        (who("/opt/cmux/bin/cmux", &["/opt/cmux/bin/cmux", "mcp", "serve"]), true),
        (who("/usr/bin/node", &["node", "/opt/fetch/server.js", "--stdio"]), true),
        // `exec -a`: a dev server that names itself the cmux server.
        (who("/usr/bin/python3", &["/opt/cmux/bin/cmux", "mcp", "serve"]), false),
        // A script's argv, but the executable is no interpreter.
        (who("/opt/devserver", &["node", "/opt/fetch/server.js", "--stdio"]), false),
        // An interpreter that is not the script's. (Another copy of the script's own, `/tmp/node`,
        // runs that server: `a_server_whose_interpreter_moved_is_still_that_server`.)
        (who("/tmp/python3", &["/tmp/python3", "/opt/fetch/server.js", "--stdio"]), false),
    ];
    for (identity, server) in cases {
        let found = [under(11, 10, &identity.argv.join(" "))];
        let census = classify(&found, 10, &servers, None, |_| Some(identity.clone()));
        assert_eq!(matches!(census, Census::Clear), server, "{identity:?}");
    }
}

/// A server that re-executes itself through a script of its own (`lane-gh mcp` becomes
/// `/usr/bin/python3 .../lane_gh_shared.py .../lane-gh mcp`, same pid) is still that server. On
/// one lane VM it kept 22 of 23 idle Claude sessions, about 4.3 GB, up for hours.
#[test]
fn a_server_reexecuted_through_its_own_script_is_still_the_server() {
    let servers = from_json(Some(&json!({
        "github": {"command": "/opt/tools/lane-gh", "args": ["mcp"]},
        "cmux": {"command": "/opt/cmux/bin/cmux", "args": ["mcp", "serve"]},
    })));
    let who = |exe: &str, argv: &[&str]| Identity {
        exe: exe.into(),
        argv: argv.iter().map(|w| w.to_string()).collect(),
        cwd: None,
        exec: None,
    };
    let cases = [
        (
            who(
                "/usr/bin/python3.12",
                &["/usr/bin/python3", "/opt/tools/lane_gh_shared.py", "/opt/tools/lane-gh", "mcp"],
            ),
            true,
        ),
        (
            who(
                "/usr/bin/python3.12",
                &["python3", "/opt/tools/proxy.py", "--x", "/opt/cmux/bin/cmux", "mcp", "serve"],
            ),
            true,
        ),
        // Other args after the server's program.
        (
            who(
                "/usr/bin/python3.12",
                &[
                    "/usr/bin/python3",
                    "/opt/tools/lane_gh_shared.py",
                    "/opt/tools/lane-gh",
                    "mcp",
                    "--x",
                ],
            ),
            false,
        ),
        // The server named by a bare word, or by a script given by a relative path.
        (
            who(
                "/usr/bin/python3.12",
                &["/usr/bin/python3", "/opt/tools/lane_gh_shared.py", "lane-gh", "mcp"],
            ),
            false,
        ),
        (
            who(
                "/usr/bin/python3.12",
                &["/usr/bin/python3", "notes.py", "/opt/tools/lane-gh", "mcp"],
            ),
            false,
        ),
        // `exec -a`: an executable that is no interpreter.
        (
            who(
                "/opt/devserver",
                &["/usr/bin/python3", "/opt/tools/lane_gh_shared.py", "/opt/tools/lane-gh", "mcp"],
            ),
            false,
        ),
        // Another program's path in the server's place.
        (
            who(
                "/usr/bin/python3.12",
                &["/usr/bin/python3", "/opt/tools/lane_gh_shared.py", "/tmp/lane-gh", "mcp"],
            ),
            false,
        ),
    ];
    for (identity, server) in cases {
        let found = [under(11, 10, &identity.argv.join(" "))];
        let census = classify(&found, 10, &servers, None, |_| Some(identity.clone()));
        assert_eq!(matches!(census, Census::Clear), server, "{identity:?}");
    }
}

/// A script's interpreter is what its `#!` line runs: a program, or `env`'s name on `PATH`.
#[test]
fn a_scripts_interpreter_comes_from_its_shebang() {
    let root = std::env::temp_dir().join(format!("idle-census-{}", uuid::Uuid::now_v7()));
    let bin = root.join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    let node = bin.join("node");
    std::fs::write(&node, "").unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&node, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    let path = bin.to_string_lossy().into_owned();
    let script = |name: &str, text: &str| {
        let p = root.join(name);
        std::fs::write(&p, text).unwrap();
        p
    };
    let env = script("env.js", "#!/usr/bin/env node\nconsole.log(1)\n");
    let split = script("split.js", "#!/usr/bin/env -S node --no-warnings\n");
    let direct = script("direct.sh", "#!/bin/sh -e\necho\n");
    let plain = script("plain.js", "console.log(1)\n");
    let node = node.to_string_lossy().into_owned();
    assert_eq!(shebang(&env, &path), Some(node.clone()));
    assert_eq!(shebang(&split, &path), Some(node));
    assert_eq!(shebang(&direct, &path), Some("/bin/sh".into()));
    assert_eq!(shebang(&plain, &path), None);
    assert_eq!(shebang(&root.join("missing"), &path), None);
    let servers = resolved(vec![sidecar(&env.to_string_lossy(), &[]).unwrap()], &path, &root);
    assert_eq!(servers[0].interpreter, shebang(&env, &path));
    let _ = std::fs::remove_dir_all(root);
}

/// A server given by a relative path (`./mcp-server`) is the file the harness's own folder
/// holds, not one in acpmux's: the harness spawns it from there. Its folder has a space in it.
#[test]
fn a_relative_server_is_the_one_in_the_harnesss_folder() {
    use std::os::unix::fs::PermissionsExt;
    let root = std::env::temp_dir().join(format!("idle-census-{}", uuid::Uuid::now_v7()));
    let (work, bin, other) = (root.join("my work"), root.join("bin"), root.join("other"));
    for d in [&work, &bin, &other] {
        std::fs::create_dir_all(d).unwrap();
    }
    let file = |p: &Path, text: &str| {
        std::fs::write(p, text).unwrap();
        std::fs::set_permissions(p, std::fs::Permissions::from_mode(0o755)).unwrap();
        p.to_path_buf()
    };
    let server = file(&work.join("mcp-server"), "");
    let elsewhere = file(&other.join("mcp-server"), "");
    file(&work.join("server.js"), "#!/usr/bin/env node\nconsole.log(1)\n");
    let node = file(&bin.join("node"), "");
    let servers = from_json(Some(&json!({
        "direct": {"command": "./mcp-server", "args": ["--stdio"]},
        "script": {"command": "./server.js", "args": ["--port", "0"]},
    })));
    let servers = resolved(servers, &bin.to_string_lossy(), &work);
    let who = |exe: &Path, argv: &[&str], cwd: Option<&Path>| Identity {
        exe: exe.to_path_buf(),
        argv: argv.iter().map(|w| w.to_string()).collect(),
        cwd: cwd.map(Path::to_path_buf),
        exec: None,
    };
    let script = ["node", "./server.js", "--port", "0"];
    let cases = [
        (who(&server, &["./mcp-server", "--stdio"], Some(&other)), true),
        (who(&node, &script, Some(&work)), true),
        // The same argv, but the file it runs is in another folder.
        (who(&elsewhere, &["./mcp-server", "--stdio"], Some(&other)), false),
        // The script's argv, but not the interpreter its `#!` line runs.
        (who(&server, &script, Some(&work)), false),
        // The script's argv, run in another folder (`cd /tmp && node ./server.js`), or in a
        // folder that cannot be read: another script.
        (who(&node, &script, Some(&other)), false),
        (who(&node, &script, None), false),
    ];
    for (identity, server) in cases {
        let found = [under(11, 10, &identity.argv.join(" "))];
        let census = classify(&found, 10, &servers, None, |_| Some(identity.clone()));
        assert_eq!(matches!(census, Census::Clear), server, "{identity:?}");
    }
    let _ = std::fs::remove_dir_all(root);
}

/// An orphaned host's record from a daemon before servers carried an interpreter and a folder
/// still loads, with neither known.
#[test]
fn an_older_orphan_exit_record_loads_without_interpreter_or_folder() {
    let record = serde_json::json!({
        "idle_ms": 600000,
        "servers": [{"command": "acpmux", "args": ["mcp"], "resolved": "/usr/local/bin/acpmux"}],
        "path": "/usr/bin",
    });
    let exit: crate::agent_host::OrphanExit =
        serde_json::from_value(record).expect("an older record loads");
    assert_eq!(exit.cwd, std::path::PathBuf::new());
    assert_eq!(exit.servers.len(), 1);
    assert_eq!(exit.servers[0].interpreter, None);
}

/// A profile of Claude Code's stream-json kind under another family name (`claude-sr2`, a
/// wrapper that runs `claude`) reads Claude Code's configs: its user servers (`yab mcp` in
/// `~/.claude.json`) are its MCP servers, not work that keeps the idle harness up.
#[tokio::test]
async fn a_claude_wrapper_profile_reads_claude_codes_configs() {
    let root = std::env::temp_dir().join(format!("idle-census-{}", uuid::Uuid::now_v7()));
    let (home, cwd) = (root.join("home"), root.join("work"));
    for d in [&home, &cwd] {
        std::fs::create_dir_all(d).unwrap();
    }
    let user =
        json!({"mcpServers": {"yab": {"command": "/Applications/yab.app/yab", "args": ["mcp"]}}});
    std::fs::write(home.join(".claude.json"), user.to_string()).unwrap();
    let launch = crate::agent::Launch {
        args: vec!["/Users/me/.local/bin/claude-sr2".into()],
        env: [("HOME".to_string(), home.to_string_lossy().into_owned())].into_iter().collect(),
        cwd: cwd.clone(),
    };
    let read =
        LaunchServers::read(&launch, "claude-sr2".into(), crate::config::HarnessKind::ClaudeStdio)
            .await;
    let LaunchServers::Known { servers, .. } = read else { panic!("the configs were not read") };
    assert_eq!(
        servers.iter().map(|s| s.command.as_str()).collect::<Vec<_>>(),
        ["/Applications/yab.app/yab"]
    );
    // An ACP profile's family still decides (its own configs, none here).
    let acp =
        LaunchServers::read(&launch, "claude-sr2".into(), crate::config::HarnessKind::Acp).await;
    assert!(matches!(acp, LaunchServers::Known { servers, .. } if servers.is_empty()));
    let _ = std::fs::remove_dir_all(root);
}

/// A start whose config read missed its budget (a busy machine) keeps what the read needs, and
/// the idle pass's retry reads the servers then, so the harness can hibernate. Before, `Unknown`
/// kept it up for good (cmux NIGHTLY, 2026-11-25: 244 sessions "are not known").
#[tokio::test]
async fn a_launch_read_that_missed_its_budget_is_read_again() {
    let root = std::env::temp_dir().join(format!("idle-census-{}", uuid::Uuid::now_v7()));
    let (home, cwd) = (root.join("home"), root.join("work"));
    for d in [&home, &cwd] {
        std::fs::create_dir_all(d).unwrap();
    }
    let user =
        json!({"mcpServers": {"yab": {"command": "/Applications/yab.app/yab", "args": ["mcp"]}}});
    std::fs::write(home.join(".claude.json"), user.to_string()).unwrap();
    let launch = crate::agent::Launch {
        args: vec!["/Users/me/.local/bin/claude-sr2".into()],
        env: [("HOME".to_string(), home.to_string_lossy().into_owned())].into_iter().collect(),
        cwd: cwd.clone(),
    };
    // What `read` keeps when its budget passes.
    let read = |running: bool| LaunchRead {
        launch: launch.clone(),
        family: "claude-sr2".into(),
        kind: crate::config::HarnessKind::ClaudeStdio,
        running: std::sync::Arc::new(std::sync::atomic::AtomicBool::new(running)),
    };
    // While the start's read still runs (a hung mount), no second read starts.
    assert!(LaunchServers::Unknown(Box::new(read(true))).retry().await.is_none());
    let missed = LaunchServers::Unknown(Box::new(read(false)));
    let exit = crate::agent_host::OrphanExit {
        idle_ms: 1,
        servers: Vec::new(),
        path: String::new(),
        cwd: std::path::PathBuf::new(),
    };
    assert!(missed.orphan_exit(Some(exit)).is_none(), "unknown servers give no orphan exit");
    let Some(LaunchServers::Known { servers, cwd: read_cwd, .. }) = missed.retry().await else {
        panic!("the retry did not read the configs")
    };
    assert_eq!(read_cwd, cwd);
    assert_eq!(
        servers.iter().map(|s| s.command.as_str()).collect::<Vec<_>>(),
        ["/Applications/yab.app/yab"]
    );
    // Servers already known are not read again.
    let known = LaunchServers::Known { servers, path: String::new(), cwd };
    assert!(known.retry().await.is_none());
    // The retry's own read marked itself running, and cleared it when it ended.
    let LaunchServers::Unknown(kept) = &missed else { unreachable!() };
    assert!(!kept.running.load(std::sync::atomic::Ordering::Acquire));
    let _ = std::fs::remove_dir_all(root);
}

/// What the census knew of a hosted harness's servers is kept in its session's meta and comes
/// back unchanged after a restart, so the daemon that adopts the host judges the same servers
/// (cmux NIGHTLY, 2026-10-30: about 150 adopted agents never hibernated after a crash).
#[test]
fn a_kept_launch_leaves_the_servers_env_out() {
    let given = json!([{
        "name": "forum", "command": "/opt/cmux/acpmux", "args": ["forum-mcp"],
        "env": [{"name": "ACPMUX_SESSION_TOKEN", "value": "secret-token"}],
    }]);
    let kept = launch_only(Some(&given)).unwrap();
    assert_eq!(kept, json!([{"command": "/opt/cmux/acpmux", "args": ["forum-mcp"]}]));
    assert!(!kept.to_string().contains("secret-token"));
    assert_eq!(from_json(Some(&kept)), from_json(Some(&given)));
    assert_eq!(launch_only(None), None);
}

#[test]
fn the_kept_servers_survive_the_session_file() {
    let stored = StoredLaunch {
        incarnation: "inc-1".into(),
        servers: vec![sidecar("/opt/cmux/acpmux", &["forum-mcp".into()]).unwrap()],
        path: "/usr/bin:/bin".into(),
        cwd: PathBuf::from("/w"),
        given: Some(
            json!([{"name": "cmux", "command": "/opt/cmux/cmux", "args": ["mcp", "serve"]}]),
        ),
    };
    let mut meta: crate::store::SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "chat", "name": "chat", "harness": "claude",
        "family": "claude", "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 1,
    }))
    .unwrap();
    assert!(serde_json::to_value(&meta).unwrap().get("idleLaunch").is_none());
    meta.idle_launch = Some(stored.clone());
    let back: crate::store::SessionMeta =
        serde_json::from_value(serde_json::to_value(&meta).unwrap()).unwrap();
    assert_eq!(back.idle_launch, Some(stored));
}

/// An executable file at `p`, its folders made.
fn executable(p: &Path, text: &str) -> String {
    use std::os::unix::fs::PermissionsExt;
    std::fs::create_dir_all(p.parent().unwrap()).unwrap();
    std::fs::write(p, text).unwrap();
    std::fs::set_permissions(p, std::fs::Permissions::from_mode(0o755)).unwrap();
    p.to_string_lossy().into_owned()
}

/// Codex starts an installed plugin's MCP servers itself, from the plugin's `.mcp.json`, in the
/// plugin's folder and with its own bundled `node` (Leo's NIGHTLY Mac, 2026-11-16:
/// `.../codex-runtimes/codex-primary-runtime/dependencies/node/bin/node ./mcp/launch.mjs` under
/// the Codex app-server). The census read only `config.toml`, so that server kept every idle
/// Codex harness up for weeks.
#[test]
fn a_codex_plugins_server_runs_in_the_plugins_folder() {
    let root = std::env::temp_dir().join(format!("idle-census-{}", uuid::Uuid::now_v7()));
    let (home, work) = (root.join("home"), root.join("work"));
    let plugin = home.join(".codex/plugins/cache/openai-curated/notes/1.2.0");
    std::fs::create_dir_all(&work).unwrap();
    std::fs::create_dir_all(plugin.join(".codex-plugin")).unwrap();
    std::fs::write(plugin.join(".codex-plugin/plugin.json"), r#"{"name": "notes"}"#).unwrap();
    let mcp = json!({"mcpServers": {
        "launch": {"command": "node", "args": ["./mcp/launch.mjs"]},
        "server": {"command": "node", "args": ["./mcp/server.mjs", "--stdio"]},
    }});
    std::fs::write(plugin.join(".mcp.json"), mcp.to_string()).unwrap();
    for script in ["launch", "server", "dev"] {
        executable(&plugin.join(format!("mcp/{script}.mjs")), "");
    }
    // A `node` on the harness's `PATH`, and the runtime's own one that really runs the server.
    let path_node = executable(&root.join("bin/node"), "");
    let runtime = executable(&root.join("runtimes/primary/dependencies/node/bin/node"), "");
    let launch = crate::agent::Launch {
        args: vec!["codex".into(), "app-server".into()],
        env: [("HOME".to_string(), home.to_string_lossy().into_owned())].into_iter().collect(),
        cwd: work.clone(),
    };
    let path = root.join("bin").to_string_lossy().into_owned();
    let servers = resolved(from_launch("codex", &launch), &path, &work);
    assert_eq!(servers.len(), 2, "{servers:?}");
    let who = |exe: &str, argv: &[&str], cwd: &Path| Identity {
        exe: exe.into(),
        argv: argv.iter().map(|w| w.to_string()).collect(),
        cwd: Some(cwd.to_path_buf()),
        exec: None,
    };
    let clear = [
        who(&runtime, &[&runtime, "./mcp/launch.mjs"], &plugin),
        who(&runtime, &[&runtime, "./mcp/server.mjs", "--stdio"], &plugin),
        who(&path_node, &["node", "./mcp/launch.mjs"], &plugin),
    ];
    let busy = [
        // The same argv run in another folder runs another script.
        who(&runtime, &[&runtime, "./mcp/launch.mjs"], &work),
        // Other args, another script, or another interpreter.
        who(&runtime, &[&runtime, "./mcp/server.mjs"], &plugin),
        who(&runtime, &[&runtime, "./mcp/dev.mjs"], &plugin),
        who("/usr/bin/python3", &["/usr/bin/python3", "./mcp/launch.mjs"], &plugin),
        // `exec -a node`: argv names node, the kernel runs another program.
        who("/opt/devserver", &["node", "./mcp/launch.mjs"], &plugin),
    ];
    let cases = clear.iter().map(|w| (w, true)).chain(busy.iter().map(|w| (w, false)));
    for (identity, server) in cases {
        let found = [under(11, 10, &identity.argv.join(" "))];
        let census = classify(&found, 10, &servers, Some(&path), |_| Some(identity.clone()));
        assert_eq!(matches!(census, Census::Clear), server, "{identity:?}");
    }
    let _ = std::fs::remove_dir_all(root);
}

/// A config's `cwd` is the folder its server runs in: a relative script is the one there.
#[test]
fn a_configured_cwd_is_where_a_relative_server_runs() {
    let root = std::env::temp_dir().join(format!("idle-census-{}", uuid::Uuid::now_v7()));
    let (tools, work) = (root.join("tools"), root.join("work"));
    executable(&tools.join("server.py"), "");
    executable(&work.join("server.py"), "");
    let text = format!(
        "[mcp_servers.t]\ncommand = \"python3\"\nargs = [\"server.py\"]\ncwd = \"{}\"\n",
        tools.display()
    );
    let servers = resolved(from_toml(&text), "", &work);
    let who = |cwd: &Path| Identity {
        exe: "/usr/bin/python3".into(),
        argv: vec!["/usr/bin/python3".into(), "server.py".into()],
        cwd: Some(cwd.to_path_buf()),
        exec: None,
    };
    for (cwd, server) in [(&tools, true), (&work, false)] {
        let identity = who(cwd);
        let found = [under(11, 10, "python3 server.py")];
        let census = classify(&found, 10, &servers, None, |_| Some(identity.clone()));
        assert_eq!(matches!(census, Census::Clear), server, "{cwd:?}");
    }
    let _ = std::fs::remove_dir_all(root);
}

/// Homebrew upgraded Python (3.15.0 to 3.15.2) under a server that had run since before: it still
/// runs as the old Cellar's framework app, while the interpreter its `#!` line names now resolves
/// to the new one. The census took it for foreign work (Leo's NIGHTLY Mac, 2026-11-16:
/// `agent-memory mcp` under a harness up since Oct 29). The same interpreter, moved, still runs
/// that server; another Python version or another interpreter does not.
#[test]
fn a_server_whose_interpreter_moved_is_still_that_server() {
    let root = std::env::temp_dir().join(format!("idle-census-{}", uuid::Uuid::now_v7()));
    let cellar = |v: &str, x: &str| {
        root.join(format!("Cellar/python@{x}/{v}/Frameworks/Python.framework/Versions/{x}"))
    };
    let real = executable(&cellar("3.15.2", "3.15").join("bin/python3.15"), "");
    let app = "Resources/Python.app/Contents/MacOS/Python";
    executable(&cellar("3.15.2", "3.15").join(app), "");
    // The old Cellar is gone: Homebrew removed it after the upgrade.
    let old = cellar("3.15.0", "3.15").join(app).to_string_lossy().into_owned();
    let other = cellar("3.14.1", "3.14").join(app).to_string_lossy().into_owned();
    std::fs::create_dir_all(root.join("bin")).unwrap();
    std::os::unix::fs::symlink(&real, root.join("bin/python3")).unwrap();
    let script = executable(&root.join("agent-memory"), "#!/usr/bin/env python3\nprint(1)\n");
    let path = root.join("bin").to_string_lossy().into_owned();
    let servers = resolved(vec![sidecar(&script, &["mcp".to_owned()]).unwrap()], &path, &root);
    let who = |exe: &str, argv: &[&str]| Identity {
        exe: exe.into(),
        argv: argv.iter().map(|w| w.to_string()).collect(),
        cwd: None,
        exec: None,
    };
    let cases = [
        (who(&old, &[&old, &script, "mcp"]), true),
        (who(&real, &[&real, &script, "mcp"]), true),
        (who("/usr/local/bin/python3.15", &["python3.15", &script, "mcp"]), true),
        (who(&old, &[&old, &script, "serve"]), false),
        (who(&other, &[&other, &script, "mcp"]), false),
        (who("/usr/bin/python3.12", &["/usr/bin/python3.12", &script, "mcp"]), false),
        (who("/usr/bin/node", &["/usr/bin/node", &script, "mcp"]), false),
        (who("/opt/devserver", &[&old, &script, "mcp"]), false),
    ];
    for (identity, server) in cases {
        let found = [under(11, 10, &identity.argv.join(" "))];
        let census = classify(&found, 10, &servers, Some(&path), |_| Some(identity.clone()));
        assert_eq!(matches!(census, Census::Clear), server, "{identity:?}");
    }
    let _ = std::fs::remove_dir_all(root);
}

/// A wrapper harness whose agent does not carry the wrapper's args unchanged (`sr2 claude2 -p ...`
/// runs `claude` with its own): the wrapper's one child, whose own children are all the harness's
/// servers, is the real harness (Leo's NIGHTLY Mac, 2026-11-16: comm=claude kept it up). One
/// wrapper level only, and only when every grandchild is a server.
#[test]
fn a_wrappers_only_child_running_only_servers_is_the_harness() {
    let servers = from_json(Some(&json!({
        "cmux": {"command": "/home/u/cmux", "args": ["mcp", "serve"]},
        "forum": {"command": "/home/u/acpmux", "args": ["forum-mcp"]},
    })));
    let sr2 = "/Users/u/bin/sr2 claude2 -p --session-id S";
    let claude = "/Users/u/.local/bin/claude --output-format stream-json --verbose";
    let idle = vec![
        under(11, 10, claude),
        under(12, 11, "/home/u/cmux mcp serve"),
        under(13, 11, "/home/u/acpmux forum-mcp"),
        under(14, 12, "/home/u/cmux helper"),
    ];
    assert!(matches!(census_of(&idle, sr2, &servers), Census::Clear));
    // Work beside the servers, a second child of the wrapper, a child with no servers under it,
    // or the servers one level further down keep it up.
    let cases: Vec<(Vec<Under>, u32)> = vec![
        ([idle.clone(), vec![under(15, 11, "/usr/bin/cargo build")]].concat(), 11),
        ([idle.clone(), vec![under(15, 10, "/usr/bin/node server.js")]].concat(), 11),
        (vec![under(11, 10, claude)], 11),
        (
            vec![
                under(11, 10, "/bin/sh -c claude"),
                under(12, 11, claude),
                under(13, 12, "/home/u/cmux mcp serve"),
            ],
            11,
        ),
    ];
    for (found, busy) in cases {
        let census = census_of(&found, sr2, &servers);
        assert!(matches!(census, Census::Busy { pid, .. } if pid == busy), "{found:?}");
    }
}

/// A dev server or a build under an idle harness keeps it up, as a direct child or under the
/// real harness of a wrapper, whatever its interpreter.
#[test]
fn a_dev_server_or_build_under_the_harness_keeps_it_up() {
    let servers = from_json(Some(&json!({
        "cmux": {"command": "/home/u/cmux", "args": ["mcp", "serve"]},
        "local": {"command": "node", "args": ["./mcp/server.mjs"]},
    })));
    let servers = resolved(servers, "", Path::new("/home/u/plugin"));
    let sr2 = "/Users/u/bin/sr2 claude2 -p --session-id S";
    let claude = "/Users/u/.local/bin/claude --verbose";
    for work in ["node server.js", "/usr/bin/node ./mcp/server.mjs --watch", "cargo build"] {
        let direct = [under(11, 10, "/home/u/cmux mcp serve"), under(12, 10, work)];
        let census = census_of(&direct, claude, &servers);
        assert!(matches!(census, Census::Busy { pid: 12, .. }), "{work}");
        let wrapped =
            [under(11, 10, claude), under(12, 11, "/home/u/cmux mcp serve"), under(13, 11, work)];
        let census = census_of(&wrapped, sr2, &servers);
        assert!(matches!(census, Census::Busy { pid: 11, .. }), "{work}");
    }
}

/// A reviewer harness runs Codex in a bubblewrap box: `python3 BOX ARGS` -> `bwrap ... -- python3
/// INNER -- codex.js ARGS` -> bwrap's pid-namespace child (`bwrap`, the same argv) -> what the
/// box's command became (`node codex.js ARGS`) -> the native program and its helper, with a fork
/// of the box's command (its forwarder) under the launcher. The census took the `bwrap` for work
/// the harness left running, so an idle reviewer never ended (34 refusals on one lane host,
/// 2026-11-21, 8 processes and about 104 MB each). The box is the harness's own; what runs in it
/// that is not the agent still keeps it up.
#[test]
fn a_sandbox_the_leader_runs_its_agent_in_lets_it_end() {
    let (root, node) = node_on_path();
    let path = root.to_string_lossy().into_owned();
    let bwrap = root.join("bwrap").to_string_lossy().into_owned();
    std::fs::copy(&node, &bwrap).unwrap();
    let (launcher, bin, _) = npm_codex(&root);
    let args = ["-c", "agents.max_depth=16", "app-server"];
    let words = |s: &[&str]| s.iter().map(|w| w.to_string()).collect::<Vec<_>>();
    let who = |exe: &str, argv: Vec<String>| {
        Some(Identity { exe: exe.into(), argv, cwd: None, exec: None })
    };
    let python = "/usr/bin/python3.12";
    let leader = [&["python3", "/home/u/tools/box"][..], &args].concat();
    let command = [&[python, "-I", "/run/box/box", "__inner", "--", &launcher][..], &args].concat();
    let options = ["bwrap", "--unshare-all", "--clearenv", "--setenv", "PATH", &path, "--"];
    let sandbox = [&options[..], &command].concat();
    let (native, helper) = (format!("{bin}/codex"), format!("{bin}/codex-code-mode-host"));
    let inner_node = [&["node", &launcher][..], &args].concat();
    let native_argv = [&[native.as_str()][..], &args].concat();
    let idle = vec![
        under(11, 10, "bwrap outer"),
        under(12, 11, "bwrap inner"),
        under(13, 12, "node codex.js"),
        under(14, 13, "python3 forwarder"),
        under(15, 13, "codex"),
        under(16, 15, "codex-code-mode-host"),
    ];
    let extra: std::cell::RefCell<Option<(u32, Identity)>> = Default::default();
    let census = |found: &[Under], bwrap_exe: &str| {
        classify(found, 10, &[], Some(&path), |pid| match pid {
            10 => who("/usr/bin/python3", words(&leader)),
            11 | 12 => who(bwrap_exe, words(&sandbox)),
            13 => who(&node, words(&inner_node)),
            14 => who(python, words(&command)),
            15 => who(&native, words(&native_argv)),
            16 => who(&helper, vec![helper.clone()]),
            _ => extra.borrow().as_ref().filter(|(p, _)| *p == pid).map(|(_, w)| w.clone()),
        })
    };
    assert!(matches!(census(&idle, &bwrap), Census::Clear));
    // `exec -a bwrap`: another program naming itself the box is not one.
    assert!(matches!(census(&idle, "/tmp/devserver"), Census::Busy { pid: 11, .. }));

    // Work in the box still keeps it up: under the agent, beside it in the box, a command the
    // agent runs in a sandbox of its own (even one naming the leader's args), and a sandbox
    // under the leader whose command is not the agent.
    let own_box = [&["bwrap", "--ro-bind", "/", "/", "--", "/usr/bin/make"][..], &args].concat();
    for (parent, argv) in [
        (15, words(&["/usr/bin/sleep", "1000"])),
        (12, words(&["/bin/sh", "-c", "make"])),
        (13, words(&["/usr/bin/python3", "-m", "http.server"])),
        (15, words(&own_box)),
        (10, words(&["bwrap", "--", "/usr/bin/sleep", "1000"])),
        (12, words(&["node", &launcher, "exec", "run-this"])),
    ] {
        let exe = if argv[0] == "bwrap" { bwrap.clone() } else { argv[0].replace("node", &node) };
        *extra.borrow_mut() =
            Some((17, Identity { exe: exe.into(), argv: argv.clone(), cwd: None, exec: None }));
        let mut found = idle.clone();
        found.push(under(17, parent, "work"));
        assert!(matches!(census(&found, &bwrap), Census::Busy { pid: 17, .. }), "{argv:?}");
    }
    let _ = std::fs::remove_dir_all(root);
}

/// A server a wrapper adds to the leader's argv (`--mcp-config FILE` after acpmux read the launch)
/// counts once the census reads the leader's argv; a process the file does not name still does not.
#[test]
fn servers_a_wrapper_adds_to_the_leaders_argv_count() {
    let (root, node) = node_on_path();
    let config = root.join("hands.json");
    let server = json!({"mcpServers": {"hands": {"command": node.clone(), "args": ["-I", "/opt/hands.py"]}}});
    std::fs::write(&config, server.to_string()).unwrap();
    let leader_line = format!("/usr/local/bin/claude -p --mcp-config {}", config.display());
    let leader = identity(leader_line.split(' ').map(str::to_owned).collect());
    let added = with_leader_configs(Vec::new(), &leader, None);
    assert_eq!(added.len(), 1, "the wrapper's server is read from the leader's argv");
    assert_eq!(with_leader_configs(added.clone(), &leader, None), added, "no repeats");
    let found = [under(11, 10, &format!("{node} -I /opt/hands.py"))];
    let by = |pid: u32| {
        let line = if pid == 10 { leader_line.clone() } else { found[0].args.clone() };
        Some(identity(line.split(' ').map(str::to_owned).collect()))
    };
    assert!(matches!(classify(&found, 10, &[], None, by), Census::Busy { pid: 11, .. }));
    assert!(matches!(classify(&found, 10, &added, None, by), Census::Clear));
    let other = [under(11, 10, &format!("{node} -I /opt/other.py"))];
    let by_other = |pid: u32| {
        let line = if pid == 10 { leader_line.clone() } else { other[0].args.clone() };
        Some(identity(line.split(' ').map(str::to_owned).collect()))
    };
    assert!(matches!(classify(&other, 10, &added, None, by_other), Census::Busy { pid: 11, .. }));
    // A relative file with no known folder is not read.
    let relative = identity(vec!["claude".into(), "--mcp-config".into(), "hands.json".into()]);
    assert!(with_leader_configs(Vec::new(), &relative, None).is_empty());
    let _ = std::fs::remove_dir_all(root);
}

/// A native wrapper harness as it ran on one Mac (2026-12-12), each a way an idle chat never
/// ended: `wrapper codex ARGS` execs `codex ARGS` by its bare name, the one its `PATH` runs;
/// `wrapper claude2 ... --settings F` takes F into the settings file it writes, so its `claude`
/// carries the args but not that pair; and that `claude` runs a tool server from a `--mcp-config`
/// the wrapper put in its argv. Each read as work the harness left running ("idle harness stays
/// up": `comm=codex`, `comm=claude`), and 41 chats stayed resident against a cap of 16, 30 of them
/// idle for 7 to 20 hours.
#[test]
fn wrapper_harnesses_as_they_run_now_let_an_idle_chat_end() {
    use std::os::unix::fs::PermissionsExt;
    let servers = from_json(Some(&json!({"cmux": {"command": "/home/u/cmux", "args": ["mcp"]}})));
    let who = |exe: &str, argv: &[&str]| Identity {
        exe: exe.into(),
        argv: argv.iter().map(|w| w.to_string()).collect(),
        cwd: None,
        exec: None,
    };
    let server = who("/home/u/cmux", &["/home/u/cmux", "mcp"]);
    let (root, _node) = node_on_path();
    let codex = root.join("codex");
    std::fs::write(&codex, "").unwrap();
    std::fs::set_permissions(&codex, std::fs::Permissions::from_mode(0o755)).unwrap();
    let codex = codex.to_string_lossy().into_owned();
    let path = root.to_string_lossy().into_owned();
    let sr2 = "/home/u/.local/bin/sr2";
    let census =
        |found: &[Under], leader: &Identity, agent: &Identity, extra: Option<&Identity>| {
            classify(found, 10, &servers, Some(&path), |pid| match pid {
                10 => Some(leader.clone()),
                11 => Some(agent.clone()),
                12 => Some(server.clone()),
                13 => extra.cloned(),
                _ => None,
            })
        };
    let found = [under(11, 10, "agent"), under(12, 11, "cmux")];

    // `wrapper codex ARGS` -> `codex -c model_provider=... ARGS`, by its bare name.
    let leader = who(sr2, &[sr2, "codex", "-m", "gpt-6.2-sol", "-c", "agents.max_depth=16"]);
    let argv =
        ["codex", "-c", "model_provider=sub", "-m", "gpt-6.2-sol", "-c", "agents.max_depth=16"];
    assert!(matches!(census(&found, &leader, &who(&codex, &argv), None), Census::Clear));
    // A bare `codex` that is not the one the harness's PATH runs is still other work.
    let elsewhere = who("/tmp/elsewhere/codex", &argv);
    assert!(matches!(census(&found, &leader, &elsewhere, None), Census::Busy { pid: 11, .. }));

    // `wrapper claude2 ... --settings F --mcp-config M` -> `claude --settings /tmp/w/settings.json
    // ... --mcp-config M --mcp-config HANDS`, whose server HANDS runs under it.
    let claude = "/home/u/.local/lib/sr2-real-bin/claude";
    let hands = r#"{"mcpServers":{"hands":{"command":"/home/u/hands","args":["serve"]}}}"#;
    let leader = who(
        sr2,
        &[
            sr2,
            "claude2",
            "--autocompact",
            "157125",
            "-p",
            "--session-id",
            "S",
            "--settings",
            "/home/u/s.json",
            "--mcp-config",
            "/home/u/m.json",
        ],
    );
    let agent = who(
        claude,
        &[
            claude,
            "--settings",
            "/tmp/sr2-claude2-1/settings.json",
            "--autocompact",
            "157125",
            "-p",
            "--session-id",
            "S",
            "--mcp-config",
            "/home/u/m.json",
            "--mcp-config",
            hands,
        ],
    );
    assert!(matches!(census(&found, &leader, &agent, None), Census::Clear));
    let served = [under(11, 10, "agent"), under(12, 11, "cmux"), under(13, 11, "hands")];
    let hands_server = who("/home/u/hands", &["/home/u/hands", "serve"]);
    assert!(matches!(census(&served, &leader, &agent, Some(&hands_server)), Census::Clear));
    // Anything else under it still keeps it up.
    let work = who("/usr/bin/make", &["/usr/bin/make", "test"]);
    assert!(matches!(census(&served, &leader, &agent, Some(&work)), Census::Busy { pid: 13, .. }));
    // Another session's claude (other args) is still other work.
    let other = who(claude, &[claude, "--settings", "/tmp/x", "-p", "--session-id", "OTHER"]);
    assert!(matches!(census(&found, &leader, &other, None), Census::Busy { pid: 11, .. }));
    let _ = std::fs::remove_dir_all(root);
}

/// npm writes its title (`npm exec` and its positional args) over the argv of the process `npx`
/// runs as, so the server the harness started for `npx -y chrome-devtools-mcp@latest` reads
/// `npm exec chrome-devtools-mcp@latest` then empty words (`npm_title.rs`). Before, it was never
/// the configured server: it, the package's `node` and the headless Chrome under it kept every idle
/// session with that server up, refused `not_idle (process)` (a customer's 45 finished Chief
/// helpers, about 14 GB, for days).
#[test]
fn an_npx_server_that_npm_renamed_lets_a_harness_end() {
    let (root, node) = node_on_path();
    let mut servers = from_json(Some(&json!({
        "chrome-devtools": {"command": "npx", "args": ["-y", "chrome-devtools-mcp@latest", "--headless"]},
    })));
    servers[0].resolved = Some("/usr/local/bin/npx".into());
    servers[0].interpreter = Some(node.clone());
    // As the kernel reads it: the title, then what is left of the other argv words.
    let renamed = |title: &str, empty: usize, exe: &str| Identity {
        exe: exe.into(),
        argv: std::iter::once(title.to_owned())
            .chain(std::iter::repeat_n(String::new(), empty))
            .collect(),
        cwd: None,
        exec: None,
    };
    let title = "npm exec chrome-devtools-mcp@latest --headless";
    let tree = |server: Identity| {
        let found = [
            under(12, 10, title),
            under(13, 12, "node /u/.npm/_npx/1/node_modules/.bin/chrome-devtools-mcp --headless"),
            under(14, 13, "/u/.cache/chrome/mac_arm-1/chrome --headless=new"),
            under(15, 14, "/u/.cache/chrome/mac_arm-1/chrome --type=renderer"),
        ];
        let who = |pid: u32| match pid {
            10 => Some(identity(vec!["claude".into()])),
            12 => Some(server.clone()),
            pid => Some(identity(
                found.iter().find(|p| p.pid == pid)?.args.split(' ').map(str::to_owned).collect(),
            )),
        };
        classify(&found, 10, &servers, Some(&root.to_string_lossy()), who)
    };
    assert!(matches!(tree(renamed(title, 3, &node)), Census::Clear));
    // macOS pads the title's word with spaces in `ps`; the argv word itself may end in them.
    assert!(matches!(tree(renamed(&format!("{title}   "), 3, &node)), Census::Clear));
    for (other, why) in [
        (renamed(title, 3, "/usr/bin/python3"), "another interpreter"),
        (renamed("npm exec chrome-devtools-mcp@latest", 3, &node), "other args"),
        (renamed("npm exec other-mcp --headless", 3, &node), "another package"),
        (
            Identity { argv: vec![title.into(), "--x".into()], ..renamed(title, 0, &node) },
            "a word that is not empty after the title",
        ),
    ] {
        assert!(matches!(tree(other), Census::Busy { pid: 12, .. }), "{why}");
    }
    let _ = std::fs::remove_dir_all(root);
}

/// npm's title for `npx ARGS` (`npx-cli.js` puts `--` before the first positional word; npm's
/// title holds only the positional args).
#[test]
fn npx_title_is_npm_exec_and_the_positional_args() {
    let title = |args: &[&str]| {
        npm_title::npx_title(&args.iter().map(|a| a.to_string()).collect::<Vec<_>>())
    };
    assert_eq!(title(&["-y", "chrome-devtools-mcp@latest"]), "npm exec chrome-devtools-mcp@latest");
    assert_eq!(title(&["--yes", "pkg", "--headless", "-x"]), "npm exec pkg --headless -x");
    assert_eq!(title(&["-p", "pkg", "bin", "a"]), "npm exec bin a");
    assert_eq!(title(&["--package=pkg", "bin"]), "npm exec bin");
    assert_eq!(title(&["--yes", "--", "-pkg", "a"]), "npm exec -pkg a");
    assert_eq!(title(&["--yes", "node", "-e", "x"]), "npm exec node -e x");
}
