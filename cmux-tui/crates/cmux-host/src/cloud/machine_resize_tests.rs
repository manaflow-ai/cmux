use super::*;

fn ask(v: Value) -> ResizeAsk {
    check_ask(&v).expect("a valid ask")
}

#[test]
fn a_size_letter_names_its_ladder_row() {
    assert_eq!(size_named("L").map(|s| s.name), Some("lg"));
    assert_eq!(size_named("xl").map(|s| s.name), Some("xl"));
    assert_eq!(size_named("small").map(|s| s.name), Some("sm"));
    assert_eq!(size_named("2XL").map(|s| s.name), Some("2xl"));
    assert_eq!(size_named("huge"), None);
    assert_eq!(letter("lg"), "L");
}

#[test]
fn a_named_size_sends_its_name_and_only_the_axes_named_over_it() {
    let a = ask(json!({"size": "L", "for": "a big build"}));
    assert_eq!((a.size, a.vcpu, a.mem_gib, a.disk_gib), (Some("lg"), None, None, None));
    assert_eq!(a.target_mem_gib(), Some(16));
    let b = ask(json!({"size": "M", "disk_gib": 128, "for": "data"}));
    assert_eq!((b.size, b.mem_gib, b.disk_gib), (Some("md"), None, Some(128)));
    assert_eq!(b.apply, None);
}

#[test]
fn a_bad_ask_says_what_is_wrong() {
    let err = |v: Value| check_ask(&v).unwrap_err();
    assert!(err(json!({"for": "x"})).contains("needs size"));
    assert!(err(json!({"size": "huge", "for": "x"})).contains("not a Cloud size"));
    assert!(err(json!({"size": "L"})).contains("needs for"));
    assert!(err(json!({"size": "L", "for": "x", "apply": "later"})).contains("now or pause"));
    assert!(err(json!({"vcpu": 0, "for": "x"})).contains("vcpu"));
    assert!(err(json!("L")).contains("JSON object"));
    assert_eq!(ask(json!({"size": "S", "for": "x", "apply": "pause"})).apply, Some(Apply::Pause));
}

#[test]
fn the_op_names_the_bound_machine_and_carries_what_it_uses() {
    let mut v = json!({"size": "L", "for": "build", "apply": "now", "machine": "vm_someone_else"});
    let a = ask(v.take());
    let usage = Usage { mem_used_mb: 3000, disk_used_mb: 9000 };
    let r = request(&a, "vm_mine", Some(usage));
    assert_eq!(r.op, OP);
    assert_eq!(r.params["machine"], "vm_mine");
    assert_eq!(r.params["size"], "lg");
    assert_eq!(r.params["apply"], "now");
    assert_eq!(r.params["in_use"], json!({"memory_mb": 3000, "disk_mb": 9000}));
    assert_eq!(r.params["intent"]["from_epoch"], 0);
    assert!(r.params["intent"]["key"].as_str().unwrap().starts_with("machine-resize-0-"));
}

#[test]
fn a_resize_intent_is_stable_for_retries_and_fenced_by_epoch() {
    let a = ask(json!({"size": "S", "for": "save money", "apply": "now"}));
    let first = intent_for(&a, "vm_mine", 41);
    let retry = intent_for(&a, "vm_mine", 41);
    let next_epoch = intent_for(&a, "vm_mine", 42);
    let other_machine = intent_for(&a, "vm_other", 41);
    let other_target =
        intent_for(&ask(json!({"size": "M", "for": "save money", "apply": "now"})), "vm_mine", 41);
    let other_reason = intent_for(
        &ask(json!({"size": "S", "for": "run a smaller build", "apply": "now"})),
        "vm_mine",
        41,
    );
    assert_eq!(first, retry);
    assert_ne!(first.key, next_epoch.key);
    assert_ne!(first.key, other_machine.key);
    assert_ne!(first.key, other_target.key);
    assert_ne!(first.key, other_reason.key);
    assert_eq!(first.from_epoch, 41);

    let with_usage = request_with_epoch(
        &a,
        "vm_mine",
        Some(Usage { mem_used_mb: 3000, disk_used_mb: 9000 }),
        41,
    );
    let without_usage = request_with_epoch(&a, "vm_mine", None, 41);
    assert_eq!(with_usage.params["intent"], without_usage.params["intent"]);
}

