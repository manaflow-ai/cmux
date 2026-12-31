use serde_json::{Value, json};

use super::{Surface, check, contrast, scenes_in};

/// A scene of `nodes` (`(type, props)`) under one VStack root.
fn scene(nodes: &[(&str, Value)]) -> Value {
    let mut ops =
        vec![json!({"op": "create", "id": "root", "type": "VStack", "props": {"spacing": 4}})];
    let mut children = Vec::new();
    for (i, (kind, props)) in nodes.iter().enumerate() {
        let id = format!("n{i}");
        ops.push(json!({"op": "create", "id": id, "type": kind, "props": props}));
        children.push(id);
    }
    ops.push(json!({"op": "children", "id": "root", "children": children}));
    ops.push(json!({"op": "root", "id": "root"}));
    Value::Array(ops)
}

fn checks(ops: &Value, surface: Surface) -> Vec<&'static str> {
    check(&[ops], surface).iter().map(|f| f.check).collect()
}

#[test]
fn a_view_on_the_scales_has_no_design_warnings() {
    let ops = scene(&[
        ("Text", json!({"text": "72°", "font": 34, "weight": "semibold", "lineLimit": 1})),
        (
            "Text",
            json!({"text": "Sunny", "font": 13, "weight": "semibold", "color": "accent", "lineLimit": 1}),
        ),
        ("Text", json!({"text": "H 75 L 60", "font": 12, "color": "secondary", "lineLimit": 1})),
    ]);
    assert_eq!(checks(&ops, Surface::Widget), Vec::<&str>::new());
}

#[test]
fn an_off_scale_font_size_names_the_nearest_roles() {
    let ops = scene(&[("Text", json!({"text": "9:41", "font": 40, "lineLimit": 1}))]);
    let findings = check(&[&ops], Surface::Widget);
    assert_eq!(findings[0].check, "type-size");
    assert!(findings[0].fix.contains("BigNumber(...)"), "{}", findings[0].fix);
}

#[test]
fn an_apple_title_style_off_the_roles_is_a_rename_hint() {
    let ops = scene(&[("Text", json!({"text": "Monday", "font": "largeTitle", "lineLimit": 1}))]);
    let findings = check(&[&ops], Surface::Other);
    assert_eq!(findings.len(), 1, "{findings:?}");
    assert_eq!(findings[0].check, "type-style");
    // One table draws it in both renderers now (RFD 0009 slice 2): no per-renderer sizes to report.
    assert!(findings[0].message.contains("draws 34 pt regular"), "{}", findings[0].message);
    assert_eq!(findings[0].fix, "rename it: font \"numeral\" or BigNumber(...)");
}

#[test]
fn role_names_and_apple_names_at_a_role_are_clean() {
    let ops = scene(&[
        ("Text", json!({"text": "72", "font": "numeral", "lineLimit": 1})),
        ("Text", json!({"text": "Monday", "font": "title", "lineLimit": 1})),
        ("Text", json!({"text": "Lisbon", "font": "headline", "lineLimit": 1})),
        ("Text", json!({"text": "Sunny", "font": "caption2", "lineLimit": 1})),
    ]);
    assert!(check(&[&ops], Surface::Widget).is_empty());
}

#[test]
fn a_font_name_and_its_size_count_as_one_text_style() {
    let ops = scene(&[
        ("Text", json!({"text": "a", "font": "numeral", "lineLimit": 1})),
        ("Text", json!({"text": "b", "font": 34, "weight": "semibold", "lineLimit": 1})),
        ("Text", json!({"text": "c", "font": "headline", "lineLimit": 1})),
        ("Text", json!({"text": "d", "font": "label", "lineLimit": 1})),
        ("Text", json!({"text": "e", "font": "caption", "lineLimit": 1})),
        ("Text", json!({"text": "f", "font": "footnote", "lineLimit": 1})),
        ("Text", json!({"text": "g", "font": "caption2", "lineLimit": 1})),
    ]);
    // numeral, label, caption, footnote: four styles, within the limit.
    assert!(check(&[&ops], Surface::Widget).is_empty());
}

#[test]
fn a_font_name_no_renderer_knows_is_named() {
    let ops = scene(&[("Text", json!({"text": "Hi", "font": "display", "lineLimit": 1}))]);
    let findings = check(&[&ops], Surface::Other);
    assert_eq!(findings[0].check, "type-style");
    assert!(findings[0].message.contains("draws as body"), "{}", findings[0].message);
    assert!(findings[0].fix.contains("numeral"), "{}", findings[0].fix);
}

