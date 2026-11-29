//! Parity with the Swift motion descriptors: AttentionSteadyTests, AttentionDismissFlashTests,
//! AttentionDefaultTests, the LiveResize tests, PopupReduceMotionTests, PopupGrowMotionTests and
//! the decision parts of PagePopupMotionTests and PaneAttentionDismissFlashTests case by case,
//! plus golden cases (citing the Swift lines) for the pieces no Swift test covers, every one
//! through `ops::call("motion.NAME")` JSON.

use cmux_design_core::ops::call;
use serde_json::{Value, json};

fn op(name: &str, request: Value) -> Value {
    call(&format!("motion.{name}"), &request).unwrap_or_else(|e| panic!("motion.{name}: {e:?}"))
}

fn num(v: &Value) -> f64 {
    v.as_f64().unwrap_or_else(|| panic!("not a number: {v}"))
}

fn nums(v: &Value) -> Vec<f64> {
    v.as_array().unwrap_or_else(|| panic!("not an array: {v}")).iter().map(num).collect()
}

fn close(a: f64, b: f64) -> bool {
    (a - b).abs() < 1e-6
}

const REDUCE: &str = r#"{"reduceMotion":true}"#;

fn policy(raw: &str) -> Value {
    serde_json::from_str(raw).unwrap()
}

fn attention(policy: Value, settings: Value, extra: Value) -> Value {
    let mut request = json!({"policy": policy, "settings": settings});
    if let Value::Object(extra) = extra {
        request.as_object_mut().unwrap().extend(extra);
    }
    op("attention", request)
}

fn dismiss(policy: Value, settings: Value, extra: Value) -> Value {
    let mut request = json!({"policy": policy, "settings": settings});
    if let Value::Object(extra) = extra {
        request.as_object_mut().unwrap().extend(extra);
    }
    op("attentionDismiss", request)
}

// AttentionDefaultTests

#[test]
fn attention_default_style_is_steady_and_every_style_reads() {
    let reply = attention(json!({}), json!({}), json!({}));
    assert_eq!(reply["style"], "steady");
    for style in ["steady", "blink", "pulse"] {
        let reply = attention(json!({}), json!({"style": style}), json!({}));
        assert_eq!(reply["style"], style);
        assert!(reply["animation"].is_object(), "{style} drew no arrival");
    }
}

// AttentionSteadyTests

#[test]
fn steady_rests_clearly_visible_and_blink_rests_faint() {
    let steady = attention(json!({}), json!({"style": "steady"}), json!({}));
    assert!(num(&steady["restingOpacity"]) >= 0.65);
    let blink = attention(json!({}), json!({"style": "blink"}), json!({}));
    assert_eq!(num(&blink["restingOpacity"]), 0.4);
}

#[test]
fn steady_swells_once_and_settles_at_its_rest() {
    let reply = attention(json!({}), json!({"style": "steady"}), json!({}));
    let rest = num(&reply["restingOpacity"]);
    let swell = &reply["animation"];
    assert_eq!(swell["keyPath"], "opacity");
    let values = nums(&swell["values"]);
    assert_eq!(values.first(), Some(&0.));
    assert!(close(*values.last().unwrap(), rest));
    let peak = values.iter().cloned().fold(f64::MIN, f64::max);
    assert!(peak - rest <= 0.3 + 1e-6, "swell rises {} over the rest", peak - rest);
    let rises = values.windows(2).filter(|w| w[1] > w[0]).count();
    assert_eq!(rises, 1);
    assert!(num(&swell["duration"]) <= 0.4);
    // Motion+Attention.swift:62-68: key times 0, 0.4, 1 on ease out then ease in-out.
    assert_eq!(nums(&swell["keyTimes"]), [0., 0.4, 1.]);
    assert_eq!(swell["timings"], json!(["easeOut", "easeInEaseOut"]));
    assert_eq!(num(&swell["duration"]), 0.24);
}

