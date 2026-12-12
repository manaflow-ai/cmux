//! `cmux ext`: argument parsing, the scaffold passing validation, and
//! `ext dev --once` results and exit codes against a fake daemon that
//! answers as the real one does (apps-list's `local_dir`, `apps-changed`
//! with `local-reload` once the copied files land, a mount's scene or its
//! init failure).

use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

use serde_json::{Value, json};

use super::dev::{self, Phase};
use super::source::{self, Source};
use super::{DevOptions, Request, exit, parse, scaffold, scene, share, shot};
use crate::cli::GlobalArgs;

/// An agent's `ext dev` asks no install and removes its copy on exit, unless
/// its words ask by name; the person's keeps today's defaults (Leo, 12-05:
/// "this isn't supposed to be on by default right? why am i seeing this").
#[test]
fn agent_dev_leaves_nothing_in_the_persons_cmux() {
    let env = |set: &'static [(&'static str, &'static str)]| {
        move |key: &str| set.iter().find(|(k, _)| *k == key).map(|(_, v)| (*v).to_owned())
    };
    assert!(dev::agent_caller_in(&env(&[("ACPMUX_SESSION_ID", "01a2")])));
    assert!(dev::agent_caller_in(&env(&[("CLAUDECODE", "1")])));
    assert!(dev::agent_caller_in(&env(&[("CODEX_THREAD_ID", "t")])));
    assert!(!dev::agent_caller_in(&env(&[("CLAUDECODE", " ")])), "empty is unset");
    assert!(!dev::agent_caller_in(&env(&[("HOME", "/Users/x")])));

    let person = |words_: &str| {
        let Ok(Request::Dev(options)) = parse(&words(words_)) else { panic!("{words_}") };
        options
    };
    let mut options = person("dev");
    dev::agent_defaults(&mut options, false, false, false);
    assert!(options.install && !options.remove_on_exit, "the person's defaults stay");
    let mut options = person("dev");
    dev::agent_defaults(&mut options, false, false, true);
    assert!(!options.install && options.remove_on_exit, "an agent's: preview, removed on exit");
    let mut options = person("dev --install --keep");
    dev::agent_defaults(&mut options, true, true, true);
    assert!(options.install && !options.remove_on_exit, "an agent's explicit flags win");
    let mut options = person("dev --keep");
    dev::agent_defaults(&mut options, true, false, true);
    assert!(!options.install && !options.remove_on_exit, "--keep keeps a preview");
}

/// An agent still installs on purpose (Leo, 12-05: "well the whole point is
/// that you're still able to sometimes"): `--install` alone asks on the
/// person's own card and the copy persists past the loop.
#[test]
fn agent_dev_install_installs_and_persists() {
    let Ok(Request::Dev(mut options)) = parse(&words("dev --install")) else { panic!() };
    dev::agent_defaults(&mut options, false, true, true);
    assert!(options.install, "the install card is asked for");
    assert!(!options.remove_on_exit, "the installed copy stays when the loop ends");
    assert!(dev::AGENT_KEEP_HINT.contains("--install"));
}

/// `ext remove` drops cmux's installed record too, also when an older
/// `ext remove` already deleted the folder (12-05: `ext list` still showed it).
#[test]
fn installed_in_reads_the_apps_list_record() {
    let data = json!({"apps": [
        {"id": "local/pull-watch", "installed": true},
        {"id": "local/clock", "installed": false},
    ]});
    assert!(dev::installed_in(&data, "local/pull-watch"));
    assert!(!dev::installed_in(&data, "local/clock"));
    assert!(!dev::installed_in(&data, "local/none"));
    assert!(!dev::installed_in(&json!({}), "local/pull-watch"));
}

pub(super) fn words(text: &str) -> Vec<String> {
    text.split_whitespace().map(str::to_string).collect()
}

pub(super) fn dev_options(dir: &Path) -> DevOptions {
    DevOptions {
        dir: dir.to_path_buf(),
        once: true,
        remove_on_exit: false,
        install: false,
        build: None,
        build_timeout: dev::BUILD_TIMEOUT,
        bun: None,
        headless: false,
        every_size: false,
    }
}

pub(super) fn global(socket: &Path) -> GlobalArgs {
    GlobalArgs { socket: Some(socket.to_path_buf()), ..GlobalArgs::default() }
}

#[test]
fn parses_new_dev_list_remove_and_help() {
    assert_eq!(parse(&[]), Ok(Request::Help));
    assert_eq!(parse(&words("dev --help")), Ok(Request::Help));
    assert_eq!(
        parse(&words("new my-prs")),
        Ok(Request::New { name: "my-prs".into(), kind: "section".into(), dir: None, repo: None })
    );
    assert_eq!(
        parse(&words("new w --kind section --dir /tmp/w")),
        Ok(Request::New {
            name: "w".into(),
            kind: "section".into(),
            dir: Some("/tmp/w".into()),
            repo: None
        })
    );
    let Ok(Request::Dev(options)) = parse(&words("dev")) else { panic!("dev") };
    assert_eq!(options.dir, PathBuf::from("."));
    assert!(!options.once && !options.remove_on_exit && options.install);
    let Ok(Request::Dev(options)) =
        parse(&words("dev ext/x --once --remove-on-exit --no-install --build make"))
    else {
        panic!("dev with options")
    };
    assert_eq!(options.dir, PathBuf::from("ext/x"));
    assert!(options.once && options.remove_on_exit && !options.install);
    assert_eq!(options.build.as_deref(), Some("make"));
    let Ok(Request::Dev(options)) = parse(&words("dev --remove-on-exit --keep")) else {
        panic!("keep")
    };
    assert!(!options.remove_on_exit, "--keep after --remove-on-exit keeps");
    let Ok(Request::Dev(options)) = parse(&words("dev --no-install --install")) else {
        panic!("install")
    };
    assert!(options.install, "--install after --no-install asks");
    assert!(parse(&words("shot --install")).is_err(), "ext shot installs nothing");
    assert_eq!(options.build_timeout, dev::BUILD_TIMEOUT);
    let Ok(Request::Dev(options)) = parse(&words("dev --build-timeout 5")) else {
        panic!("build timeout")
    };
    assert_eq!(options.build_timeout, std::time::Duration::from_secs(5));
    assert_eq!(parse(&words("list")), Ok(Request::List));
    assert_eq!(parse(&words("reload")), Ok(Request::Reload { app: None }));
    assert_eq!(
        parse(&words("reload hello")),
        Ok(Request::Reload { app: Some("local/hello".into()) })
    );
    assert_eq!(parse(&words("reload acme/x")), Ok(Request::Reload { app: Some("acme/x".into()) }));
    assert_eq!(parse(&words("remove local/x")), Ok(Request::Remove { app: "local/x".into() }));
    for bad in [
        "new",
        "new Bad_Name",
        "new customize",
        "new a b",
        "dev a b",
        "dev --bogus",
        "dev --build",
        "dev --build-timeout",
        "dev --build-timeout 0",
        "dev --build-timeout soon",
        "remove",
        "remove acme/x",
        // An id names one folder in the local apps folder, never a path out of it.
        "remove local/../..",
        "remove local/../other",
        "remove local/local/x",
        "remove local/a/b",
        "remove local/",
        "remove local/customize",
        "list extra",
        "reload a b",
        "reload --all",
        "reload local/../x",
        "reload a/b/c",
        "frobnicate",
    ] {
        assert!(parse(&words(bad)).is_err(), "{bad}");
    }
}

