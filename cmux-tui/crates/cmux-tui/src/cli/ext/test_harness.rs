//! Minimal test harness for in-tree `cli/ext/{kinds_tests,recipes_tests}.rs`.

use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use serde_json::{Value, json};

use super::DevOptions;
use super::dev;
use crate::cli::GlobalArgs;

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

pub(super) struct FakeDaemon {
    pub(super) socket: PathBuf,
    _watcher: notify::RecommendedWatcher,
    _dir: cmux_unix_socket::TestDir,
}

impl FakeDaemon {
    pub(super) fn start(local_dir: &Path, app: &str, installed: bool) -> Self {
        Self::start_with(local_dir, app, installed, false)
    }

    pub(super) fn start_hosting(local_dir: &Path, app: &str) -> Self {
        Self::start_with(local_dir, app, true, true)
    }

    fn start_with(local_dir: &Path, app: &str, installed: bool, hosting: bool) -> Self {
        use notify::Watcher as _;
        let dir = cmux_unix_socket::short_test_dir("cmux-ext");
        let socket = dir.path().join("daemon.sock");
        let listener = UnixListener::bind(&socket).unwrap();
        let clients: Arc<Mutex<Vec<Writer>>> = Arc::default();
        std::fs::create_dir_all(local_dir).unwrap();
        let (watch_clients, watch_app) = (clients.clone(), app.to_string());
        let mut watcher = notify::recommended_watcher(move |event: notify::Result<notify::Event>| {
            let Ok(event) = event else { return };
            if matches!(event.kind, notify::EventKind::Access(_)) {
                return;
            }
            let line =
                json!({"event": "apps-changed", "transaction": "local-reload", "app": watch_app});
            for client in watch_clients.lock().unwrap().iter() {
                let _ = send_line(client, &line);
            }
        })
        .unwrap();
        watcher.watch(local_dir, notify::RecursiveMode::Recursive).unwrap();
        let (local, app) = (local_dir.to_path_buf(), app.to_string());
        std::thread::spawn(move || {
            for stream in listener.incoming() {
                let Ok(stream) = stream else { return };
                let writer: Writer = Arc::new(Mutex::new(stream.try_clone().unwrap()));
                clients.lock().unwrap().push(writer.clone());
                let (local, app) = (local.clone(), app.clone());
                std::thread::spawn(move || serve(stream, &writer, &local, &app, (installed, hosting)));
            }
        });
        Self { socket, _watcher: watcher, _dir: dir }
    }
}

type Writer = Arc<Mutex<UnixStream>>;

fn send_line(writer: &Writer, value: &Value) -> std::io::Result<()> {
    let line = format!("{value}\n");
    writer.lock().unwrap().write_all(line.as_bytes())
}

fn served_web_pages(package: &Path) -> Vec<Value> {
    let Ok(text) = std::fs::read_to_string(package.join("cmux-app.json")) else { return vec![] };
    let Ok(manifest) = serde_json::from_str::<Value>(&text) else { return vec![] };
    cmux_app_manifest::web_pages(&manifest)
        .into_iter()
        .map(|p| {
            json!({ "interface": p.interface, "root": p.root, "entry": p.entry, "symbol": p.symbol })
        })
        .collect()
}

fn serve(
    stream: UnixStream,
    writer: &Writer,
    local: &Path,
    app: &str,
    (installed, hosting): (bool, bool),
) {
    let name = app.trim_start_matches("local/");
    for line in BufReader::new(stream).lines() {
        let Ok(line) = line else { return };
        let request: Value = serde_json::from_str(&line).unwrap();
        let id = request["id"].clone();
        let reply = |data: Value| json!({"id": id, "ok": true, "data": data});
        let mut out = Vec::new();
        match request["cmd"].as_str().unwrap_or("") {
            "apps-list" => {
                let apps = if local.join(name).is_dir() {
                    vec![json!({"id": app, "version": "0.1.0", "installed": installed,
                        "enabled": installed, "hidden": false, "available": true,
                        "bundle_dir": local.join(name),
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
                    let export =
                        manifest["implements"][interface]["export"].as_str().unwrap_or("");
                    let mut context = request["context"].clone();
                    if interface == "cmux.widget/1" && context.is_object() {
                        context["surface"] = json!("widget");
                    }
                    out.push(
                        match super::headless::host_scene(app, &script, export, &context) {
                            Ok(ops) => {
                                json!({"event": "apps-scene", "mount_id": mount_id, "ops": ops})
                            }
                            Err(reason) => {
                                json!({"event": "apps-mount-failed", "mount_id": mount_id, "reason": reason})
                            }
                        },
                    );
                } else {
                    out.push(json!({"event": "apps-scene", "mount_id": mount_id, "ops": []}));
                }
            }
            "apps-capabilities" => out.push(reply(json!({}))),
            "apps-reload-local" => {
                if local.join(name).is_dir() {
                    out.push(json!({"event": "apps-changed", "transaction": "local-reload", "app": app}));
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