#[test]
fn reduce_motion_shows_every_style_steady_at_once() {
    for style in ["steady", "blink", "pulse"] {
        let reply = attention(policy(REDUCE), json!({"style": style}), json!({}));
        assert!(reply["animation"].is_null(), "{style} animated under Reduce Motion");
        assert_eq!(num(&reply["restingOpacity"]), 0.75);
        assert_eq!(reply["style"], "steady");
    }
}

#[test]
fn static_indicators_rest_blink_and_pulse_steady() {
    for style in ["blink", "pulse"] {
        let reply = attention(json!({}), json!({"style": style}), json!({"staticIndicator": true}));
        let rest = num(&reply["restingOpacity"]);
        assert_eq!(rest, 0.75);
        let values = nums(&reply["animation"]["values"]);
        assert!(close(*values.last().unwrap(), rest), "{style} ends off its rest");
    }
}

// Golden: Motion+Attention.swift:77-85, the blink.
#[test]
fn blink_flashes_its_count_then_rests() {
    let reply = attention(json!({}), json!({"style": "blink", "blinkCount": 2}), json!({}));
    let blink = &reply["animation"];
    assert_eq!(blink["kind"], "keyframe");
    assert_eq!(nums(&blink["values"]), [0.85, 0., 0.85, 0., 0.4]);
    assert_eq!(num(&blink["duration"]), 1.);
    let strong =
        attention(json!({}), json!({"style": "blink", "blinkCount": 1}), json!({"look": "strong"}));
    assert_eq!(nums(&strong["animation"]["values"]), [1., 0., 1.]);
}

// Golden: Motion+Attention.swift:86-102, the pulse and its settle.
#[test]
fn pulse_repeats_for_its_duration_then_settles() {
    let reply = attention(json!({}), json!({"style": "pulse", "duration": 3}), json!({}));
    let group = &reply["animation"];
    assert_eq!(group["kind"], "group");
    assert!(close(num(&group["duration"]), 3.12));
    let pulse = &group["animations"][0];
    assert_eq!(num(&pulse["from"]), 0.85);
    assert!(close(num(&pulse["to"]), 0.255));
    assert_eq!(num(&pulse["duration"]), 0.9);
    assert_eq!(pulse["autoreverses"], true);
    assert_eq!(num(&pulse["repeatDuration"]), 3.);
    let settle = &group["animations"][1];
    assert_eq!(num(&settle["to"]), 0.4);
    assert_eq!(num(&settle["beginTime"]), 3.);
    // A strong pulse rests at its peak: no settle.
    let strong = attention(json!({}), json!({"style": "pulse"}), json!({"look": "strong"}));
    assert_eq!(strong["animation"]["kind"], "basic");
    // The duration is clamped to 0.3...30.
    let short = attention(json!({}), json!({"style": "pulse", "duration": 0.01}), json!({}));
    assert_eq!(num(&short["animation"]["animations"][0]["repeatDuration"]), 0.3);
}

// Golden: Motion+Attention.swift:12-17 and 40-44, rings that do not draw or persist.
#[test]
fn a_ring_that_does_not_draw_or_persist_rests_invisible() {
    let none = attention(json!({}), json!({"style": "none"}), json!({}));
    assert!(none["animation"].is_null());
    assert_eq!(num(&none["restingOpacity"]), 0.);
    let fleeting = attention(json!({}), json!({"persists": false}), json!({}));
    assert_eq!(num(&fleeting["restingOpacity"]), 0.);
    assert_eq!(nums(&fleeting["animation"]["values"]), [0., 0.85, 0.]);
    let reduced = attention(policy(REDUCE), json!({"persists": false}), json!({}));
    assert_eq!(nums(&reduced["animation"]["values"]), [0.85, 0.]);
    let off = attention(json!({"speed": "off"}), json!({}), json!({}));
    assert!(off["animation"].is_null());
}

// AttentionDismissFlashTests