#[test]
fn capabilities_parse_and_print_the_manifest_rows() {
    assert_eq!(parse(&words("capabilities")), Ok(Request::Capabilities { op: None }));
    assert_eq!(
        parse(&words("capabilities --op net.fetch")),
        Ok(Request::Capabilities { op: Some("net.fetch".into()) })
    );
    for bad in ["capabilities --op", "capabilities net.fetch", "capabilities --op a b"] {
        assert!(parse(&words(bad)).is_err(), "{bad}");
    }
    let table = cmux_app_manifest::Capabilities::get();
    let all = super::capabilities_table(&table.manifest_json(None).unwrap());
    assert!(all.starts_with("OP "), "{all}");
    let create =
        all.lines().find(|l| l.starts_with("workspace.create ")).expect("workspace.create");
    assert!(
        create.contains("workspace:write") && create.contains("mutation sensitive"),
        "{create}"
    );
    assert!(create.contains("with a command: workspace:execute"), "{create}");
    let fetch = all.lines().find(|l| l.starts_with("net.fetch ")).expect("net.fetch");
    assert!(fetch.contains("refused when sandboxed"), "{fetch}");
    assert!(all.contains("ops no app may call") && all.contains("cmux app API "), "{all}");
    assert!(all.contains("cmux customize docs") && all.contains("cmux customize prompts"), "{all}");
    let never = table.never().next().unwrap();
    let one = super::capabilities_table(&table.manifest_json(Some(never)).unwrap());
    assert!(one.lines().nth(1).unwrap().contains("never"), "{one}");
}

#[test]
fn ext_leaves_other_commands_alone() {
    assert_eq!(super::run_if_requested(&words("apps list")), None);
    assert_eq!(super::run_if_requested(&words("extensions")), None);
}

/// A new extension, as `ext new` writes it.
fn new_extension(root: &Path, name: &str) -> PathBuf {
    let dir = root.join(name);
    scaffold::scaffold(&dir, name, "section").unwrap();
    dir
}

#[test]
fn the_scaffold_is_a_valid_package_with_its_export_built() {
    let root = tempfile::tempdir().unwrap();
    let dir = new_extension(root.path(), "my-prs");
    let pkg = dev::load_package(&dir).unwrap_or_else(|errors| panic!("{errors:?}"));
    assert_eq!(pkg.id, "local/my-prs");
    assert_eq!(pkg.name, "my-prs");
    assert_eq!(pkg.manifest["name"], "My prs");
    assert_eq!(pkg.manifest["manifestVersion"], 2);
    let export = pkg.manifest["implements"]["cmux.section/1"]["export"].as_str().unwrap();
    let main = std::fs::read_to_string(dir.join("dist/main.js")).unwrap();
    let source = std::fs::read_to_string(dir.join("src/main.ts")).unwrap();
    assert!(source.contains(&format!("export const {export} = ")), "{export} in src/main.ts");
    assert!(main.contains(&format!("{export}: () => {export}")), "{export} is packed");
    assert!(main.contains("globalThis.__cmuxAppExports"), "dist/main.js hands its exports over");
    assert!(dir.join("cmux-app.d.ts").is_file() && dir.join("README.md").is_file());
    // Only what the daemon loads is copied: no sources, no types.
    let files = dev::package_files(&pkg).unwrap();
    assert_eq!(files, vec![PathBuf::from("cmux-app.json"), PathBuf::from("dist/main.js")]);
    assert!(scaffold::scaffold(&dir, "my-prs", "section").is_err(), "a folder with files stays");
}

#[test]
fn headless_loads_catalog_exports_without_invoking_commands() {
    let root = tempfile::tempdir().unwrap();
    let dir = root.path().join("hello");
    scaffold::scaffold(&dir, "hello", "command").unwrap();
    std::fs::write(
        dir.join("dist/main.js"),
        r#"function hello() { throw new Error("command invoked"); }
globalThis.__cmuxAppExports = Object.freeze({ hello });"#,
    )
    .unwrap();
    let mut options = dev_options(&dir);
    options.headless = true;
    let outcome = dev::once(&global(&root.path().join("no-daemon.sock")), &options, false);
    assert_eq!(outcome.phase, Phase::Done, "{:?}", outcome.errors);
    assert!(
        outcome.next.as_deref().is_some_and(|next| next.contains("loaded catalog command exports")),
        "{:?}",
        outcome.next
    );
}

#[test]
fn headless_rejects_catalog_commands_that_cannot_load() {
    let root = tempfile::tempdir().unwrap();
    let dir = root.path().join("hello");
    scaffold::scaffold(&dir, "hello", "command").unwrap();
    let mut options = dev_options(&dir);
    options.headless = true;
    let args = global(&root.path().join("no-daemon.sock"));
    for (script, expected) in [
        ("throw new Error('broken init')", "broken init"),
        ("globalThis.__cmuxAppExports = {}", "missing catalog command function: hello"),
        ("globalThis.__cmuxAppExports = { hello: 42 }", "missing catalog command function: hello"),
        (
            "globalThis.__cmuxAppExports = Object.create({ hello() {} })",
            "missing catalog command function: hello",
        ),
    ] {
        std::fs::write(dir.join("dist/main.js"), script).unwrap();
        let outcome = dev::once(&args, &options, false);
        assert_eq!(outcome.phase, Phase::Load, "{:?}", outcome.errors);
        assert!(
            outcome.errors.iter().any(|e| e.message.contains(expected)),
            "{:?}",
            outcome.errors
        );
    }
}

