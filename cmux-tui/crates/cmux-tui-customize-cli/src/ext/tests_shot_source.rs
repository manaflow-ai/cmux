//! Shot, source fetch, add/share/search, web pane, and reload tests for `ext`.

use std::path::{Path, PathBuf};
use std::sync::atomic::Ordering;

use serde_json::{Value, json};

use super::dev::Phase;
use super::source::{self, Source};
use super::tests::{FakeDaemon, dev_options, global, new_extension, words};
use super::{Request, dev, exit, parse, scaffold, scene, share, shot};

#[test]
fn parses_shot_as_one_reload_with_an_out_path() {
    let Ok(Request::Shot(options)) = parse(&words("shot")) else { panic!("shot") };
    assert_eq!(options.dev.dir, PathBuf::from("."));
    assert!(options.dev.once && !options.dev.install, "one reload, no install card");
    assert_eq!(options.out, None);
    assert!(!options.record);
    assert!(!options.dev.every_size, "a plain shot probes one size");
    let Ok(Request::Shot(options)) = parse(&words("shot --record")) else { panic!("--record") };
    assert!(options.record);
    assert!(options.dev.every_size, "--record records each declared widget size");
    let Ok(Request::Shot(options)) = parse(&words("shot ext/x --out a.png --build make")) else {
        panic!("shot with options")
    };
    assert_eq!(options.dev.dir, PathBuf::from("ext/x"));
    assert_eq!(options.out, Some(PathBuf::from("a.png")));
    assert_eq!(options.dev.build.as_deref(), Some("make"));
    assert_eq!(parse(&words("shot --help")), Ok(Request::Help));
    assert_eq!(
        parse(&words("design --listing ext/x")),
        Ok(Request::DesignListing { dir: PathBuf::from("ext/x") })
    );
    for bad in ["design --listing", "design --listing x a.json", "design --listing x --widget"] {
        assert!(parse(&words(bad)).is_err(), "{bad}");
    }
    for bad in [
        "shot --out",
        "shot --out -",
        "shot a b",
        "shot --once",
        "shot --remove-on-exit",
        "shot --bogus",
    ] {
        assert!(parse(&words(bad)).is_err(), "{bad}");
    }
}

/// A scene as the app host sends it: a create per node, children, the root.
pub(super) fn hello_scene() -> Value {
    json!([
        {"op": "create", "id": "n1", "type": "VStack", "props": {}},
        {"op": "create", "id": "n2", "type": "Text", "props": {"text": "Hello  from\nhello", "font": "headline"}},
        {"op": "create", "id": "n3", "type": "Button", "props": {"title": "Refresh", "icon": "arrow.clockwise", "tint": "accent"}},
        {"op": "create", "id": "n4", "type": "Badge", "props": {"count": 3}},
        {"op": "children", "id": "n1", "children": ["n2", "n3", "n4"]},
        {"op": "root", "id": "n1"},
    ])
}

#[test]
fn the_outline_prints_the_scene_from_its_root_in_order() {
    let scene = hello_scene();
    assert_eq!(
        scene::outline(&[&scene]),
        vec![
            "VStack".to_string(),
            "  Text text=\"Hello from hello\" font=headline".into(),
            "  Button title=\"Refresh\" icon=arrow.clockwise tint=accent".into(),
            "  Badge count=3".into(),
        ]
    );
    // A later batch updates, removes and reorders, as the runtime's diffs do.
    let later = json!([
        {"op": "update", "id": "n3", "props": {"title": "Reload", "tint": null}},
        {"op": "remove", "id": "n4"},
        {"op": "children", "id": "n1", "children": ["n3", "n2"]},
    ]);
    assert_eq!(
        scene::outline(&[&scene, &later]),
        vec![
            "VStack".to_string(),
            "  Button title=\"Reload\" icon=arrow.clockwise".into(),
            "  Text text=\"Hello from hello\" font=headline".into(),
        ]
    );
    // A node two parents name prints once (the runtime never sends this; the walk stays bounded).
    let shared = json!([
        {"op": "create", "id": "r", "type": "VStack", "props": {}},
        {"op": "create", "id": "s", "type": "Text", "props": {}},
        {"op": "children", "id": "r", "children": ["s", "s"]},
        {"op": "root", "id": "r"},
    ]);
    assert_eq!(scene::outline(&[&shared]), vec!["VStack".to_string(), "  Text".into()]);
    // No root: nothing rendered yet.
    assert!(
        scene::outline(&[&json!([{"op": "create", "id": "a", "type": "Text", "props": {}}])])
            .is_empty()
    );
    // A huge scene stops at the cap and says how many more.
    let mut ops = vec![json!({"op": "create", "id": "r", "type": "List", "props": {}})];
    let ids: Vec<String> = (0..scene::MAX_LINES + 5).map(|i| format!("t{i}")).collect();
    for id in &ids {
        ops.push(json!({"op": "create", "id": id, "type": "Text", "props": {"text": id}}));
    }
    ops.push(json!({"op": "children", "id": "r", "children": ids}));
    ops.push(json!({"op": "root", "id": "r"}));
    let big = scene::outline(&[&Value::Array(ops)]);
    assert_eq!(big.len(), scene::MAX_LINES + 1);
    assert_eq!(big.last().unwrap(), "… 6 more");
}

#[test]
fn the_picture_is_read_from_the_screenshot_reply_or_its_refusal() {
    let reply = r#"{"ok":true,"run":{"result":{"path":"/tmp/s.png","width":2880,"height":1800,"scale":2.0,"method":"window"}}}"#;
    assert_eq!(
        shot::picture_from(0, reply, ""),
        Ok(shot::Picture { path: "/tmp/s.png".into(), width: Some(2880), height: Some(1800) })
    );
    let refused = r#"{"ok":false,"error":{"code":"screenshot.unavailable","reason":"the window is not on screen"}}"#;
    let problem = shot::picture_from(1, refused, "").unwrap_err();
    assert_eq!(problem.message, "no picture: the window is not on screen");
    let problem = shot::picture_from(1, "", "cmux: no app is running\n").unwrap_err();
    assert_eq!(problem.message, "no picture: cmux: no app is running");
    assert_eq!(
        shot::screenshot_argv(&words("--socket /s"), Some(Path::new("/o.png"))),
        words("--socket /s window screenshot --out /o.png --json")
    );
    assert_eq!(shot::screenshot_argv(&[], None), words("window screenshot --json"));
    // `cmux --json ext shot`: the child takes one output mode, its own.
    assert_eq!(
        shot::screenshot_argv(&words("--json --socket /s"), None),
        words("--socket /s window screenshot --json")
    );
}