#[test]
fn more_than_four_text_styles_warn_once_in_a_widget() {
    let ops = scene(&[
        ("Text", json!({"text": "a", "font": 34, "weight": "semibold"})),
        ("Text", json!({"text": "b", "font": 20, "weight": "semibold"})),
        ("Text", json!({"text": "c", "font": 15, "weight": "semibold"})),
        ("Text", json!({"text": "d", "font": 13})),
        ("Text", json!({"text": "e", "font": 11})),
    ]);
    assert_eq!(checks(&ops, Surface::Widget), vec!["line-limit", "type-roles"]);
    // A pane (or a specimen page that shows every role) may use more.
    assert_eq!(checks(&ops, Surface::Other), Vec::<&str>::new());
}

#[test]
fn off_scale_spacing_and_padding_name_the_nearest_step() {
    let ops = scene(&[("HStack", json!({"spacing": 5, "padding": {"top": 10, "leading": 16}}))]);
    let findings = check(&[&ops], Surface::Other);
    let found: Vec<_> = findings.iter().map(|f| (f.check, f.fix.as_str())).collect();
    assert_eq!(found.len(), 2, "{found:?}");
    assert!(found[0].1.starts_with("use 4") || found[0].1.starts_with("use 6"), "{found:?}");
    assert!(found[1].1.starts_with("use 8") || found[1].1.starts_with("use 12"), "{found:?}");
}

#[test]
fn raw_and_unknown_colors_warn_and_repeats_merge() {
    let ops = scene(&[
        ("Text", json!({"text": "a", "color": "#336699", "lineLimit": 1})),
        ("Text", json!({"text": "b", "color": "#336699", "lineLimit": 1})),
        ("Text", json!({"text": "c", "color": "blue", "lineLimit": 1})),
    ]);
    let findings = check(&[&ops], Surface::Widget);
    let raw = findings.iter().find(|f| f.message.contains("raw color")).expect("raw color");
    assert_eq!(raw.count, 2);
    assert!(findings.iter().any(|f| f.message.contains("draws nothing")));
}

#[test]
fn more_than_two_accents_warn() {
    let ops = scene(&[
        ("Text", json!({"text": "a", "color": "accent", "lineLimit": 1})),
        ("Text", json!({"text": "b", "color": "success", "lineLimit": 1})),
        ("Icon", json!({"symbol": "x", "color": "warning"})),
    ]);
    assert_eq!(checks(&ops, Surface::Widget), vec!["accents"]);
}

#[test]
fn hex_text_reads_against_its_background_or_both_cmux_surfaces() {
    assert!((contrast([0.0; 3], [1.0; 3]) - 21.0).abs() < 0.01);
    // A light grey on the theme's surface fails on light; on its own dark background it passes.
    let on_theme = scene(&[("Text", json!({"text": "a", "color": "#dddddd", "lineLimit": 1}))]);
    let contrast_checks: Vec<_> = check(&[&on_theme], Surface::Widget)
        .into_iter()
        .filter(|f| f.check == "contrast")
        .collect();
    assert_eq!(contrast_checks.len(), 1);
    assert!(contrast_checks[0].message.contains("light background"));
    let on_dark = json!([
        {"op": "create", "id": "bg", "type": "VStack", "props": {"background": "#101010"}},
        {"op": "create", "id": "t", "type": "Text", "props": {"text": "a", "color": "#dddddd", "lineLimit": 1}},
        {"op": "children", "id": "bg", "children": ["t"]},
        {"op": "root", "id": "bg"}
    ]);
    assert!(!checks(&on_dark, Surface::Widget).contains(&"contrast"));
}

#[test]
fn a_widget_text_with_no_line_limit_warns_but_a_pane_does_not() {
    let ops = scene(&[("Text", json!({"text": "A long reminder title"}))]);
    assert_eq!(checks(&ops, Surface::Widget), vec!["line-limit"]);
    assert_eq!(checks(&ops, Surface::Other), Vec::<&str>::new());
}

