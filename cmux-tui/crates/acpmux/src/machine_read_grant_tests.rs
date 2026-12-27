use super::*;
use serde_json::json;

struct Tree {
    _dir: tempfile::TempDir,
    home: PathBuf,
    granted: PathBuf,
    other: PathBuf,
}

/// home/{granted/{a.txt, sub/b.txt, out -> ../other}, other/secret.txt}
fn tree() -> Tree {
    let dir = tempfile::tempdir().unwrap();
    std::fs::create_dir_all(dir.path().join("home")).unwrap();
    let home = dir.path().join("home").canonicalize().unwrap();
    let granted = home.join("granted");
    let other = home.join("other");
    std::fs::create_dir_all(granted.join("sub")).unwrap();
    std::fs::create_dir_all(&other).unwrap();
    std::fs::write(granted.join("a.txt"), "a").unwrap();
    std::fs::write(granted.join("sub/b.txt"), "b").unwrap();
    std::fs::write(other.join("secret.txt"), "s").unwrap();
    #[cfg(unix)]
    std::os::unix::fs::symlink(&other, granted.join("out")).unwrap();
    Tree { _dir: dir, home, granted, other }
}

fn grants(t: &Tree, expires_at: Option<u64>) -> Vec<ReadGrant> {
    vec![grant("vm-1", &t.granted, &t.home, expires_at, "g1".into()).unwrap()]
}

fn read(path: &Path) -> Value {
    json!({"path": path.to_string_lossy()})
}

#[test]
fn a_granted_folder_reads_and_lists() {
    let t = tree();
    let g = grants(&t, None);
    let out = admit(&g, "vm-1", 0, "fs.read", &read(&t.granted.join("sub/b.txt"))).unwrap();
    assert_eq!(out["path"], t.granted.join("sub/b.txt").to_string_lossy().as_ref());
    assert!(admit(&g, "vm-1", 0, "fs.list", &read(&t.granted)).is_ok());
    let glob = json!({"root": t.granted.to_string_lossy(), "pattern": "**/*.txt"});
    assert!(admit(&g, "vm-1", 0, "fs.glob", &glob).is_ok());
}

#[test]
fn only_reads_are_covered() {
    let t = tree();
    let g = grants(&t, None);
    for action in ["fs.write", "fs.edit", "fs.patch", "exec", "nope"] {
        let (code, _) = admit(&g, "vm-1", 0, action, &read(&t.granted.join("a.txt"))).unwrap_err();
        assert_eq!(code, NOT_GRANTED, "{action}");
    }
}

#[test]
fn another_machine_or_folder_is_refused() {
    let t = tree();
    let g = grants(&t, None);
    assert!(admit(&g, "vm-2", 0, "fs.read", &read(&t.granted.join("a.txt"))).is_err());
    assert!(admit(&g, "vm-1", 0, "fs.read", &read(&t.other.join("secret.txt"))).is_err());
    assert!(admit(&[], "vm-1", 0, "fs.read", &read(&t.granted.join("a.txt"))).is_err());
}

#[test]
fn dot_dot_and_symlinks_cannot_leave_the_folder() {
    let t = tree();
    let g = grants(&t, None);
    let dotdot = t.granted.join("sub/../../other/secret.txt");
    assert!(admit(&g, "vm-1", 0, "fs.read", &read(&dotdot)).is_err());
    #[cfg(unix)]
    assert!(admit(&g, "vm-1", 0, "fs.read", &read(&t.granted.join("out/secret.txt"))).is_err());
    for pattern in ["../other/*", "/etc/*", "sub/../../*", "~/x"] {
        let glob = json!({"root": t.granted.to_string_lossy(), "pattern": pattern});
        assert!(admit(&g, "vm-1", 0, "fs.glob", &glob).is_err(), "{pattern}");
    }
    let grep = json!({"root": t.granted.to_string_lossy(), "pattern": "x", "glob": "../*"});
    assert!(admit(&g, "vm-1", 0, "fs.grep", &grep).is_err());
}