#[test]
fn a_shrink_below_the_memory_in_use_is_refused_in_plain_words() {
    let a = ask(json!({"size": "S", "for": "save money", "apply": "now"}));
    // 4 GiB of S: 3.5 GiB in use needs 4.4 GiB with its headroom.
    let busy = Usage { mem_used_mb: 3584, disk_used_mb: 1024 };
    let refused = preflight(&a, Some(busy)).expect("refused");
    assert_eq!(refused["ok"], json!(false));
    assert_eq!(refused["error"]["code"], "machine.too_small_for_use");
    let message = refused["error"]["message"].as_str().unwrap();
    assert!(message.contains("3.5 GiB of memory"), "{message}");
    assert!(message.contains("the S size has 4 GiB"), "{message}");
    // Light use fits.
    assert_eq!(preflight(&a, Some(Usage { mem_used_mb: 1024, disk_used_mb: 1024 })), None);
    // No reading: the platform decides.
    assert_eq!(preflight(&a, None), None);
}

#[test]
fn a_disk_shrink_below_what_is_stored_is_refused() {
    // A named size alone keeps the disk: no disk check.
    let s = ask(json!({"size": "S", "for": "x"}));
    assert_eq!(preflight(&s, Some(Usage { mem_used_mb: 512, disk_used_mb: 100 * 1024 })), None);
    let a = ask(json!({"size": "S", "disk_gib": 16, "for": "x", "apply": "pause"}));
    let full = Usage { mem_used_mb: 512, disk_used_mb: 15 * 1024 };
    let refused = preflight(&a, Some(full)).expect("refused");
    let message = refused["error"]["message"].as_str().unwrap();
    assert!(message.contains("stores 15 GiB"), "{message}");
    assert!(message.contains("disk is 16 GiB"), "{message}");
}

#[cfg(unix)]
#[test]
fn usage_reads_meminfo_and_the_disk() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::create_dir_all(dir.path().join("proc")).unwrap();
    std::fs::write(
        dir.path().join("proc/meminfo"),
        "MemTotal:       16384000 kB\nMemFree:  100 kB\nMemAvailable:   12288000 kB\n",
    )
    .unwrap();
    let u = Usage::read(dir.path()).expect("a reading");
    assert_eq!(u.mem_used_mb, (16384000 - 12288000) / 1024);
}

#[test]
fn the_chat_line_says_the_agent_resized_it() {
    let reply = json!({
        "ok": true, "outcome": "resized", "machine": "vm_1",
        "to": {"name": "lg", "vcpu": 8, "mem_gib": 16, "disk_gib": 64},
    });
    assert_eq!(
        chat_line(&reply, "a big build").as_deref(),
        Some("Resized to L (8 vCPU, 16 GiB memory, 64 GiB disk) by the agent: a big build")
    );
    let later = json!({"ok": true, "outcome": "scheduled", "to": {"name": "sm", "vcpu": 2, "mem_gib": 4, "disk_gib": 16}});
    assert!(chat_line(&later, "").unwrap().contains("shrink to S"));
    // Nothing changed, or a refusal: no line.
    assert_eq!(chat_line(&json!({"ok": true, "outcome": "confirm_restart", "to": {}}), "x"), None);
    assert_eq!(chat_line(&json!({"ok": false}), "x"), None);
}

#[test]
fn the_platform_answer_becomes_the_reply_line() {
    let ok = Answer::Http {
        status: 200,
        body: json!({"ok": true, "value": {"outcome": "resized", "message": "m", "machine": "vm_1"}}),
    };
    assert_eq!(reply_for(&ok)["outcome"], "resized");
    let refused = Answer::Http {
        status: 200,
        body: json!({"ok": false, "error": {"code": "cloud.size.locked", "message": "past your plan"}}),
    };
    assert_eq!(reply_for(&refused)["error"]["code"], "cloud.size.locked");
}