#[test]
fn recorded_files_hold_one_scene_or_scenes_by_name() {
    let one = scene(&[]);
    assert_eq!(scenes_in("a.json", &one).len(), 1);
    let fixture = json!({"clock.small": one, "clock.medium": one});
    assert_eq!(scenes_in("f.json", &fixture).len(), 2);
    let preview = json!({"small-rain": {"size": "small", "ops": one}});
    assert_eq!(scenes_in("p.json", &preview)[0].0, "p.json:small-rain");
    assert!(scenes_in("x.json", &json!(3)).is_empty());
}

#[test]
fn a_translucent_tint_is_blended_over_the_surface_not_read_as_solid() {
    // Calendar's event rows: an 18% tint of the event color behind text in the same color.
    let ops = json!([
        {"op": "create", "id": "row", "type": "HStack", "props": {"background": "#1badf82e"}},
        {"op": "create", "id": "t", "type": "Text", "props": {"text": "Room 4", "color": "#1badf8", "lineLimit": 1}},
        {"op": "children", "id": "row", "children": ["t"]},
        {"op": "root", "id": "row"}
    ]);
    let findings = check(&[&ops], Surface::Widget);
    let contrast: Vec<_> = findings.iter().filter(|f| f.check == "contrast").collect();
    assert!(contrast.iter().all(|f| !f.message.starts_with("text contrast 1.0")), "{contrast:?}");
    assert!(
        contrast
            .iter()
            .any(|f| f.message.contains("tinted background over cmux's light background")),
        "{contrast:?}"
    );
}

#[test]
fn hex_text_on_a_theme_background_is_not_measured_against_cmuxs_surfaces() {
    // A "NEW" pill: white text on the accent. The accent's value is the theme's, so no ratio.
    let ops = json!([
        {"op": "create", "id": "pill", "type": "HStack", "props": {"background": "accent"}},
        {"op": "create", "id": "t", "type": "Text", "props": {"text": "NEW", "color": "#ffffff", "lineLimit": 1}},
        {"op": "children", "id": "pill", "children": ["t"]},
        {"op": "root", "id": "pill"}
    ]);
    assert!(!checks(&ops, Surface::Widget).contains(&"contrast"));
}

#[test]
fn a_translucent_text_color_is_measured_as_drawn() {
    // Black at 20% on white draws a light grey: below 4.5:1, though opaque black is 21:1.
    let ops = scene(&[("Text", json!({"text": "a", "color": "#00000033", "lineLimit": 1}))]);
    let contrast: Vec<_> =
        check(&[&ops], Surface::Widget).into_iter().filter(|f| f.check == "contrast").collect();
    assert!(contrast.iter().any(|f| f.message.contains("light background")), "{contrast:?}");
}

/// The `DesignCheck` gallery entry shows each recorded scene's warnings as this check gives them, so
/// the record must follow the check. On a mismatch the message carries the current warnings: put
/// them under each scene's `warnings` in the fixture.
#[test]
fn the_design_check_gallery_fixture_records_this_check() {
    let text =
        include_str!("../../../../../webviews/src/apps/scene/fixtures/design-check-scenes.json");
    let fixture: Value = serde_json::from_str(text).expect("the fixture reads");
    let mut current = serde_json::Map::new();
    let mut stale = Vec::new();
    for (name, recorded) in fixture.as_object().expect("an object of scenes") {
        let mut sides = serde_json::Map::new();
        for side in ["before", "after"] {
            let got: Vec<Value> = check(&[&recorded[side]], Surface::Widget)
                .iter()
                .map(|f| json!({"check": f.check, "count": f.count, "message": f.message}))
                .collect();
            if recorded["warnings"][side] != Value::Array(got.clone()) {
                stale.push(format!("{name}.{side}"));
            }
            sides.insert(side.into(), Value::Array(got));
        }
        current.insert(name.clone(), Value::Object(sides));
    }
    assert!(
        stale.is_empty(),
        "stale warnings in design-check-scenes.json: {stale:?}\nCURRENT-WARNINGS {}",
        Value::Object(current)
    );
}