#[test]
fn dismiss_flashes_twice_by_default() {
    let flash = &dismiss(json!({}), json!({}), json!({}))["animation"];
    assert_eq!(nums(&flash["values"]), [0., 1., 0., 1., 0.]);
    assert_eq!(nums(&flash["keyTimes"]), [0., 0.25, 0.5, 0.75, 1.]);
    assert_eq!(flash["timings"], json!(["easeOut", "easeIn", "easeOut", "easeIn"]));
    let duration = num(&flash["duration"]);
    assert!(duration >= 0.9);
    // At least the flash loop's period (MotionLoop.flash, 1 s).
    assert!(duration >= 1.);
}

#[test]
fn dismiss_blinks_its_count_and_ends_dark() {
    for count in [1, 3, 5] {
        let flash = &dismiss(json!({}), json!({"blinkCount": count}), json!({}))["animation"];
        let values = nums(&flash["values"]);
        assert_eq!(values.iter().filter(|&&v| v == 1.).count(), count);
        assert_eq!(values.last(), Some(&0.));
    }
}

#[test]
fn dismiss_is_nothing_for_no_ring_or_reduce_motion() {
    assert!(dismiss(json!({}), json!({"style": "none"}), json!({}))["animation"].is_null());
    assert!(dismiss(policy(REDUCE), json!({}), json!({}))["animation"].is_null());
}

// PaneAttentionDismissFlashTests (the decision part): the read ring's dismiss is the flash, and a
// static indicator fades the ring out from its rest instead.
#[test]
fn pane_dismiss_is_the_flash_and_static_fades_once() {
    let flash = &dismiss(json!({}), json!({"blinkCount": 2}), json!({}))["animation"];
    assert_eq!(flash["kind"], "keyframe");
    assert_eq!(nums(&flash["values"]).len(), 5);
    // Golden: Motion+Attention.swift:118-122.
    let fade = &dismiss(json!({}), json!({}), json!({"staticIndicator": true}))["animation"];
    assert_eq!(nums(&fade["values"]), [0.75, 0.]);
    assert_eq!(num(&fade["duration"]), 0.12);
}

// Golden: Motion+Attention.swift:138-151, the glow hold.
#[test]
fn glow_hold_holds_opacity_and_radius_for_the_flash() {
    let reply = op("attentionGlowHold", json!({"opacity": 0.6, "radius": 9, "duration": 1}));
    let group = &reply["animation"];
    assert_eq!(group["kind"], "group");
    assert_eq!(num(&group["duration"]), 1.);
    let opacity = &group["animations"][0];
    assert_eq!(opacity["keyPath"], "shadowOpacity");
    // `Double(Float(0.6))`, widened as Swift does.
    assert_eq!(num(&opacity["from"]), f64::from(0.6f32));
    assert_eq!(opacity["from"], opacity["to"]);
    assert_eq!(group["animations"][1]["keyPath"], "shadowRadius");
    assert_eq!(num(&group["animations"][1]["to"]), 9.);
    assert!(
        op("attentionGlowHold", json!({"opacity": 1, "radius": 9, "duration": 0}))["animation"]
            .is_null()
    );
}

// Popups

fn effects_with(reply: &Value, kind: &str) -> Vec<Value> {
    reply["effects"].as_array().unwrap().iter().filter(|e| e["kind"] == kind).cloned().collect()
}

// PopupReduceMotionTests
#[test]
fn reduce_motion_popup_close_only_fades() {
    let reply = op(
        "popup",
        json!({"action": "close", "policy": policy(REDUCE), "pivot": {"x": 10, "y": 0}}),
    );
    let added = effects_with(&reply, "addAnimation");
    assert_eq!(added.len(), 1);
    assert_eq!(added[0]["key"], "opacity");
    assert!(!added.iter().any(|e| e["key"] == "sublayerTransform"));
    assert_eq!(num(&added[0]["animation"]["duration"]), 0.08);
    let removed = effects_with(&reply, "removeAnimation");
    assert!(removed.iter().any(|e| e["key"] == "sublayerTransform"));
    // A live resize is the same (Motion+Popup.swift:56-58).
    let live = op("popup", json!({"action": "close", "policy": {"liveResize": true}}));
    assert!(!effects_with(&live, "addAnimation").iter().any(|e| e["key"] == "sublayerTransform"));
}