#[test]
fn headless_keeps_manifest_only_composer_extensions_load_free() {
    let root = tempfile::tempdir().unwrap();
    let dir = root.path().join("composer");
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(
        dir.join("cmux-app.json"),
        r#"{
          "manifestVersion": 2,
          "id": "local/composer",
          "name": "Composer",
          "version": "1.0.0",
          "description": "A manifest-only composer extension.",
          "engines": { "cmux": "^2.0" },
          "implements": {
            "cmux.composer.command/1": {
              "title": "Composer",
              "options": {
                "commands": [
                  { "name": "hello", "insert": "Say hello." }
                ]
              }
            }
          }
        }"#,
    )
    .unwrap();
    let mut options = dev_options(&dir);
    options.headless = true;
    let outcome = dev::once(&global(&root.path().join("no-daemon.sock")), &options, false);
    assert_eq!(outcome.phase, Phase::Done, "{:?}", outcome.errors);
    assert!(outcome.probe.is_none());
}

/// A folder outside a cmux checkout (a sample copied out, one a person
/// installs) has no copy of `cmux-extension-sdk`: the packer gets the SDK the
/// CLI carries, whole, so it builds with no install.
#[test]
fn the_packer_carries_the_sdk_so_a_folder_outside_a_checkout_builds() {
    let packer = tempfile::tempdir().unwrap();
    let entry = dev::write_packer(packer.path()).unwrap();
    let index = std::fs::read_to_string(&entry).unwrap();
    assert!(index.contains("export function section("), "the SDK's own source");
    // Check imports in every runtime module, including transitive imports and re-exports.
    for (path, source) in scaffold::runtime_sdk_files() {
        if !path.ends_with(".ts") {
            continue;
        }
        let parent = packer.path().join(path);
        let parent = parent.parent().unwrap();
        for line in source.lines().map(str::trim_start) {
            if !(line.starts_with("import ") || line.starts_with("export ")) {
                continue;
            }
            let specifier = line.split_once(" from ").map_or(&line[7..], |(_, from)| from);
            if let Some(quote @ ('"' | '\'')) = specifier.chars().next()
                && let Some((import, _)) = specifier[1..].split_once(quote)
                && import.starts_with('.')
            {
                assert!(parent.join(import).is_file(), "{path} imports missing {import}");
            }
        }
    }
    // `cmux-extension-sdk/customize`, written from this build's schema.
    let types = entry.parent().unwrap().join("generated/customize.ts");
    let schema = cmux_customize::schema::Schema::current();
    assert_eq!(
        std::fs::read_to_string(&types).ok(),
        Some(cmux_customize::schema::typescript(&schema)),
        "the customize types are carried with the SDK"
    );

    let Some(bun) = dev::find_bun() else {
        eprintln!("bun is not on PATH: the build half of this test needs it");
        return;
    };
    let root = tempfile::tempdir().unwrap();
    let dir = root.path().join("hello");
    std::fs::create_dir_all(dir.join("src")).unwrap();
    std::fs::write(
        dir.join("src/main.ts"),
        "import { section, Text } from \"cmux-extension-sdk\"\nexport const renderHello = section(() => Text(\"hi\"))\n",
    )
    .unwrap();
    let pkg = dev::Package {
        dir: dir.clone(),
        manifest: json!({}),
        id: "local/hello".into(),
        name: "hello".into(),
    };
    dev::build(&pkg, &dev::BuildPlan::Pack(bun), dev::BUILD_TIMEOUT)
        .unwrap_or_else(|problems| panic!("{problems:?}"));
    let main = std::fs::read_to_string(dir.join("dist/main.js")).unwrap();
    assert!(main.contains("var renderHello = section("), "{main}");
}

#[test]
fn package_files_refuse_links_and_paths_out_of_the_folder() {
    let root = tempfile::tempdir().unwrap();
    let dir = new_extension(root.path(), "linked");
    let secret = root.path().join("secret.txt");
    std::fs::write(&secret, "not the extension's").unwrap();
    let path = dir.join("cmux-app.json");
    let original: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    let with_files = |files: Value| {
        let mut manifest = original.clone();
        manifest["files"] = files;
        std::fs::write(&path, manifest.to_string()).unwrap();
        dev::load_package(&dir).unwrap_or_else(|errors| panic!("{errors:?}"))
    };

    // A `files` entry that is a link to a file outside the folder.
    std::os::unix::fs::symlink(&secret, dir.join("notes.txt")).unwrap();
    let error = dev::package_files(&with_files(json!(["dist/", "notes.txt"]))).unwrap_err();
    assert_eq!(error.file.as_deref(), Some("notes.txt"), "{error:?}");
    assert!(error.message.contains("symbolic link"), "{error:?}");

    // A link inside a listed folder is refused by its path too.
    std::os::unix::fs::symlink(&secret, dir.join("dist/leak.js")).unwrap();
    let error = dev::package_files(&with_files(json!(["dist/"]))).unwrap_err();
    assert_eq!(error.file.as_deref(), Some("dist/leak.js"), "{error:?}");
    std::fs::remove_file(dir.join("dist/leak.js")).unwrap();

    // A linked folder, and a path that climbs out.
    std::os::unix::fs::symlink(root.path(), dir.join("assets")).unwrap();
    let error = dev::package_files(&with_files(json!(["dist/", "assets/secret.txt"]))).unwrap_err();
    assert!(error.message.contains("symbolic link"), "{error:?}");
    // The manifest check may refuse a climbing path first; either way it is
    // never copied.
    let mut manifest = original.clone();
    manifest["files"] = json!(["dist/", "../secret.txt"]);
    std::fs::write(&path, manifest.to_string()).unwrap();
    if let Ok(pkg) = dev::load_package(&dir) {
        let error = dev::package_files(&pkg).unwrap_err();
        assert!(error.message.contains("outside the extension folder"), "{error:?}");
    }

    // Nothing linked: the listed files only.
    let files = dev::package_files(&with_files(json!(["dist/"]))).unwrap();
    assert_eq!(files, vec![PathBuf::from("cmux-app.json"), PathBuf::from("dist/main.js")]);
}

