//! The memory mount against an in-process fake of the store (`/v1/memory`, the contract
//! helper A's cmux-platform route serves): path rules, the three-way merge, conflict names, and
//! two machines' engines syncing through one store.

use std::collections::BTreeMap;
use std::path::Path;
use std::sync::{Arc, Mutex};

use axum::Router;
use axum::body::Bytes;
use axum::extract::{Path as UrlPath, Query, State as AxState};
use axum::http::{HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::get;
use serde_json::json;

use super::client::{Client, Entry, Tree};
use super::engine::Engine;
use super::merge::{Merged, conflict_name, three_way};
use super::*;

// ---- pure rules ----

#[test]
fn canonical_project_is_the_same_on_a_mac_and_linux() {
    assert_eq!(
        canonical_project("-Users-leo-Projects-cmux", Path::new("/Users/leo")),
        "Projects-cmux"
    );
    assert_eq!(
        canonical_project("-home-cmux-Projects-cmux", Path::new("/home/cmux")),
        "Projects-cmux"
    );
    assert_eq!(canonical_project("-home-cmux", Path::new("/home/cmux")), "home");
    assert_eq!(canonical_project("-srv-data", Path::new("/home/cmux")), "srv-data");
    assert_eq!(claude_slugify("/Users/leo.li/Projects/x_y"), "-Users-leo-li-Projects-x-y");
}

#[test]
fn editor_and_hidden_files_are_skipped() {
    for skipped in
        ["a.md.swp", "notes~", ".#notes.md", ".DS_Store", "dir/.hidden/a.md", ".a.md.memtmp-1-2"]
    {
        assert!(skipped_name(skipped), "{skipped}");
    }
    for kept in ["MEMORY.md", "claude/Projects-cmux/feedback.md", "agent-memory/notes.jsonl"] {
        assert!(!skipped_name(kept), "{kept}");
    }
    assert!(engine::safe_rel("a/b.md"));
    for bad in ["../a", "a/../b", "/a", "a//b", ""] {
        assert!(!engine::safe_rel(bad), "{bad}");
    }
}

#[test]
fn three_way_merges_separate_edits_and_refuses_overlapping_ones() {
    let base = "one\ntwo\nthree\nfour\nfive\n";
    let ours = "ONE\ntwo\nthree\nfour\nfive\n";
    let theirs = "one\ntwo\nthree\nfour\nFIVE\n";
    assert_eq!(
        three_way("a.md", base.as_bytes(), ours.as_bytes(), theirs.as_bytes()),
        Merged::Clean(b"ONE\ntwo\nthree\nfour\nFIVE\n".to_vec())
    );
    assert_eq!(
        three_way(
            "a.md",
            base.as_bytes(),
            b"one\nX\nthree\nfour\nfive\n",
            b"one\nY\nthree\nfour\nfive\n"
        ),
        Merged::Conflict
    );
    // One side unchanged: the other side, whatever it is.
    assert_eq!(three_way("a.bin", b"\xff", b"\xff", b"\xfe"), Merged::Clean(b"\xfe".to_vec()));
    assert_eq!(three_way("a.bin", b"\xff", b"\xfd", b"\xfe"), Merged::Conflict);
}

#[test]
fn a_side_that_only_added_lines_the_other_has_takes_the_fuller_side() {
    let base = "---\nname: s\n---\n- 11-27 start\n";
    let ours = "---\nname: s\n---\n- 11-27 start\n- 11-28 01:00Z step\n";
    let theirs = "---\nname: s\n---\n- 11-27 start\n- 11-28 01:00Z step\n- 11-28 02:00Z next\n";
    assert_eq!(
        three_way("s-state.md", base.as_bytes(), ours.as_bytes(), theirs.as_bytes()),
        Merged::Clean(theirs.as_bytes().to_vec())
    );
    assert_eq!(
        three_way("s-state.md", base.as_bytes(), theirs.as_bytes(), ours.as_bytes()),
        Merged::Clean(theirs.as_bytes().to_vec())
    );
    // Ours removed a base line theirs kept: not a pure addition, so still a conflict.
    let ours_cut = "---\nname: s\n---\n- 11-28 01:00Z step\n";
    let theirs_more =
        "---\nname: s\n---\n- 11-27 start\n- 11-28 02:00Z next\n- 11-28 01:00Z step\n";
    assert_eq!(
        three_way("s-state.md", base.as_bytes(), ours_cut.as_bytes(), theirs_more.as_bytes()),
        Merged::Conflict
    );
    // Both added different lines at the same place: a conflict, as before.
    assert_eq!(
        three_way(
            "s-state.md",
            base.as_bytes(),
            format!("{base}- ours\n").as_bytes(),
            format!("{base}- theirs\n").as_bytes()
        ),
        Merged::Conflict
    );
}

#[test]
fn jsonl_merges_by_lines_keeping_both_sides_appends() {
    let base = "{\"a\":1}\n";
    let ours = "{\"a\":1}\n{\"b\":2}\n";
    let theirs = "{\"a\":1}\n{\"c\":3}\n";
    let Merged::Clean(out) =
        three_way("notes.jsonl", base.as_bytes(), ours.as_bytes(), theirs.as_bytes())
    else {
        panic!("jsonl always merges");
    };
    assert_eq!(String::from_utf8(out).unwrap(), "{\"a\":1}\n{\"c\":3}\n{\"b\":2}\n");
}

#[test]
fn conflict_names_stay_beside_the_file() {
    assert_eq!(conflict_name("notes/a.md", "lane-1", 17), "notes/a.conflict-lane-1-17.md");
    assert_eq!(conflict_name("MEMORY.md", "mac.local", 5), "MEMORY.conflict-mac_local-5.md");
    assert_eq!(conflict_name("README", "h/x", 5), "README.conflict-h_x-5");
}

// ---- the fake store ----

#[derive(Clone)]
struct Version {
    version: u64,
    bytes: Vec<u8>,
    deleted: bool,
    seq: u64,
    author: String,
}

#[derive(Default)]
struct Store {
    seq: u64,
    files: BTreeMap<(String, String), Vec<Version>>,
    puts: u64,
    /// 503s a file get answers before it serves the path (the store under load).
    unavailable: BTreeMap<String, u32>,
    /// Files served, one per path, by a get or inside a batch.
    gets: u64,
    /// Requests that read files: each get and each batch call.
    reads: u64,
    /// Answer batch with 404, as a store from before the batch route does.
    no_batch: bool,
    /// A batch's byte budget (the store's is 8 MiB); past it the rest comes back as `more`.
    batch_bytes: Option<usize>,
}

type Shared = Arc<Mutex<Store>>;

fn entry(path: &str, v: &Version) -> Entry {
    Entry {
        path: path.to_owned(),
        version: v.version,
        sha256: if v.deleted { String::new() } else { sha256_hex(&v.bytes) },
        size: v.bytes.len() as u64,
        mtime: None,
        deleted: v.deleted,
        seq: v.seq,
        author: Some(v.author.clone()),
    }
}

fn tree_since(store: &Store, scope: &str, since: u64) -> Tree {
    let entries = store
        .files
        .iter()
        .filter(|((s, _), _)| s == scope)
        .filter_map(|((_, path), versions)| versions.last().map(|v| entry(path, v)))
        .filter(|e| e.seq > since)
        .collect();
    Tree { seq: store.seq, entries }
}

async fn tree(
    AxState(store): AxState<Shared>,
    UrlPath(scope): UrlPath<String>,
    Query(q): Query<BTreeMap<String, String>>,
) -> Response {
    let since = q.get("since").and_then(|s| s.parse().ok()).unwrap_or(0);
    axum::Json(tree_since(&store.lock().unwrap(), &scope, since)).into_response()
}

async fn file_get(
    AxState(store): AxState<Shared>,
    UrlPath((scope, path)): UrlPath<(String, String)>,
) -> Response {
    let mut store = store.lock().unwrap();
    store.gets += 1;
    store.reads += 1;
    if let Some(left) = store.unavailable.get_mut(&path).filter(|left| **left > 0) {
        *left -= 1;
        return (
            StatusCode::SERVICE_UNAVAILABLE,
            axum::Json(json!({"code": "memory.unavailable"})),
        )
            .into_response();
    }
    match store.files.get(&(scope, path)).and_then(|v| v.last()) {
        Some(v) if !v.deleted => v.bytes.clone().into_response(),
        _ => {
            (StatusCode::NOT_FOUND, axum::Json(json!({"code": "memory.not_found"}))).into_response()
        }
    }
}

/// `POST .../batch {"paths": [...]}`: the files' rows with base64 bytes, the paths it has no
/// file for, and the paths past the byte budget as `more`. A path the store will not serve
/// fails the whole call with 503, as the store's own object does.
async fn batch(
    AxState(store): AxState<Shared>,
    UrlPath(scope): UrlPath<String>,
    axum::Json(body): axum::Json<serde_json::Value>,
) -> Response {
    use base64::Engine as _;
    let mut store = store.lock().unwrap();
    if store.no_batch {
        return (StatusCode::NOT_FOUND, axum::Json(json!({"code": "memory.not_found"})))
            .into_response();
    }
    store.reads += 1;
    let paths: Vec<String> = body["paths"]
        .as_array()
        .map(|a| a.iter().filter_map(|p| p.as_str().map(str::to_owned)).collect())
        .unwrap_or_default();
    for path in &paths {
        if let Some(left) = store.unavailable.get_mut(path).filter(|left| **left > 0) {
            *left -= 1;
            return (
                StatusCode::SERVICE_UNAVAILABLE,
                axum::Json(json!({"code": "memory.unavailable"})),
            )
                .into_response();
        }
    }
    let budget = store.batch_bytes.unwrap_or(8 << 20);
    let (mut files, mut missing, mut more, mut taken) = (Vec::new(), Vec::new(), Vec::new(), 0);
    for (i, path) in paths.iter().enumerate() {
        let Some(v) = store.files.get(&(scope.clone(), path.clone())).and_then(|v| v.last()) else {
            missing.push(path.clone());
            continue;
        };
        if v.deleted {
            missing.push(path.clone());
            continue;
        }
        if !files.is_empty() && taken + v.bytes.len() > budget {
            more = paths[i..].to_vec();
            break;
        }
        taken += v.bytes.len();
        let mut row = serde_json::to_value(entry(path, v)).unwrap();
        row["bytes"] = json!(base64::engine::general_purpose::STANDARD.encode(&v.bytes));
        files.push(row);
    }
    store.gets += files.len() as u64;
    axum::Json(json!({"files": files, "missing": missing, "more": more})).into_response()
}

fn write(
    store: &Shared,
    scope: String,
    path: String,
    headers: &HeaderMap,
    bytes: Option<Bytes>,
) -> Response {
    let mut store = store.lock().unwrap();
    let want: u64 = headers
        .get("If-Match-Version")
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.parse().ok())
        .unwrap_or(u64::MAX);
    let author =
        headers.get("X-Memory-Author").and_then(|v| v.to_str().ok()).unwrap_or("").to_owned();
    if let Some(bytes) = &bytes
        && bytes.windows(9).any(|w| w == b"refuse-me")
    {
        return (
            StatusCode::UNPROCESSABLE_ENTITY,
            axum::Json(json!({"code": "memory.secret_refused"})),
        )
            .into_response();
    }
    let key = (scope, path);
    let current = store.files.get(&key).and_then(|v| v.last()).cloned();
    let current_version = current.as_ref().map(|v| v.version).unwrap_or(0);
    // A tombstone's version must be named too (0 matches only "never existed").
    if want != current_version {
        let sha = current
            .as_ref()
            .filter(|v| !v.deleted)
            .map(|v| sha256_hex(&v.bytes))
            .unwrap_or_default();
        return (
            StatusCode::CONFLICT,
            axum::Json(json!({"code": "memory.conflict", "current": {"version": current_version, "sha256": sha}})),
        )
            .into_response();
    }
    store.seq += 1;
    store.puts += 1;
    let seq = store.seq;
    let version = current_version + 1;
    let deleted = bytes.is_none();
    store.files.entry(key).or_default().push(Version {
        version,
        bytes: bytes.map(|b| b.to_vec()).unwrap_or_default(),
        deleted,
        seq,
        author,
    });
    axum::Json(json!({"version": version, "seq": seq})).into_response()
}