// PopupGrowMotionTests
#[test]
fn popup_opens_at_once_and_closes_shrinking() {
    let open = op("popup", json!({"action": "open"}));
    assert_eq!(effects_with(&open, "setAlpha")[0]["value"], 1.);
    assert!(effects_with(&open, "addAnimation").is_empty());
    let layer = &effects_with(&open, "setLayer")[0];
    assert_eq!(layer["opacity"], 1.);
    assert_eq!(layer["sublayerTransform"], json!(identity()));

    let layer = json!({"width": 200, "height": 100, "anchorPoint": {"x": 0, "y": 0}});
    let close = op(
        "popup",
        json!({"action": "close", "window": {"layer": layer}, "pivot": {"x": 100, "y": 100}}),
    );
    let added = effects_with(&close, "addAnimation");
    let fade = added.iter().find(|e| e["key"] == "opacity").unwrap();
    assert!(num(&fade["animation"]["duration"]) > 0.1);
    assert_eq!(num(&fade["animation"]["to"]), 0.);
    assert_eq!(fade["animation"]["timing"], "easeOut");
    let shrink = added.iter().find(|e| e["key"] == "sublayerTransform").unwrap();
    let scale = num(&shrink["animation"]["to"][0]);
    assert!(scale > 0.95 && scale < 1.);
    assert_eq!(scale, 0.97);
    assert_eq!(shrink["animation"]["from"], json!(identity()));
    let model = effects_with(&close, "setModel");
    assert_eq!(model[0], json!({"kind": "setModel", "key": "opacity", "value": 0.}));
    assert_eq!(
        close["effects"].as_array().unwrap().last().unwrap(),
        &json!({"kind": "complete", "atTransactionEnd": true})
    );

    let reset = op("popup", json!({"action": "reset"}));
    let layer = &effects_with(&reset, "setLayer")[0];
    assert_eq!(layer["opacity"], 1.);
    assert_eq!(layer["sublayerTransform"], json!(identity()));
}

fn identity() -> [f64; 16] {
    [1., 0., 0., 0., 0., 1., 0., 0., 0., 0., 1., 0., 0., 0., 0., 1.]
}

// Golden: Motion+Popup.swift:51-55, a window out of sight hides at once.
#[test]
fn popup_close_out_of_sight_hides_at_once() {
    let reply = op("popup", json!({"action": "close", "window": {"canAnimate": false}}));
    assert_eq!(
        reply["effects"],
        json!([{"kind": "setAlpha", "value": 0.}, {"kind": "complete", "atTransactionEnd": false}])
    );
    let off = op("popup", json!({"action": "close", "policy": {"speed": "off"}}));
    assert_eq!(effects_with(&off, "setLayer")[0]["opacity"], 0.);
    assert!(effects_with(&off, "addAnimation").is_empty());
    // No presentation value: the model is set and the animation removed (Motion+AppKit.swift:376-379).
    let bare = op(
        "popup",
        json!({"action": "close", "policy": REDUCE.parse::<Value>().unwrap(), "window": {"opacity": null}}),
    );
    assert!(effects_with(&bare, "addAnimation").is_empty());
    assert!(
        op("popup", json!({"action": "reset", "window": {"hasLayer": false}}))["effects"]
            .as_array()
            .unwrap()
            .is_empty()
    );
    assert!(call("motion.popup", &json!({"action": "spin"})).is_err());
}