#[test]
fn native_frames_and_shapes_need_usable_dimensions() {
    for frame in [
        json!("full"),
        json!({"w": 16}),
        json!({"width": -1}),
        json!({"height": "100%"}),
        json!({"minWidth": "infinity"}),
        json!({"minHeight": 80, "maxHeight": 20}),
        json!({"width": 42, "maxWidth": 32}),
        json!({"height": 42, "minHeight": 48}),
    ] {
        let ops = scene(&[("Text", json!({"text": "Pin", "frame": frame}))]);
        assert_eq!(checks(&ops, Surface::Other), ["frame"], "{frame}");
    }
    let shapes = scene(&[
        ("Rectangle", json!({"frame": {"width": 44}})),
        ("Circle", json!({"size": -1})),
        ("Capsule", json!({"size": "wide"})),
    ]);
    assert_eq!(checks(&shapes, Surface::Other), ["shape-size"; 3]);
    let good = scene(&[
        ("Circle", json!({"size": 24})),
        ("Line", json!({})),
        ("Rectangle", json!({"frame": {"minHeight": 12, "maxWidth": "infinity"}})),
        ("Text", json!({"frame": {"width": 28, "alignment": "trailing"}, "position": null})),
    ]);
    assert!(checks(&good, Surface::Other).is_empty());
}

fn layered(frame: Value, position: Value) -> Value {
    json!([
        {"op":"create","id":"z","type":"ZStack","props":{"frame":frame}},
        {"op":"create","id":"g","type":"Group"},
        {"op":"create","id":"list","type":"ForEach"},
        {"op":"create","id":"pin","type":"Text","props":{"text":"Pin","position":position}},
        {"op":"children","id":"z","children":["g"]},
        {"op":"children","id":"g","children":["list"]},
        {"op":"children","id":"list","children":["pin"]},
        {"op":"root","id":"z"}
    ])
}

#[test]
fn positioned_children_need_a_sizing_layer_or_both_axes() {
    let center = json!({"x": 0.5, "unit": "fraction"});
    for frame in [
        Value::Null,
        json!({}),
        json!({"width": 240}),
        json!({"height": 160}),
        json!({"width": 0, "height": 10}),
        json!({"maxWidth": "infinity", "maxHeight": 80}),
    ] {
        let ops = layered(frame, center.clone());
        assert_eq!(checks(&ops, Surface::Other), ["layer-size"]);
    }
    for frame in [json!({"width": 240, "height": 160}), json!({"minWidth": 120, "minHeight": 80})] {
        assert!(checks(&layered(frame, center.clone()), Surface::Other).is_empty());
    }
    let ops = layered(Value::Null, Value::Null);
    assert!(checks(&ops, Surface::Other).is_empty());
    let place = json!([{"op":"update","id":"pin","props":{"position":center}}]);
    let clear = json!([{"op":"update","id":"pin","props":{"position":null}}]);
    let remove = json!([{"op":"remove","id":"pin"}]);
    let findings = check(&[&ops, &place], Surface::Other);
    assert!(findings.iter().any(|f| f.check == "layer-size" && f.fix.contains("unpositioned")));
    assert!(check(&[&ops, &place, &clear], Surface::Other).is_empty());
    assert!(check(&[&ops, &place, &remove], Surface::Other).is_empty());
}

#[test]
fn position_checks_parent_units_and_center_coordinates() {
    let ops = scene(&[("Text", json!({"text":"Pin"}))]);
    let later = json!([{"op":"update","id":"n0","props":{"position":{"x":1}}}]);
    let findings = check(&[&ops, &later], Surface::Other);
    assert!(
        findings
            .iter()
            .any(|f| f.check == "position" && f.node.as_deref() == Some("Text text=\"Pin\""))
    );
    let frame = json!({"width": 240, "height": 160});
    for pos in [
        json!({}),
        json!(true),
        json!({"x":"50%"}),
        json!({"top":4}),
        json!({"y":2, "unit":"pixels"}),
        json!({"x":-0.1,"unit":"fraction"}),
        json!({"y":1.1,"unit":"fraction"}),
    ] {
        assert_eq!(checks(&layered(frame.clone(), pos), Surface::Other), ["position"]);
    }
    for pos in
        [json!({"x":-8}), json!({"y":10,"unit":"points"}), json!({"x":0,"y":1,"unit":"fraction"})]
    {
        assert!(checks(&layered(frame.clone(), pos), Surface::Other).is_empty());
    }
}