async fn file_put(
    AxState(store): AxState<Shared>,
    UrlPath((scope, path)): UrlPath<(String, String)>,
    headers: HeaderMap,
    body: Bytes,
) -> Response {
    write(&store, scope, path, &headers, Some(body))
}

async fn file_delete(
    AxState(store): AxState<Shared>,
    UrlPath((scope, path)): UrlPath<(String, String)>,
    headers: HeaderMap,
) -> Response {
    write(&store, scope, path, &headers, None)
}

async fn history(
    AxState(store): AxState<Shared>,
    UrlPath((scope, path)): UrlPath<(String, String)>,
) -> Response {
    let store = store.lock().unwrap();
    let versions: Vec<Entry> = store
        .files
        .get(&(scope, path.clone()))
        .map(|v| v.iter().map(|v| entry(&path, v)).collect())
        .unwrap_or_default();
    axum::Json(json!({"versions": versions})).into_response()
}

async fn fake() -> (Client, Shared) {
    let _ = rustls::crypto::ring::default_provider().install_default();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let origin = format!("http://127.0.0.1:{}", listener.local_addr().unwrap().port());
    let store: Shared = Arc::default();
    let router = Router::new()
        .route("/v1/memory/{scope}/tree", get(tree))
        .route("/v1/memory/{scope}/watch", get(tree))
        .route("/v1/memory/{scope}/file/{*path}", get(file_get).put(file_put).delete(file_delete))
        .route("/v1/memory/{scope}/history/{*path}", get(history))
        .route("/v1/memory/{scope}/batch", axum::routing::post(batch))
        .with_state(store.clone());
    tokio::spawn(async move {
        let _ = axum::serve(listener, router).await;
    });
    (Client::new(origin, "cmm_test".into()).unwrap(), store)
}