#[test]
fn a_relative_path_is_refused() {
    let t = tree();
    let g = grants(&t, None);
    assert!(admit(&g, "vm-1", 0, "fs.read", &json!({"path": "a.txt"})).is_err());
    assert!(admit(&g, "vm-1", 0, "fs.read", &json!({})).is_err());
}

/// #76637 replaced `out[key] = ...` (which panics on a non-object `Value`) with `.get()` and
/// `as_object_mut()`: params that are not an object, or lack the path field, are refused with
/// [`NOT_GRANTED`], never a panic; a good call keeps its other fields and gets the resolved path.
#[test]
fn non_object_or_missing_path_params_are_refused_not_a_panic() {
    let t = tree();
    let g = grants(&t, None);
    let path = t.granted.join("a.txt").to_string_lossy().into_owned();
    let shapes = [
        Value::Null,
        json!(true),
        json!(7),
        json!(path),
        json!([path]),
        json!([{"path": path}]),
        json!({}),
        json!({"root": path}),
        json!({"path": null}),
        json!({"path": 7}),
        json!({"path": [path]}),
        json!({"path": {"path": path}}),
    ];
    for &action in READ_ACTIONS {
        let key = path_key(action).unwrap();
        for params in &shapes {
            // `{"root": a.txt}` names the path a glob or grep reads: that one is a good call.
            if params.get(key).is_some_and(Value::is_string) {
                continue;
            }
            let got = admit(&g, "vm-1", 0, action, params);
            let (code, _) = got.unwrap_err();
            assert_eq!(code, NOT_GRANTED, "{action} {params}");
        }
    }

    let resolved = t.granted.join("sub/b.txt");
    let asked = t.granted.join("sub/../sub/b.txt");
    let params = json!({"path": asked.to_string_lossy(), "limit": 3});
    let out = admit(&g, "vm-1", 0, "fs.read", &params).unwrap();
    let fields = out.as_object().expect("admitted params are an object");
    assert_eq!(fields["path"], resolved.to_string_lossy().as_ref());
    assert_eq!(fields["limit"], 3);
    assert_eq!(fields.len(), 2);
    let glob = json!({"root": t.granted.to_string_lossy(), "pattern": "*.txt"});
    let out = admit(&g, "vm-1", 0, "fs.glob", &glob).unwrap();
    assert_eq!(out["root"], t.granted.to_string_lossy().as_ref());
    assert_eq!(out["pattern"], "*.txt");
}

/// The `as_object_mut()` refusal itself: params that are not an object are refused with
/// [`NOT_GRANTED`]. Indexing (`out[key] = ...`, before #76637) panics on every one of these, so
/// this test fails if the code goes back to it.
#[test]
fn with_resolved_path_refuses_params_that_are_not_an_object() {
    let resolved = Path::new("/granted/a.txt");
    let shapes = [json!(true), json!(7), json!("/granted/a.txt"), json!([]), json!([{"path": 1}])];
    for params in shapes {
        let call = || with_resolved_path("fs.read", &params, "path", resolved);
        let got = std::panic::catch_unwind(call)
            .unwrap_or_else(|_| panic!("{params} panicked instead of being refused"));
        let (code, message) = got.expect_err(&format!("{params} was admitted"));
        assert_eq!(code, NOT_GRANTED, "{params}");
        assert!(message.contains("fs.read params must be an object"), "{params}: {message}");
    }
    assert_eq!(
        with_resolved_path("fs.read", &Value::Null, "path", resolved).unwrap(),
        json!({"path": "/granted/a.txt"})
    );
    assert_eq!(
        with_resolved_path("fs.grep", &json!({"root": "x", "pattern": "p"}), "root", resolved)
            .unwrap(),
        json!({"root": "/granted/a.txt", "pattern": "p"})
    );
}

