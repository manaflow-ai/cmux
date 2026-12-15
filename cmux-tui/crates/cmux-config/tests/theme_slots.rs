//! `appearance.theme` is one light and one dark color scheme (Leo, 2026-12-11: "users can have a
//! specific light theme and a specific dark theme"). Every writer goes through the owner: one name
//! edits its own side's slot and keeps the other, and a single name saved by an older cmux moves
//! once into its slot.

use std::path::PathBuf;

use cmux_config::managed::FixedManagedReader;
use cmux_config::{
    ConfigStore, Domains, Edit, EditKind, FileRead, ManagedPreferences, Op, Origin, Schema, State,
    Target, TeamPolicyLayer, WriteMeta, apply,
};
use serde_json::{Value, json};

fn state_with(text: &str) -> State {
    State::new(
        Schema::embedded(),
        FileRead::Text(text.to_string()),
        ManagedPreferences::default(),
        TeamPolicyLayer::default(),
        Domains::default(),
        7,
    )
}

fn theme_of(text: &str) -> Value {
    let root: Value = serde_json::from_str(text).expect("JSON");
    root.pointer("/appearance/theme")
        .or_else(|| root.get("appearance.theme"))
        .cloned()
        .unwrap_or(Value::Null)
}

fn set(text: &str, value: &str, exact: bool) -> String {
    let meta = WriteMeta { origin: Origin::User, ..WriteMeta::default() };
    let target = Target::Key("appearance.theme".to_string());
    let op = if exact {
        let kind = EditKind::SetExact(json!(value));
        Op::Edit { edits: vec![Edit { target, kind }], meta }
    } else {
        Op::Set { target, value: json!(value), meta }
    };
    apply(&state_with(text), op).expect("the write applies").write.expect("the file changes")
}

#[test]
fn one_name_edits_its_own_slot_and_keeps_the_other() {
    for exact in [false, true] {
        // Unset: the other side takes the default.
        assert_eq!(
            theme_of(&set("{}", "Nord", exact)),
            "light:Apple System Colors Light,dark:Nord"
        );
        let pair =
            r#"{ "appearance": { "theme": "light:Catppuccin Latte,dark:Catppuccin Mocha" } }"#;
        assert_eq!(
            theme_of(&set(pair, "Rose Pine Dawn", exact)),
            "light:Rose Pine Dawn,dark:Catppuccin Mocha"
        );
        assert_eq!(theme_of(&set(pair, "Dracula", exact)), "light:Catppuccin Latte,dark:Dracula");
        // A dotted spelling is read the same way.
        let dotted = r#"{ "appearance.theme": "light:Catppuccin Latte,dark:Nord" }"#;
        assert_eq!(theme_of(&set(dotted, "Dracula", exact)), "light:Catppuccin Latte,dark:Dracula");
        // A pair and a theme of no known side are stored as written.
        assert_eq!(
            theme_of(&set("{}", "light:Nord Light,dark:Nord", exact)),
            "light:Nord Light,dark:Nord"
        );
        assert_eq!(theme_of(&set(pair, "/tmp/my-own-theme", exact)), "/tmp/my-own-theme");
    }
}

struct Dirs(PathBuf);

impl Dirs {
    fn new(name: &str) -> Dirs {
        let root =
            std::env::temp_dir().join(format!("cmux-theme-slots-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(root.join("state")).unwrap();
        Dirs(root)
    }
    fn config(&self) -> PathBuf {
        self.0.join("cmux-next.json")
    }
    fn open(&self) -> ConfigStore {
        let reader = Box::new(FixedManagedReader(ManagedPreferences::default()));
        ConfigStore::open(self.config(), None, Some(self.0.join("state")), reader)
    }
    fn theme(&self) -> Value {
        theme_of(&std::fs::read_to_string(self.config()).unwrap())
    }
}

impl Drop for Dirs {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

#[test]
fn a_single_saved_name_moves_once_into_its_slot() {
    // Leo's screenshot: Color scheme Claude Light (a light scheme) under Interface theme Dark.
    let dirs = Dirs::new("light");
    std::fs::write(dirs.config(), r#"{ "appearance": { "theme": "Claude Light" } }"#).unwrap();
    drop(dirs.open());
    assert_eq!(dirs.theme(), "light:Claude Light,dark:Apple System Colors");
    // Once: a single name written by hand afterwards stays as written.
    std::fs::write(dirs.config(), r#"{ "appearance": { "theme": "Nord" } }"#).unwrap();
    drop(dirs.open());
    assert_eq!(dirs.theme(), "Nord");

    let dirs = Dirs::new("dark");
    std::fs::write(dirs.config(), r#"{ "appearance.theme": "Catppuccin Mocha" }"#).unwrap();
    drop(dirs.open());
    assert_eq!(dirs.theme(), "light:Apple System Colors Light,dark:Catppuccin Mocha");

    // A pair and a theme of no known side are left alone.
    for kept in ["light:Catppuccin Latte,dark:Nord", "My Own Theme"] {
        let dirs = Dirs::new("kept");
        let text = format!(r#"{{ "appearance": {{ "theme": "{kept}" }} }}"#);
        std::fs::write(dirs.config(), &text).unwrap();
        drop(dirs.open());
        assert_eq!(dirs.theme(), kept);
    }
}
