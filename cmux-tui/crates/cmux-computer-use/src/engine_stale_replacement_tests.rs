use std::sync::atomic::{AtomicU64, Ordering};

use super::super::*;
use crate::desktop::fake::FakeDesktop;
use crate::desktop::{Element, Rect};

fn ctx() -> CallContext {
    CallContext {
        session: "s1".into(),
        label: "Claude".into(),
        call_id: None,
        origin: OriginKind::Local,
        tag: None,
        scope: None,
    }
}

fn el(id: &str, role: &str, name: &str) -> Element {
    Element { id: id.into(), role: role.into(), name: name.into(), ..Element::default() }
}

fn framed(mut e: Element, x: f64, y: f64, w: f64, h: f64) -> Element {
    e.frame = Some(Rect { x, y, width: w, height: h });
    e
}

fn with(mut e: Element, children: Vec<Element>) -> Element {
    e.children = children;
    e
}

fn form(generation: u32, save_disabled: bool, focus_save: bool, name: &str) -> Element {
    let mut save =
        framed(el(&format!("{generation}.1"), "button", "Save"), 400.0, 320.0, 80.0, 30.0);
    save.disabled = save_disabled;
    save.focused = focus_save;
    let mut field =
        framed(el(&format!("{generation}.2"), "text_field", "Name"), 40.0, 100.0, 200.0, 30.0);
    field.value = name.into();
    field.focused = !focus_save;
    with(
        framed(el(&format!("{generation}.0"), "window", "Doc"), 0.0, 0.0, 600.0, 400.0),
        vec![save, field],
    )
}

fn rig() -> (Arc<FakeDesktop>, Engine) {
    let d = Arc::new(FakeDesktop::standard());
    *d.tree.lock().unwrap() = Some(form(1, false, false, ""));
    let mut parts = EngineParts::new(d.clone());
    let now = Arc::new(AtomicU64::new(0));
    let (a, b) = (now.clone(), now);
    parts.sleep = Arc::new(move |t| {
        a.fetch_add(t.as_millis() as u64, Ordering::SeqCst);
    });
    parts.clock = Arc::new(move || Duration::from_millis(b.load(Ordering::SeqCst)));
    parts.config.settle = SettleMode::Adaptive;
    (d, Engine::new(parts))
}

fn set_tree(d: &FakeDesktop, root: Element) {
    *d.tree.lock().unwrap() = Some(root);
}

fn json_id(root: &Value, role: &str, name: &str) -> Option<String> {
    if root.get("role").and_then(Value::as_str) == Some(role)
        && root.get("name").and_then(Value::as_str) == Some(name)
    {
        return root.get("id").and_then(Value::as_str).map(str::to_string);
    }
    root.get("children")?.as_array()?.iter().find_map(|c| json_id(c, role, name))
}