#[test]
fn an_expired_or_revoked_grant_stops_the_next_call() {
    let t = tree();
    let path = read(&t.granted.join("a.txt"));
    let g = grants(&t, Some(100));
    assert!(admit(&g, "vm-1", 99, "fs.read", &path).is_ok());
    assert!(admit(&g, "vm-1", 100, "fs.read", &path).is_err());
    assert!(any_live(&g, "vm-1", 99));
    assert!(!any_live(&g, "vm-1", 100));
    let mut g = grants(&t, None);
    assert!(revoke(&mut g, "g1"));
    assert!(!revoke(&mut g, "g1"));
    assert!(admit(&g, "vm-1", 0, "fs.read", &path).is_err());
}

#[test]
fn home_root_and_missing_folders_cannot_be_granted() {
    let t = tree();
    assert!(grant("vm-1", &t.home, &t.home, None, "x".into()).is_err());
    assert!(grant("vm-1", t.home.parent().unwrap(), &t.home, None, "x".into()).is_err());
    assert!(grant("vm-1", Path::new("/"), &t.home, None, "x".into()).is_err());
    assert!(grant("vm-1", &t.granted.join("a.txt"), &t.home, None, "x".into()).is_err());
    assert!(grant("vm-1", &t.granted.join("missing"), &t.home, None, "x".into()).is_err());
    assert!(grant("", &t.granted, &t.home, None, "x".into()).is_err());
}

#[test]
fn the_file_round_trips_and_a_bad_file_grants_nothing() {
    let t = tree();
    let file = t.home.join("read-grants.json");
    assert!(load(&file).is_empty());
    let g = grants(&t, Some(5));
    save_store(&file, &Store { grants: g.clone(), ..Store::default() }).unwrap();
    assert_eq!(load(&file), g);
    std::fs::write(&file, "{not json").unwrap();
    assert!(load(&file).is_empty());
}

fn read_ask(id: &str, machine: &str, folder: &Path, at: u64) -> Ask {
    Ask {
        id: id.into(),
        kind: AskKind::Read,
        machine: machine.into(),
        name: Some("cloud-1".into()),
        action: "fs.read".into(),
        folder: folder.to_owned(),
        paths: Vec::new(),
        argv: None,
        call: String::new(),
        at,
    }
}

fn owner_ask(id: &str, call: &str, at: u64) -> Ask {
    Ask {
        id: id.into(),
        kind: AskKind::Owner,
        machine: "vm-1".into(),
        name: None,
        action: "fs.read".into(),
        folder: "/h/.ssh/config".into(),
        paths: vec!["/h/.ssh/config".into()],
        argv: None,
        call: call.into(),
        at,
    }
}

#[test]
fn suggest_folder_names_the_nearest_folder_inside_home_only() {
    let t = tree();
    assert_eq!(suggest_folder(&t.granted.join("a.txt"), &t.home), Some(t.granted.clone()));
    assert_eq!(suggest_folder(&t.granted.join("sub"), &t.home), Some(t.granted.join("sub")));
    // A path not there yet asks for the folder that is.
    assert_eq!(suggest_folder(&t.granted.join("new/x.txt"), &t.home), Some(t.granted.clone()));
    // Through a link, the folder it resolves to.
    #[cfg(unix)]
    assert_eq!(suggest_folder(&t.granted.join("out/secret.txt"), &t.home), Some(t.other.clone()));
    // Never the home folder, what holds it, or the root.
    assert_eq!(suggest_folder(&t.home.join("top.txt"), &t.home), None);
    assert_eq!(suggest_folder(&t.home, &t.home), None);
    assert_eq!(suggest_folder(Path::new("/"), &t.home), None);
}

