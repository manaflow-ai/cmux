use super::super::joined::{self, Carrier, JoinedMachine};
use super::super::{Start, parse};

fn words(items: &[&str]) -> Vec<String> {
    items.iter().map(|s| (*s).to_owned()).collect()
}

fn start(items: &[&str]) -> Start {
    parse(&words(items), None).unwrap()
}

/// A joined or peer machine forwards `--effort` on start (both `session start` and `new --machine`
/// accept `--effort`), while still refusing `--mode` so remote starts stay in an asking mode.
#[test]
fn a_joined_machine_forwards_effort_and_refuses_mode() {
    let hub = JoinedMachine {
        id: None,
        name: "studio".into(),
        host: "studio".into(),
        carrier: Carrier::Hub,
    };
    assert_eq!(
        joined::start_words(
            &start(&[
                "--harness",
                "antigravity",
                "--model",
                "gemini-4-neon",
                "--effort",
                "high",
                "go",
            ]),
            &hub,
            "n",
        )
        .unwrap(),
        words(&[
            "session",
            "start",
            "n",
            "--machine",
            "studio",
            "-m",
            "antigravity/gemini-4-neon",
            "--effort",
            "high",
            "--json",
        ])
    );
    let peer = JoinedMachine { carrier: Carrier::Peer, ..hub.clone() };
    assert_eq!(
        joined::start_words(
            &start(&[
                "--harness",
                "antigravity",
                "--model",
                "gemini-4-neon",
                "--effort",
                "low",
                "go",
            ]),
            &peer,
            "n",
        )
        .unwrap(),
        words(&[
            "new",
            "--machine",
            "studio",
            "-n",
            "n",
            "-d",
            "-m",
            "antigravity/gemini-4-neon",
            "--effort",
            "low",
            "--json",
        ])
    );
    for machine in [&hub, &peer] {
        let error =
            joined::start_words(&start(&["--mode", "plan", "go"]), machine, "n").unwrap_err();
        assert!(error.0.contains("--mode"), "{}", error.0);
        assert!(error.0.contains("cmux agent session set"), "{}", error.0);
    }
}
