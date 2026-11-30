use serde_json::json;

use super::*;

fn words(text: &str) -> Vec<String> {
    text.split_whitespace().map(str::to_owned).collect()
}

fn ask(text: &str) -> Ask {
    let command = words(text);
    let (verb, rest) = verb_of(&command).expect("a break-glass verb");
    let mut output = OutputMode::Human;
    parse(verb, rest, &mut output).expect("parses").expect("not help")
}

fn machine(id: &str, name: &str, status: &str, rate: f64) -> Machine {
    machine_of(&json!({
        "id": id, "name": name, "status": status,
        "size": {"cpu": 4, "memory_mb": 8192, "disk_mb": 65536},
        "idle_policy": {"idle_seconds": 1800}, "keep": false,
        "hourly_rate_usd": rate, "paused_hourly_rate_usd": rate / 10.0,
    }))
    .expect("a machine")
}

#[test]
fn verbs_route_in_both_scopes_and_leave_one_machine_stop_alone() {
    assert_eq!(verb_of(&words("vm pin dev")).map(|v| v.0), Some(Verb::Pin));
    assert_eq!(verb_of(&words("cloud keep-warm")).map(|v| v.0), Some(Verb::KeepWarm));
    assert_eq!(verb_of(&words("vm stop --all")).map(|v| v.0), Some(Verb::StopAll));
    assert_eq!(verb_of(&words("vm stop-all")).map(|v| v.0), Some(Verb::StopAll));
    assert!(verb_of(&words("vm stop dev")).is_none());
    assert!(verb_of(&words("chat pin dev")).is_none());
}

#[test]
fn durations_read_people_words() {
    assert_eq!(duration("forever"), Some(0));
    assert_eq!(duration("30m"), Some(1800));
    assert_eq!(duration("4h"), Some(14_400));
    assert_eq!(duration("1d"), Some(86_400));
    assert_eq!(duration("8d"), None, "past the server's 7 d limit");
    assert_eq!(duration("soon"), None);
}

#[test]
fn pin_with_a_size_grows_then_keeps() {
    let machines = [machine("m1", "dev", "running", 0.5)];
    let plan = plan(&ask("vm pin dev --size 16x64 --yes"), &machines).expect("plan");
    let ops: Vec<_> = plan.steps.iter().map(|s| s.op).collect();
    assert_eq!(ops, ["cloud.machine.resize", "cloud.machine.keep"]);
    assert_eq!(
        plan.steps[0].args,
        json!({"machine": "m1", "size": {"cpu": 16, "memory_mb": 65536}, "pin": true})
    );
    assert_eq!(plan.undo.as_deref(), Some("cmux vm pin m1 --off"));
    assert!(plan.cost.contains("$0.50/h"), "{}", plan.cost);
}

#[test]
fn pin_refuses_to_shrink() {
    let machines = [machine("m1", "dev", "running", 0.5)];
    let refused = plan(&ask("vm pin --vcpu 2"), &machines).expect_err("shrink");
    assert_eq!(refused.code, "cloud.size.shrink");
}

#[test]
fn pin_off_unpins_without_asking() {
    let machines = [machine("m1", "dev", "paused", 0.5)];
    let plan = plan(&ask("vm pin vm:m1 --off"), &machines).expect("plan");
    assert_eq!(plan.steps[0].args, json!({"machine": "m1", "size": {}, "pin": false}));
    assert_eq!(plan.steps[1].args, json!({"machine": "m1", "keep": false}));
    assert!(!plan.asks);
}

#[test]
fn pin_without_a_size_pins_at_the_size_it_has() {
    let machines = [machine("m1", "dev", "running", 0.5)];
    let plan = plan(&ask("vm pin dev --yes"), &machines).expect("plan");
    let ops: Vec<_> = plan.steps.iter().map(|s| s.op).collect();
    assert_eq!(ops, ["cloud.machine.resize", "cloud.machine.keep"]);
    assert_eq!(plan.steps[0].args, json!({"machine": "m1", "size": {}, "pin": true}));
}

#[test]
fn keep_warm_prices_the_worst_idle_stretch_and_names_its_undo() {
    let machines = [machine("m1", "dev", "running", 0.5)];
    let plan = plan(&ask("vm keep-warm dev --for 4h"), &machines).expect("plan");
    assert_eq!(plan.steps[0].args, json!({"machine": "m1", "idle_seconds": 14_400}));
    assert_eq!(plan.worst_usd, Some(2.0));
    assert_eq!(plan.undo.as_deref(), Some("cmux vm keep-warm m1 --for 30m --yes"));
    let forever = super::plan(&ask("vm keep-warm"), &machines).expect("plan");
    assert_eq!(forever.worst_usd, Some(12.0), "the 24 h backstop bounds forever");
}

#[test]
fn several_machines_need_a_name() {
    let machines = [machine("m1", "dev", "running", 0.5), machine("m2", "big", "running", 1.0)];
    let refused = plan(&ask("vm keep-warm"), &machines).expect_err("ambiguous");
    assert_eq!(refused.code, "cloud.machine_ambiguous");
    assert!(plan(&ask("vm keep-warm BIG"), &machines).is_ok(), "a unique name in any case");
}

#[test]
fn stop_all_sums_what_running_machines_save() {
    let machines = [
        machine("m1", "dev", "running", 0.5),
        machine("m2", "big", "running", 1.0),
        machine("m3", "old", "paused", 2.0),
    ];
    let plan = plan(&ask("vm stop --all"), &machines).expect("plan");
    assert_eq!(plan.machines, ["m1", "m2"]);
    assert_eq!(plan.now_usd_per_hour, Some(1.5));
    assert_eq!(plan.steps[0].op, "cloud.machine.pause_all");
    let idle = super::plan(&ask("vm stop --all"), &machines[2..]).expect("plan");
    assert!(idle.steps.is_empty(), "nothing running pauses nothing");
}

#[test]
fn stop_all_takes_no_machine_and_flags_are_checked() {
    let mut output = OutputMode::Human;
    assert!(parse(Verb::StopAll, &words("--all dev"), &mut output).is_err());
    assert!(parse(Verb::Pin, &words("--off --vcpu 8"), &mut output).is_err());
    assert!(parse(Verb::KeepWarm, &words("--size 8x16"), &mut output).is_err());
    let asked = parse(Verb::Pin, &words("--json -n -y"), &mut output).unwrap().unwrap();
    assert!(asked.dry_run && asked.yes);
    assert_eq!(output, OutputMode::Json);
}