#[test]
fn asks_dedupe_cap_and_expire() {
    let t = tree();
    let mut store = Store::default();
    assert_eq!(store.ask(read_ask("a1", "vm-1", &t.granted, 10), 10), "a1");
    // The same machine and folder again moves its time; it is still one ask.
    assert_eq!(store.ask(read_ask("a2", "vm-1", &t.granted, 20), 20), "a1");
    assert_eq!(store.asks.len(), 1);
    assert_eq!(store.asks[0].at, 20);
    // Another machine's ask is its own.
    assert_eq!(store.ask(read_ask("a3", "vm-2", &t.granted, 30), 30), "a3");
    // Owner asks dedupe on their exact call.
    assert_eq!(store.ask(owner_ask("o1", "c1", 30), 30), "o1");
    assert_eq!(store.ask(owner_ask("o2", "c1", 31), 31), "o1");
    assert_eq!(store.ask(owner_ask("o3", "c2", 31), 31), "o3");
    assert_eq!(store.asks.len(), 4);
    // At most MAX_ASKS: the oldest go.
    for i in 0..MAX_ASKS as u64 {
        store.ask(read_ask(&format!("n{i}"), &format!("vm-n{i}"), &t.granted, 100 + i), 100 + i);
    }
    assert_eq!(store.asks.len(), MAX_ASKS);
    assert!(store.asks.iter().all(|a| a.id.starts_with('n')));
    // A day later none is pending.
    let later = 100 + ASK_TTL + MAX_ASKS as u64;
    assert_eq!(store.pending(later).count(), 0);
}

#[test]
fn allowing_a_read_ask_makes_its_grant_and_drops_the_asks_it_covers() {
    let t = tree();
    let mut store = Store::default();
    store.ask(read_ask("a1", "vm-1", &t.granted, 10), 10);
    store.ask(read_ask("a2", "vm-1", &t.granted.join("sub"), 11), 11);
    store.ask(read_ask("a3", "vm-2", &t.granted, 12), 12);
    let made = store.answer("a1", true, &t.home, 13, Some(99), "g1".into()).unwrap().unwrap();
    assert_eq!((made.machine.as_str(), &made.folder), ("vm-1", &t.granted));
    assert_eq!(made.name.as_deref(), Some("cloud-1"));
    assert_eq!(made.expires_at, Some(99));
    assert_eq!(store.grants, vec![made]);
    // vm-1's asks under the folder are gone; vm-2's stays.
    assert_eq!(store.asks.iter().map(|a| a.id.as_str()).collect::<Vec<_>>(), ["a3"]);
    // Not now drops it and grants nothing.
    assert_eq!(store.answer("a3", false, &t.home, 14, None, "g2".into()), Ok(None));
    assert!(store.asks.is_empty());
    assert_eq!(store.grants.len(), 1);
    // An unknown or answered id is refused.
    assert!(store.answer("a3", true, &t.home, 15, None, "g3".into()).is_err());
}

/// A card asked again for a scratch folder another of the person's machines already held: a read
/// under the granted folder, of a path not there yet, suggested that same folder, asked again,
/// and Allow granted it a second time.
#[test]
fn a_folder_already_granted_is_not_asked_or_granted_again() {
    let t = tree();
    let mut store = Store::default();
    store.ask(read_ask("a1", "vm-1", &t.granted, 10), 10);
    let made = store.answer("a1", true, &t.home, 11, None, "g1".into()).unwrap().unwrap();
    // The read that made the second card: a file not there yet, under the granted folder.
    let missing = t.granted.join("new/x.txt");
    assert!(admit(&store.grants, "vm-1", 12, "fs.read", &read(&missing)).is_err());
    let folder = suggest_folder(&missing, &t.home).unwrap();
    assert_eq!(folder, t.granted);
    // No card: the ask names the grant that covers it, and nothing is pending.
    assert_eq!(store.ask(read_ask("a2", "vm-1", &folder, 12), 12), made.id);
    assert_eq!(store.ask(read_ask("a3", "vm-1", &t.granted.join("sub"), 12), 12), made.id);
    assert!(store.asks.is_empty());
    // An ask made before the grant (two cards up at once): its Allow adds no second grant.
    store.asks.push(read_ask("a4", "vm-1", &t.granted, 13));
    assert_eq!(store.answer("a4", true, &t.home, 13, None, "g2".into()), Ok(Some(made.clone())));
    assert_eq!(store.grants, vec![made.clone()]);
    assert!(store.asks.is_empty());
    // Real consent stays: another machine, a folder outside the grant, or a grant that ended.
    assert_eq!(store.ask(read_ask("b1", "vm-2", &t.granted, 14), 14), "b1");
    assert_eq!(store.ask(read_ask("b2", "vm-1", &t.other, 14), 14), "b2");
    let mut ended = Store::default();
    ended.grants.push(grant("vm-1", &t.granted, &t.home, Some(20), "g3".into()).unwrap());
    assert_eq!(ended.ask(read_ask("b3", "vm-1", &t.granted, 20), 20), "b3");
}