fn machine(client: &Client, root: &Path, host: &str) -> Engine {
    Engine::new(client.clone(), Scope::Team, root, host.to_owned()).unwrap()
}

fn put_file(root: &Path, rel: &str, text: &str) {
    let path = scope_dir(root, Scope::Team).join(rel);
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(path, text).unwrap();
}

fn read(root: &Path, rel: &str) -> Option<String> {
    std::fs::read_to_string(scope_dir(root, Scope::Team).join(rel)).ok()
}

// ---- two machines through one store ----

#[tokio::test]
async fn a_note_written_on_one_machine_reaches_the_other() {
    let (client, store) = fake().await;
    let (a_root, b_root) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (mut a, mut b) =
        (machine(&client, a_root.path(), "a"), machine(&client, b_root.path(), "b"));

    put_file(a_root.path(), "notes/fleet.md", "hello\n");
    put_file(a_root.path(), "notes/fleet.md.swp", "editor junk");
    let report = a.pass().await.unwrap();
    assert_eq!(report.pushed, vec!["notes/fleet.md"]);
    b.pass().await.unwrap();
    assert_eq!(read(b_root.path(), "notes/fleet.md").as_deref(), Some("hello\n"));
    assert!(read(b_root.path(), "notes/fleet.md.swp").is_none());

    // A pass with nothing new publishes nothing (no echo of what it just pulled).
    let puts = store.lock().unwrap().puts;
    a.pass().await.unwrap();
    b.pass().await.unwrap();
    assert_eq!(store.lock().unwrap().puts, puts);
    assert!(a.pending().is_empty() && b.pending().is_empty());

    // An edit there comes back here; a delete there removes it here.
    put_file(b_root.path(), "notes/fleet.md", "hello again\n");
    b.pass().await.unwrap();
    a.pass().await.unwrap();
    assert_eq!(read(a_root.path(), "notes/fleet.md").as_deref(), Some("hello again\n"));
    std::fs::remove_file(scope_dir(a_root.path(), Scope::Team).join("notes/fleet.md")).unwrap();
    assert_eq!(a.pass().await.unwrap().deleted, vec!["notes/fleet.md"]);
    b.pass().await.unwrap();
    assert!(read(b_root.path(), "notes/fleet.md").is_none());

    // No temps left behind.
    for root in [a_root.path(), b_root.path()] {
        let names: Vec<_> = std::fs::read_dir(scope_dir(root, Scope::Team).join("notes"))
            .unwrap()
            .flatten()
            .map(|e| e.file_name().to_string_lossy().into_owned())
            .filter(|n| n.contains("memtmp"))
            .collect();
        assert!(names.is_empty(), "{names:?}");
    }
}