// PagePopupMotionTests (the pivot part) and Motion+Popup.swift:20-26.
#[test]
fn popup_pivots_on_the_edge_nearest_its_control() {
    let frame = json!({"x": 100, "y": 100, "width": 200, "height": 100});
    let above = op(
        "popupPivot",
        json!({"frame": frame, "anchor": {"x": 150, "y": 250, "width": 20, "height": 10}}),
    );
    assert_eq!(above, json!({"x": 60., "y": 100.}));
    let below = op(
        "popupPivot",
        json!({"frame": frame, "anchor": {"x": 500, "y": 0, "width": 20, "height": 10}}),
    );
    assert_eq!(below, json!({"x": 200., "y": 0.}));
    let left = op(
        "popupPivot",
        json!({"frame": frame, "anchor": {"x": 0, "y": 0, "width": 10, "height": 10}}),
    );
    assert_eq!(left["x"], 0.);
}

// Golden: Motion+Popup.swift:100-145, PopupFade.
#[test]
fn popup_fade_opens_closes_and_ignores_a_stale_close() {
    let frame = json!({"x": 0, "y": 0, "width": 100, "height": 100});
    let anchor = json!({"x": 40, "y": 200, "width": 20, "height": 10});
    let open = json!({"kind": "open", "visible": false, "sameParent": false, "frame": frame, "anchor": anchor});
    let reply = op("popupFade", json!({"events": [open]}));
    assert_eq!(reply["state"], json!({"isClosing": false, "generation": 1}));
    assert_eq!(
        reply["effects"],
        json!([
            {"kind": "setIgnoresMouse", "value": false},
            {"kind": "setAlpha", "value": 0.},
            {"kind": "addToParent"},
            {"kind": "orderFront"},
            {"kind": "openPopup", "pivot": {"x": 50., "y": 100.}},
        ])
    );

    let close = json!({"kind": "close", "visible": true, "isKey": true, "parentVisible": true, "frame": frame, "anchor": anchor});
    let reply =
        op("popupFade", json!({"state": reply["state"], "events": [close.clone(), close.clone()]}));
    assert_eq!(reply["state"], json!({"isClosing": true, "generation": 2}));
    assert_eq!(
        reply["effects"],
        json!([
            {"kind": "setIgnoresMouse", "value": true},
            {"kind": "clearFirstResponder"},
            {"kind": "makeParentKey"},
            {"kind": "closePopup", "pivot": {"x": 50., "y": 100.}, "closing": 2},
        ])
    );

    // Reopened mid-close: it opens again (still visible) and the old close's end does nothing.
    let reopen = json!({"kind": "open", "visible": true, "sameParent": true, "frame": frame, "anchor": anchor});
    let reply = op(
        "popupFade",
        json!({"state": reply["state"], "events": [reopen, {"kind": "closeEnded", "closing": 2}]}),
    );
    assert_eq!(reply["state"], json!({"isClosing": false, "generation": 3}));
    let kinds: Vec<_> =
        reply["effects"].as_array().unwrap().iter().map(|e| e["kind"].clone()).collect();
    assert_eq!(kinds, [json!("setIgnoresMouse"), json!("orderFront"), json!("openPopup")]);

    let close = json!({"kind": "close", "visible": true, "frame": frame, "anchor": anchor});
    let reply = op(
        "popupFade",
        json!({"state": reply["state"], "events": [close, {"kind": "closeEnded", "closing": 4}]}),
    );
    assert_eq!(reply["state"], json!({"isClosing": false, "generation": 4}));
    let tail: Vec<_> = reply["effects"]
        .as_array()
        .unwrap()
        .iter()
        .rev()
        .take(3)
        .map(|e| e["kind"].clone())
        .collect();
    assert_eq!(tail, [json!("resetPopupScale"), json!("orderOut"), json!("removeFromParent")]);
    assert!(!reply["effects"].as_array().unwrap().iter().any(|e| e["kind"] == "makeParentKey"));

    // A hidden popup's close does nothing; a move to a new parent leaves the old one.
    let hidden = op("popupFade", json!({"events": [{"kind": "close", "visible": false}]}));
    assert!(hidden["effects"].as_array().unwrap().is_empty());
    let moved = op(
        "popupFade",
        json!({"events": [{"kind": "open", "visible": true, "sameParent": false, "hasParent": true}]}),
    );
    let kinds: Vec<_> =
        moved["effects"].as_array().unwrap().iter().map(|e| e["kind"].clone()).collect();
    assert_eq!(
        kinds,
        [
            json!("setIgnoresMouse"),
            json!("removeFromParent"),
            json!("addToParent"),
            json!("orderFront")
        ]
    );
}