#[test]
fn shot_outlines_what_rendered_and_takes_no_picture_of_a_preview() {
    let root = tempfile::tempdir().unwrap();
    let dir = new_extension(root.path(), "pic");
    let local = root.path().join("state/apps/local");
    let fake = FakeDaemon::start(&local, "local/pic", false);
    let outcome = dev::once(&global(&fake.socket), &dev_options(&dir), false);
    assert_eq!(outcome.phase, Phase::Done, "{:?}", outcome.errors);
    assert_eq!(outcome.scene, scene::outline(&[&hello_scene()]));
    assert_eq!(outcome.to_json(&dir)["scene"][1], "  Text text=\"Hello from hello\" font=headline");
    // Not installed: it rendered as a preview, which no window shows.
    assert!(!shot::shown(&outcome));
    let (text, code) = shot::report(&outcome, &dir, None, None, false);
    assert_eq!(code, exit::SHOT_FAILED);
    assert!(text.contains("rendered cmux.section/1:\n  VStack\n    Text"), "{text}");
    assert!(text.contains("no picture: cmux apps install local/pic"), "{text}");
    let (json_text, _) = shot::report(&outcome, &dir, None, None, true);
    let json: Value = serde_json::from_str(&json_text).unwrap();
    assert_eq!((json["ok"].clone(), json["phase"].clone()), (json!(false), json!("shot")));
    assert_eq!(json["exitCode"], exit::SHOT_FAILED);
    assert!(json["shot"]["error"].as_str().unwrap().starts_with("no picture"));
    // `ext shot --json` carries the design check, as `ext dev --once --json` does: the
    // skill's loop reads it there (`hello_scene` is clean, so an empty list, not a missing key).
    assert_eq!(json["design"], outcome.to_json(&dir)["design"]);
    assert_eq!(json["design"], json!([]));

    // `--record`: the scene goes into preview/scenes.json by name, beside the file's others.
    std::fs::create_dir_all(dir.join("preview")).unwrap();
    std::fs::write(dir.join("preview/scenes.json"), r#"{"cmux.pane/1":{"ops":[]}}"#).unwrap();
    let recorded = shot::record(&dir, &outcome);
    assert_eq!(recorded, Ok(dir.join("preview/scenes.json")));
    let file: Value =
        serde_json::from_str(&std::fs::read_to_string(dir.join("preview/scenes.json")).unwrap())
            .unwrap();
    assert_eq!(file["cmux.section/1"]["ops"], hello_scene());
    assert_eq!(file["cmux.pane/1"]["ops"], json!([]));
    let (text, _) = shot::report(&outcome, &dir, None, Some(&recorded), false);
    assert!(text.contains("recorded the scene in"), "{text}");
    let (json_text, _) = shot::report(&outcome, &dir, None, Some(&recorded), true);
    let json: Value = serde_json::from_str(&json_text).unwrap();
    assert_eq!(json["recorded"], json!(dir.join("preview/scenes.json")));

    // Installed and shown: the picture is reported with where the extension is.
    let fake = FakeDaemon::start(&local, "local/pic", true);
    let outcome = dev::once(&global(&fake.socket), &dev_options(&dir), false);
    assert!(shot::shown(&outcome), "{:?}", outcome.placed);
    let picture =
        Ok(shot::Picture { path: "/tmp/p.png".into(), width: Some(10), height: Some(20) });
    let (text, code) = shot::report(&outcome, &dir, Some(&picture), None, false);
    assert_eq!(code, exit::OK);
    assert!(
        text.ends_with("picture of the window (10x20): /tmp/p.png; the extension is in the sidebar, bottom region"),
        "{text}"
    );
    let (json_text, _) = shot::report(&outcome, &dir, Some(&picture), None, true);
    let json: Value = serde_json::from_str(&json_text).unwrap();
    assert_eq!((json["ok"].clone(), json["phase"].clone()), (json!(true), json!("done")));
    assert_eq!(json["shot"]["path"], "/tmp/p.png");

    // A failed load is reported as ext dev reports it: its own exit code, no picture.
    std::fs::write(dir.join("dist/main.js"), "// THROW_AT_INIT\n").unwrap();
    let broken = dev::once(&global(&fake.socket), &dev_options(&dir), false);
    let (_, code) = shot::report(&broken, &dir, None, None, false);
    assert_eq!(code, exit::LOAD_FAILED);
}

/// `ext shot --record` that cannot write `preview/scenes.json` says why and exits
/// RECORD_FAILED, even with a picture taken: a script must not go on with stale scenes.
#[test]
fn a_record_that_cannot_be_written_fails_the_shot() {
    let root = tempfile::tempdir().unwrap();
    let dir = new_extension(root.path(), "unwritable");
    let local = root.path().join("state/apps/local");
    let fake = FakeDaemon::start(&local, "local/unwritable", true);
    let outcome = dev::once(&global(&fake.socket), &dev_options(&dir), false);
    assert_eq!(outcome.phase, Phase::Done, "{:?}", outcome.errors);
    // `preview` is a file, so the folder for scenes.json cannot be made.
    std::fs::write(dir.join("preview"), "not a folder").unwrap();
    let recorded = shot::record(&dir, &outcome);
    let error = recorded.clone().unwrap_err();
    assert!(error.starts_with("cannot create"), "{error}");
    let picture =
        Ok(shot::Picture { path: "/tmp/p.png".into(), width: Some(10), height: Some(20) });
    let (text, code) = shot::report(&outcome, &dir, Some(&picture), Some(&recorded), false);
    assert_eq!(code, exit::RECORD_FAILED);
    assert!(text.contains("not recorded: cannot create"), "{text}");
    let (json_text, code) = shot::report(&outcome, &dir, Some(&picture), Some(&recorded), true);
    assert_eq!(code, exit::RECORD_FAILED);
    let json: Value = serde_json::from_str(&json_text).unwrap();
    assert_eq!((json["ok"].clone(), json["phase"].clone()), (json!(false), json!("record")));
    assert_eq!(json["exitCode"], exit::RECORD_FAILED);
    assert!(json["recorded"]["error"].as_str().unwrap().starts_with("cannot create"));
    // Nothing drawn to record is a failed record too, not a quiet success.
    let mut nothing = outcome;
    nothing.recorded.clear();
    let recorded = shot::record(&dir, &nothing);
    assert!(recorded.as_ref().unwrap_err().starts_with("nothing to record"), "{recorded:?}");
    let (_, code) = shot::report(&nothing, &dir, Some(&picture), Some(&recorded), false);
    assert_eq!(code, exit::RECORD_FAILED);
}

/// `ext shot --record` of a widget probes and records each size its manifest declares (and
/// only those a person can place); a plain reload probes one.
#[test]
fn recording_a_widget_records_each_declared_size() {
    let root = tempfile::tempdir().unwrap();
    let dir = root.path().join("tile");
    scaffold::scaffold(&dir, "tile", "widget").unwrap();
    let path = dir.join("cmux-app.json");
    let mut manifest: Value =
        serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
    manifest["implements"]["cmux.widget/1"]["options"] =
        json!({ "sizes": ["small", "medium", "large"] });
    std::fs::write(&path, serde_json::to_string_pretty(&manifest).unwrap()).unwrap();
    let local = root.path().join("state/apps/local");
    let fake = FakeDaemon::start(&local, "local/tile", false);
    let mounted = |fake: &FakeDaemon| -> Vec<Value> {
        fake.requests
            .lock()
            .unwrap()
            .iter()
            .filter(|r| r["cmd"] == "apps-mount")
            .map(|r| r["context"]["size"].clone())
            .collect()
    };

    let one = dev::once(&global(&fake.socket), &dev_options(&dir), false);
    assert_eq!(one.phase, Phase::Done, "{:?}", one.errors);
    let names: Vec<&str> = one.recorded.iter().map(|(n, _)| n.as_str()).collect();
    assert_eq!(names.len(), 1, "{names:?}");
    assert_eq!(mounted(&fake).len(), 1);

    let mut options = dev_options(&dir);
    options.every_size = true;
    let every = dev::once(&global(&fake.socket), &options, false);
    assert_eq!(every.phase, Phase::Done, "{:?}", every.errors);
    let mut names: Vec<&str> = every.recorded.iter().map(|(n, _)| n.as_str()).collect();
    names.sort();
    assert_eq!(names, ["cmux.widget/1 large", "cmux.widget/1 medium", "cmux.widget/1 small"]);
    let mut sizes: Vec<String> =
        mounted(&fake).iter().skip(1).map(|size| size.as_str().unwrap_or("").to_string()).collect();
    sizes.sort();
    assert_eq!(sizes, ["large", "medium", "small"], "each size mounted once");

    let recorded = shot::record(&dir, &every);
    assert_eq!(recorded, Ok(dir.join("preview/scenes.json")));
    let file: Value =
        serde_json::from_str(&std::fs::read_to_string(dir.join("preview/scenes.json")).unwrap())
            .unwrap();
    for size in ["small", "medium", "large"] {
        assert!(file[format!("cmux.widget/1 {size}")]["ops"].is_array(), "{size}: {file}");
    }
    let (text, code) = shot::report(&every, &dir, None, Some(&recorded), false);
    assert_eq!(code, exit::SHOT_FAILED, "a preview has no picture: {text}");
    assert!(text.contains("recorded 3 scenes ("), "{text}");

    // A sidebar-only widget cannot be large: that size is not probed.
    manifest["implements"]["cmux.widget/1"]["options"]["places"] = json!(["sidebar"]);
    let sizes: Vec<String> =
        dev::widget_sizes(&manifest).into_iter().map(|(size, _)| size).collect();
    assert_eq!(sizes, ["small", "medium"]);
}

// --- ext add / share / search ---------------------------------------------------------------

fn git_in(dir: &Path, args: &[&str]) -> String {
    let mut all =
        vec!["-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false"];
    all.extend_from_slice(args);
    source::git(Some(dir), &all).unwrap_or_else(|said| panic!("git {args:?}: {said}"))
}

/// A repository holding a built extension in `widgets/hello` (its `dist/main.js` committed), on
/// `main`, with a branch `feature/x` one commit ahead.
fn extension_repo(root: &Path) -> PathBuf {
    let repo = root.join("upstream");
    std::fs::create_dir_all(&repo).unwrap();
    git_in(&repo, &["init", "--quiet", "-b", "main"]);
    std::fs::create_dir_all(repo.join("widgets")).unwrap();
    scaffold::scaffold(&repo.join("widgets/hello"), "hello", "section").unwrap();
    git_in(&repo, &["add", "-A"]);
    git_in(&repo, &["commit", "--quiet", "-m", "hello"]);
    git_in(&repo, &["checkout", "--quiet", "-b", "feature/x"]);
    std::fs::write(repo.join("widgets/hello/NOTE"), "x").unwrap();
    git_in(&repo, &["add", "-A"]);
    git_in(&repo, &["commit", "--quiet", "-m", "x"]);
    git_in(&repo, &["checkout", "--quiet", "main"]);
    repo
}

#[test]
fn parses_add_share_and_search() {
    assert_eq!(
        parse(&words("add acme/widgets")),
        Ok(Request::Add(share::AddOptions { source: "acme/widgets".into(), install: true }))
    );
    assert_eq!(
        parse(&words("add ./x --no-install")),
        Ok(Request::Add(share::AddOptions { source: "./x".into(), install: false }))
    );
    assert_eq!(
        parse(&words("share")),
        Ok(Request::Share { dir: ".".into(), name: None, private: false })
    );
    assert_eq!(
        parse(&words("share ext/x")),
        Ok(Request::Share { dir: "ext/x".into(), name: None, private: false })
    );
    assert_eq!(parse(&words("search")), Ok(Request::Search { query: None }));
    assert_eq!(
        parse(&words("search pull requests")),
        Ok(Request::Search { query: Some("pull requests".into()) })
    );
    for bad in ["add", "add a b", "add a --bogus", "share a b", "share --bogus", "search --bogus"] {
        assert!(parse(&words(bad)).is_err(), "{bad}");
    }
}

#[test]
fn sources_name_folders_repositories_and_folders_inside_them() {
    let root = tempfile::tempdir().unwrap();
    let cwd = root.path();
    std::fs::create_dir_all(cwd.join("mine")).unwrap();
    assert_eq!(source::parse("./mine", cwd), Ok(Source::Folder(cwd.join("./mine"))));
    assert_eq!(source::parse("mine", cwd), Ok(Source::Folder(cwd.join("mine"))));
    let git = |raw: &str| match source::parse(raw, cwd) {
        Ok(Source::Git { repo, tail, subdir }) => (repo.url(), tail, subdir),
        other => panic!("{raw}: {other:?}"),
    };
    assert_eq!(git("acme/widgets"), ("https://github.com/acme/widgets.git".into(), vec![], None));
    assert_eq!(
        git("acme/widgets@v1"),
        ("https://github.com/acme/widgets.git".into(), vec!["v1".into()], None)
    );
    assert_eq!(
        git("https://github.com/acme/widgets/tree/feature/x/widgets/hello"),
        (
            "https://github.com/acme/widgets.git".into(),
            ["feature", "x", "widgets", "hello"].map(String::from).to_vec(),
            None
        )
    );
    // The community registry's ref form (its `ref` and `install_app`): a URL with no scheme.
    assert_eq!(
        git("github.com/acme/widgets@045033d72611844e7d5fc421140cea4be4cf7a50"),
        (
            "https://github.com/acme/widgets.git".into(),
            vec!["045033d72611844e7d5fc421140cea4be4cf7a50".into()],
            None
        )
    );
    assert_eq!(
        git("github.com/acme/widgets"),
        ("https://github.com/acme/widgets.git".into(), vec![], None)
    );
    assert_eq!(
        git("https://gitlab.example.com/g/sub/widgets#clock"),
        ("https://gitlab.example.com/g/sub/widgets.git".into(), vec![], Some("clock".into()))
    );
    for bad in [
        "file:///tmp/x",
        "ext::sh -c touch% /tmp/pwned",
        "https://user:token@github.com/acme/widgets",
        "acme/widgets#../escape",
        "https://github.com/acme/widgets/tree/main/../x",
        "https://github.com/acme/widgets/tree/--upload-pack=x/y",
        "not a source",
        "user:token@github.com/acme/widgets",
        "file.example/../etc/x",
    ] {
        assert!(source::parse(bad, cwd).is_err(), "{bad}");
    }
}

#[test]
fn a_tree_path_splits_at_the_shortest_ref_that_exists() {
    let refs = |name: &str| match name {
        "refs/remotes/origin/HEAD" => Some("c-main".to_string()),
        "refs/remotes/origin/feature/x" => Some("c-x".to_string()),
        "refs/tags/v1" => Some("c-v1".to_string()),
        "0123abcd" => Some("0123abcd-full".to_string()),
        _ => None,
    };
    let tail = |text: &str| text.split('/').map(String::from).collect::<Vec<_>>();
    assert_eq!(source::resolve(&[], refs), Some(("c-main".into(), None, None)));
    assert_eq!(
        source::resolve(&tail("feature/x/widgets/hello"), refs),
        Some(("c-x".into(), Some("feature/x".into()), Some("widgets/hello".into())))
    );
    assert_eq!(source::resolve(&tail("v1"), refs), Some(("c-v1".into(), Some("v1".into()), None)));
    assert_eq!(
        source::resolve(&tail("0123abcd/clock"), refs),
        Some(("0123abcd-full".into(), Some("0123abcd".into()), Some("clock".into())))
    );
    assert_eq!(source::resolve(&tail("nope/x"), refs), None);
}

#[test]
fn full_commit_pins_require_the_requested_object() {
    for len in [40, 64] {
        let pin = "a".repeat(len);
        let other = "b".repeat(len);
        let tail = vec![pin.clone(), "widgets".into(), "hello".into()];
        assert_eq!(
            source::resolve(&tail, |name| {
                Some(if name == pin { pin.clone() } else { other.clone() })
            }),
            Some((pin.clone(), Some(pin.clone()), Some("widgets/hello".into())))
        );
        // A missing object must not fall back to a branch/tag, even a longer ref.
        assert_eq!(source::resolve(&tail, |name| (name != pin).then(|| other.clone())), None);
        assert_eq!(source::resolve(&tail, |_| Some(other.clone())), None);
    }
}

#[test]
fn fetch_commit_pins_ignore_shadowing_remote_branches_and_tags() {
    let root = tempfile::tempdir().unwrap();
    let upstream = extension_repo(root.path());
    let pin = git_in(&upstream, &["rev-parse", "HEAD"]);
    let url = upstream.to_string_lossy().into_owned();
    let clone = root.path().join("clone");
    let tail = vec![pin.clone(), "widgets".into(), "hello".into()];
    let first = source::fetch(&url, &tail, None, &clone).unwrap();
    assert_eq!(first.commit, pin);
    assert!(!first.dir.join("NOTE").exists());

    // The publisher later adds refs named after the shared commit, at different code.
    git_in(&upstream, &["branch", &pin, "feature/x"]);
    git_in(&upstream, &["tag", &pin, "feature/x"]);
    let again = source::fetch(&url, &tail, None, &clone).unwrap();
    assert_eq!(again.commit, pin);
    assert!(!again.dir.join("NOTE").exists());

    // A pin that is not an object cannot be supplied by either ref namespace.
    let missing = "f".repeat(40);
    git_in(&upstream, &["branch", &missing, "feature/x"]);
    git_in(&upstream, &["tag", &missing, "feature/x"]);
    assert!(source::fetch(&url, &[missing], Some("widgets/hello"), &clone).is_err());
}

/// A repository that moves a tag (cmux's `nightly` moves every night) must not break the next
/// add: the cache clone takes the tag where it is now (base red: `git fetch --tags` refused with
/// "would clobber existing tag", so every add from that repository failed after the first).
#[test]
fn a_second_add_follows_a_tag_the_repository_moved() {
    let root = tempfile::tempdir().unwrap();
    let upstream = extension_repo(root.path());
    let url = upstream.to_string_lossy().into_owned();
    let clone = root.path().join("clone");
    git_in(&upstream, &["tag", "nightly"]);
    let first = source::fetch(&url, &["nightly".into()], Some("widgets/hello"), &clone).unwrap();

    std::fs::write(upstream.join("widgets/hello/README.md"), "tonight").unwrap();
    git_in(&upstream, &["add", "-A"]);
    git_in(&upstream, &["commit", "--quiet", "-m", "tonight"]);
    git_in(&upstream, &["tag", "--force", "nightly"]);
    let moved = git_in(&upstream, &["rev-parse", "HEAD"]);

    let again = source::fetch(&url, &["nightly".into()], Some("widgets/hello"), &clone).unwrap();
    assert_ne!(again.commit, first.commit);
    assert_eq!(again.commit, moved);
    // Another branch's add from the same clone works too.
    assert!(source::fetch(&url, &[], Some("widgets/hello"), &clone).is_ok());
}

#[test]
fn fetch_clones_checks_out_the_named_folder_and_updates_on_a_second_add() {
    let root = tempfile::tempdir().unwrap();
    let upstream = extension_repo(root.path());
    let url = upstream.to_string_lossy().into_owned();
    let clone = root.path().join("cache/cmux/extensions/example/acme/widgets");
    let tail: Vec<String> = ["feature", "x", "widgets", "hello"].map(String::from).to_vec();

    let fetched = source::fetch(&url, &tail, None, &clone).unwrap();
    assert_eq!(fetched.reference.as_deref(), Some("feature/x"));
    assert_eq!(fetched.subdir.as_deref(), Some("widgets/hello"));
    assert_eq!(fetched.dir, clone.join("widgets/hello"));
    assert!(fetched.dir.join("NOTE").is_file() && fetched.dir.join("dist/main.js").is_file());

    // The default branch, with the folder as `#PATH`: no NOTE there.
    let main = source::fetch(&url, &[], Some("widgets/hello"), &clone).unwrap();
    assert_eq!(main.reference, None);
    assert!(!main.dir.join("NOTE").exists());
    assert_ne!(main.commit, fetched.commit);

    // A new upstream commit: adding again fetches it.
    std::fs::write(upstream.join("widgets/hello/README.md"), "new").unwrap();
    git_in(&upstream, &["add", "-A"]);
    git_in(&upstream, &["commit", "--quiet", "-m", "readme"]);
    let again = source::fetch(&url, &[], Some("widgets/hello"), &clone).unwrap();
    assert_ne!(again.commit, main.commit);
    assert_eq!(std::fs::read_to_string(again.dir.join("README.md")).unwrap(), "new");

    // A folder the commit does not have, a ref that is not there, and a clone of another repository.
    assert!(
        source::fetch(&url, &[], Some("widgets/none"), &clone)
            .unwrap_err()
            .contains("has no folder")
    );
    assert!(
        source::fetch(&url, &["nope".into()], None, &clone)
            .unwrap_err()
            .contains("no branch, tag or commit")
    );
    assert!(
        source::fetch("https://github.com/other/repo.git", &[], None, &clone)
            .unwrap_err()
            .contains("is a clone of")
    );
}

#[test]
fn an_added_extension_loads_records_its_origin_and_is_never_built() {
    let root = tempfile::tempdir().unwrap();
    let upstream = extension_repo(root.path());
    let clone = root.path().join("cache/acme/widgets");
    let fetched =
        source::fetch(&upstream.to_string_lossy(), &[], Some("widgets/hello"), &clone).unwrap();
    let local = root.path().join("state/apps/local");
    let fake = FakeDaemon::start(&local, "local/hello", false);
    let options = dev_options(&fetched.dir);
    let outcome = dev::once(&global(&fake.socket), &options, false);
    assert_eq!(outcome.phase, Phase::Done, "{:?}", outcome.errors);
    let folder = outcome.folder.clone().unwrap();
    assert!(folder.join("dist/main.js").is_file());

    let repo = cmux_cloud_start_core::machine_repo::parse("acme/widgets").unwrap();
    let origin = json!({ "url": repo.url(), "commit": fetched.commit, "path": "widgets/hello",
                          "link": share::share_link(&repo, &fetched.commit, Some("widgets/hello")) });
    share::record_origin(&folder, &origin).unwrap();
    assert_eq!(share::recorded_origin(&folder), Some(origin.clone()));
    // The marker still names its source, so `ext remove` and the next add keep working.
    let marker: Value =
        serde_json::from_str(&std::fs::read_to_string(folder.join(dev::MARKER)).unwrap()).unwrap();
    assert!(marker["source"].is_string() && marker["app"] == "local/hello");
    let row = dev::list_rows(&json!({"apps": [{"id": "local/hello", "bundle_dir": folder}]}));
    assert_eq!(row[0]["from"], origin["link"]);

    let (text, code) = share::report(&outcome, &fetched.dir, Some(&origin), false);
    assert_eq!(code, exit::OK);
    assert!(
        text.contains("added local/hello from https://github.com/acme/widgets.git at"),
        "{text}"
    );
    assert!(
        text.contains("add it again to update it; cmux ext remove local/hello removes it"),
        "{text}"
    );
    let (json_text, _) = share::report(&outcome, &fetched.dir, Some(&origin), true);
    let json: Value = serde_json::from_str(&json_text).unwrap();
    assert_eq!(json["from"]["path"], "widgets/hello");
    assert_eq!(json["ok"], true);
}

#[test]
fn share_prints_a_pinned_link_only_for_a_pushed_commit_with_its_script() {
    let root = tempfile::tempdir().unwrap();
    let upstream = extension_repo(root.path());
    let work = root.path().join("work");
    source::git(None, ["clone", "--quiet", upstream.to_str().unwrap(), work.to_str().unwrap()])
        .unwrap();
    let dir = work.join("widgets/hello");

    // A local path origin is not something `ext add` reads.
    let check = share::check_share(&dir).unwrap();
    assert!(check.blocking.iter().any(|b| b.contains("not a GitHub repository")), "{check:?}");

    // A credentialed origin is refused without its login or token in the message.
    git_in(
        &work,
        &["remote", "set-url", "origin", "https://user:s3cret-token@github.com/acme/widgets"],
    );
    let check = share::check_share(&dir).unwrap();
    let said = check.blocking.join("\n");
    assert!(said.contains("origin https://github.com/acme/widgets is not"), "{said}");
    assert!(!said.contains("s3cret-token") && !said.contains("user:"), "{said}");

    git_in(&work, &["remote", "set-url", "origin", "git@github.com:acme/widgets.git"]);
    let check = share::check_share(&dir).unwrap();
    let head = git_in(&work, &["rev-parse", "HEAD"]);
    assert_eq!(check.blocking, Vec::<String>::new());
    assert_eq!(
        check.link,
        Some(format!("https://github.com/acme/widgets/tree/{head}/widgets/hello"))
    );
    assert!(check.notes.iter().any(|n| n.contains(share::TOPIC)));

    // A new commit not pushed yet, and a script that is not committed.
    std::fs::write(dir.join("dist/extra.js"), "x").unwrap();
    git_in(&work, &["rm", "--quiet", "--cached", "widgets/hello/dist/main.js"]);
    git_in(&work, &["commit", "--quiet", "-m", "drop the build"]);
    let check = share::check_share(&dir).unwrap();
    assert!(check.blocking.iter().any(|b| b.contains("not pushed")), "{check:?}");
    assert_eq!(check.link, None, "a refused share prints no link: {check:?}");
    assert!(
        check.blocking.iter().any(|b| b.contains("dist/main.js is not committed")),
        "{check:?}"
    );
    assert!(check.notes.iter().any(|n| n.contains("uncommitted")), "{check:?}");

    // Another host's link is URL@COMMIT#PATH, which `ext add` reads back.
    let gitlab =
        cmux_cloud_start_core::machine_repo::parse("https://gitlab.example.com/g/widgets").unwrap();
    let link = share::share_link(&gitlab, "abc123", Some("clock"));
    assert_eq!(link, "https://gitlab.example.com/g/widgets@abc123#clock");
    match source::parse(&link, root.path()) {
        Ok(Source::Git { tail, subdir, .. }) => {
            assert_eq!((tail, subdir), (vec!["abc123".to_string()], Some("clock".to_string())));
        }
        other => panic!("{other:?}"),
    }
}

#[test]
fn messages_never_echo_a_login_or_token() {
    assert_eq!(
        source::redact_login("https://user:token@gitlab.com/acme/widget.git"),
        "https://gitlab.com/acme/widget.git"
    );
    assert_eq!(source::redact_login("https://tok@github.com"), "https://github.com");
    assert_eq!(source::redact_login("https://a:b@host?x=1"), "https://host?x=1");
    assert_eq!(source::redact_login("git@github.com:acme/w.git"), "git@github.com:acme/w.git");
    assert_eq!(source::redact_login("https://github.com/acme/w"), "https://github.com/acme/w");
    let err =
        source::parse("https://user:s3cret@github.com/acme/widgets", Path::new("/nonexistent"))
            .unwrap_err();
    assert!(!err.contains("s3cret") && err.contains("https://github.com/acme/widgets"), "{err}");
}

#[test]
fn the_search_client_builds_with_tls() {
    // reqwest uses rustls-no-provider: without an installed provider this fails or panics.
    assert!(share::search_client().is_ok());
}

#[test]
fn search_lists_tagged_repositories_with_the_command_that_adds_each() {
    assert_eq!(
        share::search_url(Some(" pull requests ")),
        "https://api.github.com/search/repositories?q=topic%3Acmux-extension+pull+requests&sort=stars&order=desc&per_page=30"
    );
    assert!(share::search_url(None).contains("q=topic%3Acmux-extension&"));
    let answer = json!({"items": [
        {"full_name": "acme/my-prs", "description": "PRs in the sidebar", "stargazers_count": 12,
         "html_url": "https://github.com/acme/my-prs"},
        {"full_name": "bob/clock", "description": null, "stargazers_count": 0, "html_url": "https://github.com/bob/clock"},
        {"description": "no name: skipped"},
    ]});
    let rows = share::search_rows(&answer);
    assert_eq!(rows.len(), 2);
    assert_eq!(rows[0]["add"], "cmux ext add acme/my-prs");
    assert_eq!(
        share::search_table(&rows),
        "acme/my-prs  (12 stars)  PRs in the sidebar\n    cmux ext add acme/my-prs\nbob/clock  (0 stars)  \n    cmux ext add bob/clock\n"
    );
}

/// `ext dev` reports the web panes (`render: web`) the daemon hosts, and
/// fails the load when the daemon does not host one the manifest declares.
#[test]
fn ext_dev_reports_web_panes_and_fails_when_the_daemon_hosts_none() {
    let manifest = json!({
        "id": "local/web-pane", "runtime": { "web": { "root": "web" } },
        "implements": { "cmux.pane/1": { "web": "web/index.html" } }
    });
    let page = json!({ "interface": "cmux.pane/1", "root": "web", "entry": "index.html" });
    let served = json!({ "id": "local/web-pane", "web_pages": [page] });
    assert_eq!(dev::web_check(&manifest, Some(&served)).unwrap(), vec![page]);
    // A daemon older than web panes lists no `web_pages`.
    let old = json!({ "id": "local/web-pane" });
    let problem = dev::web_check(&manifest, Some(&old)).unwrap_err();
    assert_eq!(problem.field.as_deref(), Some("/implements/cmux.pane~11/web"));
    // A scene app has nothing to check.
    let scene =
        json!({ "id": "local/s", "implements": { "cmux.pane/1": { "export": "renderPane" } } });
    assert!(dev::web_check(&scene, Some(&old)).unwrap().is_empty());
}

/// The sample web pane in examples/extensions passes the manifest and file
/// checks `ext dev` runs first, and its page is one the daemon hosts.
#[test]
fn the_web_pane_example_is_a_valid_package() {
    let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../examples/extensions/web-pane");
    let pkg = dev::load_package(&dir).expect("valid package");
    assert_eq!(pkg.id, "local/web-pane");
    let pages = cmux_app_manifest::web_pages(&pkg.manifest);
    assert_eq!(pages.len(), 1);
    assert_eq!(
        (pages[0].interface.as_str(), pages[0].root.as_str(), pages[0].entry.as_str()),
        ("cmux.pane/1", "web", "index.html")
    );
}

/// The `web_pages` the real daemon lists for the copied package (supervisor
/// `entry`: cmux_app_manifest::web_pages of its manifest).
pub(super) fn served_web_pages(package: &Path) -> Vec<Value> {
    let Ok(text) = std::fs::read_to_string(package.join("cmux-app.json")) else { return vec![] };
    let Ok(manifest) = serde_json::from_str::<Value>(&text) else { return vec![] };
    cmux_app_manifest::web_pages(&manifest)
        .into_iter()
        .map(|p| json!({ "interface": p.interface, "root": p.root, "entry": p.entry, "symbol": p.symbol }))
        .collect()
}

/// `cmux ext dev --once --json` on the sample web pane: the files are copied
/// to the daemon's local folder, the reload is picked up, no scene probe
/// runs (a web pane has no export), and the result names the hosted page.
#[test]
fn once_loads_the_web_pane_example() {
    let sample =
        Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../examples/extensions/web-pane");
    let root = tempfile::tempdir().unwrap();
    let dir = root.path().join("web-pane");
    for file in ["cmux-app.json", "web/index.html", "web/page.js", "web/page.css"] {
        let to = dir.join(file);
        std::fs::create_dir_all(to.parent().unwrap()).unwrap();
        std::fs::copy(sample.join(file), &to).unwrap();
    }
    let local = root.path().join("state/apps/local");
    let fake = FakeDaemon::start(&local, "local/web-pane", true);
    let outcome = dev::once(&global(&fake.socket), &dev_options(&dir), false);
    assert_eq!(outcome.phase, Phase::Done, "{:?}", outcome.errors);
    assert!(outcome.changed);
    assert_eq!(outcome.probe, None, "a web pane has no scene to probe");
    assert!(local.join("web-pane/web/index.html").is_file());
    let json = outcome.to_json(&dir);
    assert_eq!(json["ok"], true);
    assert_eq!(json["web"][0]["interface"], "cmux.pane/1");
    assert_eq!(json["web"][0]["entry"], "index.html");
    assert!(outcome.line().contains("1 web pane reloads in place"), "{}", outcome.line());
    assert!(!fake.cmds().contains(&"apps-mount".to_string()));
}

/// A copied change reloads as soon as the daemon's pass answers, with no
/// file event at all: on a loaded Mac the watch's events came 3.6 s to past
/// 30 s late, and `ext dev` waited for them (base red: this run waits out
/// `PICKUP_DEADLINE` and fails "not reloaded", ask-7fc19bd861).
#[test]
fn a_reload_does_not_wait_for_the_file_watch() {
    let root = tempfile::tempdir().unwrap();
    let dir = new_extension(root.path(), "quick");
    let local = root.path().join("state/apps/local");
    let fake = FakeDaemon::start(&local, "local/quick", true);
    fake.watch_off.store(true, Ordering::SeqCst);
    let started = std::time::Instant::now();
    let outcome = dev::once(&global(&fake.socket), &dev_options(&dir), false);
    assert_eq!(outcome.phase, Phase::Done, "{:?}", outcome.errors);
    assert!(outcome.changed);
    assert!(started.elapsed() < std::time::Duration::from_secs(10), "{:?}", started.elapsed());
    let cmds = fake.cmds();
    assert!(cmds.contains(&"apps-reload-local".to_string()), "{cmds:?}");
    // It names the folder it copied to, so the daemon's pass reads that
    // folder only, not every local app.
    let requests = fake.requests.lock().unwrap();
    let asked = requests.iter().find(|r| r["cmd"] == "apps-reload-local").unwrap();
    let folders = asked["folders"].as_array().unwrap();
    assert_eq!(folders.len(), 1, "{asked}");
    assert_eq!(Path::new(folders[0].as_str().unwrap()).parent(), Some(local.as_path()), "{asked}");
}

/// A daemon older than `apps-reload-local` refuses it and still reloads on
/// its watch, which `ext dev` waits for as before.
#[test]
fn an_older_daemon_reloads_on_its_watch() {
    let root = tempfile::tempdir().unwrap();
    let dir = new_extension(root.path(), "older");
    let local = root.path().join("state/apps/local");
    let fake = FakeDaemon::start(&local, "local/older", true);
    fake.old.store(true, Ordering::SeqCst);
    let outcome = dev::once(&global(&fake.socket), &dev_options(&dir), false);
    assert_eq!(outcome.phase, Phase::Done, "{:?}", outcome.errors);
    assert!(outcome.changed);
}

/// `ext dev` says where a New Tab view shows: over the composer, only once the person picks it.
#[test]
fn a_new_tab_page_is_placed_where_the_person_picks_it() {
    let manifest = json!({ "implements": { "cmux.newtab/1": { "export": "renderNewTab" } } });
    let picked = dev::NewTabPick { app: Some("local/clock".into()), native: false };
    let placed = dev::placements(&manifest, "local/clock", true, &picked);
    assert_eq!(placed.len(), 1);
    assert_eq!(placed[0]["interface"], "cmux.newtab/1");
    assert_eq!(placed[0]["shown"], true, "{placed:?}");
    assert!(
        placed[0]["where"].as_str().is_some_and(|w| w.contains("tabs.newTabApp")),
        "{placed:?}"
    );
}

/// `ext reload NAME`: one `apps-reload` naming the app; a script that does
/// not load exits 1 and names file and line, an unknown name is refused.
#[test]
fn reload_asks_the_daemon_and_names_a_script_that_does_not_load() {
    let root = tempfile::tempdir().unwrap();
    let local = root.path().join("state/apps/local");
    let fake = FakeDaemon::start(&local, "local/hello", true);
    std::fs::create_dir_all(local.join("hello/dist")).unwrap();
    std::fs::write(local.join("hello/dist/main.js"), "var __cmuxAppExports = {};").unwrap();

    let data = super::reload_call(&global(&fake.socket), Some("local/hello")).unwrap();
    assert_eq!(super::reload_exit(&data), exit::OK);
    assert_eq!(super::reload_text(&data), "reloaded local/hello\n");
    let asked = fake.requests.lock().unwrap().last().cloned().unwrap();
    assert_eq!(asked, json!({"id": asked["id"], "cmd": "apps-reload", "app": "local/hello"}));

    std::fs::write(local.join("hello/dist/main.js"), "const a b // THROW_AT_INIT").unwrap();
    let data = super::reload_call(&global(&fake.socket), None).unwrap();
    assert_eq!(super::reload_exit(&data), exit::LOAD_FAILED);
    let text = super::reload_text(&data);
    assert!(text.contains("local/hello did not load (the last good version stays)"), "{text}");
    assert!(text.contains("dist/main.js:2:12"), "{text}");
    assert!(fake.requests.lock().unwrap().last().unwrap().get("app").is_none(), "every app");

    let (code, message) =
        super::reload_call(&global(&fake.socket), Some("local/nope")).unwrap_err();
    assert_eq!(code, 1);
    assert!(message.contains("local/nope is not an extension"), "{message}");
    let (code, message) =
        super::reload_call(&global(&fake.socket), Some("local/older-daemon")).unwrap_err();
    assert_eq!(code, 1);
    assert!(message.contains("older than cmux ext reload"), "{message}");
    let gone = super::reload_call(&global(&root.path().join("missing.sock")), None).unwrap_err();
    assert_eq!(gone.0, exit::NO_DAEMON);
}

#[test]
fn reload_says_when_there_is_nothing_to_reload() {
    let none = json!({"reloaded": [], "refused": [], "removed": []});
    assert!(super::reload_text(&none).starts_with("no extensions in a local folder"));
    assert_eq!(super::reload_exit(&none), exit::OK);
    let removed = json!({"reloaded": [], "refused": [], "removed": ["local/old"]});
    assert_eq!(super::reload_text(&removed), "removed local/old (its folder is gone)\n");
}

/// An installed New Tab page the person has not picked is not reported as
/// shown, and says the one command that picks it (base red: `shown` read the
/// app's record only, so a Clock page in the Customize folder was reported as
/// shown while `tabs.newTabApp` was unset and Cmd-T drew cmux's own page,
/// ask-7fc19bd861).
#[test]
fn an_unpicked_new_tab_page_is_not_reported_as_shown() {
    let manifest = json!({ "implements": {
        "cmux.newtab/1": { "export": "renderNewTab" },
        "cmux.section/1": { "export": "renderSection" },
    } });
    let id = "local/customize";
    let cases = [
        (dev::NewTabPick::default(), "tabs.newTabApp is unset"),
        (dev::NewTabPick { app: Some("local/other".into()), native: false }, "names local/other"),
        (dev::NewTabPick { app: Some(id.into()), native: true }, "tabs.nativeNewTabPage false"),
    ];
    for (pick, why) in cases {
        let placed = dev::placements(&manifest, id, true, &pick);
        let new_tab = placed.iter().find(|p| p["interface"] == "cmux.newtab/1").unwrap();
        assert_eq!(new_tab["shown"], false, "{pick:?}: {new_tab}");
        let text = new_tab["why"].as_str().unwrap_or_default();
        assert!(text.contains(why), "{pick:?}: {text}");
        if pick.app.as_deref() != Some(id) {
            assert!(text.contains("cmux settings set tabs.newTabApp local/customize"), "{text}");
        }
        // Other contributions keep the record's answer.
        let section = placed.iter().find(|p| p["interface"] == "cmux.section/1").unwrap();
        assert_eq!(section["shown"], true, "{section}");
    }
}

/// The pick is read the way the app reads it: nested `tabs` keys, comments allowed.
#[test]
fn the_new_tab_pick_reads_the_settings_file() {
    let pick = dev::NewTabPick::of(
        "{ // mine\n \"tabs\": { \"newTabApp\": \"local/customize\", \"nativeNewTabPage\": true } }",
    );
    assert_eq!(pick, dev::NewTabPick { app: Some("local/customize".into()), native: true });
    assert_eq!(dev::NewTabPick::of("{}"), dev::NewTabPick::default());
    assert_eq!(dev::NewTabPick::of("not json"), dev::NewTabPick::default());
}

