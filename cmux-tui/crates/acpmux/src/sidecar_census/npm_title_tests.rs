//! Tests of `npm_title.rs`.
use super::super::super::*;
use super::npx_title;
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

/// A new folder holding an executable `node`, and that `node`'s path.
fn node_on_path() -> (PathBuf, String) {
    use std::os::unix::fs::PermissionsExt;
    let root = std::env::temp_dir().join(format!("npm-title-{}", uuid::Uuid::now_v7()));
    std::fs::create_dir_all(&root).unwrap();
    let node = root.join("node");
    std::fs::write(&node, "").unwrap();
    std::fs::set_permissions(&node, std::fs::Permissions::from_mode(0o755)).unwrap();
    (root, node.to_string_lossy().into_owned())
}

/// npm writes its title (`npm exec` and its positional args) over the argv of the process `npx`
/// runs as, so the server the harness started for `npx -y chrome-devtools-mcp@latest` reads
/// `npm exec chrome-devtools-mcp@latest` then empty words. Before, it was never the configured
/// server: it, the package's `node` and the headless Chrome under it kept every idle session with
/// that server up, refused `not_idle (process)` (a customer's 45 finished Chief helpers, about
/// 14 GB, for days).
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
    let title = |args: &[&str]| npx_title(&args.iter().map(|a| a.to_string()).collect::<Vec<_>>());
    assert_eq!(title(&["-y", "chrome-devtools-mcp@latest"]), "npm exec chrome-devtools-mcp@latest");
    assert_eq!(title(&["--yes", "pkg", "--headless", "-x"]), "npm exec pkg --headless -x");
    assert_eq!(title(&["-p", "pkg", "bin", "a"]), "npm exec bin a");
    assert_eq!(title(&["--package=pkg", "bin"]), "npm exec bin");
    assert_eq!(title(&["--yes", "--", "-pkg", "a"]), "npm exec -pkg a");
    assert_eq!(title(&["--yes", "node", "-e", "x"]), "npm exec node -e x");
}
