//! Host-side expectations of the runtime ABI, ported from the bun tests
//! (`js/test/*.test.ts`) to the native QuickJS host.

use crate::common;

use std::time::{Duration, Instant};

use cmux_app_host::{AppInfo, AppVm, FatalReason, InitParams, Limits, VmError};
use common::{Harness, app};
use serde_json::{Value, json};

/// Module named `apps` so `verify-cmux-tui-hosted.sh --filter apps::` selects
/// every app platform test in the workspace.
mod apps {
    use super::*;

    /// A script that does not parse names its own file and line (`main.js:2:7`), not QuickJS's
    /// `eval_script`, so the error a sidebar section shows points at the line to fix.
    #[test]
    fn a_syntax_error_names_the_script_file_and_line() {
        let mut vm = AppVm::new(Limits::default()).expect("vm");
        let error = vm
            .init(InitParams {
                app: AppInfo { id: "local/customize".into(), version: "1.0.0".into() },
                settings: json!({}),
                api_version: "1.0.0".into(),
                ops: None,
                known_ops: None,
                locale: None,
                strings: Value::Null,
                main: "const ok = 1\nconst a b = 2\n".into(),
                main_name: Some("main.js".into()),
            })
            .expect_err("a syntax error fails init");
        let VmError::Init(message) = error else { panic!("not an init error: {error:?}") };
        assert!(message.contains("main.js:2"), "{message}");
        assert!(!message.contains("eval_script"), "{message}");
    }

    #[test]
    fn initial_mount_emits_create_children_and_root_in_one_batch() {
        let mut h = Harness::new(&app(
            r#"return { render: () => VStack({ spacing: 4 }, [Text("Hello").bold(), Divider()]) }"#,
        ));
        assert_eq!(h.mount("m1", "render", json!({})), None);
        let batches = h.batches("m1");
        assert_eq!(batches.len(), 1);
        let ops = &batches[0];
        let created: Vec<&str> =
            ops.iter().filter(|o| o["op"] == "create").filter_map(|o| o["type"].as_str()).collect();
        assert_eq!(created, ["VStack", "Text", "Divider"]);
        let text = ops.iter().find(|o| o["type"] == "Text").expect("text");
        assert_eq!(text["props"], json!({ "text": "Hello", "weight": "bold" }));
        assert_eq!(ops.last().expect("ops")["op"], "root");
    }