#[tokio::test]
async fn edits_to_different_lines_on_two_machines_merge() {
    let (client, _store) = fake().await;
    let (a_root, b_root) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (mut a, mut b) =
        (machine(&client, a_root.path(), "a"), machine(&client, b_root.path(), "b"));
    put_file(a_root.path(), "m.md", "one\ntwo\nthree\nfour\nfive\n");
    a.pass().await.unwrap();
    b.pass().await.unwrap();

    put_file(a_root.path(), "m.md", "ONE\ntwo\nthree\nfour\nfive\n");
    put_file(b_root.path(), "m.md", "one\ntwo\nthree\nfour\nFIVE\n");
    a.pass().await.unwrap();
    let report = b.pass().await.unwrap(); // 409, pulls, merges, publishes the merge
    assert_eq!(report.merged, vec!["m.md"]);
    a.pass().await.unwrap();
    let want = "ONE\ntwo\nthree\nfour\nFIVE\n";
    assert_eq!(read(a_root.path(), "m.md").as_deref(), Some(want));
    assert_eq!(read(b_root.path(), "m.md").as_deref(), Some(want));
    assert!(a.pending().is_empty() && b.pending().is_empty());
}

#[tokio::test]
async fn overlapping_edits_keep_both_sides_and_publish_both() {
    let (client, store) = fake().await;
    let (a_root, b_root) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (mut a, mut b) =
        (machine(&client, a_root.path(), "a"), machine(&client, b_root.path(), "b"));
    put_file(a_root.path(), "m.md", "one\ntwo\nthree\n");
    a.pass().await.unwrap();
    b.pass().await.unwrap();

    put_file(a_root.path(), "m.md", "one\nFROM A\nthree\n");
    put_file(b_root.path(), "m.md", "one\nFROM B\nthree\n");
    a.pass().await.unwrap();
    let report = b.pass().await.unwrap();
    assert_eq!(report.conflicts.len(), 1);
    let side = &report.conflicts[0];
    assert!(side.starts_with("m.conflict-b-") && side.ends_with(".md"), "{side}");
    // Theirs keeps the name; ours is beside it; both are in the store.
    assert_eq!(read(b_root.path(), "m.md").as_deref(), Some("one\nFROM A\nthree\n"));
    assert_eq!(read(b_root.path(), side).as_deref(), Some("one\nFROM B\nthree\n"));
    a.pass().await.unwrap();
    assert_eq!(read(a_root.path(), side).as_deref(), Some("one\nFROM B\nthree\n"));
    assert!(store.lock().unwrap().files.contains_key(&("team".to_owned(), side.clone())));
}

#[tokio::test]
async fn a_conflict_on_a_generated_index_makes_no_side_copy() {
    let (client, _store) = fake().await;
    let (a_root, b_root) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (mut a, mut b) =
        (machine(&client, a_root.path(), "a"), machine(&client, b_root.path(), "b"));
    for rel in ["MEMORY.md", "INDEX-all.md"] {
        put_file(
            a_root.path(),
            rel,
            "one
two
three
",
        );
    }
    a.pass().await.unwrap();
    b.pass().await.unwrap();
    for rel in ["MEMORY.md", "INDEX-all.md"] {
        put_file(
            a_root.path(),
            rel,
            "one
FROM A
three
",
        );
        put_file(
            b_root.path(),
            rel,
            "one
FROM B
three
",
        );
    }
    a.pass().await.unwrap();
    let report = b.pass().await.unwrap();
    assert!(report.conflicts.is_empty(), "{:?}", report.conflicts);
    assert_eq!(
        read(b_root.path(), "MEMORY.md").as_deref(),
        Some(
            "one
FROM A
three
"
        )
    );
    let names: Vec<_> = std::fs::read_dir(b_root.path())
        .unwrap()
        .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
        .filter(|n| n.contains("conflict"))
        .collect();
    assert!(names.is_empty(), "{names:?}");
}

#[tokio::test]
async fn a_change_here_survives_a_delete_there() {
    let (client, _store) = fake().await;
    let (a_root, b_root) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (mut a, mut b) =
        (machine(&client, a_root.path(), "a"), machine(&client, b_root.path(), "b"));
    put_file(a_root.path(), "m.md", "v1\n");
    a.pass().await.unwrap();
    b.pass().await.unwrap();
    std::fs::remove_file(scope_dir(a_root.path(), Scope::Team).join("m.md")).unwrap();
    a.pass().await.unwrap();
    put_file(b_root.path(), "m.md", "v2 from b\n");
    b.pass().await.unwrap();
    assert_eq!(read(b_root.path(), "m.md").as_deref(), Some("v2 from b\n"));
    a.pass().await.unwrap();
    assert_eq!(read(a_root.path(), "m.md").as_deref(), Some("v2 from b\n"));
}

#[tokio::test]
async fn refused_files_stay_local_until_they_change() {
    let (client, store) = fake().await;
    let root = tempfile::tempdir().unwrap();
    let mut a = machine(&client, root.path(), "a");
    put_file(root.path(), "s.md", "please refuse-me\n");
    let report = a.pass().await.unwrap();
    assert_eq!(report.refused, vec!["s.md"]);
    assert_eq!(a.state.refused["s.md"].reason, "memory.secret_refused");
    let report = a.pass().await.unwrap();
    assert!(report.refused.is_empty() && report.pushed.is_empty(), "not retried while unchanged");
    put_file(root.path(), "s.md", "fine now\n");
    assert_eq!(a.pass().await.unwrap().pushed, vec!["s.md"]);
    assert!(a.state.refused.is_empty());
    assert_eq!(store.lock().unwrap().puts, 1);
}