// Live resize

fn resize(events: Value, extra: Value) -> Value {
    let mut request = json!({"events": events});
    if let Value::Object(extra) = extra {
        request.as_object_mut().unwrap().extend(extra);
    }
    op("liveResize", request)
}

fn chain(ids: &[u64]) -> Value {
    json!(ids.iter().map(|id| json!({"id": id})).collect::<Vec<_>>())
}

// LiveResizeTrackerTests
#[test]
fn a_window_resizes_between_its_start_and_its_end_or_close() {
    let start = json!({"kind": "willStartLiveResize", "window": 1});
    let reply = resize(json!([start]), json!({"chain": chain(&[1])}));
    assert_eq!(reply["liveResizing"], true);
    assert_eq!(reply["changes"], 1);
    let ended = resize(
        json!([start, {"kind": "didEndLiveResize", "window": 1}]),
        json!({"chain": chain(&[1])}),
    );
    assert_eq!(ended["liveResizing"], false);
    assert_eq!(ended["changes"], 2);
    let closed =
        resize(json!([start, {"kind": "willClose", "window": 1}]), json!({"chain": chain(&[1])}));
    assert_eq!(closed["liveResizing"], false);
    // The state carries across calls.
    let carried = op(
        "liveResize",
        json!({"state": resize(json!([start]), json!({}))["state"], "chain": chain(&[1])}),
    );
    assert_eq!(carried["liveResizing"], true);
}

// LiveResizeChildWindowTests
#[test]
fn a_child_or_grandchild_counts_its_parents_resize() {
    let start = json!([{"kind": "willStartLiveResize", "window": 1}]);
    assert_eq!(resize(start.clone(), json!({"chain": chain(&[2, 1])}))["liveResizing"], true);
    assert_eq!(resize(start.clone(), json!({"chain": chain(&[3, 2, 1])}))["liveResizing"], true);
    assert_eq!(resize(start.clone(), json!({"chain": chain(&[4])}))["liveResizing"], false);
    // A detached child is its own chain.
    assert_eq!(resize(start, json!({"chain": chain(&[2])}))["liveResizing"], false);
    // AppKit's own flag counts too.
    let flagged = resize(json!([]), json!({"chain": [{"id": 5, "inLiveResize": true}]}));
    assert_eq!(flagged["liveResizing"], true);
    assert_eq!(resize(json!([]), json!({"chain": []}))["liveResizing"], false);
}

// LiveResizeFullScreenTests
#[test]
fn a_full_screen_transition_counts_as_a_resize_until_it_ends_or_fails() {
    let enter = json!({"kind": "willEnterFullScreen", "window": 1});
    let reply = resize(json!([enter]), json!({"chain": chain(&[2, 1]), "window": 1}));
    assert_eq!(reply["liveResizing"], true);
    assert_eq!(reply["fullScreenTransitioning"], true);
    assert_eq!(reply["fullScreenTransitionActive"], true);
    for end in ["didEnterFullScreen", "transitionFailed", "willClose"] {
        let reply = resize(
            json!([enter, {"kind": end, "window": 1}]),
            json!({"chain": chain(&[1]), "window": 1}),
        );
        assert_eq!(reply["liveResizing"], false, "{end}");
        assert_eq!(reply["fullScreenTransitionActive"], false, "{end}");
    }
    let exit = resize(
        json!([{"kind": "willExitFullScreen", "window": 1}, {"kind": "didExitFullScreen", "window": 1}]),
        json!({}),
    );
    assert_eq!(exit["fullScreenTransitionActive"], false);
    assert_eq!(exit["changes"], 2);
}

