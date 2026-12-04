//! `tests/cases/path_policy.json` against the `path_check` op. The Swift test
//! AcpmuxPathPolicyParityTests runs the same cases against
//! AcpmuxPathPolicy.check on a real disk; here a small in-memory disk plays
//! the host's part (realpath, isDirectory, AgentHome.ensure).
//!
//! `$T` names the case's folder as the test spells it, `$R` its realpath:
//! `$T` is a link to `$R`, as a temporary folder under /var is a link into
//! /private/var on a Mac.

use cmux_agent_pane_policy::path_policy::call;
use serde_json::{Map, Value, json};
use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

const T: &str = "/vt/T";
const R: &str = "/vr/R";

fn subst(text: &str) -> String {
    text.replace("$T", T).replace("$R", R)
}

fn subst_value(value: &Value) -> Value {
    match value {
        Value::String(s) => Value::String(subst(s)),
        Value::Array(a) => Value::Array(a.iter().map(subst_value).collect()),
        Value::Object(o) => {
            Value::Object(o.iter().map(|(k, v)| (subst(k), subst_value(v))).collect())
        }
        other => other.clone(),
    }
}

#[derive(Default, Clone)]
struct Disk {
    dirs: BTreeSet<String>,
    files: BTreeSet<String>,
    links: BTreeMap<String, String>,
}

impl Disk {
    fn of(fs: &Value) -> Disk {
        let mut disk = Disk::default();
        for d in ["/", "/vt", "/vr", R] {
            disk.dirs.insert(d.to_owned());
        }
        disk.links.insert(T.to_owned(), R.to_owned());
        let list = |key: &str| -> Vec<String> {
            fs[key]
                .as_array()
                .map(|a| a.iter().filter_map(Value::as_str).map(subst).collect())
                .unwrap_or_default()
        };
        disk.dirs.extend(list("dirs"));
        disk.files.extend(list("files"));
        if let Some(links) = fs["links"].as_object() {
            for (from, to) in links {
                disk.links.insert(subst(from), subst(to.as_str().unwrap()));
            }
        }
        disk
    }

    /// realpath(3) with Swift's guard: a path that does not start with "/"
    /// as a grapheme, or holds NUL, has none.
    fn realpath(&self, path: &str) -> Option<String> {
        if !path.starts_with('/') || path.contains('\0') {
            return None;
        }
        // "/\u{301}" does not start with "/" to Swift's hasPrefix.
        if path.chars().nth(1).is_some_and(is_combining) {
            return None;
        }
        self.walk(path, 0)
    }

    fn walk(&self, path: &str, depth: usize) -> Option<String> {
        if depth > 16 {
            return None;
        }
        let mut now: Vec<String> = Vec::new();
        let parts: Vec<&str> = path.split('/').collect();
        for (i, part) in parts.iter().enumerate() {
            match *part {
                "" | "." => {}
                ".." => {
                    now.pop();
                }
                name => {
                    let candidate = format!(
                        "/{}",
                        now.iter().map(String::as_str).chain([name]).collect::<Vec<_>>().join("/")
                    );
                    if let Some(target) = self.links.get(&candidate) {
                        let rest = parts[i + 1..].join("/");
                        let next = if rest.is_empty() {
                            target.clone()
                        } else {
                            format!("{target}/{rest}")
                        };
                        return self.walk(&next, depth + 1);
                    }
                    if self.dirs.contains(&candidate) {
                        now.push(name.to_owned());
                    } else if self.files.contains(&candidate) {
                        if parts[i + 1..].iter().any(|p| !p.is_empty()) {
                            return None;
                        }
                        now.push(name.to_owned());
                    } else {
                        return None;
                    }
                }
            }
        }
        Some(format!("/{}", now.join("/")))
    }

    fn entry(&self, path: &str, agent_home_base: Option<&str>) -> Value {
        let canonical = self.realpath(path);
        let dir = canonical.as_ref().is_some_and(|c| self.dirs.contains(c));
        let in_agent_home = agent_home_base.is_some_and(|base| agent_home_contains(base, path));
        json!({"path": path, "canonical": canonical, "dir": dir, "in_agent_home": in_agent_home})
    }
}

/// AgentHome.contains: `path` with `.` and `..` resolved as text, by
/// components under `base`. No disk read.
fn agent_home_contains(base: &str, path: &str) -> bool {
    if !path.starts_with('/') {
        return false;
    }
    let mut parts: Vec<&str> = Vec::new();
    for part in path.split('/') {
        match part {
            "" | "." => {}
            ".." => {
                parts.pop();
            }
            name => parts.push(name),
        }
    }
    let root: Vec<&str> = base.split('/').filter(|p| !p.is_empty()).collect();
    parts.len() >= root.len() && root.iter().zip(&parts).all(|(a, b)| a == b)
}

fn is_combining(c: char) -> bool {
    ('\u{300}'..='\u{36f}').contains(&c)
}