#[test]
fn an_invalid_manifest_names_its_file_and_field_and_exits_4() {
    let root = tempfile::tempdir().unwrap();
    let dir = new_extension(root.path(), "broken");
    let path = dir.join("cmux-app.json");
    let mut manifest: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    manifest["implements"]["cmux.section/1"]["options"]["defaultRegion"] = json!("left");
    std::fs::write(&path, manifest.to_string()).unwrap();
    // No daemon is needed to say so.
    let outcome =
        dev::once(&global(Path::new("/nonexistent/cmux.sock")), &dev_options(&dir), false);
    assert_eq!(outcome.phase, Phase::Manifest);
    assert_eq!(outcome.exit_code(), exit::MANIFEST_INVALID);
    let error = &outcome.errors[0];
    assert_eq!(error.file.as_deref(), Some("cmux-app.json"));
    assert!(error.field.as_deref().unwrap_or("").contains("defaultRegion"), "{error:?}");
    let json = outcome.to_json(&dir);
    assert_eq!(json["ok"], false);
    assert_eq!(json["phase"], "manifest");
    assert_eq!(json["exitCode"], 4);

    // A published id (with its repository) loads as local/NAME, the only publisher the local
    // folder holds (publish_tests); a store id with no repository is refused by the validator.
    manifest["implements"]["cmux.section/1"]["options"]["defaultRegion"] = json!("bottom");
    manifest["id"] = json!("acme/broken");
    manifest["repository"] = json!("https://github.com/acme/broken");
    std::fs::write(&path, manifest.to_string()).unwrap();
    assert_eq!(dev::load_package(&dir).unwrap().id, "local/broken");
    manifest.as_object_mut().unwrap().remove("repository");
    std::fs::write(&path, manifest.to_string()).unwrap();
    let errors = dev::load_package(&dir).unwrap_err();
    assert_eq!(errors[0].field.as_deref(), Some("/repository"), "{errors:?}");
}

/// A fresh clone: `src/main.ts` and no `dist/` (every example gitignores it). The build makes
/// `dist/main.js`, so the manifest check before the build does not ask for it; with nothing to
/// build, a missing main script is still a manifest error (exit 4).
#[test]
fn ext_dev_builds_a_fresh_folder_before_checking_its_main() {
    let root = tempfile::tempdir().unwrap();
    let dir = new_extension(root.path(), "fresh");
    let built = root.path().join("built-main.js");
    std::fs::copy(dir.join("dist/main.js"), &built).unwrap();
    std::fs::remove_dir_all(dir.join("dist")).unwrap();
    let local = root.path().join("state/apps/local");
    let fake = FakeDaemon::start(&local, "local/fresh", false);

    // `--build CMD` writes the main script.
    let mut options = dev_options(&dir);
    options.build = Some(format!("mkdir -p dist && cp '{}' dist/main.js", built.display()));
    let outcome = dev::once(&global(&fake.socket), &options, false);
    assert_eq!(outcome.phase, Phase::Done, "{:?}", outcome.errors);
    assert_eq!(outcome.build, Some("command"));
    assert!(local.join("fresh/dist/main.js").is_file(), "the built script is copied");

    // The packer writes it from `src/main.ts` when bun is on PATH.
    if let Some(bun) = dev::find_bun() {
        std::fs::remove_dir_all(dir.join("dist")).unwrap();
        let mut options = dev_options(&dir);
        options.bun = Some(bun);
        let outcome = dev::once(&global(&fake.socket), &options, false);
        assert_eq!(outcome.phase, Phase::Done, "{:?}", outcome.errors);
        assert_eq!(outcome.build, Some("pack"));
        assert!(dir.join("dist/main.js").is_file(), "the packer wrote the main script");
    } else {
        eprintln!("bun is not on PATH: the packer half of this test needs it");
    }

    // Nothing to build (no `--build`, and no bun for `src/main.ts`): still exit 4 at manifest,
    // with or without a daemon.
    std::fs::remove_dir_all(dir.join("dist")).ok();
    for socket in [fake.socket.clone(), PathBuf::from("/nonexistent/cmux.sock")] {
        let outcome = dev::once(&global(&socket), &dev_options(&dir), false);
        assert_eq!(outcome.phase, Phase::Manifest, "{:?}", outcome.errors);
        assert_eq!(outcome.exit_code(), exit::MANIFEST_INVALID);
        assert_eq!(outcome.build, None);
        let error = &outcome.errors[0];
        assert_eq!(error.field.as_deref(), Some("/runtime/main"), "{error:?}");
        assert!(error.message.contains("path.missing"), "{error:?}");
    }
    std::fs::remove_file(dir.join("src/main.ts")).unwrap();
    let outcome = dev::once(&global(&fake.socket), &dev_options(&dir), false);
    assert_eq!(outcome.phase, Phase::Manifest, "{:?}", outcome.errors);
    assert_eq!(outcome.exit_code(), exit::MANIFEST_INVALID);

    // A build that does not write the main script fails the check after it.
    std::fs::write(dir.join("src/main.ts"), "").unwrap();
    let mut options = dev_options(&dir);
    options.build = Some("true".into());
    let outcome = dev::once(&global(&fake.socket), &options, false);
    assert_eq!(outcome.phase, Phase::Manifest, "{:?}", outcome.errors);
    assert_eq!(outcome.errors[0].field.as_deref(), Some("/runtime/main"));
}

