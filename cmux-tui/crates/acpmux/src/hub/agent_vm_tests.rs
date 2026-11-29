use super::{agent_vm_in, ssh_host};
use serde_json::json;

fn registry() -> serde_json::Value {
    json!({"machines": {
        "agent-lane-1": {"agent_vm": true, "aliases": ["lane-1"]},
        "caller-box": {"aliases": ["hb"]},
        "mini-3": {"agent_vm": false},
    }})
}

/// A start from another machine onto a lane VM its registry marks `agent_vm` asks for the VM
/// boundary (so the lane runs unsandboxed, the VM being the boundary); any other peer does not.
#[test]
fn only_a_registry_agent_vm_peer_is_held_at_the_vm_boundary() {
    let r = registry();
    assert!(agent_vm_in(&r, "agent-lane-1", "ssh://agent-lane-1"));
    assert!(agent_vm_in(&r, "lane-1", "ssh://cmux@agent-lane-1:22"), "an alias");
    assert!(agent_vm_in(&r, "Agent-Lane-1", "ssh://AGENT-LANE-1"), "case aside");
    assert!(!agent_vm_in(&r, "agent-lane-1", "ws://127.0.0.1:7777"), "a leased ws peer");
    assert!(!agent_vm_in(&r, "agent-lane-1", "wss://lane.example"), "not ssh");
    assert!(!agent_vm_in(&r, "agent-lane-1", "ssh://evil.example"), "dials elsewhere");
    assert!(
        !agent_vm_in(&r, "agent-lane-1", "ssh://agent-lane-1.evil.example"),
        "no short-name match on the host"
    );
    assert!(
        !agent_vm_in(&r, "agent-lane-1.evil", "ssh://agent-lane-1"),
        "no short-name match on the name"
    );
    assert!(!agent_vm_in(&r, "agent-lane-1", "ssh://caller-box"), "another machine");
    assert!(!agent_vm_in(&r, "caller-box", "ssh://caller-box"), "no agent_vm");
    assert!(!agent_vm_in(&r, "mini-3", "ssh://mini-3"), "agent_vm false");
    assert!(!agent_vm_in(&r, "stranger", "ssh://stranger"), "not in the registry");
    assert!(!agent_vm_in(&json!({}), "agent-lane-1", "ssh://agent-lane-1"));
}

#[test]
fn ssh_host_reads_the_dialed_host() {
    assert_eq!(ssh_host("ssh://a").as_deref(), Some("a"));
    assert_eq!(ssh_host("ssh://u@A:2222/x").as_deref(), Some("a"));
    assert_eq!(ssh_host("ssh://[::1]:22").as_deref(), Some("::1"));
    assert_eq!(ssh_host("wss://a"), None);
    assert_eq!(ssh_host("ssh://"), None);
}

/// [`RegistryNames`] answers as [`agent_vm_in`] does, the first machine in order winning a name
/// two of them list, case and spaces aside.
#[test]
fn indexed_names_answer_as_the_walk() {
    let mut r = registry();
    r["machines"]["zz-later"] = json!({"agent_vm": true, "aliases": ["LANE-1", "zz"]});
    r["origins"] = json!({"caller-box": {"hostnames": ["box.example"]}});
    let names = super::RegistryNames::new(&r);
    for (name, url) in [
        ("agent-lane-1", "ssh://agent-lane-1"),
        ("lane-1", "ssh://u@Agent-Lane-1:22"),
        ("lane-1", "ssh://zz"),
        ("zz", "ssh://zz-later"),
        ("caller-box", "ssh://box.example"),
        (" Agent-Lane-1 ", "ssh://lane-1"),
        ("mini-3", "ssh://mini-3"),
        ("nobody", "ssh://nobody"),
        ("agent-lane-1", "ws://agent-lane-1"),
    ] {
        assert_eq!(names.agent_vm(name, url), agent_vm_in(&r, name, url), "{name} {url}");
    }
}

/// Per-`peers`-call cost of the registry lookups every row makes (`Hub::peers`): the walk per
/// row (before) against the names indexed once (after), over a real registry and peer list.
/// `PEERS_BENCH_REGISTRY=machines/fleet-registry.json PEERS_BENCH_NAMES=names.txt
///  cargo test -p acpmux --release --lib peers_registry_cost -- --ignored --nocapture`
#[test]
#[ignore]
fn peers_registry_cost() {
    // The real files when given; else one the fleet's size (11-29: 191 machines, 106 aliases,
    // 293 `peers` rows).
    let (registry, names): (serde_json::Value, Vec<String>) =
        match (std::env::var("PEERS_BENCH_REGISTRY"), std::env::var("PEERS_BENCH_NAMES")) {
            (Ok(reg), Ok(names)) => (
                serde_json::from_slice(&std::fs::read(reg).unwrap()).unwrap(),
                std::fs::read_to_string(names).unwrap().lines().map(str::to_owned).collect(),
            ),
            _ => {
                let mut machines = serde_json::Map::new();
                for i in 0..191 {
                    let mut m = json!({"agent_vm": i % 2 == 0, "roles": ["lanes"]});
                    if i < 106 {
                        m["aliases"] = json!([format!("alias-{i}")]);
                    }
                    if i % 3 == 0 {
                        m["lanes"] = json!({"accept_new": i % 6 == 0});
                    }
                    machines.insert(format!("fs-agent-lane-{i}"), m);
                }
                let names =
                    (0..293)
                        .map(|i| {
                            if i < 191 { format!("fs-agent-lane-{i}") } else { format!("chat-{i}") }
                        })
                        .collect();
                (json!({"machines": machines}), names)
            }
        };
    let urls: Vec<String> = names.iter().map(|n| format!("ssh://{n}")).collect();
    let runs = 20;
    let time = |f: &mut dyn FnMut() -> Vec<serde_json::Value>| {
        let t = std::time::Instant::now();
        let mut out = Vec::new();
        for _ in 0..runs {
            out = f();
        }
        (t.elapsed().as_secs_f64() * 1000.0 / f64::from(runs), out)
    };
    let (before, walked) = time(&mut || {
        names
            .iter()
            .zip(&urls)
            .map(|(n, u)| {
                json!([
                    agent_vm_in(&registry, n, u),
                    crate::fleet_elastic::derive_with(Some(&registry), None, n)
                ])
            })
            .collect()
    });
    let (after, indexed) = time(&mut || {
        let index = super::RegistryNames::new(&registry);
        let mut rows: Vec<serde_json::Value> = names.iter().map(|n| json!({"name": n})).collect();
        crate::fleet_elastic::annotate_with(&mut rows, Some(&registry), None);
        names
            .iter()
            .zip(&urls)
            .zip(rows)
            .map(|((n, u), row)| json!([index.agent_vm(n, u), row.get("elastic")]))
            .collect()
    });
    assert_eq!(walked, indexed, "the index answers as the walk");
    eprintln!(
        "peers registry cost per call, {} rows: before {before:.2} ms, after {after:.3} ms",
        names.len()
    );
}