/// AgentHome.isSafeID.
fn safe_id(id: &str) -> bool {
    (1..=128).contains(&id.len())
        && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

struct Run {
    reply: Value,
    rounds: usize,
}

fn run(case: &Value, fs: &Value) -> Run {
    let mut disk = Disk::of(fs);
    if let Some(extra) = case["extra_dirs"].as_array() {
        disk.dirs.extend(extra.iter().filter_map(Value::as_str).map(subst));
    }
    let frame = frame_text(case);
    let s = &case["scope"];
    let strings = |key: &str| subst_value(s.get(key).unwrap_or(&json!([])));
    let mut agent_home = Value::Null;
    let mut home_path: Option<String> = None;
    let mut home_base: Option<String> = None;
    let mut home_workspace = String::new();
    if let Some(home) = s.get("agent_home").and_then(Value::as_object) {
        let base = subst(home["base"].as_str().unwrap());
        let workspace = home["workspace"].as_str().unwrap();
        home_path = safe_id(workspace).then(|| format!("{base}/{workspace}"));
        agent_home = json!({"path": home_path, "workspace": workspace});
        home_base = Some(base);
        home_workspace = workspace.to_owned();
    }
    let base = home_base.as_deref();
    let scope = json!({
        "roots": strings("roots"),
        "gesture_roots": strings("gesture_roots"),
        "fill_cwd": s.get("fill_cwd").map(subst_value).unwrap_or(Value::Null),
        "agent_home": agent_home,
        "home": subst_value(&s["home"]),
        "granted": strings("granted"),
        "workspace_id": s.get("workspace_id").cloned().unwrap_or(Value::Null),
        "inherited_cwds": strings("inherited_cwds"),
    });
    let mut request = json!({"frame": frame, "scope": scope, "resolved": []});
    for rounds in 1..=6 {
        let reply = call(&request).expect("path_check answers a well-formed request");
        if let Some(paths) = reply.get("resolve").and_then(Value::as_array) {
            let resolved = request["resolved"].as_array_mut().unwrap();
            for p in paths {
                resolved.push(disk.entry(p.as_str().unwrap(), base));
            }
            continue;
        }
        if reply.get("ensure_agent_home").is_some() {
            // AgentHome.ensure: nil for an unsafe id, else the folder made
            // when it is its own realpath.
            // AgentHome.made's why when it makes none.
            let Some(path) = home_path.clone() else {
                request["ensured"] = Value::Null;
                request["unmade"] =
                    json!(format!("workspace id \"{home_workspace}\" names no safe folder"));
                continue;
            };
            disk.dirs.insert(path.clone());
            let real = disk.realpath(&path);
            if real.as_deref() == Some(path.as_str()) {
                request["ensured"] = json!(path);
            } else {
                request["ensured"] = Value::Null;
                let spelled = real.unwrap_or_else(|| "(unresolved)".to_owned());
                request["unmade"] = json!(format!("{path} is spelled {spelled} on disk"));
            }
            request["resolved"].as_array_mut().unwrap().push(disk.entry(&path, base));
            continue;
        }
        return Run { reply, rounds };
    }
    panic!("{}: no answer in 6 rounds", case["name"]);
}

fn frame_text(case: &Value) -> String {
    match case.get("frame_text") {
        Some(t) => subst(t.as_str().unwrap()),
        None => serde_json::to_string(&subst_value(&case["frame"])).unwrap(),
    }
}

#[test]
fn path_policy_cases() {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/cases/path_policy.json");
    let corpus: Value = serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
    let cases = corpus["cases"].as_array().unwrap();
    assert!(cases.len() >= 40, "path_policy.json holds {} cases", cases.len());
    let mut failures = Vec::new();
    for case in cases {
        let name = case["name"].as_str().unwrap();
        let expect = subst_value(&case["expect"]);
        let Run { reply, rounds } = run(case, &corpus["fs"]);
        let got = observed(case, &reply);
        let want = wanted(case, &expect);
        if got != want {
            failures.push(format!("{name} ({rounds} rounds)\n  got  {got}\n  want {want}"));
        }
    }
    assert!(
        failures.is_empty(),
        "{} of {} cases differ:\n{}",
        failures.len(),
        cases.len(),
        failures.join("\n")
    );
}

/// What the test compares: the frame the host would send (parsed) or the
/// refusal, the gesture roots used, the notes.
fn observed(case: &Value, reply: &Value) -> Value {
    let notes = reply.get("notes").cloned().unwrap_or(json!([]));
    if let Some(refusal) = reply.get("refusal") {
        return json!({"refusal": refusal, "notes": notes});
    }
    let frame = match reply["text"].as_str() {
        None => Value::String("unchanged".into()),
        Some(text) => serde_json::from_str(text)
            .unwrap_or_else(|_| panic!("{}: text is not JSON", case["name"])),
    };
    json!({"frame": frame, "used": reply["gesture_roots_used"], "notes": notes})
}

fn wanted(case: &Value, expect: &Value) -> Value {
    let notes = expect.get("notes").cloned().unwrap_or(json!([]));
    if let Some(refusal) = expect.get("refusal") {
        return json!({"refusal": refusal, "notes": notes});
    }
    let frame = if expect["unchanged"].as_bool() == Some(true) {
        Value::String("unchanged".into())
    } else {
        let mut frame: Map<String, Value> =
            subst_value(&case["frame"]).as_object().cloned().unwrap();
        frame.insert("params".into(), expect["params"].clone());
        Value::Object(frame)
    };
    json!({"frame": frame, "used": expect["used"], "notes": notes})
}

/// The in-memory disk is the one the cases mean: a link out of the root
/// leaves it, `..` climbs, a file ends a path.
#[test]
fn the_test_disk_resolves_as_realpath_would() {
    let corpus: Value = serde_json::from_str(
        &std::fs::read_to_string(
            Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/cases/path_policy.json"),
        )
        .unwrap(),
    )
    .unwrap();
    let disk = Disk::of(&corpus["fs"]);
    assert_eq!(disk.realpath(&subst("$T/root/escape")), Some(subst("$R/out")));
    assert_eq!(disk.realpath(&subst("$T/root/a/../a/./b")), Some(subst("$R/root/a/b")));
    assert_eq!(disk.realpath(&subst("$T/root/f.txt/x")), None);
    assert_eq!(disk.realpath(&subst("$T/root/gone")), None);
    assert_eq!(disk.realpath("/"), Some("/".into()));
    assert_eq!(disk.realpath(&subst("$T")), Some(R.into()));
    assert_eq!(disk.realpath("/\u{301}x"), None);
}