    /// `Particles {choreography}`: the host passes a valid document through and sends a refused one
    /// as null, with a warning naming the first bad path (particles.rs).
    #[test]
    fn a_refused_choreography_leaves_the_host_as_null_with_a_warning() {
        let mut h = Harness::new(&app(
            r#"const doc = (duration) => ({ "$schema": "cmux.particles/1", particle: { size: 3 },
                phases: { dot: { duration, frames: [{ at: 0, dots: [[0, 0, 1]] }] } } })
            return { render: () => VStack([
                Particles({ choreography: doc(400), trigger: "read" }),
                Particles({ choreography: doc(10) }),
            ]) }"#,
        ));
        assert_eq!(h.mount("m1", "render", json!({})), None);
        let ops = &h.batches("m1")[0];
        let fields: Vec<&Value> = ops
            .iter()
            .filter(|o| o["type"] == "Particles")
            .map(|o| &o["props"]["choreography"])
            .collect();
        assert_eq!(fields.len(), 2);
        assert_eq!(fields[0]["phases"]["dot"]["duration"], 400);
        assert_eq!(fields[1], &Value::Null);
        let warnings: Vec<&String> =
            h.logs.iter().filter(|(level, _)| level == "warn").map(|(_, m)| m).collect();
        assert_eq!(warnings.len(), 1, "{:?}", h.logs);
        assert!(
            warnings[0].ends_with("phases.dot.duration: must be from 50 to 30000"),
            "{}",
            warnings[0]
        );
    }

    #[test]
    fn render_errors_and_missing_exports_are_error_strings() {
        let mut h = Harness::new(&app(r#"return { render: () => { throw new Error("boom") } }"#));
        assert!(h.mount("m1", "render", json!({})).expect("error").contains("boom"));
        assert!(h.batches("m1").is_empty());
        assert!(h.mount("m2", "nope", json!({})).expect("error").contains("nope"));
    }

    #[test]
    fn a_signal_write_emits_one_update_after_the_job_queue_drains() {
        let mut h = Harness::new(&app(r#"const [count, setCount] = signal(0)
        globalThis.bump = () => Promise.resolve().then(() => setCount((c) => c + 1))
        return { render: () => VStack([Text(() => "n=" + count()), Text("static")]) }"#));
        h.mount("m1", "render", json!({}));
        h.eval("bump()");
        let last = h.batches("m1").last().expect("batch").clone();
        assert_eq!(last.len(), 1, "{last:?}");
        assert_eq!(last[0]["op"], "update");
        assert_eq!(last[0]["props"], json!({ "text": "n=1" }));
    }

    #[test]
    fn dispatch_runs_the_handler_and_resolve_feeds_the_scene() {
        let mut h = Harness::new(&app(r#"const [name, setName] = signal("…")
        return { render: () => VStack([
          Text(() => name()),
          Button("load", async () => { const ws = await cmux.workspace.list({}); setName(ws[0].name) })
        ]) }"#));
        h.handle("workspace.list", |_, _| (true, json!({ "value": [{ "name": "alpha" }] })));
        h.mount("m", "render", json!({}));
        let button = h.find("m", |n| n.props.get("title") == Some(&json!("load"))).expect("button");
        h.dispatch("m", &button, "tap", json!({ "gesture": "g1" }));
        assert_eq!(h.calls[0].name, "workspace.list");
        assert_eq!(h.calls[0].options["gesture"], "g1");
        assert!(h.texts("m").contains(&"alpha".to_string()), "{:?}", h.texts("m"));
    }

    #[test]
    fn unknown_op_is_operation_unsupported_and_ungranted_is_scope_missing() {
        let mut h = Harness::with(
            "",
            json!({ "knownOps": ["workspace.list", "tab.close"], "ops": ["workspace.list"] }),
            Limits::default(),
        );
        h.eval(r#"(cmux.made.up({}).catch((e) => globalThis.a = e.code), cmux.tab.close({}).catch((e) => globalThis.b = e.code), 0)"#);
        assert_eq!(
            h.eval("[globalThis.a, globalThis.b]"),
            json!(["operation.unsupported", "scope.missing"])
        );
        assert!(h.calls.is_empty());
    }

    #[test]
    fn errors_from_the_host_reject_with_their_code() {
        let mut h = Harness::new("");
        h.eval(r#"(cmux.tab.focus({ tab: "tab_1" }).catch((e) => globalThis.code = e.code), 0)"#);
        assert_eq!(h.eval("globalThis.code"), json!("operation.unsupported"));
    }

    #[test]
    fn gesture_tokens_follow_the_synchronous_handler_only() {
        let mut h = Harness::new(&app(r#"return { render: () => VStack([
          Button("async", async () => {
            const g = cmux.gesture()
            await cmux.terminal.get({ terminal: "term_1" })
            await cmux.tab.focus({ tab: "tab_2" })
            await cmux.tab.focus({ tab: "tab_3" }, { gesture: g })
          })
        ]) }"#));
        h.handle("tab.focus", |_, _| (true, json!({ "value": null })));
        h.handle("terminal.get", |_, _| (true, json!({ "value": { "id": "term_1" } })));
        h.mount("m", "render", json!({}));
        let button =
            h.find("m", |n| n.props.get("title") == Some(&json!("async"))).expect("button");
        h.dispatch("m", &button, "tap", json!({ "gesture": "g2" }));
        let focus: Vec<(Value, Value)> = h
            .calls
            .iter()
            .filter(|c| c.name == "tab.focus")
            .map(|c| {
                (c.params["tab"].clone(), c.options.get("gesture").cloned().unwrap_or(Value::Null))
            })
            .collect();
        assert_eq!(focus, vec![(json!("tab_2"), Value::Null), (json!("tab_3"), json!("g2"))]);
        assert_eq!(
            h.calls[0].options["gesture"], "g2",
            "the first call is synchronous in the handler"
        );
    }

    #[test]
    fn timers_fire_from_the_host_and_rearm_when_repeating() {
        let mut h = Harness::new(&app(r#"const [n, setN] = signal(0)
        return { render: () => { cmux.timer.every(5, () => setN((v) => v + 1)); return Text(() => "t" + n()) } }"#));
        h.mount("m", "render", json!({}));
        let due = h.vm.next_timer_due().expect("armed");
        assert!(
            due >= Instant::now() + Duration::from_millis(900),
            "repeating timers are floored to 1 s"
        );
        h.vm.fire_due_timers(due).expect("fire");
        h.pump().expect("pump");
        assert!(h.texts("m").contains(&"t1".to_string()), "{:?}", h.texts("m"));
        assert!(h.vm.next_timer_due().expect("re-armed") > due);
        h.vm.unmount("m").expect("unmount");
        assert_eq!(h.vm.next_timer_due(), None, "unmount clears the app's timers");
    }

    /// A one-shot armed while a timer fires is a chain (`after` re-arming itself): the host floors
    /// it at 1 s like a repeating timer, so a chain of 50 ms one-shots cannot run at 20 Hz. A
    /// one-shot armed outside a timer (a render, a tap) keeps the 50 ms floor.
    #[test]
    fn a_chained_one_shot_timer_is_floored_at_one_second_in_the_host() {
        let mut h = Harness::new(&app(r#"const [n, setN] = signal(0)
        const tick = () => { setN((v) => v + 1); cmux.timer.after(5, tick) }
        const fromJob = () => { setN((v) => v + 1); Promise.resolve().then(() => cmux.timer.after(5, fromJob)) }
        return {
          render: () => { cmux.timer.after(5, tick); return Text(() => "t" + n()) },
          job: () => { cmux.timer.after(5, fromJob); return Text(() => "j" + n()) },
        }"#));
        h.mount("m", "render", json!({}));
        let first = h.vm.next_timer_due().expect("armed");
        assert!(
            first < Instant::now() + Duration::from_millis(500),
            "a first one-shot keeps 50 ms"
        );
        h.vm.fire_due_timers(first).expect("fire");
        h.pump().expect("pump");
        assert!(h.texts("m").contains(&"t1".to_string()), "{:?}", h.texts("m"));
        let chained = h.vm.next_timer_due().expect("re-armed by the callback");
        assert!(
            chained >= Instant::now() + Duration::from_millis(900),
            "a one-shot armed in a timer callback is floored to 1 s"
        );
        h.vm.unmount("m").expect("unmount");

        h.mount("j", "job", json!({}));
        let first = h.vm.next_timer_due().expect("armed");
        h.vm.fire_due_timers(first).expect("fire");
        h.pump().expect("pump");
        let chained = h.vm.next_timer_due().expect("re-armed from a microtask");
        assert!(
            chained >= Instant::now() + Duration::from_millis(900),
            "a microtask of the timer entry counts as the chain too"
        );
        h.vm.unmount("j").expect("unmount");

        h.mount("m", "render", json!({}));
        let after_timer = h.vm.next_timer_due().expect("armed");
        assert!(
            after_timer < Instant::now() + Duration::from_millis(500),
            "a one-shot armed outside a timer entry is not chained"
        );
    }

    #[test]
    fn unmount_releases_subscriptions_and_live_rereads_on_events() {
        let mut h = Harness::new(&app(
            r#"return { render: () => { const ws = cmux.live("workspace.list"); return Text(() => String((ws() ?? []).length)) } }"#,
        ));
        let count = std::rc::Rc::new(std::cell::Cell::new(1));
        let c = count.clone();
        h.handle("workspace.list", move |_, _| {
            (true, json!({ "value": vec![json!({}); c.get()] }))
        });
        h.mount("m", "render", json!({}));
        assert!(h.texts("m").contains(&"1".to_string()), "{:?}", h.texts("m"));
        assert_eq!(h.subscriptions.len(), 1);
        count.set(3);
        let stream = h.subscriptions.values().next().expect("sub").0.clone();
        h.emit(&stream, json!({}));
        assert!(h.texts("m").contains(&"3".to_string()), "{:?}", h.texts("m"));
        h.vm.unmount("m").expect("unmount");
        h.pump().expect("pump");
        assert!(h.subscriptions.is_empty());
    }

    #[test]
    fn commands_report_through_done() {
        let mut h = Harness::new(&app(r#"return { refresh: async (args) => ({ got: args.n }) }"#));
        h.vm.run_command(7, "refresh", &json!({ "n": 2 }), None).expect("run");
        h.pump().expect("pump");
        assert_eq!(h.done.get(&7), Some(&(true, json!({ "value": { "got": 2 } }))));
        h.vm.run_command(8, "missing", &json!({}), None).expect("run");
        h.pump().expect("pump");
        assert_eq!(h.done[&8].1["code"], "export.missing");
    }

    #[test]
    fn the_pending_call_cap_rejects_calls_past_it_with_app_limit() {
        let mut h = Harness::with(
            &app("return {}"),
            json!({}),
            Limits { max_pending_calls: 4, ..Limits::default() },
        );
        h.auto_answer = false;
        h.eval(r#"(globalThis.codes = [], [1,2,3,4,5,6].forEach((i) => cmux.workspace.list({ i }).catch((e) => codes.push(e.code))), 0)"#);
        assert_eq!(h.unanswered.len(), 4);
        assert_eq!(h.eval("codes"), json!(["app.limit", "app.limit"]));
        assert_eq!(h.vm.pending_calls(), 4);
        let cb = h.unanswered[0].cb;
        h.answer(cb, true, json!({ "value": [] })).expect("answer");
        assert_eq!(h.vm.pending_calls(), 3);
    }

    #[test]
    fn a_runaway_entry_is_interrupted_and_kills_only_its_vm() {
        let mut runaway = Harness::new(&app(r#"return { render: () => { for (;;) {} } }"#));
        let healthy_src = app(r#"return { render: () => Text("ok") }"#);
        let mut healthy = Harness::new(&healthy_src);
        let started = Instant::now();
        let error = runaway.vm.mount("m", "render", &json!({})).expect_err("interrupted");
        assert!(started.elapsed() < Duration::from_secs(2), "deadline is 250 ms");
        assert!(
            matches!(error, VmError::Fatal { reason: FatalReason::Interrupt, .. }),
            "{error:?}"
        );
        assert_eq!(runaway.vm.dead(), Some(FatalReason::Interrupt));
        assert!(runaway.vm.unmount("m").is_err(), "a dead VM refuses every entry");
        assert_eq!(healthy.mount("m", "render", json!({})), None);
        assert_eq!(healthy.texts("m"), ["ok"]);
    }

    #[test]
    fn a_runaway_promise_chain_is_interrupted_during_the_job_drain() {
        let mut h = Harness::new(&app(
            r#"const spin = () => Promise.resolve().then(spin); return { go: () => { spin() } }"#,
        ));
        // Each step nests one more promise, so the chain also grows; whichever
        // limit trips first, the drain stops it and the VM dies.
        let error = h.vm.run_command(1, "go", &json!({}), None).expect_err("stopped");
        assert!(
            matches!(
                error,
                VmError::Fatal { reason: FatalReason::Interrupt | FatalReason::Memory, .. }
            ),
            "{error:?}"
        );
    }

    /// Spins for `ms` of VM time.
    const SPIN: &str = "(ms) => { const t = Date.now(); while (Date.now() - t < ms) {} return ms }";

    /// The per-entry deadline alone lets an app run 249 ms every 50 ms; the CPU window (2 s of VM
    /// time in any 10 s) stops it (leo-workspace design/app-store.md, the first primitive). The
    /// entries spin 150 ms and idle 50 ms on the VM clock, so all of them fall in one window; the
    /// entry deadline is raised to 5 s here so a loaded runner's pause in a spin cannot turn the
    /// window's kill into an entry-deadline interrupt.
    #[test]
    fn entries_of_150_ms_every_50_ms_are_killed_within_the_cpu_window() {
        let limits = Limits { entry_deadline: Duration::from_secs(5), ..Limits::default() };
        let mut h =
            Harness::with(&app(r#"return { render: () => Text("ok") }"#), json!({}), limits);
        let mut error = None;
        // 2 s of budget is used up by the 14th entry; 30 would be 4.5 s of VM time.
        for _ in 0..30 {
            match h.vm.eval_json(&format!("({SPIN})(150)")) {
                Ok(result) => assert_eq!(result, Ok(json!(150))),
                Err(e) => {
                    error = Some(e);
                    break;
                }
            }
            h.vm.advance_clock(Duration::from_millis(50));
        }
        let error = error.expect("killed within 30 entries of 150 ms (4.5 s of VM time in 6 s)");
        assert!(
            matches!(error, VmError::Fatal { reason: FatalReason::CpuBudget, .. }),
            "{error:?}"
        );
        assert_eq!(h.vm.dead(), Some(FatalReason::CpuBudget));
        assert!(h.vm.unmount("m").is_err(), "a dead VM refuses every entry");
    }

    /// 1 ms every 50 ms is 2% of a core, well under the 20% budget: a minute of it (on the VM's
    /// clock, so the test does not sleep for one) is never stopped.
    #[test]
    fn entries_of_1_ms_every_50_ms_run_for_a_minute_and_are_never_killed() {
        let mut h = Harness::new(&app(r#"return { render: () => Text("ok") }"#));
        for entry in 0..1200 {
            let result = h.vm.eval_json(&format!("({SPIN})(1)"));
            assert_eq!(result, Ok(Ok(json!(1))), "entry {entry}");
            h.vm.advance_clock(Duration::from_millis(49));
        }
        assert_eq!(h.vm.dead(), None);
        assert_eq!(h.mount("m", "render", json!({})), None);
        assert_eq!(h.texts("m"), ["ok"]);
    }

    /// The script profile has no CPU window: a script cell is the person's own code.
    #[test]
    fn the_script_profile_has_no_cpu_window() {
        assert_eq!(Limits::script().cpu, None);
        assert_eq!(Limits::default().cpu, Some(cmux_app_host::CpuBudget::default()));
    }

    #[test]
    fn memory_past_the_limit_kills_only_its_vm() {
        let limits = Limits { memory_bytes: 8 * 1024 * 1024, ..Limits::default() };
        let mut hog = Harness::with(
            &app(
                r#"globalThis.keep = []; return { grow: () => { for (;;) keep.push("x".repeat(65536) + keep.length) } }"#,
            ),
            json!({}),
            limits,
        );
        let mut other = Harness::with(
            &app(r#"return { render: () => Text("still here") }"#),
            json!({}),
            limits,
        );
        let error = hog.vm.run_command(1, "grow", &json!({}), None).expect_err("memory");
        assert!(matches!(error, VmError::Fatal { reason: FatalReason::Memory, .. }), "{error:?}");
        hog.pump().ok();
        assert!(matches!(
            hog.fatal,
            Some(cmux_app_host::FromHost::Fatal { reason: FatalReason::Memory, .. })
        ));
        assert!(other.vm.memory_used() < limits.memory_bytes);
        assert_eq!(other.mount("m", "render", json!({})), None);
        assert_eq!(other.texts("m"), ["still here"]);
    }

    /// cmuxterm-hq#15405: QuickJS's `Array.prototype.find`, interrupted between elements, frees
    /// the element it already freed, so the array is left pointing at an object counted once
    /// short. Freeing that engine aborted the process in `JS_RunGC`
    /// (`gc_decref_child: JS_REF_COUNT(p) > 0`). A VM a limit stopped is dropped without freeing
    /// its engine; one that never was is still freed.
    #[test]
    fn a_vm_interrupted_inside_a_builtin_drops_without_freeing_its_engine() {
        let mut spun =
            Harness::new(&app(r#"const o = {}; globalThis.keep = [o]; globalThis.items = [];
               for (let i = 0; i < 1e5; i++) items.push(o);
               return { spin: () => { for (;;) items.find(Number.isNaN) } }"#));
        assert!(!spun.vm.engine_poisoned());
        let error = spun.vm.run_command(1, "spin", &json!({}), None).expect_err("interrupt");
        assert!(
            matches!(error, VmError::Fatal { reason: FatalReason::Interrupt, .. }),
            "{error:?}"
        );
        assert!(spun.vm.engine_poisoned());
        drop(spun);

        let mut healthy = Harness::new(&app(r#"return { render: () => Text("freed") }"#));
        assert_eq!(healthy.mount("m", "render", json!({})), None);
        assert!(!healthy.vm.engine_poisoned());
        drop(healthy);
    }

    #[test]
    fn settings_and_strings_reach_the_app() {
        // `main`'s top level reads them too (`init` runs before it), not only a render.
        let mut h = Harness::with(
            "globalThis.atLoad = [cmux.app.settings().login, cmux.app.locale]",
            json!({ "settings": { "login": "octo" }, "locale": "ja", "strings": { "greeting": "こんにちは {name}" } }),
            Limits::default(),
        );
        assert_eq!(
            h.eval(r#"[cmux.t("greeting", { name: "Ada" }), cmux.app.locale]"#),
            json!(["こんにちは Ada", "ja"])
        );
        assert_eq!(h.eval("globalThis.atLoad"), json!(["octo", "ja"]));
        h.vm.set_settings(&json!({ "login": "hubot" })).expect("settings");
        h.pump().expect("pump");
        assert_eq!(h.eval("cmux.app.settings().login"), json!("hubot"));
    }

    #[test]
    fn flooding_messages_timers_or_subscriptions_kills_the_vm() {
        let mut logs = Harness::new(&app(
            r#"return { go: () => { for (let i = 0; i < 1e6; i++) cmux.log("x".repeat(1000)) } }"#,
        ));
        let error = logs.vm.run_command(1, "go", &json!({}), None).expect_err("flood");
        assert!(matches!(error, VmError::Fatal { reason: FatalReason::Memory, .. }), "{error:?}");
        let mut timers = Harness::new(&app(
            r#"return { go: () => { for (let i = 0; i < 1000; i++) cmux.timer.after(60000, () => {}) } }"#,
        ));
        assert!(timers.vm.run_command(1, "go", &json!({}), None).is_err());
        let mut subs = Harness::new(&app(
            r#"return { go: () => { for (let i = 0; i < 1000; i++) cmux.events.on("x.changed", () => {}) } }"#,
        ));
        assert!(subs.vm.run_command(1, "go", &json!({}), None).is_err());
    }

    #[test]
    fn a_repeated_callback_id_never_reaches_the_supervisor_twice() {
        let mut h = Harness::new("");
        h.auto_answer = false;
        h.eval(r#"(__cmuxAppNative.call("workspace.list", "{}", "{}", 9), __cmuxAppNative.call("workspace.list", "{}", "{}", 9), 0)"#);
        assert_eq!(h.unanswered.len(), 1);
        assert_eq!(h.vm.pending_calls(), 1);
    }

    #[test]
    fn a_run_with_a_gesture_carries_it_through_ctx_cmux_until_it_settles() {
        let mut h = Harness::new(&app(r#"return { focusTab: async (args, ctx) => {
                globalThis.seen = ctx.gesture
                await ctx.cmux.tab.focus({ tab: args.tab })
                await ctx.cmux.tab.focus({ tab: "later" })
                await cmux.tab.focus({ tab: "global" })
            } }"#));
        h.handle("tab.focus", |_, _| (true, json!({ "value": null })));
        h.vm.run_command(3, "focusTab", &json!({ "tab": "tab_1" }), Some("g9")).expect("run");
        h.pump().expect("pump");
        let gestures: Vec<Value> = h
            .calls
            .iter()
            .map(|c| c.options.get("gesture").cloned().unwrap_or(Value::Null))
            .collect();
        assert_eq!(gestures, vec![json!("g9"), json!("g9"), Value::Null]);
        assert_eq!(h.eval("globalThis.seen"), json!("g9"));
        assert!(h.done[&3].0);
    }

    /// QuickJS has no Intl, and `toLocaleTimeString(..., { timeZone })` ignores the zone, so an
    /// extension (a world clock) reads another zone's offset from `cmux.time.zone`.
    #[test]
    fn cmux_time_zone_answers_any_iana_zone_with_its_offset_at_an_instant() {
        let mut h = Harness::new("");
        assert_eq!(
            h.eval(r#"cmux.time.zone("Asia/Tokyo", 0)"#),
            json!({ "zone": "Asia/Tokyo", "offsetMinutes": 540, "abbreviation": "JST" })
        );
        // 2026-07-01 and 2026-01-15, 12:00 UTC: daylight time, then standard time.
        assert_eq!(
            h.eval(r#"cmux.time.zone("America/New_York", Date.UTC(2026, 6, 1, 12))"#),
            json!({ "zone": "America/New_York", "offsetMinutes": -240, "abbreviation": "EDT" })
        );
        assert_eq!(
            h.eval(r#"cmux.time.zone("America/New_York", Date.UTC(2026, 0, 15, 12))"#),
            json!({ "zone": "America/New_York", "offsetMinutes": -300, "abbreviation": "EST" })
        );
        // A half-hour zone, and no instant given means now.
        assert_eq!(h.eval(r#"cmux.time.zone("Asia/Kolkata").offsetMinutes"#), json!(330));
        assert_eq!(
            h.eval(
                r#"(() => { try { cmux.time.zone("Mars/Olympus", 0); return null } catch (e) { return [e.name, e.code] } })()"#
            ),
            json!(["CmuxError", "zone.unknown"])
        );
    }

    /// `cmux.state`: init's `state` seeds the signal, a write sends the whole kept object.
    #[test]
    fn kept_state_seeds_from_init_and_mirrors_writes() {
        let mut h = Harness::with(
            &app(
                r#"const [open, setOpen] = cmux.state("open", false); globalThis.setOpen = setOpen; return { render: () => Text(() => open() ? "open" : "closed") }"#,
            ),
            json!({ "state": { "open": true, "scroll": 120 } }),
            Limits::default(),
        );
        assert_eq!(h.mount("m1", "render", json!({})), None);
        assert_eq!(h.texts("m1"), vec!["open".to_string()]);
        h.eval(r#"setOpen(false)"#);
        assert_eq!(h.texts("m1"), vec!["closed".to_string()]);
        assert_eq!(h.kept.last(), Some(&json!({ "open": false, "scroll": 120 })));
    }

    /// Over the key or byte cap the VM sends no `State`, only a warn line, and init drops an
    /// over-cap seed the same way.
    #[test]
    fn kept_state_over_the_cap_is_refused() {
        let mut h = Harness::new(&app("return {}"));
        h.eval(
            r#"(() => { for (let i = 0; i < 300; i++) cmux.state("k" + i, 0)[1](1); return 0 })()"#,
        );
        assert!(
            h.kept.iter().all(|v| v.as_object().is_some_and(|m| m.len() <= 256)),
            "{:?}",
            h.kept.len()
        );
        assert!(
            h.logs.iter().any(|(l, m)| l == "warn" && m.contains("256 key cap")),
            "{:?}",
            h.logs
        );
        let mut b = Harness::new(&app("return {}"));
        b.eval(r#"(() => { cmux.state("big", "")[1]("x".repeat(70000)); return 0 })()"#);
        assert!(b.kept.is_empty(), "{:?}", b.kept.len());
        assert!(b.logs.iter().any(|(l, m)| l == "warn" && m.contains("byte cap")), "{:?}", b.logs);

        let big: serde_json::Map<String, Value> =
            (0..300).map(|i| (format!("k{i}"), json!(1))).collect();
        let mut seeded = Harness::with(
            &app(r#"globalThis.k0 = cmux.state("k0", 7)[0]; return {}"#),
            json!({ "state": Value::Object(big) }),
            Limits::default(),
        );
        assert_eq!(seeded.eval("k0()"), json!(7));
        assert!(
            seeded.logs.iter().any(|(l, m)| l == "warn" && m.contains("key cap")),
            "{:?}",
            seeded.logs
        );
    }

    /// The supervisor re-checks with the same rule: an object within 256 keys and 64 KiB.
    #[test]
    fn kept_state_refusal_rules() {
        use cmux_app_host::protocol::kept_state_refusal;
        assert_eq!(kept_state_refusal(&json!({ "a": 1 }), 7), None);
        assert!(kept_state_refusal(&json!([1]), 3).is_some());
        let many: serde_json::Map<String, Value> =
            (0..257).map(|i| (format!("k{i}"), json!(1))).collect();
        assert!(kept_state_refusal(&Value::Object(many), 10).unwrap().contains("key cap"));
        assert!(kept_state_refusal(&json!({}), 64 * 1024 + 1).unwrap().contains("byte cap"));
    }
}