#[test]
fn a_failed_build_names_file_and_line_and_exits_5() {
    let root = tempfile::tempdir().unwrap();
    let dir = new_extension(root.path(), "nobuild");
    let mut options = dev_options(&dir);
    options.build = Some("echo 'src/main.ts:3:9: Expected \";\"' >&2; exit 1".into());
    let outcome = dev::once(&global(Path::new("/nonexistent/cmux.sock")), &options, false);
    assert_eq!(outcome.phase, Phase::Build);
    assert_eq!(outcome.exit_code(), exit::BUILD_FAILED);
    let error = &outcome.errors[0];
    assert_eq!(
        (error.file.as_deref(), error.line, error.column),
        (Some("src/main.ts"), Some(3), Some(9))
    );
    assert!(error.message.contains("Expected"), "{error:?}");

    // A build that hangs is stopped at its deadline, with what it started.
    let mut options = dev_options(&dir);
    options.build = Some("sleep 600 & sleep 600".into());
    options.build_timeout = std::time::Duration::from_secs(1);
    let started = std::time::Instant::now();
    let outcome = dev::once(&global(Path::new("/nonexistent/cmux.sock")), &options, false);
    assert!(started.elapsed() < std::time::Duration::from_secs(10), "{:?}", started.elapsed());
    assert_eq!(outcome.phase, Phase::Build);
    assert_eq!(outcome.exit_code(), exit::BUILD_FAILED);
    assert!(outcome.errors[0].message.contains("--build-timeout"), "{:?}", outcome.errors);
}

#[test]
fn build_output_positions_are_read_in_both_shapes() {
    let dir = Path::new("/work/ext");
    let bun = "1 | const a b = 2\n            ^\nerror: Expected \";\" but found \"b\"\n    at /work/ext/src/main.ts:1:9\n";
    let problems = dev::build_problems(bun, dir);
    assert_eq!(problems.len(), 1, "{problems:?}");
    assert_eq!(problems[0].file.as_deref(), Some("src/main.ts"));
    assert_eq!((problems[0].line, problems[0].column), (Some(1), Some(9)));
    assert_eq!(problems[0].message, "Expected \";\" but found \"b\"");
    let none = dev::build_problems("something broke\n", dir);
    assert_eq!(none[0].file, None);
    assert_eq!(none[0].message, "something broke");
    let load = dev::load_problem("init: dist/main.js:2:12 SyntaxError: unexpected token");
    assert_eq!(
        (load.file.as_deref(), load.line, load.column),
        (Some("dist/main.js"), Some(2), Some(12))
    );
}

#[test]
fn no_daemon_exits_3_with_the_reason() {
    let root = tempfile::tempdir().unwrap();
    let dir = new_extension(root.path(), "alone");
    let outcome = dev::once(&global(&root.path().join("missing.sock")), &dev_options(&dir), false);
    assert_eq!(outcome.phase, Phase::Daemon);
    assert_eq!(outcome.exit_code(), exit::NO_DAEMON);
    assert_eq!(outcome.app.as_deref(), Some("local/alone"));
    assert!(!outcome.errors[0].message.is_empty());
}

#[test]
fn the_watch_skips_reads_dot_files_and_node_modules() {
    use notify::event::{
        AccessKind, AccessMode, CreateKind, DataChange, Event, EventKind, ModifyKind,
    };
    let root = PathBuf::from("/work/ext");
    let roots = vec![root.clone()];
    let on = |kind, path: &str| Ok(Event::new(kind).add_path(root.join(path)));
    let write = || EventKind::Modify(ModifyKind::Data(DataChange::Any));
    assert!(dev::relevant(&on(write(), "src/main.ts"), &roots));
    assert!(dev::relevant(
        &on(EventKind::Access(AccessKind::Close(AccessMode::Write)), "cmux-app.json"),
        &roots
    ));
    assert!(!dev::relevant(
        &on(EventKind::Access(AccessKind::Open(AccessMode::Any)), "src/main.ts"),
        &roots
    ));
    assert!(!dev::relevant(&on(write(), "src/.main.ts.swp"), &roots));
    assert!(
        !dev::relevant(&on(write(), "src/.cmux-pack-entry.ts"), &roots),
        "the packer's wrapper"
    );
    assert!(!dev::relevant(
        &on(EventKind::Create(CreateKind::File), "node_modules/x/index.js"),
        &roots
    ));
    assert!(!dev::relevant(&on(write(), "src/main.ts~"), &roots));
    assert!(!dev::relevant(&Ok(Event::new(write()).add_path("/elsewhere/x.js".into())), &roots));
    assert!(dev::relevant(&Err(notify::Error::generic("lost events")), &roots));
}

/// A fake daemon on a Unix socket: `apps-list` names `local_dir`; a file
/// landing in it sends `apps-changed` (`local-reload`) for `app`, as the
/// daemon's folder watch does; `apps-mount` answers with a scene, or with an
/// init failure when the copied script holds `THROW_AT_INIT`. Started with
/// `start_hosting`, a mount runs the copied `dist/main.js` in the real QuickJS
/// app host instead (`host_scene`), so its scene is what the script renders.
pub(super) struct FakeDaemon {
    pub(super) socket: PathBuf,
    pub(super) requests: Arc<Mutex<Vec<Value>>>,
    /// The folder watch sends nothing, as a loaded Mac's file events that
    /// come too late: only an asked reload (`apps-reload-local`) answers.
    pub(super) watch_off: Arc<AtomicBool>,
    /// A daemon older than `apps-reload-local`: it refuses the request and
    /// reloads on its watch only.
    pub(super) old: Arc<AtomicBool>,
    _watcher: notify::RecommendedWatcher,
    _dir: cmux_unix_socket::TestDir,
}

impl FakeDaemon {
    pub(super) fn start(local_dir: &Path, app: &str, installed: bool) -> Self {
        Self::start_with(local_dir, app, installed, false)
    }

    /// An installed app whose mounts render in the real app host.
    pub(super) fn start_hosting(local_dir: &Path, app: &str) -> Self {
        Self::start_with(local_dir, app, true, true)
    }

