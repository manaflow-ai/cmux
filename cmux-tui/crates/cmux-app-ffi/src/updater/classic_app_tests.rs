use super::*;

const HOST: &str = "com.cmuxterm.app";
const CLASSIC: &str = "com.cmuxterm.app.staging.classic";

struct Mac {
    home: PathBuf,
    bundle: PathBuf,
}

impl Mac {
    fn new(name: &str) -> Mac {
        Mac::with_ids(name, HOST, CLASSIC, HOST)
    }

    fn with_ids(name: &str, host: &str, classic: &str, carried_by: &str) -> Mac {
        let root =
            std::env::temp_dir().join(format!("cmux-classic-app-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        let mac = Mac { home: root.join("home"), bundle: root.join("cmux.app") };
        app(&mac.bundle, &[("CFBundleIdentifier", host)]);
        app(
            &mac.bundle.join(NESTED),
            &[
                ("CFBundleIdentifier", classic),
                ("CFBundleName", "cmux Classic"),
                ("CFBundleVersion", "113"),
                (HOST_KEY, carried_by),
            ],
        );
        mac
    }

    fn call(&self, op: &str) -> Value {
        let request = json!({ "home": self.home, "bundle": self.bundle, "items": [] });
        super::super::call(op, &request).unwrap()
    }

    fn pair(&self) -> Pair {
        Pair::read(&self.home, &self.bundle).unwrap()
    }

    fn support(&self, path: &str) -> PathBuf {
        self.home.join("Library/Application Support").join(path)
    }

    fn write(&self, path: &str, text: &str) {
        let path = self.support(path);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, text).unwrap();
    }

    fn read(&self, path: &str) -> Option<String> {
        fs::read_to_string(self.support(path)).ok()
    }
}

fn app(at: &Path, keys: &[(&str, &str)]) {
    let mut info = plist::Dictionary::new();
    info.insert("CFBundleExecutable".into(), "cmux".into());
    for (key, value) in keys {
        info.insert((*key).into(), (*value).into());
    }
    fs::create_dir_all(at.join("Contents/MacOS")).unwrap();
    fs::create_dir_all(at.join("Contents/_CodeSignature")).unwrap();
    plist::Value::Dictionary(info).to_file_xml(at.join("Contents/Info.plist")).unwrap();
    fs::write(at.join("Contents/MacOS/cmux"), "code").unwrap();
    fs::write(at.join("Contents/_CodeSignature/CodeResources"), "seal").unwrap();
}

#[test]
fn the_first_open_brings_classics_files_and_leaves_the_originals() {
    let mac = Mac::new("first");
    let files = [
        ("cmux/session-ID.json", "windows"),
        ("cmux/session-ID-previous.json", "before"),
        ("cmux/session-ID-scrollback/panel.json", "lines"),
        ("cmux/session-history/session-ID-2026.json", "old"),
        ("cmux/agent-journal-ID.sqlite3", "journal"),
        ("cmux/agent-journal-ID.sqlite3-wal", "wal"),
        ("cmux/closed-item-history-ID.json", "closed"),
        ("cmux/notification-feed-history-ID.json", "feed"),
        ("ID/config.ghostty", "font-size = 14"),
        ("ID/browser_history.json", "pages"),
        ("ID/BrowserProfiles/work/history.json", "work pages"),
    ];
    for (path, text) in files {
        mac.write(&path.replace("ID", HOST), text);
    }
    assert_eq!(mac.call("classic_app.copy_data")["ok"], true);
    for (path, text) in files {
        assert_eq!(mac.read(&path.replace("ID", CLASSIC)).as_deref(), Some(text), "{path}");
        assert_eq!(mac.read(&path.replace("ID", HOST)).as_deref(), Some(text), "{path}");
    }
}

#[test]
fn nexts_files_and_other_channels_stay_where_they_are() {
    let mac = Mac::new("others");
    mac.write("com.cmuxterm.app/Chromium/Cookies", "next");
    mac.write("cmux/session-com.cmuxterm.app.nightly.json", "nightly");
    mac.write("cmux/session-com.cmuxterm.app.nightly-previous.json", "nightly");
    let reply = mac.call("classic_app.copy_data");
    assert_eq!(reply, json!({ "ok": true, "copied": [] }));
    assert!(!mac.support(CLASSIC).exists());
}

#[test]
fn classics_work_survives_every_later_open() {
    let mac = Mac::new("later");
    mac.write("cmux/session-com.cmuxterm.app.json", "replaced by NEXT");
    // The copy stopped before it was recorded, after this file landed.
    mac.write(&format!("cmux/session-{CLASSIC}.json"), "made in Classic");
    mac.call("classic_app.copy_data");
    assert_eq!(
        mac.read(&format!("cmux/session-{CLASSIC}.json")).as_deref(),
        Some("made in Classic")
    );

    assert_eq!(mac.call("classic_app.inspect")["copied"], false);
    assert_eq!(mac.call("classic_app.finish_copy"), json!(true));
    assert_eq!(mac.call("classic_app.inspect")["copied"], true);
    // Deleted in Classic after the copy: it stays deleted.
    fs::remove_file(mac.support(&format!("cmux/session-{CLASSIC}.json"))).unwrap();
    mac.call("classic_app.copy_data");
    assert_eq!(mac.read(&format!("cmux/session-{CLASSIC}.json")), None);
}

#[test]
fn a_linked_config_stays_linked_to_the_same_file() {
    let mac = Mac::new("linked");
    mac.write("dotfiles/ghostty", "theme = x");
    fs::create_dir_all(mac.support(HOST)).unwrap();
    std::os::unix::fs::symlink("../dotfiles/ghostty", mac.support("com.cmuxterm.app/config"))
        .unwrap();
    mac.call("classic_app.copy_data");
    let copy = mac.support(CLASSIC).join("config");
    assert!(copy.is_symlink());
    assert_eq!(fs::read_to_string(copy).unwrap(), "theme = x");
}

#[test]
fn a_copy_that_fails_says_so_and_is_not_recorded() {
    let mac = Mac::new("fails");
    mac.write("cmux/session-com.cmuxterm.app.json", "windows");
    // A file where Classic's folder has to go.
    mac.write("com.cmuxterm.app/config", "x");
    mac.write(CLASSIC, "in the way");
    let reply = mac.call("classic_app.copy_data");
    assert_eq!(reply["ok"], false);
    assert!(!reply["error"].as_str().unwrap().is_empty());
    assert_eq!(mac.call("classic_app.inspect")["copied"], false);
}

#[test]
fn a_classic_that_would_share_nexts_identity_is_refused() {
    for (name, classic, carried_by) in [
        ("same-id", HOST, HOST),
        // Classic reads an id it does not know as stable: stable's socket, and its own updates.
        ("unknown-id", "com.cmuxterm.app.classic", HOST),
        ("other-host", CLASSIC, "com.cmuxterm.app.nightly"),
    ] {
        let mac = Mac::with_ids(name, HOST, classic, carried_by);
        assert_eq!(mac.call("classic_app.inspect"), Value::Null, "{name}");
    }
}

#[test]
fn preferences_leave_nexts_and_this_macs_identity_behind() {
    let keys = [
        "appearanceMode",
        "cmuxWelcomeShown",
        "terminal.autoResumeAgentSessions",
        "SUAutomaticallyUpdate",
        "cmux.next.sidebar",
        "cmuxNext.daemonSocket",
        "mobileHost.deviceID",
        "mobile.iOSPairingHost.enabled",
    ];
    let plan = super::super::call("classic_app.preferences", &json!({ "keys": keys })).unwrap();
    assert_eq!(
        plan["copy"],
        json!(["appearanceMode", "cmuxWelcomeShown", "terminal.autoResumeAgentSessions"])
    );
    assert_eq!(plan["set"]["terminal.autoResumeAgentSessions"], false);
    assert_eq!(plan["set"]["systemWideHotkey.enabled"], false);
}

fn plain_copy(source: &Path, target: &Path) -> Result<(), String> {
    copy_tree(source, target).map_err(|e| e.to_string())
}

#[test]
fn staging_keeps_the_copy_until_next_carries_other_bytes() {
    let mac = Mac::new("stage");
    let tools = Tools { copy: plain_copy, check: |_, _| Ok(()) };
    let app = stage(&mac.pair(), &tools).unwrap();
    assert!(!app.starts_with(&mac.bundle));
    let refuses = Tools { copy: |_, _| Err("copied again".into()), check: |_, _| Ok(()) };
    assert_eq!(stage(&mac.pair(), &refuses).as_ref(), Ok(&app));

    fs::write(mac.bundle.join(NESTED).join("Contents/MacOS/cmux"), "newer").unwrap();
    stage(&mac.pair(), &tools).unwrap();
    assert_eq!(fs::read_to_string(app.join("Contents/MacOS/cmux")).unwrap(), "newer");
}

#[test]
fn a_copy_with_a_bad_signature_never_replaces_the_good_one() {
    let mac = Mac::new("signature");
    let app = stage(&mac.pair(), &Tools { copy: plain_copy, check: |_, _| Ok(()) }).unwrap();
    fs::write(mac.bundle.join(NESTED).join("Contents/MacOS/cmux"), "tampered").unwrap();
    let bad = Tools { copy: plain_copy, check: |_, _| Err("signature".into()) };
    assert_eq!(stage(&mac.pair(), &bad), Err("signature".into()));
    assert_eq!(fs::read_to_string(app.join("Contents/MacOS/cmux")).unwrap(), "code");
    assert!(!mac.pair().folder().join(".staging.app").exists());
}