#[test]
fn stale_element_surfaces_live_replacement_and_allows_immediate_retry_without_get_ui_tree() {
    let (desktop, engine) = rig();
    let calc = |gen_n: u32, clear_label: &str, display: &str| {
        let mut clear =
            framed(el(&format!("{gen_n}.1"), "button", clear_label), 140.0, 180.0, 60.0, 30.0);
        clear.identifier = "calc-clear".into();
        clear.identity = Some(0xC1EA);
        let eq = framed(el(&format!("{gen_n}.2"), "button", "="), 220.0, 180.0, 60.0, 30.0);
        let disp =
            framed(el(&format!("{gen_n}.3"), "static_text", display), 140.0, 130.0, 120.0, 24.0);
        with(
            framed(el(&format!("{gen_n}.0"), "window", "Calculator"), 100.0, 100.0, 800.0, 600.0),
            vec![clear, eq, disp],
        )
    };

    // 1. Initial look shows button "AC".
    set_tree(&desktop, calc(1, "AC", "0"));
    let look = engine.call(&ctx(), "get_ui_tree", &json!({"window_id": "1"}));
    assert!(!look.is_error);
    let ac_old = json_id(&look.body["root"], "button", "AC").expect("initial AC id");
    let eq_id = json_id(&look.body["root"], "button", "=").expect("= id");

    // 2. While typing, button toggles to "C" (burying ac_old); after "=", it toggles back to "AC" (new id).
    set_tree(&desktop, calc(2, "C", "7"));
    let _ = engine.call(&ctx(), "get_ui_tree", &json!({"window_id": "1"}));
    set_tree(&desktop, calc(3, "AC", "14"));
    let _ = engine.call(
        &ctx(),
        "click",
        &json!({"window_id": "1", "element_id": eq_id, "observe": false}),
    );

    // 3. Agent tries stale ac_old: still refused as stale_element (never silently clicks),
    //    AND surfaces the live replacement id so the agent can retry directly.
    let err = engine.call(
        &ctx(),
        "click",
        &json!({"window_id": "1", "element_id": ac_old, "observe": false}),
    );
    assert!(err.is_error);
    assert_eq!(err.code.as_deref(), Some("stale_element"));
    let msg = err.body["error"].as_str().unwrap_or("");
    assert!(msg.contains("Matching element now in this window"), "got: {msg}");
    let reps = err.body["replacements"].as_array().expect("structured replacements");
    assert_eq!(reps.len(), 1);
    assert_eq!(reps[0]["role"], "button");
    assert_eq!(reps[0]["name"], "AC");
    let new_ac = reps[0]["id"].as_u64().expect("replacement id");
    assert_ne!(new_ac.to_string(), ac_old);

    // 4. Agent retries immediately with new_ac WITHOUT calling get_ui_tree: succeeds!
    let ok = engine.call(
        &ctx(),
        "click",
        &json!({"window_id": "1", "element_id": new_ac.to_string(), "observe": false}),
    );
    assert!(!ok.is_error, "immediate retry with surfaced replacement failed: {:?}", ok.body);
}

#[test]
fn stale_element_that_toggled_label_still_refuses_and_reports_current_label() {
    let (desktop, engine) = rig();
    let make = |gen_n: u32, label: &str| {
        let mut btn = framed(el(&format!("{gen_n}.1"), "button", label), 140.0, 180.0, 60.0, 30.0);
        btn.identity = Some(0xBEEF);
        with(
            framed(el(&format!("{gen_n}.0"), "window", "Calculator"), 100.0, 100.0, 800.0, 600.0),
            vec![btn],
        )
    };
    set_tree(&desktop, make(1, "AC"));
    let look = engine.call(&ctx(), "get_ui_tree", &json!({"window_id": "1"}));
    let ac_id = json_id(&look.body["root"], "button", "AC").unwrap();

    // Button changed from "AC" to "C" on the same AX element.
    set_tree(&desktop, make(2, "C"));
    let err = engine.call(
        &ctx(),
        "click",
        &json!({"window_id": "1", "element_id": ac_id, "observe": false}),
    );
    assert!(err.is_error);
    assert_eq!(err.code.as_deref(), Some("stale_element"));
    let reps = err.body["replacements"].as_array().expect("replacement for toggled button");
    assert_eq!(reps[0]["name"], "C");
}

#[test]
fn stale_element_truly_removed_has_no_replacements() {
    let (desktop, engine) = rig();
    set_tree(&desktop, form(1, false, false, "hi"));
    let look = engine.call(&ctx(), "get_ui_tree", &json!({"window_id": "1"}));
    let save_id = json_id(&look.body["root"], "button", "Save").unwrap();

    // Remove the Save button completely (only the window remains).
    set_tree(&desktop, framed(el("2.0", "window", "Doc"), 0.0, 0.0, 600.0, 400.0));
    let err = engine.call(
        &ctx(),
        "click",
        &json!({"window_id": "1", "element_id": save_id, "observe": false}),
    );
    assert!(err.is_error);
    assert_eq!(err.code.as_deref(), Some("stale_element"));
    assert!(err.body.get("replacements").is_none());
}