    fn start_with(local_dir: &Path, app: &str, installed: bool, hosting: bool) -> Self {
        use notify::Watcher as _;
        let watch_off: Arc<AtomicBool> = Arc::default();
        let old: Arc<AtomicBool> = Arc::default();
        let muted = watch_off.clone();
        let dir = cmux_unix_socket::short_test_dir("cmux-ext");
        let socket = dir.path().join("daemon.sock");
        let listener = UnixListener::bind(&socket).unwrap();
        let clients: Arc<Mutex<Vec<Writer>>> = Arc::default();
        let requests: Arc<Mutex<Vec<Value>>> = Arc::default();
        std::fs::create_dir_all(local_dir).unwrap();
        let (watch_clients, watch_app) = (clients.clone(), app.to_string());
        let mut watcher = notify::recommended_watcher(move |event: notify::Result<notify::Event>| {
            let Ok(event) = event else { return };
            if matches!(event.kind, notify::EventKind::Access(_)) || muted.load(Ordering::SeqCst) {
                return;
            }
            let line = json!({"event": "apps-changed", "transaction": "local-reload", "app": watch_app});
            for client in watch_clients.lock().unwrap().iter() {
                let _ = send_line(client, &line);
            }
        })
        .unwrap();
        watcher.watch(local_dir, notify::RecursiveMode::Recursive).unwrap();
        let (local, app, seen) = (local_dir.to_path_buf(), app.to_string(), requests.clone());
        let serving_old = old.clone();
        std::thread::spawn(move || {
            for stream in listener.incoming() {
                let Ok(stream) = stream else { return };
                let writer: Writer = Arc::new(Mutex::new(stream.try_clone().unwrap()));
                clients.lock().unwrap().push(writer.clone());
                let (local, app, seen) = (local.clone(), app.clone(), seen.clone());
                let old = serving_old.clone();
                std::thread::spawn(move || {
                    serve(stream, &writer, &local, &app, (installed, hosting), &seen, &old);
                });
            }
        });
        Self { socket, requests, watch_off, old, _watcher: watcher, _dir: dir }
    }

    fn cmds(&self) -> Vec<String> {
        let requests = self.requests.lock().unwrap();
        requests.iter().filter_map(|r| r["cmd"].as_str().map(str::to_string)).collect()
    }
}

/// One client's socket, written by its `serve` thread and the folder watch.
type Writer = Arc<Mutex<UnixStream>>;

/// Writes `value` as one line in one `write_all` under the client's lock, so
/// the watch's `apps-changed` never lands inside a reply. (Two unlocked
/// `writeln!`s interleave serde_json's small writes; the client then drops the
/// torn line and its call waits out `REQUEST_DEADLINE`.)
fn send_line(writer: &Writer, value: &Value) -> std::io::Result<()> {
    let line = format!("{value}\n");
    writer.lock().unwrap().write_all(line.as_bytes())
}

fn serve(
    stream: UnixStream,
    writer: &Writer,
    local: &Path,
    app: &str,
    (installed, hosting): (bool, bool),
    seen: &Mutex<Vec<Value>>,
    old: &AtomicBool,
) {
    let name = app.trim_start_matches("local/");
    for line in BufReader::new(stream).lines() {
        let Ok(line) = line else { return };
        let request: Value = serde_json::from_str(&line).unwrap();
        seen.lock().unwrap().push(request.clone());
        let id = request["id"].clone();
        let reply = |data: Value| json!({"id": id, "ok": true, "data": data});
        let mut out = Vec::new();
        match request["cmd"].as_str().unwrap_or("") {
            "apps-list" => {
                let apps = if local.join(name).is_dir() {
                    vec![json!({"id": app, "version": "0.1.0", "installed": installed,
                        // As the daemon answers: an app never installed has the absent
                        // record (mirror.rs `absent`), which is not enabled.
                        "enabled": installed,
                        "hidden": false, "available": true, "bundle_dir": local.join(name),
                        "web_pages": served_web_pages(&local.join(name))})]
                } else {
                    vec![]
                };
                out.push(reply(json!({"revision": 1, "apps": apps, "local_dir": local})));
            }
            "apps-mount" => {
                out.push(reply(json!({})));
                let mount_id = request["mount_id"].clone();
                let script = std::fs::read_to_string(local.join(name).join("dist/main.js"))
                    .unwrap_or_default();
                if hosting {
                    let manifest: Value =
                        std::fs::read_to_string(local.join(name).join("cmux-app.json"))
                            .ok()
                            .and_then(|text| serde_json::from_str(&text).ok())
                            .unwrap_or_default();
                    let interface = request["interface"].as_str().unwrap_or("");
                    let export = manifest["implements"][interface]["export"].as_str().unwrap_or("");
                    // As the daemon does (cmux-tui-core apps/widgets.rs): a widget renders with
                    // `surface: "widget"`, which gives its ctx the host-owned now() clock.
                    let mut context = request["context"].clone();
                    if interface == "cmux.widget/1" && context.is_object() {
                        context["surface"] = json!("widget");
                    }
                    out.push(
                        match super::headless::host_scene(app, &script, export, &context) {
                            Ok(ops) => json!({"event": "apps-scene", "mount_id": mount_id, "ops": ops}),
                            Err(reason) => json!({"event": "apps-mount-failed", "mount_id": mount_id, "reason": reason}),
                        },
                    );
                } else if script.contains("THROW_IN_WIDGET") {
                    // A widget whose render throws: the daemon keeps it mounted, stale.
                    out.push(
                        json!({"event": "apps-widget-health", "mount_id": mount_id, "stale": true,
                        "reason": "render: dist/main.js:3:7 TypeError: ctx.nope is not a function",
                        "failures": 1, "retry_ms": 1000}),
                    );
                } else if script.contains("THROW_AT_INIT") {
                    out.push(json!({"event": "apps-mount-failed", "mount_id": mount_id,
                        "reason": "init: dist/main.js:2:12 SyntaxError: unexpected token"}));
                } else {
                    out.push(json!({"event": "apps-log", "app": app, "level": "info", "message": "rendered"}));
                    out.push(
                        json!({"event": "apps-scene", "mount_id": mount_id, "ops": hello_scene()}),
                    );
                }
            }
            // The capability manifest, when the test put a live types file
            // next to the local folder (`LIVE_TYPES`); else an older daemon's `{}`.
            "apps-capabilities" => {
                let live = local.parent().map(|state| state.join(LIVE_TYPES));
                match live.and_then(|path| std::fs::read_to_string(path).ok()) {
                    Some(types) => {
                        let digest = format!(
                            "{:x}",
                            types.len() * 31 + types.bytes().map(usize::from).sum::<usize>()
                        );
                        let mut data = json!({"apiVersion": "9.9.9", "typesDigest": digest});
                        if request["brief"] != true {
                            data["types"] = json!(types);
                        }
                        out.push(reply(data));
                    }
                    None => out.push(reply(json!({}))),
                }
            }
            // As the supervisor's `reload_local_now`: an unknown name is refused,
            // a script that does not load is named with its init error.
            "apps-reload" => {
                let asked = request["app"].as_str();
                let script = std::fs::read_to_string(local.join(name).join("dist/main.js"))
                    .unwrap_or_default();
                if asked == Some("local/older-daemon") {
                    // What a daemon from before `apps-reload` answers.
                    out.push(json!({"id": id, "ok": false, "error_code": "bad-request",
                        "error": "unknown variant `apps-reload`, expected one of `apps-list`, `apps-set`"}));
                } else if asked.is_some_and(|asked| asked != app) {
                    out.push(json!({"id": id, "ok": false, "error_code": "apps.local.unknown",
                        "error": format!("{} is not an extension in a local folder (local: {app})", asked.unwrap_or(""))}));
                } else if script.contains("THROW_AT_INIT") {
                    out.push(reply(json!({"reloaded": [], "removed": [], "refused": [{"app": app,
                        "reason": "init: dist/main.js:2:12 SyntaxError: unexpected token"}]})));
                } else {
                    out.push(reply(json!({"reloaded": [app], "refused": [], "removed": []})));
                }
            }
            // The daemon's pass: its events, then the reply (`Supervisor::reload_local_apps_now`).
            "apps-reload-local" if old.load(Ordering::SeqCst) => out.push(json!({
                "id": id, "ok": false, "error": "unknown command", "error_code": "parse"
            })),
            "apps-reload-local" => {
                if local.join(name).is_dir() {
                    out.push(
                        json!({"event": "apps-changed", "transaction": "local-reload", "app": app}),
                    );
                }
                out.push(reply(json!({})));
            }
            _ => out.push(reply(json!({}))),
        }
        for value in out {
            if send_line(writer, &value).is_err() {
                return;
            }
        }
    }
}