// Golden: Motion+LiveResize.swift:21, only eight links of a chain count.
#[test]
fn only_eight_links_of_a_chain_count() {
    let start = json!([{"kind": "willStartLiveResize", "window": 8}]);
    let eight: Vec<u64> = (1..=8).collect();
    assert_eq!(resize(start.clone(), json!({"chain": chain(&eight)}))["liveResizing"], true);
    let start = json!([{"kind": "willStartLiveResize", "window": 9}]);
    let nine: Vec<u64> = (1..=9).collect();
    assert_eq!(resize(start, json!({"chain": chain(&nine)}))["liveResizing"], false);
}

// LiveResizeFadeTests: fades still animate in a live resize while movement does not.
#[test]
fn fades_animate_during_a_live_resize() {
    let live = json!({"liveResize": true});
    let ring = attention(live.clone(), json!({"style": "steady"}), json!({}));
    assert!(ring["animation"].is_object());
    let close = op("popup", json!({"action": "close", "policy": live.clone()}));
    assert!(effects_with(&close, "addAnimation").iter().any(|e| e["key"] == "opacity"));
    assert!(op("move", json!({"policy": live, "curve": {"spring": "move"}}))["move"].is_null());
}

// Golden: Motion+Wiggle.swift:7-22.
#[test]
fn wiggle_turns_either_way_about_its_center() {
    let reply = op("wiggle", json!({"center": {"x": 10, "y": 20}, "phase": 0.5}));
    let wiggle = &reply["animation"];
    assert_eq!(wiggle["keyPath"], "transform");
    assert_eq!(num(&wiggle["duration"]), 0.3);
    assert!(close(num(&wiggle["timeOffset"]), 0.15));
    assert_eq!(wiggle["repeatForever"], true);
    assert_eq!(wiggle["removedOnCompletion"], false);
    assert_eq!(wiggle["timings"], json!(["easeInEaseOut", "easeInEaseOut"]));
    let values = wiggle["values"].as_array().unwrap();
    assert_eq!(values.len(), 3);
    assert_eq!(values[0], values[2]);
    // A turn of -0.022: the rotation's sine sits at m12, and the center stays put.
    let first = nums(&values[0]);
    assert!(close(first[1], (-0.022f64).sin()));
    let (cx, cy) = (10., 20.);
    assert!(close(cx * first[0] + cy * first[4] + first[12], cx));
    assert!(close(cx * first[1] + cy * first[5] + first[13], cy));
    let clamped = op("wiggle", json!({"phase": 4, "angle": 0.1}));
    assert!(close(num(&clamped["animation"]["timeOffset"]), 0.3));
    assert!(op("wiggle", json!({"policy": policy(REDUCE)}))["animation"].is_null());
}

// Golden: Motion+Nudge.swift:7-18.
#[test]
fn nudge_bobs_its_travel_about_the_rest() {
    let nudge = &op("nudge", json!({"travel": 4}))["animation"];
    assert_eq!(nudge["keyPath"], "transform.translation.y");
    assert_eq!(nudge["from"], -2.);
    assert_eq!(nudge["to"], 2.);
    assert_eq!(num(&nudge["duration"]), 0.5);
    assert_eq!(nudge["autoreverses"], true);
    assert_eq!(nudge["repeatForever"], true);
    assert!(op("nudge", json!({"travel": 0}))["animation"].is_null());
    assert!(op("nudge", json!({"travel": 4, "policy": policy(REDUCE)}))["animation"].is_null());
}

