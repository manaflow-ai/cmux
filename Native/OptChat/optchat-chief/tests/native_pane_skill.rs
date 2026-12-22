//! Every Chief gets cmux-native-pane, the steps that build a native macOS app (a SwiftUI or
//! AppKit view) and show it in a cmux pane, and the web custom-pane skill sends that ask there.
//! It is the one text acpmux gives every agent cmux starts (skills/cmux-native-pane).

use optchat_chief::skills;

#[test]
fn the_native_pane_skill_ships_to_every_chief() {
    let dir = tempfile::tempdir().unwrap();
    let shared = skills::shared_dir(&dir.path().join("default"));
    let written = skills::install_builtin(&shared).unwrap();
    assert!(
        written.contains(&"cmux-native-pane".to_owned()),
        "{written:?}"
    );
    let loaded = skills::load(&shared, &skills::chief_dir(&dir.path().join("default")));
    let skill = loaded
        .iter()
        .find(|s| s.name == "cmux-native-pane")
        .expect("cmux-native-pane loads");
    for word in ["macOS app", "SwiftUI", "AppKit", "pane"] {
        assert!(skill.description.contains(word), "{}", skill.description);
    }
    let text = std::fs::read_to_string(&skill.path).unwrap();
    assert!(
        text.contains("cmux-managed: true"),
        "the host may rewrite it"
    );
    // Literal steps, in order: the project and its view handed to the SDK, then build.sh (the SDK
    // at the running app's own commit, linked, an ad hoc signature), the check, the open that
    // waits for the person's click, then a look at the pane's picture and the iteration.
    let steps = [
        ".package(path: \"CmuxRemoteLayerKit\")",
        // Several tabs of one app, each with its own saved state, by default.
        "@CmuxStorage(\"count\")",
        "RemoteLayerApplication.shared",
        "RemoteLayerHelper(name: \"$NAME\") { open, cmux in",
        "RemoteLayerSurface(rootView: ContentView())",
        "--version | awk '$1 == \"app\"",
        "sparse-checkout set --no-cone /Packages/Shared/CmuxRemoteLayerKit/",
        "--depth 1 --filter=blob:none origin \"$COMMIT\"",
        "ln -sfn \"$SDK\" \"$DIR/CmuxRemoteLayerKit\"",
        // Sealed: library validation in effect, or cmux asks about each start of an added helper.
        "codesign --force --sign - --options runtime",
        "helper check \"$APP\"",
        "helper open \"$APP\" --pane \"$PANE\" --focus",
        "helper shot \"$TAB\" --out",
        "helper reload",
        "helper state",
    ];
    let mut at = 0;
    for step in steps {
        let found = text[at..]
            .find(step)
            .unwrap_or_else(|| panic!("{step:?} missing or out of order"));
        at += found + step.len();
    }
    // What only the person does, and the pane's states an agent reads.
    for word in [
        "must not try",
        "Use This Build",
        "two minutes",
        "declined",
        "timed_out",
        "not_signed",
        "not_sealed",
        "disable-library-validation",
        "not_responding",
        "protocol",
        "onLiveResize",
        "scope: .shared",
        "surface.storage",
        "surface.link",
        "sizingOptions = []",
        // The pane sizes the view: never a minimum past a pane's, and the shot shows the result.
        "Never give the view a minimum size larger",
        "minWidth: 900",
        "GeometryReader",
        "aspectRatio",
        "after every build",
        "outside_cmux",
        "no_picture",
    ] {
        assert!(text.contains(word), "skill lacks {word:?}");
    }
}

#[test]
fn the_custom_pane_skill_sends_a_native_app_to_the_native_pane_skill() {
    let custom = skills::BUILTIN
        .iter()
        .find(|(name, _)| *name == "cmux-custom-pane")
        .map(|(_, text)| *text)
        .unwrap();
    let (_, description) = skills::front_matter(custom).unwrap();
    assert!(description.contains("cmux-native-pane"), "{description}");
    let native = skills::BUILTIN
        .iter()
        .find(|(name, _)| *name == "cmux-native-pane")
        .map(|(_, text)| *text)
        .unwrap();
    let (_, description) = skills::front_matter(native).unwrap();
    assert!(
        description.contains("Not for a web or HTML panel"),
        "{description}"
    );
}