#[test]
fn once_loads_a_new_extension_then_reports_a_load_error_with_its_position() {
    let root = tempfile::tempdir().unwrap();
    let dir = new_extension(root.path(), "hello");
    let local = root.path().join("state/apps/local");
    let fake = FakeDaemon::start(&local, "local/hello", false);
    let options = dev_options(&dir);

    let outcome = dev::once(&global(&fake.socket), &options, false);
    assert_eq!(outcome.phase, Phase::Done, "{:?}", outcome.errors);
    assert_eq!(outcome.exit_code(), exit::OK);
    assert!(outcome.changed);
    assert!(outcome.reload_ms.is_some());
    assert_eq!(outcome.installed, Some(false));
    assert!(outcome.next.as_deref().unwrap_or("").contains("cmux apps install local/hello"));
    assert_eq!(outcome.probe.as_deref(), Some("cmux.section/1"));
    assert_eq!(outcome.placed[0]["where"], "sidebar, bottom region");
    assert!(outcome.logs.iter().any(|l| l["message"] == "rendered"), "{:?}", outcome.logs);
    let copy = local.join("hello");
    assert_eq!(outcome.folder.as_deref(), Some(copy.as_path()));
    assert!(copy.join("cmux-app.json").is_file() && copy.join("dist/main.js").is_file());
    assert!(
        !copy.join("src").exists() && !copy.join("cmux-app.d.ts").exists(),
        "sources stay home"
    );
    assert!(copy.join(dev::MARKER).is_file());
    let json = outcome.to_json(&dir);
    assert_eq!((json["ok"].clone(), json["phase"].clone()), (json!(true), json!("done")));
    assert_eq!(json["app"], "local/hello");
    assert!(json["reloadMs"].is_u64());
    // Not installed: a preview mount, which needs no install.
    let mounts: Vec<Value> = fake
        .requests
        .lock()
        .unwrap()
        .iter()
        .filter(|r| r["cmd"] == "apps-mount")
        .cloned()
        .collect();
    assert_eq!(mounts[0]["context"]["preview"], true);
    assert!(fake.cmds().contains(&"apps-unmount".to_string()), "the probe unmounts");

    // Nothing changed: no copy, the load is still checked.
    let again = dev::once(&global(&fake.socket), &options, false);
    assert_eq!(again.phase, Phase::Done, "{:?}", again.errors);
    assert!(!again.changed);
    assert!(again.reload_ms.is_some());

    // A script that does not load: exit 1 with its file and line.
    std::fs::write(dir.join("dist/main.js"), "// THROW_AT_INIT\nconst a b = 2\n").unwrap();
    let broken = dev::once(&global(&fake.socket), &options, false);
    assert_eq!(broken.phase, Phase::Load);
    assert_eq!(broken.exit_code(), exit::LOAD_FAILED);
    let error = &broken.errors[0];
    assert_eq!(
        (error.file.as_deref(), error.line, error.column),
        (Some("dist/main.js"), Some(2), Some(12))
    );
    assert!(broken.line().contains("the last good version stays live"), "{}", broken.line());

    // A widget whose render throws stays mounted and goes stale (let it crash): the probe
    // reports the render error at once, not a timeout.
    std::fs::write(dir.join("dist/main.js"), "// THROW_IN_WIDGET\n").unwrap();
    let stale = dev::once(&global(&fake.socket), &options, false);
    assert_eq!(stale.phase, Phase::Load, "{:?}", stale.errors);
    assert_eq!(stale.exit_code(), exit::LOAD_FAILED);
    assert!(stale.errors[0].message.contains("TypeError"), "{:?}", stale.errors);

    // `ext remove` drops the copy it made, and only that.
    assert_eq!(dev::remove_made_folder(&copy), Ok(true));
    assert!(!copy.exists());
}

/// The live types file the fake daemon serves as `apps-capabilities`.
const LIVE_TYPES: &str = "live-cmux-app.d.ts";