#[tokio::test]
async fn one_sync_per_scope_and_state_survives_a_restart() {
    let (client, _store) = fake().await;
    let root = tempfile::tempdir().unwrap();
    let mut a = machine(&client, root.path(), "a");
    assert!(Engine::new(client.clone(), Scope::Team, root.path(), "a".into()).is_err());
    put_file(root.path(), "x.md", "x\n");
    a.pass().await.unwrap();
    let seq = a.state.last_seq;
    drop(a);
    let again = machine(&client, root.path(), "a");
    assert_eq!(again.state.last_seq, seq);
    assert!(again.pending().is_empty());
    let history = client.history(Scope::Team, "x.md").await.unwrap();
    assert_eq!(history["versions"].as_array().unwrap().len(), 1);
}

#[tokio::test]
async fn link_merges_the_old_folder_then_symlinks_it() {
    let home = tempfile::tempdir().unwrap();
    let mount = tempfile::tempdir().unwrap();
    let private = mount.path().join("private");
    let slug = claude_slugify(&home.path().join("Projects/cmux").to_string_lossy());
    let old = home.path().join(".claude/projects").join(&slug).join("memory");
    std::fs::create_dir_all(&old).unwrap();
    std::fs::write(old.join("MEMORY.md"), "mine\n").unwrap();
    std::fs::create_dir_all(private.join("claude/Projects-cmux")).unwrap();
    std::fs::write(private.join("claude/Projects-cmux/other.md"), "from the fleet\n").unwrap();

    let links = link::plan(link::Harness::Claude, home.path(), &private).unwrap();
    assert_eq!(links.len(), 1);
    assert_eq!(links[0].rel, "claude/Projects-cmux");
    assert_eq!(links[0].files, vec!["MEMORY.md"]);
    assert!(old.join("MEMORY.md").exists(), "a dry run changes nothing");

    let applied = link::apply(&links, None, "a").await.unwrap();
    let kept = applied[0].kept.clone().unwrap();
    assert_eq!(std::fs::read_link(&old).unwrap(), private.join("claude/Projects-cmux"));
    assert_eq!(std::fs::read_to_string(old.join("MEMORY.md")).unwrap(), "mine\n");
    assert_eq!(std::fs::read_to_string(old.join("other.md")).unwrap(), "from the fleet\n");
    assert_eq!(std::fs::read_to_string(kept.join("MEMORY.md")).unwrap(), "mine\n");
    // Linked now: a second plan says so and apply leaves it.
    let again = link::plan(link::Harness::Claude, home.path(), &private).unwrap();
    assert!(again[0].linked);
}

/// The daemon runs a pass per change, here or on any machine: one with nothing new here must
/// not read and hash the whole folder, nor rewrite `state.json` (thousands of notes made each
/// pass cost a core on a maintainer's Mac).
#[tokio::test]
async fn an_idle_pass_reads_no_file_and_writes_no_state() {
    let (client, store) = fake().await;
    let (a_root, b_root) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (mut a, mut b) =
        (machine(&client, a_root.path(), "a"), machine(&client, b_root.path(), "b"));
    for n in 0..200 {
        let rel = format!("notes/n{n}.md");
        put_file(a_root.path(), &rel, &format!("note {n}\n"));
        age(a_root.path(), &rel);
    }
    assert_eq!(a.pass().await.unwrap().pushed.len(), 200);
    assert_eq!(a.hashed_reads, 200);
    a.pass().await.unwrap(); // takes in the store's echo of our own puts (`last_seq` moves)
    assert_eq!(a.hashed_reads, 200);
    // A pass appends its change to `state.log` and writes `state.json` only to compact (#65315),
    // so the bytes the engine wrote to either say whether a pass saved anything.
    let written = a.state_bytes_written;
    assert!(written > 0, "the first passes saved their state");

    // Nothing new: no file read, no state written.
    assert_eq!(a.pass().await.unwrap(), engine::Report::default());
    assert_eq!(a.hashed_reads, 200);
    assert_eq!(a.state_bytes_written, written);

    // A same-length edit with an old mtime is still seen (ctime moved).
    put_file(a_root.path(), "notes/n7.md", "NOTE 7\n");
    age(a_root.path(), "notes/n7.md");
    assert_eq!(a.pass().await.unwrap().pushed, vec!["notes/n7.md"]);
    assert_eq!(a.hashed_reads, 201);

    // A note from another machine is pulled without rereading the rest.
    b.pass().await.unwrap();
    put_file(b_root.path(), "notes/n3.md", "from b\n");
    b.pass().await.unwrap();
    let puts = store.lock().unwrap().puts;
    assert_eq!(a.pass().await.unwrap().pulled, vec!["notes/n3.md"]);
    assert!(a.hashed_reads <= 202, "{}", a.hashed_reads);
    assert_eq!(read(a_root.path(), "notes/n3.md").as_deref(), Some("from b\n"));
    assert_eq!(store.lock().unwrap().puts, puts, "no echo");
    assert!(a.pending().is_empty());
}