#[test]
fn a_grant_is_added_again_only_when_it_lasts_longer() {
    let t = tree();
    let mut store = Store::default();
    let short = grant("vm-1", &t.granted, &t.home, Some(50), "g1".into()).unwrap();
    assert_eq!(store.add_grant(short.clone(), 10), short);
    // The same or a shorter one, or one for a folder inside it: the grant held.
    let same = grant("vm-1", &t.granted, &t.home, Some(40), "g2".into()).unwrap();
    assert_eq!(store.add_grant(same, 10), short);
    let inside = grant("vm-1", &t.granted.join("sub"), &t.home, Some(50), "g3".into()).unwrap();
    assert_eq!(store.add_grant(inside, 10), short);
    assert_eq!(store.grants.len(), 1);
    // One that lasts longer is the person widening it: added.
    let long = grant("vm-1", &t.granted, &t.home, None, "g4".into()).unwrap();
    assert_eq!(store.add_grant(long.clone(), 10), long);
    assert_eq!(store.grants.len(), 2);
    // Another machine's is its own.
    let other = grant("vm-2", &t.granted, &t.home, None, "g5".into()).unwrap();
    assert_eq!(store.add_grant(other.clone(), 10), other);
}

#[test]
fn an_allowed_owner_ask_lets_exactly_that_call_run_once_within_its_window() {
    let t = tree();
    let mut store = Store::default();
    store.ask(owner_ask("o1", "c1", 10), 10);
    assert!(!store.take_approval("vm-1", "c1", 10), "no approval before the answer");
    assert_eq!(store.answer("o1", true, &t.home, 20, None, "x".into()), Ok(None));
    assert!(store.grants.is_empty() && store.asks.is_empty());
    assert!(!store.take_approval("vm-2", "c1", 21), "another machine");
    assert!(!store.take_approval("vm-1", "c2", 21), "another call");
    assert!(store.take_approval("vm-1", "c1", 21));
    assert!(!store.take_approval("vm-1", "c1", 22), "once");
    // An approval not used within its window lapses.
    store.ask(owner_ask("o2", "c1", 30), 30);
    store.answer("o2", true, &t.home, 30, None, "x".into()).unwrap();
    assert!(!store.take_approval("vm-1", "c1", 30 + APPROVAL_TTL));
}