#[test]
fn layer_order_follows_the_final_inline_children_once() {
    let ops = layered(Value::Null, Value::Null);
    let background = json!([
        {"op":"create","id":"b","type":"Particles","props":{"frame":null}},
        {"op":"children","id":"z","children":["b","g"]}
    ]);
    assert!(check(&[&ops, &background], Surface::Other).is_empty());
    let change = json!([
        {"op":"children","id":"g","children":["list","g"]},
        {"op":"children","id":"z","children":["g","b"]},
        {"op":"update","id":"b","props":{"position":{"y":0}}},
        {"op":"update","id":"z","props":{"alignment":"leading"}}
    ]);
    let findings = check(&[&ops, &background, &change], Surface::Other);
    assert_eq!(
        findings.iter().map(|f| f.check).collect::<Vec<_>>(),
        ["layer-alignment", "position", "layer-order"]
    );
    let fix = json!([
        {"op":"update","id":"z","props":{"alignment":"center"}},
        {"op":"update","id":"b","props":{"frame":{"width":8,"height":8}}}
    ]);
    assert!(check(&[&ops, &background, &change, &fix], Surface::Other).is_empty());
}

#[test]
fn native_pane_sizing_rules_do_not_reject_widget_tile_layouts() {
    let ops = layered(Value::Null, json!({"x": 8}));
    assert!(!checks(&ops, Surface::Widget).contains(&"layer-size"));
    let widget = scene(&[
        ("VStack", json!({"frame":{"minHeight":"infinity","maxHeight":"infinity"}})),
        ("Capsule", json!({"frame":{"width":4,"maxHeight":"infinity"}})),
    ]);
    assert!(checks(&widget, Surface::Widget).is_empty());
    assert_eq!(checks(&widget, Surface::Other), ["frame", "shape-size"]);
    let nested = json!([
        {"op":"create","id":"outer","type":"VStack"},
        {"op":"children","id":"outer","children":["z"]},
        {"op":"root","id":"outer"}
    ]);
    assert!(check(&[&ops, &nested], Surface::Other).iter().any(|f| f.check == "layer-size"));
}

#[test]
fn hex_lut_and_srgb_linear_lut_match_reference_exactly() {
    for v in 0u8..=255 {
        let s = format!("#{v:02x}{v:02X}{v:02x}");
        let (rgb, a) = super::hex(&s).expect("valid 6-digit hex");
        let expected = f64::from(v) / 255.0;
        assert_eq!(rgb, [expected, expected, expected]);
        assert_eq!(a, 1.0);

        let s8 = format!("#{v:02x}0aF0{v:02X}");
        let (rgb8, a8) = super::hex(&s8).expect("valid 8-digit hex");
        assert_eq!(rgb8, [expected, 10.0 / 255.0, 240.0 / 255.0]);
        assert_eq!(a8, expected);

        // Exact IEEE-754 parity with direct powf(2.4) WCAG contrast formula
        let ref_lin =
            |x: f64| if x <= 0.040_45 { x / 12.92 } else { ((x + 0.055) / 1.055).powf(2.4) };
        let ref_lum =
            0.2126 * ref_lin(expected) + 0.7152 * ref_lin(expected) + 0.0722 * ref_lin(expected);
        assert_eq!(super::luminance_u8([v, v, v]).to_bits(), ref_lum.to_bits());
        assert_eq!(contrast(rgb, [0.0, 0.0, 0.0]).to_bits(), ((ref_lum + 0.05) / 0.05).to_bits());
    }
    assert!(super::hex("#12345").is_none());
    assert!(super::hex("#12345g").is_none());
    assert!(super::hex("112233").is_none());
}

#[test]
fn scene_line_streaming_matches_debug_quoting_and_truncation() {
    let tricky = "  hello\t'single'\n\"quoted\"  \\backslash\\  café 🚀  \x07  ";
    let long = format!("{}  extra_tail_words", "abcdefghij ".repeat(12));
    for raw in ["", "   ", "plain text", tricky, &long] {
        let collapsed: String = raw.split_whitespace().collect::<Vec<_>>().join(" ");
        let cut: String = collapsed.chars().take(80).collect();
        let ellipsis = if cut.len() < collapsed.len() { "…" } else { "" };
        let expected = format!("Text title={:?}", format!("{cut}{ellipsis}"));

        let ops = json!([
            {"op": "create", "id": "r", "type": "Text", "props": {"title": raw}},
            {"op": "root", "id": "r"}
        ]);
        let out = crate::ext::scene::outline(&[&ops]);
        assert_eq!(out, vec![expected]);
    }
}
