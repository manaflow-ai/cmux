//! Parity with ChiefTeleportChip's `show()` / `updateLayer()` choices, through `dock.teleport_chip`.

use cmux_home_rules::call;
use serde_json::{Value, json};

fn chip(request: Value) -> Value {
    call("dock.teleport_chip", &request).expect("dock.teleport_chip")
}

#[test]
fn this_mac_plain_is_here_in_secondary_ink() {
    let c = chip(json!({"phase": "idle", "location": "thisMac", "style": "plain"}));
    assert_eq!(c["tone"], "here");
    assert_eq!(c["place"], "thisMac");
    assert_eq!(c["text"], "place");
    assert_eq!(c["symbol"], "laptopcomputer");
    assert_eq!(c["labelInk"], "secondary");
    assert_eq!(c["glyphInk"], "secondary");
    assert_eq!(c["chevronInk"], "tertiary");
    assert_eq!(c["fill"], Value::Null);
    assert_eq!(c["padding"], 2);
    assert_eq!(c["dotInk"], "tertiary");
    assert_eq!(c["tooltip"], false);
    assert_eq!(c["chevronSymbol"], "chevron.down");
}

#[test]
fn a_fork_on_this_mac_names_it_and_away_does_not() {
    let here =
        chip(json!({"phase": "done", "location": "thisMac", "style": "plain", "hasFork": true}));
    assert_eq!(here["text"], "withFork");
    let away = chip(
        json!({"phase": "rolledBack", "location": "cloud", "style": "plain", "hasFork": true}),
    );
    assert_eq!(away["text"], "place");
    assert_eq!(away["tone"], "away");
    assert_eq!(away["symbol"], "cloud");
    assert_eq!(away["labelInk"], "secondary", "plain keeps away quiet");
    let badge = chip(
        json!({"phase": "idle", "location": "host", "style": "awayBadge", "hasCurrentTitle": true}),
    );
    assert_eq!(badge["place"], "current");
    assert_eq!(badge["symbol"], "macmini");
    assert_eq!(badge["labelInk"], "primary");
    assert_eq!(badge["fill"], "selection");
    assert_eq!(badge["dotInk"], "primary");
    let badge_here = chip(json!({"phase": "idle", "location": "thisMac", "style": "awayBadge"}));
    assert_eq!(badge_here["fill"], Value::Null);
}

#[test]
fn a_running_move_shows_its_status_line_or_the_place() {
    for phase in ["checking", "moving", "verifying"] {
        let c = chip(
            json!({"phase": phase, "location": "thisMac", "style": "plain", "hasStatusLine": true, "hasFork": true}),
        );
        assert_eq!(c["tone"], "running");
        assert_eq!(c["text"], "status");
        assert_eq!(c["symbol"], "arrow.triangle.2.circlepath");
        assert_eq!(c["labelInk"], "primary");
    }
    let back = chip(json!({"phase": "rollingBack", "location": "cloud", "style": "plain"}));
    assert_eq!(back["text"], "place");
    assert_eq!(back["symbol"], "arrow.uturn.backward");
    let failed = chip(
        json!({"phase": "failed", "location": "cloud", "style": "dot", "hasStatusLine": true}),
    );
    assert_eq!(failed["tone"], "failed");
    assert_eq!(failed["symbol"], "exclamationmark.triangle");
    assert_eq!(failed["labelInk"], "danger");
    assert_eq!(failed["dotInk"], "danger");
    assert_eq!(failed["showsDot"], true);
    assert_eq!(failed["showsGlyph"], false);
    assert_eq!(failed["showsChevron"], false);
}

#[test]
fn each_style_shapes_the_chip() {
    let field = chip(json!({"phase": "idle", "location": "thisMac", "style": "field"}));
    assert_eq!(field["labelInk"], "primary");
    assert_eq!(field["chevronInk"], "primary");
    assert_eq!(field["fill"], "selection");
    assert_eq!(field["fieldShape"], true);
    assert_eq!(field["padding"], 8);
    assert_eq!(field["chevronSymbol"], "chevron.up.chevron.down");
    let capsule = chip(json!({"phase": "idle", "location": "thisMac", "style": "capsule"}));
    assert_eq!(capsule["fill"], "hover");
    assert_eq!(capsule["borderWidth"], 0);
    let outline = chip(json!({"phase": "idle", "location": "thisMac", "style": "outline"}));
    assert_eq!(outline["fill"], Value::Null);
    assert_eq!(outline["borderWidth"], 1);
    assert_eq!(outline["padding"], 8);
    let icon = chip(json!({"phase": "idle", "location": "thisMac", "style": "iconOnly"}));
    assert_eq!(icon["showsText"], false);
    assert_eq!(icon["showsChevron"], false);
    assert_eq!(icon["showsGlyph"], true);
    assert_eq!(icon["tooltip"], true);
    assert_eq!(icon["padding"], 2);
}