#[test]
fn revoke_drops_a_grant_or_an_ask_and_the_store_round_trips() {
    let t = tree();
    let file = t.home.join("read-grants.json");
    let mut store = Store { grants: grants(&t, None), ..Store::default() };
    store.ask(read_ask("a1", "vm-2", &t.granted, 10), 10);
    save_store(&file, &store).unwrap();
    assert_eq!(load_store(&file), store);
    assert!(store.revoke("a1"));
    assert!(store.revoke("g1"));
    assert!(!store.revoke("g1"));
    assert_eq!(store, Store::default());
    // An older file (grants only) still reads.
    std::fs::write(&file, r#"{"grants":[]}"#).unwrap();
    assert_eq!(load_store(&file), Store::default());
}

#[test]
fn call_digest_tells_calls_apart() {
    let a = call_digest("fs.read", &json!({"path": "/h/.ssh/config"}));
    assert_eq!(a, call_digest("fs.read", &json!({"path": "/h/.ssh/config"})));
    assert_ne!(a, call_digest("fs.read", &json!({"path": "/h/.ssh/known_hosts"})));
    assert_ne!(a, call_digest("fs.list", &json!({"path": "/h/.ssh/config"})));
}

#[test]
fn asked_path_is_the_absolute_path_a_read_names() {
    assert_eq!(asked_path("fs.read", &json!({"path": "/a/b"})), Some(PathBuf::from("/a/b")));
    assert_eq!(asked_path("fs.grep", &json!({"root": "/a"})), Some(PathBuf::from("/a")));
    assert_eq!(asked_path("fs.read", &json!({"path": "a/b"})), None);
    assert_eq!(asked_path("fs.write", &json!({"path": "/a/b"})), None);
}

/// Another computer's trust asks: one per folder, apart from the read asks (so neither fills the
/// other's room, and an acpmux from before them still reads the grants), shown with them.
#[test]
fn trust_asks_are_kept_apart_and_shown_with_the_others() {
    let t = tree();
    let mut store = Store::default();
    store.ask(read_ask("a1", "vm-1", &t.other, 10), 10);
    assert_eq!(store.ask_trust(&t.granted, "mac-a", 10, "t1".into()), TrustAsked::Waits);
    assert_eq!(store.ask_trust(&t.granted, "mac-a", 11, "t2".into()), TrustAsked::Waits);
    assert_eq!(store.trust_asks.len(), 1);
    assert!(store.trust_asked(&t.granted, 12) && !store.trust_asked(&t.other, 12));
    let shown = store.shown(12);
    assert_eq!(shown.iter().map(|a| a.id.as_str()).collect::<Vec<_>>(), ["a1", "t1"]);
    assert_eq!(serde_json::to_value(&shown[1]).unwrap()["kind"], "trust");
    // A flood of trust asks drops no read ask, and no question that waits already: the new one is refused. One
    // caller fills only its own places, so another computer can still ask.
    let mut i = 0;
    for caller in ["mac-a", "mac-b", "", "mac-c", "mac-d"] {
        let held = store.trust_asks.len();
        for _ in 0..2 * MAX_ASKS {
            i += 1;
            let folder = format!("/f/{i}");
            let _ = store.ask_trust(Path::new(&folder), caller, 20, format!("n{i}"));
        }
        let room = if caller == "mac-d" { 0 } else { MAX_ASKS_PER_CALLER };
        let own = store.trust_asks.iter().filter(|ask| ask.machine == caller).count();
        assert_eq!(own, room, "{caller:?} beside {held} others");
        // Its own question again, or another computer's for the same folder, still waits.
        assert_eq!(store.ask_trust(&t.granted, caller, 21, "again".into()), TrustAsked::Waits);
    }
    assert_eq!((store.asks.len(), store.trust_asks.len()), (1, MAX_ASKS));
    assert!(store.trust_asked(&t.granted, 60), "the oldest question went without an answer");
    // It makes no read grant, ends with its answer or a revoke, and expires.
    let mut store = Store::default();
    let _ = store.ask_trust(&t.granted, "mac-a", 10, "t1".into());
    assert!(!store.trust_asked(&t.granted, 10 + ASK_TTL));
    assert!(store.revoke("t1") && !store.trust_asked(&t.granted, 11));
    let _ = store.ask_trust(&t.granted, "mac-a", 10, "t2".into());
    assert_eq!(store.take_trust_ask("t2").unwrap().folder, t.granted);
    assert!(store.take_trust_ask("t2").is_none() && store.grants.is_empty());
}

/// Not Now holds for that folder, and a few of them for every folder, until the time is over.
#[test]
fn not_now_holds_for_a_while() {
    let mut store = Store::default();
    let ask = |store: &mut Store, name: &str, now: u64| {
        let _ = store.ask_trust(Path::new(name), "mac-a", now, format!("{name}@{now}"));
        store.trust_asked(Path::new(name), now)
    };
    assert!(ask(&mut store, "/a", 10));
    store.decline_trust("/a@10", 11);
    assert!(!ask(&mut store, "/a", 12), "asked again at once");
    assert!(ask(&mut store, "/b", 12), "one Not Now is about one folder");
    store.decline_trust("/b@12", 13);
    assert!(ask(&mut store, "/c", 14) && ask(&mut store, "/d", 14));
    store.decline_trust("/c@14", 15);
    assert!(!ask(&mut store, "/e", 16), "a caller that goes on asks no more");
    assert!(store.shown(16).is_empty(), "its other questions stay on the card");
    assert!(ask(&mut store, "/a", 16 + TRUST_QUIET));
}
