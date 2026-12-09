//! The mock cannot spend anyone's usage: no network code, no dependency that has any, and no read
//! of a credential. These read the crate's own source and manifest.

use std::path::Path;

fn sources() -> Vec<(String, String)> {
    let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
    let mut out = Vec::new();
    for entry in std::fs::read_dir(&dir).expect("src") {
        let path = entry.expect("entry").path();
        if path.extension().is_some_and(|e| e == "rs") {
            let name =
                path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
            out.push((name, std::fs::read_to_string(&path).expect("read")));
        }
    }
    out
}

#[test]
fn the_only_dependency_is_serde_json() {
    let manifest =
        std::fs::read_to_string(Path::new(env!("CARGO_MANIFEST_DIR")).join("Cargo.toml"))
            .expect("manifest");
    let deps = manifest
        .split("[dependencies]")
        .nth(1)
        .and_then(|s| s.split("\n[").next())
        .unwrap_or_default();
    let names: Vec<&str> = deps
        .lines()
        .map(str::trim)
        .filter(|l| !l.is_empty() && !l.starts_with('#'))
        .filter_map(|l| l.split(['=', '.']).next().map(str::trim))
        .collect();
    assert_eq!(names, ["serde_json"], "a dependency was added: {names:?}");
}

#[test]
fn no_network_or_process_code() {
    for (name, text) in sources() {
        for banned in
            ["std::net", "TcpStream", "UdpSocket", "UnixStream", "process::Command", "Command::new"]
        {
            // The shared server's Unix socket (`app-server --listen unix://PATH`) is opened in
            // listen.rs and nowhere else; the test below holds that file to listening.
            if name == "listen.rs" && banned == "UnixStream" {
                continue;
            }
            assert!(!text.contains(banned), "{name} uses {banned}");
        }
    }
}

/// The one socket the mock has is a Unix socket it listens on, at a path it is given: it never
/// connects to one, and no other source file names a socket type.
#[test]
fn the_only_socket_is_a_unix_socket_it_listens_on() {
    for (name, text) in sources() {
        for banned in ["connect(", "UnixDatagram", "SocketAddr", "ToSocketAddrs"] {
            assert!(!text.contains(banned), "{name} uses {banned}");
        }
        if name != "listen.rs" {
            assert!(!text.contains("UnixListener"), "{name} opens a socket");
        }
    }
    let listen =
        sources().into_iter().find(|(n, _)| n == "listen.rs").map(|(_, t)| t).unwrap_or_default();
    assert_eq!(listen.matches("UnixListener::bind(").count(), 1, "one listener");
}

#[test]
fn reads_no_credential_and_only_its_own_variables() {
    for (name, text) in sources() {
        for banned in [
            "OPENAI_API_KEY",
            "CODEX_API_KEY",
            "CODEX_HOME",
            "auth.json",
            "access.json",
            "Keychain",
            "HOME\"",
        ] {
            assert!(!text.contains(banned), "{name} names {banned}");
        }
        // Every env read goes through config.rs's VARS.
        if name != "config.rs" {
            assert!(!text.contains("env::var("), "{name} reads the environment outside config.rs");
        }
    }
    let config =
        sources().into_iter().find(|(n, _)| n == "config.rs").map(|(_, t)| t).unwrap_or_default();
    assert_eq!(
        config.matches("std::env::var(").count(),
        1,
        "config.rs reads one lookup, keyed by VARS"
    );
    for var in cmux_mock_codex::config::VARS {
        assert!(var.starts_with("CMUX_MOCK_CODEX_"), "{var}");
    }
}