/// An mtime an hour back, so the file is past the racy window a stamp waits out.
/// A pull per remote change on a folder of hundreds of notes appends what moved to
/// `state.log`, not the whole `files` map to `state.json` (two megabytes rewritten about once a
/// second on a fleet host's private scope); a restart reads back the same state.
#[tokio::test]
async fn pulls_append_their_change_not_the_whole_state() {
    let (client, _store) = fake().await;
    let (a_root, b_root) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (mut a, mut b) =
        (machine(&client, a_root.path(), "a"), machine(&client, b_root.path(), "b"));
    for n in 0..500 {
        let rel = format!("notes/a-long-enough-note-name-{n}.md");
        put_file(a_root.path(), &rel, &format!("note {n}\n"));
        age(a_root.path(), &rel);
    }
    a.pass().await.unwrap();
    a.pass().await.unwrap();
    b.pass().await.unwrap();
    let snapshot = serde_json::to_vec(&a.state).unwrap().len() as u64;
    assert!(snapshot > 50_000, "{snapshot}");

    let before = a.state_bytes_written;
    let pulls = 20u64;
    for n in 0..pulls {
        put_file(b_root.path(), &format!("notes/from-b-{n}.md"), &format!("b {n}\n"));
        b.pass().await.unwrap();
        let pulled = a.pass_changed(paths(&[])).await.unwrap().pulled;
        assert_eq!(pulled, vec![format!("notes/from-b-{n}.md")]);
    }
    let written = a.state_bytes_written - before;
    // Each pull used to write the whole snapshot: `pulls * snapshot` bytes (over 1 MB here).
    assert!(written < snapshot / 4, "{written} bytes for {pulls} pulls; snapshot {snapshot}");

    let state = a.state.clone();
    drop(a);
    let again = machine(&client, a_root.path(), "a");
    assert_eq!(again.state, state);
    assert_eq!(again.state.files.len(), 520);
}

/// A torn last log line (a crash mid-append) is ignored, and the next save starts a snapshot
/// instead of gluing a line onto it.
#[tokio::test]
async fn a_torn_log_tail_is_ignored_and_compacted() {
    let (client, _store) = fake().await;
    let root = tempfile::tempdir().unwrap();
    let mut a = machine(&client, root.path(), "a");
    put_file(root.path(), "notes/one.md", "one\n");
    a.pass().await.unwrap();
    put_file(root.path(), "notes/two.md", "two\n");
    a.pass().await.unwrap();
    let state = a.state.clone();
    drop(a);
    let log = state_dir(root.path(), Scope::Team).join("state.log");
    let mut bytes = std::fs::read(&log).unwrap();
    bytes.extend_from_slice(b"{\"epoch\":");
    std::fs::write(&log, &bytes).unwrap();

    let mut a = machine(&client, root.path(), "a");
    assert_eq!(a.state, state);
    put_file(root.path(), "notes/three.md", "three\n");
    a.pass().await.unwrap();
    assert_eq!(std::fs::read(&log).unwrap(), b"", "compacted into a new snapshot");
    let state = a.state.clone();
    drop(a);
    assert_eq!(machine(&client, root.path(), "a").state, state);
}

fn age(root: &Path, rel: &str) {
    let hour_ago = std::time::SystemTime::now() - std::time::Duration::from_secs(3600);
    let path = scope_dir(root, Scope::Team).join(rel);
    std::fs::File::options().write(true).open(path).unwrap().set_modified(hour_ago).unwrap();
}

/// `cargo test -p acpmux --lib idle_pass_cost -- --ignored --nocapture`: the CPU of the passes a
/// daemon runs on a lane host's folder (6,000 notes, 32 MB) when only other machines write.
#[tokio::test]
#[ignore]
async fn idle_pass_cost() {
    let (client, _store) = fake().await;
    let root = tempfile::tempdir().unwrap();
    let mut a = machine(&client, root.path(), "a");
    let body = "x".repeat(5_400);
    for n in 0..6_000 {
        let rel = format!("claude/p{}/n{n}.md", n % 60);
        put_file(root.path(), &rel, &format!("{n}\n{body}"));
        age(root.path(), &rel);
    }
    a.pass().await.unwrap();
    a.pass().await.unwrap(); // the store's echo of our own puts
    let (ticks, started) = (cpu_ticks(), std::time::Instant::now());
    const PASSES: u64 = 30;
    for _ in 0..PASSES {
        a.pass().await.unwrap();
    }
    let ms = started.elapsed().as_millis() as u64 / PASSES;
    let cpu_ms = (cpu_ticks() - ticks) * 10 / PASSES;
    eprintln!("idle_pass_cost: {ms} ms wall, {cpu_ms} ms cpu per pass over 6000 files");
}

/// This process's user + system CPU in clock ticks (Linux; 0 elsewhere).
fn cpu_ticks() -> u64 {
    let Ok(stat) = std::fs::read_to_string("/proc/self/stat") else { return 0 };
    let tail = stat.rsplit(')').next().unwrap_or_default();
    tail.split_whitespace().skip(11).take(2).filter_map(|v| v.parse::<u64>().ok()).sum()
}

// ---- passes that do not walk the folder ----

fn paths(list: &[&str]) -> std::collections::BTreeSet<String> {
    list.iter().map(|p| (*p).to_owned()).collect()
}