// Golden: Motion+Scale.swift:7-29.
#[test]
fn scale_about_a_pivot_keeps_the_pivot_still() {
    let reply = op(
        "scale",
        json!({"scale": 0.5, "pivot": {"x": 10, "y": 0}, "layer": {"width": 100, "height": 50}}),
    );
    let t = nums(&reply["transform"]);
    assert_eq!(t[0], 0.5);
    assert_eq!(t[5], 0.5);
    assert_eq!(t[10], 1.);
    assert_eq!(t[12], 5.);
    assert_eq!(t[13], 0.);
    // A centered anchor measures the pivot from the middle.
    let centered = op(
        "scale",
        json!({"scale": 0.5, "pivot": {"x": 50, "y": 25}, "layer": {"width": 100, "height": 50, "anchorPoint": {"x": 0.5, "y": 0.5}}}),
    );
    assert_eq!(nums(&centered["transform"])[12], 0.);
    assert_eq!(
        reply["scales"],
        json!({"panelOpenScale": 0.97, "panelCloseScale": 0.98, "popupOpenScale": 0.95, "popupCloseScale": 0.97})
    );
    assert!(op("scale", json!({}))["transform"].is_null());
}

// Golden: Motion+Sampled.swift:9-26.
#[test]
fn sampled_keyframes_step_evenly_and_linearly() {
    let reply = op("sampled", json!({"keyPath": "backgroundColor", "values": [1, 2, 3]}));
    let a = &reply["animation"];
    assert_eq!(nums(&a["keyTimes"]), [0., 0.5, 1.]);
    assert_eq!(a["calculationMode"], "linear");
    assert_eq!(a["timing"], "linear");
    assert_eq!(num(&a["duration"]), 0.2);
    assert_eq!(reply["colorTransitionDefaultDuration"], 0.2);
    let one = op("sampled", json!({"keyPath": "x", "values": [7], "duration": 1}));
    assert_eq!(nums(&one["animation"]["keyTimes"]), [0.]);
    assert_eq!(num(&one["animation"]["duration"]), 1.);
}

// Golden: MotionMove.swift:30-70.
#[test]
fn moves_are_tweens_or_springs_and_nothing_when_off() {
    let tween = op(
        "move",
        json!({"curve": {"tween": "tabMove"}, "keyPath": "position.x", "from": -12, "to": 0}),
    );
    assert!(num(&tween["move"]["duration"]) > 0.);
    assert_eq!(tween["move"]["curve"], json!({"tween": "tabMove"}));
    let a = &tween["animation"];
    assert_eq!(a["kind"], "basic");
    assert_eq!(a["additive"], true);
    assert_eq!(a["from"], -12);
    assert_eq!(a["to"], 0);
    assert_eq!(a["duration"], tween["move"]["duration"]);
    assert!(a["timing"].is_string() || a["timing"].is_object());

    let spring = op("move", json!({"curve": {"spring": "move"}, "keyPath": "position"}));
    let a = &spring["animation"];
    assert_eq!(a["kind"], "spring");
    assert_eq!(a["mass"], 1.);
    assert!(num(&a["stiffness"]) > 0. && num(&a["damping"]) > 0.);
    assert_eq!(a["duration"], spring["move"]["duration"]);

    assert!(
        op("move", json!({"curve": {"spring": "move"}, "policy": policy(REDUCE)}))["move"]
            .is_null()
    );
    assert!(
        op("move", json!({"curve": {"tween": "tabMove"}, "policy": {"speed": "off"}}))["move"]
            .is_null()
    );
    let bare = op("move", json!({"curve": {"tween": "tabOpen"}}));
    assert!(bare["animation"].is_null());
}

#[test]
fn unknown_names_and_bad_requests_fail() {
    assert!(call("motion.wobble", &json!({})).is_err());
    assert!(call("motion.nudge", &json!({})).is_err());
    assert!(call("motion.popupFade", &json!({"events": [{"kind": "spin"}]})).is_err());
}