/// Hot reload of the API: `ext dev` writes the running cmux's typed global
/// into the project when it differs, on start and when the daemon's digest
/// moves; an unchanged digest fetches nothing more, and a daemon without the
/// manifest (older) changes nothing.
#[test]
fn ext_dev_writes_the_live_types_when_they_differ() {
    let root = tempfile::tempdir().unwrap();
    let dir = new_extension(root.path(), "typed");
    let local = root.path().join("state/apps/local");
    let fake = FakeDaemon::start(&local, "local/typed", true);
    let options = dev_options(&dir);
    let scaffolded = std::fs::read_to_string(dir.join(dev::TYPES_FILE)).unwrap();

    // An older daemon: no manifest, the file stays.
    let outcome = dev::once(&global(&fake.socket), &options, false);
    assert_eq!(outcome.phase, Phase::Done, "{:?}", outcome.errors);
    assert_eq!(outcome.types_updated, None);
    assert_eq!(std::fs::read_to_string(dir.join(dev::TYPES_FILE)).unwrap(), scaffolded);

    // A daemon whose API differs: the file becomes its text, once.
    // Next to the local folder, where the fake daemon looks.
    let live = root.path().join("state/apps").join(LIVE_TYPES);
    std::fs::write(&live, "declare const cmux: { newOp(): void }\n").unwrap();
    let outcome = dev::once(&global(&fake.socket), &options, false);
    assert_eq!(outcome.phase, Phase::Done, "{:?}", outcome.errors);
    assert_eq!(outcome.types_updated.as_deref(), Some("9.9.9"));
    assert!(outcome.line().contains("cmux-app.d.ts now matches this cmux"), "{}", outcome.line());
    assert_eq!(outcome.to_json(&dir)["typesUpdated"], "9.9.9");
    assert_eq!(
        std::fs::read_to_string(dir.join(dev::TYPES_FILE)).unwrap(),
        "declare const cmux: { newOp(): void }\n"
    );
    let again = dev::once(&global(&fake.socket), &options, false);
    assert_eq!(again.types_updated, None, "the same text is not written again");

    // One session: the digest is remembered, so a reload with no API change
    // asks only the brief answer; a moved digest (a new cmux) rewrites.
    let (sender, wakes) = std::sync::mpsc::channel();
    let daemon = super::daemon::Daemon::connect(&global(&fake.socket), sender, wakes).unwrap();
    let mut session = dev::Session::new(dir.clone(), &options, daemon);
    std::fs::write(dir.join(dev::TYPES_FILE), "stale").unwrap();
    assert_eq!(session.reload(true).types_updated.as_deref(), Some("9.9.9"));
    let full = |fake: &FakeDaemon| {
        let requests = fake.requests.lock().unwrap();
        requests.iter().filter(|r| r["cmd"] == "apps-capabilities" && r["brief"] != true).count()
    };
    let before = full(&fake);
    assert_eq!(session.reload(false).types_updated, None);
    assert_eq!(full(&fake), before, "an unchanged digest fetches no manifest");
    std::fs::write(&live, "declare const cmux: { newerOp(): void }\n").unwrap();
    assert_eq!(session.reload(false).types_updated.as_deref(), Some("9.9.9"));
    assert!(std::fs::read_to_string(dir.join(dev::TYPES_FILE)).unwrap().contains("newerOp"));
    assert!(
        !dir.join(format!(".{}.cmux-ext-dev", dev::TYPES_FILE)).exists(),
        "no staged file left"
    );

    // A folder that does not use the types gets none.
    let plain = root.path().join("plain");
    std::fs::create_dir_all(&plain).unwrap();
    assert!(!dev::write_types(&plain, "x").unwrap());
    assert!(!plain.join(dev::TYPES_FILE).exists());
}

#[test]
fn a_local_folder_ext_dev_did_not_make_is_left_alone() {
    let root = tempfile::tempdir().unwrap();
    let dir = new_extension(root.path(), "taken");
    let local = root.path().join("state/apps/local");
    std::fs::create_dir_all(local.join("taken")).unwrap();
    std::fs::write(local.join("taken/cmux-app.json"), "{}").unwrap();
    let fake = FakeDaemon::start(&local, "local/taken", true);
    let outcome = dev::once(&global(&fake.socket), &dev_options(&dir), false);
    assert_eq!(outcome.phase, Phase::Reload, "{:?}", outcome.errors);
    assert!(outcome.errors[0].message.contains("did not make it"), "{:?}", outcome.errors);
    assert_eq!(std::fs::read_to_string(local.join("taken/cmux-app.json")).unwrap(), "{}");
    assert!(dev::remove_made_folder(&local.join("taken")).is_err());
}

#[test]
fn the_fingerprint_follows_contents_and_skips_dot_files() {
    let root = tempfile::tempdir().unwrap();
    let dir = new_extension(root.path(), "prints");
    let before = dev::fingerprint(&dir);
    std::fs::write(dir.join("src/.main.ts.swp"), "typing").unwrap();
    assert_eq!(dev::fingerprint(&dir), before, "an editor's swap file is no change");
    std::fs::write(dir.join("src/main.ts"), "export function renderSection() {}\n").unwrap();
    assert_ne!(dev::fingerprint(&dir), before);
}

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
fn hello_scene() -> Value {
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
fn served_web_pages(package: &Path) -> Vec<Value> {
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

/// Seeded secrets on the wire (cmux_egress::capture): `ext search` sends a GitHub token only in
/// `Authorization` and the person's search words only in the query.
/// tests/egress_seeded.json names this test for `cmux_tui::cli::ext::share`.
#[test]
fn search_sends_the_github_token_only_in_authorization() {
    let _ = rustls::crypto::ring::default_provider().install_default();
    cmux_egress::capture::install().unwrap();
    let token = "SEEDextSearchToken-4b9e";
    let words = "SEEDextSearchWords-c07a";
    let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
    let _ = runtime.block_on(share::search_with(Some(words), Some(token)));
    let sent = cmux_egress::capture::requests_to("api.github.com");
    assert!(sent.iter().any(|r| r.target.starts_with("/search/repositories?")), "{sent:?}");
    let places = cmux_egress::capture::leaks(token);
    assert_eq!(places.len(), 1, "{places:?}");
    assert!(places[0].ends_with(": header authorization"), "{places:?}");
    let places = cmux_egress::capture::leaks(words);
    assert!(!places.is_empty(), "{sent:?}");
    assert!(places.iter().all(|p| p.ends_with(": target")), "{places:?}");
}