/// A remote edit somewhere in the fleet wakes every daemon; its pass pulls without walking the
/// folder. Before: each wake was a full pass, one `lstat` per file (9,592 on a lane host,
/// about one wake a second).
#[tokio::test]
async fn remote_changes_pull_without_walking_the_folder() {
    let (client, store) = fake().await;
    let (a_root, b_root) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (mut a, mut b) =
        (machine(&client, a_root.path(), "a"), machine(&client, b_root.path(), "b"));
    const FILES: usize = 300;
    for n in 0..FILES {
        put_file(a_root.path(), &format!("notes/n{n}.md"), &format!("note {n}\n"));
    }
    a.pass().await.unwrap();
    b.pass().await.unwrap();
    assert_eq!((a.scans, b.scans), (1, 1));
    let hashed = a.hashed_reads;

    const REMOTE_EDITS: usize = 20;
    for n in 0..REMOTE_EDITS {
        put_file(b_root.path(), &format!("notes/n{n}.md"), &format!("edited on b {n}\n"));
        b.pass_changed(paths(&[&format!("notes/n{n}.md")])).await.unwrap();
        let report = a.pass_changed(Default::default()).await.unwrap();
        assert_eq!(report.pulled, vec![format!("notes/n{n}.md")]);
    }
    assert_eq!(a.scans, 1, "remote-only passes walk nothing");
    assert_eq!(b.scans, 1, "a pass over named paths walks nothing");
    assert_eq!(a.hashed_reads, hashed, "and read no local file to publish");
    assert_eq!(read(a_root.path(), "notes/n7.md").as_deref(), Some("edited on b 7\n"));
    let puts = store.lock().unwrap().puts;
    assert_eq!(a.pass().await.unwrap(), Default::default(), "the backstop pass finds nothing");
    assert_eq!(store.lock().unwrap().puts, puts, "no echo");
    assert!(a.pending().is_empty());
    eprintln!(
        "remote_changes_pull_without_walking_the_folder: {REMOTE_EDITS} remote edits over \
         {FILES} files: 0 folder walks (0 lstat); a full pass per wake was {REMOTE_EDITS} walks \
         ({} lstat)",
        REMOTE_EDITS * FILES
    );
}

/// A local edit the watcher named is published (and a named path gone here is deleted, with
/// every agreed file under a removed folder), still without walking the folder.
#[tokio::test]
async fn named_local_changes_publish_and_delete_without_walking() {
    let (client, _store) = fake().await;
    let (a_root, b_root) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (mut a, mut b) =
        (machine(&client, a_root.path(), "a"), machine(&client, b_root.path(), "b"));
    put_file(a_root.path(), "notes/keep.md", "keep\n");
    put_file(a_root.path(), "old/x.md", "x\n");
    put_file(a_root.path(), "old/y.md", "y\n");
    a.pass().await.unwrap();
    b.pass().await.unwrap();

    put_file(a_root.path(), "notes/keep.md", "keep, edited\n");
    put_file(a_root.path(), "notes/new.md", "new\n");
    let report = a.pass_changed(paths(&["notes/keep.md", "notes/new.md"])).await.unwrap();
    assert_eq!(report.pushed, vec!["notes/keep.md", "notes/new.md"]);

    std::fs::remove_dir_all(scope_dir(a_root.path(), Scope::Team).join("old")).unwrap();
    let report = a.pass_changed(paths(&["old"])).await.unwrap();
    assert_eq!(report.deleted, vec!["old/x.md", "old/y.md"]);
    assert_eq!(a.scans, 1);

    b.pass_changed(Default::default()).await.unwrap();
    assert_eq!(read(b_root.path(), "notes/keep.md").as_deref(), Some("keep, edited\n"));
    assert_eq!(read(b_root.path(), "notes/new.md").as_deref(), Some("new\n"));
    assert!(read(b_root.path(), "old/x.md").is_none());
    assert!(a.pending().is_empty());

    // A named folder that exists has files nobody named: the full push walks it.
    put_file(a_root.path(), "fresh/z.md", "z\n");
    let report = a.pass_changed(paths(&["fresh"])).await.unwrap();
    assert_eq!(report.pushed, vec!["fresh/z.md"]);
    assert_eq!(a.scans, 2);
}

/// A merge a remote-only pass made is published by that same pass, not left for the backstop.
#[tokio::test]
async fn a_merge_from_a_remote_pass_is_published_by_it() {
    let (client, _store) = fake().await;
    let (a_root, b_root) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (mut a, mut b) =
        (machine(&client, a_root.path(), "a"), machine(&client, b_root.path(), "b"));
    put_file(a_root.path(), "n.md", "one\ntwo\nthree\nfour\nfive\n");
    a.pass().await.unwrap();
    b.pass().await.unwrap();
    put_file(a_root.path(), "n.md", "ONE\ntwo\nthree\nfour\nfive\n");
    put_file(b_root.path(), "n.md", "one\ntwo\nthree\nfour\nFIVE\n");
    b.pass_changed(paths(&["n.md"])).await.unwrap();
    // a's edit is not named (its watcher event is still in flight): the pull merges it.
    let report = a.pass_changed(Default::default()).await.unwrap();
    assert_eq!(report.merged, vec!["n.md"]);
    assert_eq!(report.pushed, vec!["n.md"]);
    b.pass_changed(Default::default()).await.unwrap();
    assert_eq!(read(b_root.path(), "n.md").as_deref(), Some("ONE\ntwo\nthree\nfour\nFIVE\n"));
    assert_eq!((a.scans, b.scans), (1, 1));
}

#[test]
fn watcher_events_name_folder_relative_paths_or_ask_for_a_full_pass() {
    use super::engine::{Change, change_of};
    use notify::event::{CreateKind, Flag, ModifyKind};
    use notify::{Event, EventKind};
    let root = Path::new("/m/team");
    let ev = |kind, paths: &[&str]| {
        let mut e = Event::new(kind);
        for p in paths {
            e = e.add_path(root.join(p));
        }
        e
    };
    assert_eq!(
        change_of(root, &ev(EventKind::Create(CreateKind::File), &["a/b.md", ".a.md.memtmp-1"])),
        Some(Change::Paths(vec!["a/b.md".into()]))
    );
    assert_eq!(change_of(root, &ev(EventKind::Modify(ModifyKind::Any), &["x.swp"])), None);
    assert_eq!(
        change_of(root, &ev(EventKind::Access(notify::event::AccessKind::Any), &["a.md"])),
        None
    );
    assert_eq!(
        change_of(root, &Event::new(EventKind::Other).set_flag(Flag::Rescan)),
        Some(Change::Rescan)
    );
    assert_eq!(
        change_of(
            root,
            &Event::new(EventKind::Modify(ModifyKind::Any)).add_path(root.to_path_buf())
        ),
        Some(Change::Rescan)
    );
}