#[test]
fn stale_element_recovery_before_after_benchmark() {
    // Same-harness comparison on a 400-element window after a button toggles
    // AC -> C -> AC:
    // - Legacy recovery path: stale click -> get_ui_tree -> retry click (3 calls, 3 walks).
    // - Replacement-hint path: stale click (surfaces new id) -> retry click (2 calls, 2 walks).
    let make_window = |gen_n: u32, clear_label: &str| {
        let mut children = Vec::with_capacity(400);
        let mut clear =
            framed(el(&format!("{gen_n}.1"), "button", clear_label), 140.0, 180.0, 60.0, 30.0);
        clear.identifier = "calc-clear".into();
        clear.identity = Some(0xAC00);
        children.push(clear);
        for i in 2..=400 {
            children.push(framed(
                el(&format!("{gen_n}.{i}"), "static_text", &format!("Row {i}")),
                140.0,
                220.0 + (i % 100) as f64,
                100.0,
                14.0,
            ));
        }
        with(
            framed(el(&format!("{gen_n}.0"), "window", "Bench"), 100.0, 100.0, 800.0, 600.0),
            children,
        )
    };

    let iters = 25usize;
    let mut legacy_total = Duration::ZERO;
    let mut fast_total = Duration::ZERO;
    let mut legacy_calls = 0usize;
    let mut fast_calls = 0usize;

    for iter in 0..iters {
        let g = (iter as u32) * 10 + 1;
        // Legacy path (ignores replacements, calls get_ui_tree then retries).
        let (desktop, engine) = rig();
        set_tree(&desktop, make_window(g, "AC"));
        let look = engine.call(&ctx(), "get_ui_tree", &json!({"window_id": "1"}));
        let ac_old = json_id(&look.body["root"], "button", "AC").unwrap();
        set_tree(&desktop, make_window(g + 1, "C"));
        let _ = engine.call(&ctx(), "get_ui_tree", &json!({"window_id": "1"}));
        set_tree(&desktop, make_window(g + 2, "AC"));

        let t0 = std::time::Instant::now();
        let e1 = engine.call(
            &ctx(),
            "click",
            &json!({"window_id": "1", "element_id": ac_old, "observe": false}),
        );
        assert_eq!(e1.code.as_deref(), Some("stale_element"));
        let relook = engine.call(&ctx(), "get_ui_tree", &json!({"window_id": "1"}));
        let ac_new = json_id(&relook.body["root"], "button", "AC").unwrap();
        let ok1 = engine.call(
            &ctx(),
            "click",
            &json!({"window_id": "1", "element_id": ac_new, "observe": false}),
        );
        assert!(!ok1.is_error);
        legacy_total += t0.elapsed();
        legacy_calls += 3;

        // Replacement-hint path (uses replacements[0].id directly, zero get_ui_tree).
        let (desktop2, engine2) = rig();
        set_tree(&desktop2, make_window(g, "AC"));
        let look2 = engine2.call(&ctx(), "get_ui_tree", &json!({"window_id": "1"}));
        let ac_old2 = json_id(&look2.body["root"], "button", "AC").unwrap();
        set_tree(&desktop2, make_window(g + 1, "C"));
        let _ = engine2.call(&ctx(), "get_ui_tree", &json!({"window_id": "1"}));
        set_tree(&desktop2, make_window(g + 2, "AC"));

        let t1 = std::time::Instant::now();
        let e2 = engine2.call(
            &ctx(),
            "click",
            &json!({"window_id": "1", "element_id": ac_old2, "observe": false}),
        );
        assert_eq!(e2.code.as_deref(), Some("stale_element"));
        let rep_id = e2.body["replacements"][0]["id"].as_u64().unwrap().to_string();
        let ok2 = engine2.call(
            &ctx(),
            "click",
            &json!({"window_id": "1", "element_id": rep_id, "observe": false}),
        );
        assert!(!ok2.is_error);
        fast_total += t1.elapsed();
        fast_calls += 2;
    }

    assert!(fast_calls < legacy_calls);
    eprintln!(
        "BENCH stale_recovery(400 nodes, {} iters): legacy_calls={} ({:?}) -> replacement_calls={} ({:?}, -{:.1}% time, -1 get_ui_tree turn/recovery)",
        iters,
        legacy_calls,
        legacy_total,
        fast_calls,
        fast_total,
        100.0 * (legacy_total.as_secs_f64() - fast_total.as_secs_f64())
            / legacy_total.as_secs_f64().max(1e-9),
    );
}