// ---- a new host's first pull ----

#[tokio::test]
async fn a_first_pull_of_many_files_rides_out_503s_and_resumes_where_it_stopped() {
    let (client, store) = fake().await;
    let (a_root, b_root) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let mut a = machine(&client, a_root.path(), "a");
    for i in 0..600 {
        put_file(a_root.path(), &format!("notes/n{i:03}.md"), &format!("note {i}\n"));
    }
    a.pass().await.unwrap();

    // A store that answers 503 twice on one file: retried, the pull completes.
    store.lock().unwrap().unavailable.insert("notes/n010.md".into(), 2);
    let mut b = machine(&client, b_root.path(), "b");
    b.pass().await.unwrap();
    assert_eq!(read(b_root.path(), "notes/n599.md").as_deref(), Some("note 599\n"));
    assert!(b.pending().is_empty());
    drop(b);

    // A file the store will not serve: passed over, everything after it still lands, the place
    // is kept just before it, and the next pass fetches only that file.
    let c_root = tempfile::tempdir().unwrap();
    let stuck = "notes/n400.md";
    let stuck_seq = {
        let mut s = store.lock().unwrap();
        s.unavailable.insert(stuck.into(), u32::MAX);
        s.files.get(&("team".to_owned(), stuck.to_owned())).unwrap().last().unwrap().seq
    };
    let mut c = machine(&client, c_root.path(), "c");
    assert!(c.pass().await.is_err());
    assert_eq!(c.state.last_seq, stuck_seq - 1);
    assert_eq!(read(c_root.path(), "notes/n000.md").as_deref(), Some("note 0\n"));
    assert_eq!(read(c_root.path(), "notes/n599.md").as_deref(), Some("note 599\n"));
    assert_eq!(read(c_root.path(), stuck), None);
    {
        let mut s = store.lock().unwrap();
        s.unavailable.clear();
        s.gets = 0;
    }
    c.pass().await.unwrap();
    assert_eq!(read(c_root.path(), stuck).as_deref(), Some("note 400\n"));
    assert_eq!(store.lock().unwrap().gets, 1, "the second pass fetched more than the one left");
}

#[tokio::test]
async fn a_first_pull_reads_files_in_batches_not_one_get_each() {
    let (client, store) = fake().await;
    let (a_root, b_root) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let mut a = machine(&client, a_root.path(), "a");
    for i in 0..600 {
        put_file(a_root.path(), &format!("notes/n{i:03}.md"), &format!("note {i}\n"));
    }
    a.pass().await.unwrap();

    // 600 files, a window of 256 at a time, and a byte budget that splits each window once more.
    {
        let mut s = store.lock().unwrap();
        s.reads = 0;
        s.batch_bytes = Some(1500);
    }
    let mut b = machine(&client, b_root.path(), "b");
    b.pass().await.unwrap();
    assert_eq!(read(b_root.path(), "notes/n000.md").as_deref(), Some("note 0\n"));
    assert_eq!(read(b_root.path(), "notes/n599.md").as_deref(), Some("note 599\n"));
    assert!(b.pending().is_empty());
    let reads = store.lock().unwrap().reads;
    assert!(reads <= 10, "a first pull of 600 files took {reads} reads");

    // A store from before the batch route: the same pull, one get per file.
    let c_root = tempfile::tempdir().unwrap();
    {
        let mut s = store.lock().unwrap();
        s.no_batch = true;
        s.reads = 0;
    }
    let mut c = machine(&client, c_root.path(), "c");
    c.pass().await.unwrap();
    assert_eq!(read(c_root.path(), "notes/n599.md").as_deref(), Some("note 599\n"));
    assert_eq!(store.lock().unwrap().reads, 600);
}

#[tokio::test]
async fn a_first_pull_reports_its_progress_after_each_window() {
    let (client, _store) = fake().await;
    let (a_root, b_root) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let mut a = machine(&client, a_root.path(), "a");
    for i in 0..600 {
        put_file(a_root.path(), &format!("notes/n{i:03}.md"), &format!("note {i}\n"));
    }
    a.pass().await.unwrap();

    // A first pull of thousands of files ran for many minutes and printed nothing until it ended.
    let seen: Arc<Mutex<Vec<(usize, usize)>>> = Arc::default();
    let mut b = machine(&client, b_root.path(), "b");
    let log = seen.clone();
    b.progress = Some(Box::new(move |p: super::engine::Progress| {
        log.lock().unwrap().push((p.done, p.total));
    }));
    b.pass().await.unwrap();
    let seen = seen.lock().unwrap().clone();
    assert_eq!(seen, vec![(0, 600), (256, 600), (512, 600), (600, 600)]);

    // A pull with nothing to do reports nothing.
    seen_nothing(&client, b_root.path()).await;
}

async fn seen_nothing(client: &Client, root: &Path) {
    let seen: Arc<Mutex<u32>> = Arc::default();
    let mut b = machine(client, root, "b");
    let log = seen.clone();
    b.progress = Some(Box::new(move |_| *log.lock().unwrap() += 1));
    b.pass().await.unwrap();
    assert_eq!(*seen.lock().unwrap(), 0);
}
