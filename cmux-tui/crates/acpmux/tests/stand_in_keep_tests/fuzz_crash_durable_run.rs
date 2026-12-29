use super::*;

// ------------------------------------------------------------------ the checks after a restart

/// Text of every record of `kinds` in a chat's log.
fn log_text(client: &mut Client, id: &str, kinds: &[&str]) -> Result<String, String> {
    let page = client.get(
        "_acpmux/events",
        json!({"sessionId": id, "afterSeq": 0, "limit": 5000, "maxBytes": 4_194_304, "kinds": kinds}),
    )?;
    Ok(page["events"].to_string())
}

fn step_of(model: &Model, pred: impl Fn(&Op) -> bool) -> (usize, String) {
    model
        .issued
        .iter()
        .enumerate()
        .rev()
        .find(|(_, i)| pred(&i.op))
        .map(|(n, i)| (n, i.op.name().to_owned()))
        .unwrap_or((0, "-".into()))
}

/// Durable answers the checks after the restarts compared, by kind (coverage: a pass that
/// checked nothing proves nothing).
static CHECKED: Mutex<BTreeMap<&'static str, u64>> = Mutex::new(BTreeMap::new());

fn checked(kind: &'static str, n: usize) {
    *CHECKED.lock().unwrap().entry(kind).or_default() += n as u64;
}

/// Checks the restarted daemon against the model.
fn check(daemon: &mut Daemon, model: &Model) -> (Vec<Finding>, Vec<Seen>) {
    let mut out = Vec::new();
    let mut seen_all: Vec<Seen> = Vec::new();
    let mut bad = |step: usize, op: &str, kind: &'static str, what: String| {
        out.push(Finding { step, op: op.to_owned(), kind, what });
    };
    let last = model.issued.len().saturating_sub(1);
    let Some(mut client) = Client::connect(&daemon.socket) else {
        bad(last, "restart", "restart", "the restarted daemon does not answer".into());
        return (out, seen_all);
    };
    // (3) Every listed session once, and only sessions this test created.
    match client.get("session/list", json!({})) {
        Ok(list) => {
            let ids: Vec<String> = list["sessions"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|s| s["sessionId"].as_str().map(str::to_owned))
                .collect();
            let unique: BTreeSet<&String> = ids.iter().collect();
            if unique.len() != ids.len() {
                bad(
                    last,
                    "session/list",
                    "duplicate",
                    format!("a session is listed twice: {ids:?}"),
                );
            }
            let known: BTreeSet<String> =
                model.chats.values().filter_map(|c| c.id.clone()).collect();
            let unsure = model.chats.values().filter(|c| c.unsure).count();
            let extra: Vec<&String> =
                unique.iter().copied().filter(|i| !known.contains(*i)).collect();
            if extra.len() > unsure {
                bad(
                    last,
                    "session/list",
                    "phantom",
                    format!("sessions this test did not create: {extra:?}"),
                );
            }
            for (label, c) in &model.chats {
                if let Some(id) = &c.id
                    && !unique.contains(id)
                {
                    let (step, op) =
                        step_of(model, |o| matches!(o, Op::NewChat { label: l, .. } if l == label));
                    bad(step, &op, "lost-session", format!("chat c{label} ({id}) is not listed"));
                }
            }
        }
        Err(e) => bad(last, "session/list", "restart", e),
    }
    for (label, c) in &model.chats {
        let Some(id) = &c.id else { continue };
        let info = match client.get("_acpmux/info", json!({"sessionId": id})) {
            Ok(v) => v,
            Err(e) => {
                bad(last, "_acpmux/info", "restart", format!("c{label}: {e}"));
                continue;
            }
        };
        checked("chats", 1);
        let mut seen = Seen {
            label: *label,
            name: Some(info["name"].as_str().map(str::to_owned)),
            mode: Some(info["currentModeId"].as_str().map(str::to_owned)),
            ..Seen::default()
        };
        let draft = client
            .get("_acpmux/draft_get", json!({"sessionId": id}))
            .map(|v| v["draft"].as_str().map(str::to_owned));
        if let Ok(d) = &draft {
            seen.draft = Some(d.clone());
        }
        // Drafts: promised durable.
        if counts_as_draft_check(c) {
            checked("drafts", 1);
        }
        if let Some(ok) = allowed(&c.drafts) {
            let now = draft;
            match now {
                Ok(now) if !ok.contains(&now) => {
                    let (step, op) =
                        step_of(model, |o| matches!(o, Op::DraftSet { chat, .. } if chat == label));
                    bad(step, &op, "lost-draft", format!("c{label} draft {now:?}, allowed {ok:?}"));
                }
                Ok(_) => {}
                Err(e) => bad(last, "_acpmux/draft_get", "restart", e),
            }
        }
        // Not promised: the name, the mode, the unread mark.
        if let Some(ok) = allowed(&c.names) {
            let now = info["name"].as_str().map(str::to_owned);
            if !ok.contains(&now) {
                let (step, op) =
                    step_of(model, |o| matches!(o, Op::Rename { chat, .. } if chat == label));
                bad(step, &op, "note:name", format!("c{label} name {now:?}, allowed {ok:?}"));
            }
        }
        if let Some(ok) = allowed(&c.modes) {
            let now = info["currentModeId"].as_str().map(str::to_owned);
            if !ok.contains(&now) {
                let (step, op) =
                    step_of(model, |o| matches!(o, Op::SetMode { chat, .. } if chat == label));
                bad(step, &op, "note:mode", format!("c{label} mode {now:?}, allowed {ok:?}"));
            }
        }
        if c.unread_acked && info["unread"] != true {
            let (step, op) =
                step_of(model, |o| matches!(o, Op::MarkUnread { chat } if chat == label));
            bad(
                step,
                &op,
                "note:unread",
                format!("c{label} unread is {} after an acknowledged markUnread", info["unread"]),
            );
        }
        // Accepted prompts: still queued, or ran. Removed ones: neither queued nor run since.
        // A prompt may move from the queue to its turn between the two reads: read again.
        let mut verdict = PromptVerdict::default();
        let mut before: Option<PromptVerdict> = None;
        for attempt in 0..6 {
            let queue = match client.get("_acpmux/info", json!({"sessionId": id})) {
                Ok(v) => v["queue"].to_string(),
                Err(e) => {
                    bad(last, "_acpmux/info", "restart", e);
                    break;
                }
            };
            let ran = match log_text(&mut client, id, &["user_message"]) {
                Ok(t) => t,
                Err(e) => {
                    bad(last, "_acpmux/events", "restart", e);
                    break;
                }
            };
            verdict = classify_prompts(c, &queue, &ran);
            if !read_again(attempt, &verdict, before.as_ref()) {
                break;
            }
            before = Some(verdict.clone());
            std::thread::sleep(Duration::from_millis(300));
        }
        checked("prompts", c.accepted.len());
        checked("removals", c.removed.len());
        for p in std::mem::take(&mut verdict.lost) {
            let (step, op) = step_of(model, |o| matches!(o, Op::Prompt { pid, .. } if *pid == p));
            bad(
                step,
                &op,
                "lost-prompt",
                format!("c{label} accepted prompt {p} is neither queued nor run"),
            );
        }
        for p in std::mem::take(&mut verdict.back) {
            let (step, op) =
                step_of(model, |o| matches!(o, Op::QueueRemove { pid, .. } if *pid == p));
            bad(
                step,
                &op,
                "removed-back",
                format!("c{label} removed prompt {p} is queued or ran after its removal"),
            );
        }
        seen.prompts = verdict;
        seen_all.push(seen);
        if !c.answered.is_empty() {
            let decisions = log_text(&mut client, id, &["permission_decision"]).unwrap_or_default();
            for p in &c.answered {
                if !decisions.contains(p.as_str()) {
                    let (step, op) = step_of(
                        model,
                        |o| matches!(o, Op::PermissionAnswer { chat } if chat == label),
                    );
                    bad(
                        step,
                        &op,
                        "note:permission",
                        format!("c{label} answered permission {p} has no permission_decision"),
                    );
                }
            }
        }
    }
    // The outbox: every acknowledged delivery is still known.
    checked("deliveries", model.deliveries.len());
    for (delivery, step) in &model.deliveries {
        if let Err(e) = client.get("_acpmux/send_status", json!({"deliveryId": delivery})) {
            bad(*step, "_acpmux/send_queue", "lost-delivery", format!("delivery {delivery}: {e}"));
        }
    }
    // Watches: an acknowledged add is listed, pending or delivered; an acknowledged remove
    // stays removed.
    match client.get("_acpmux/watch_ls", json!({})) {
        Ok(ls) => {
            let listed = ls["watches"].to_string();
            let owed = ls["deliveries"].to_string();
            for (tag, w) in &model.watches {
                let Some(wid) = &w.id else { continue };
                checked(if w.removed { "watch_removals" } else { "watches" }, 1);
                let (step, op) =
                    step_of(model, |o| matches!(o, Op::WatchAdd { tag: t, .. } if t == tag));
                let is_listed = listed.contains(&format!("\"id\":\"{wid}\""));
                if w.removed && is_listed {
                    let (step, op) =
                        step_of(model, |o| matches!(o, Op::WatchRm { tag: t } if t == tag));
                    bad(step, &op, "watch-back", format!("removed watch {wid} is listed again"));
                } else if !w.removed
                    && !w.maybe_removed
                    && !is_listed
                    && !owed.contains(wid.as_str())
                {
                    // Delivered: its message went to the recipient (once watches end on delivery).
                    let to_text = model
                        .id(w.to)
                        .map(|id| {
                            log_text(&mut client, &id, &["user_message", "queued"])
                                .unwrap_or_default()
                        })
                        .unwrap_or_default();
                    if !to_text.contains(wid.as_str()) {
                        bad(
                            step,
                            &op,
                            "lost-watch",
                            format!("watch {wid} is neither listed nor delivered"),
                        );
                    }
                }
            }
        }
        Err(e) => bad(last, "_acpmux/watch_ls", "restart", e),
    }
    drop(client);
    std::thread::sleep(Duration::from_millis(300));
    if !daemon.running() {
        bad(
            last,
            "restart",
            "crash-loop",
            format!("the restarted daemon exited: {}", daemon.stderr_tail()),
        );
    }
    (out, seen_all)
}

/// After a restart: start the waiting turns again (the agents died with the daemon).
fn rearm(daemon: &Daemon, model: &Mutex<Model>, epoch: u64) -> Option<Client> {
    let mut client = Client::connect(&daemon.socket)?;
    let chats: Vec<(String, Role)> = {
        let mut m = model.lock().unwrap();
        // The waiting turns' prompts show their chats: unread clears (see `run_op`).
        for c in m.chats.values_mut() {
            if c.role.is_some_and(|r| r != Role::Plain) {
                c.unread_acked = false;
            }
        }
        m.chats.values().filter_map(|c| Some((c.id.clone()?, c.role?))).collect()
    };
    for (id, role) in chats {
        arm(&mut client, &id, role, 1_000_000 + epoch);
    }
    Some(client)
}

// ------------------------------------------------------------------ one fuzz run

#[derive(Default)]
struct Totals {
    ops: u64,
    kills: u64,
    latencies: Vec<u64>,
    violations: Vec<Finding>,
    notes: Vec<Finding>,
    restart_ms: Vec<u64>,
    /// Requests the kill cut before their answer (in flight at the kill).
    cut: u64,
}

/// Splits the findings: notes (unpromised losses) and violations.
fn sort_findings(found: Vec<Finding>, totals: &mut Totals) {
    for f in found {
        if f.kind.starts_with("note:") {
            totals.notes.push(f);
        } else {
            totals.violations.push(f);
        }
    }
}

/// One seed: `rounds` epochs of concurrent clients, each ended by a `kill -9`. Returns the
/// issued log (with kill markers) for the shrinker.
fn fuzz_seed(seed: u64, rounds: u32, budget: Duration, totals: &mut Totals) -> Vec<Op> {
    let began = Instant::now();
    let mut daemon = Daemon::new(&format!("{:x}", seed & 0xffff_ffff));
    let model = Arc::new(Mutex::new(Model::default()));
    let mut log: Vec<Op> = Vec::new();
    let mut rng = Rng(seed);
    if let Err(e) = daemon.start() {
        totals.violations.push(Finding { step: 0, op: "start".into(), kind: "restart", what: e });
        return log;
    }
    let mut admin = rearm(&daemon, &model, 0);
    for epoch in 0..u64::from(rounds) {
        if began.elapsed() > budget {
            break;
        }
        let acked = Arc::new(AtomicU64::new(0));
        let stop = Arc::new(AtomicBool::new(false));
        let mut threads = Vec::new();
        for c in 0..CLIENTS {
            let mut crng =
                Rng(seed ^ (epoch << 32) ^ (c as u64 + 1).wrapping_mul(0x5851_F42D_4C95_7F2D));
            let (model, acked, stop) = (model.clone(), acked.clone(), stop.clone());
            let (socket, home) = (daemon.socket.clone(), daemon.home.clone());
            threads.push(std::thread::spawn(move || {
                let Some(mut client) = Client::connect(&socket) else { return };
                for _ in 0..OPS_PER_CLIENT {
                    if stop.load(Ordering::SeqCst) {
                        return;
                    }
                    let op = generate(&mut crng, &mut model.lock().unwrap(), seed);
                    if !run_op(&mut client, &model, op, &home) {
                        return;
                    }
                    acked.fetch_add(1, Ordering::SeqCst);
                    // A little spacing, seeded, so kills land in different places.
                    std::thread::sleep(Duration::from_millis(crng.below(20)));
                }
            }));
        }
        // The kill point: after `target` answers, with the other clients' requests in flight,
        // or once every client has stopped (between requests).
        let target = 4 + rng.below((CLIENTS * OPS_PER_CLIENT) as u64 - 4);
        let in_flight = rng.below(3) != 0;
        let wait_until = Instant::now() + Duration::from_secs(60);
        while acked.load(Ordering::SeqCst) < target
            && !threads.iter().all(|t| t.is_finished())
            && Instant::now() < wait_until
        {
            std::thread::sleep(Duration::from_millis(2));
        }
        if !in_flight {
            stop.store(true, Ordering::SeqCst);
            for t in threads.drain(..) {
                let _ = t.join();
            }
        }
        model.lock().unwrap().killed_at = Some(Instant::now());
        daemon.kill9();
        if let Some(status) = daemon.self_exit.take() {
            let step = model.lock().unwrap().issued.len();
            totals.violations.push(Finding {
                step,
                op: "kill -9".into(),
                kind: "daemon-exit",
                what: format!("the daemon had exited by itself before the kill: {status}"),
            });
        }
        drop(admin.take());
        for t in threads.drain(..) {
            let _ = t.join();
        }
        totals.kills += 1;
        {
            let m = model.lock().unwrap();
            log = m.issued.iter().map(|i| i.op.clone()).collect();
        }
        log.push(Op::Kill);
        match daemon.start() {
            Ok(took) => totals.restart_ms.push(took.as_millis() as u64),
            Err(e) => {
                let step = model.lock().unwrap().issued.len();
                totals.violations.push(Finding {
                    step,
                    op: "restart".into(),
                    kind: "restart",
                    what: e,
                });
                break;
            }
        }
        let (found, seen) = check(&mut daemon, &model.lock().unwrap());
        settle(&mut model.lock().unwrap(), &seen, Instant::now());
        let had = totals.violations.len();
        sort_findings(found, totals);
        if totals.violations.len() > had {
            break;
        }
        admin = rearm(&daemon, &model, epoch + 1);
        // Mark the kill in the issued log so later steps number after it.
        model.lock().unwrap().issued.push(Issued {
            op: Op::Kill,
            outcome: "kill",
            latency_ms: None,
        });
    }
    let m = model.lock().unwrap();
    for i in m.issued.iter().filter(|i| !matches!(i.op, Op::Kill)) {
        totals.ops += 1;
        if i.outcome == "dead" {
            totals.cut += 1;
        }
        if let Some(ms) = i.latency_ms {
            totals.latencies.push(ms);
        }
    }
    totals.violations.extend(stall_findings(&m.issued));
    log
}

// ------------------------------------------------------------------ replay and shrink

/// Runs `ops` one at a time on a fresh daemon; the kinds of violation it shows (stalls left out:
/// a replay measures durability).
fn replay(ops: &[Op], tag: &str) -> BTreeSet<&'static str> {
    let mut kinds = BTreeSet::new();
    let mut daemon = Daemon::new(tag);
    if daemon.start().is_err() {
        kinds.insert("restart");
        return kinds;
    }
    let model = Mutex::new(Model::default());
    let mut client = Client::connect(&daemon.socket);
    for op in ops {
        if matches!(op, Op::Kill) {
            model.lock().unwrap().killed_at = Some(Instant::now());
            daemon.kill9();
            if daemon.self_exit.take().is_some() {
                kinds.insert("daemon-exit");
            }
            drop(client.take());
            if daemon.start().is_err() {
                kinds.insert("restart");
                return kinds;
            }
            let (found, seen) = check(&mut daemon, &model.lock().unwrap());
            settle(&mut model.lock().unwrap(), &seen, Instant::now());
            for f in found {
                if !f.kind.starts_with("note:") {
                    kinds.insert(f.kind);
                }
            }
            client = rearm(&daemon, &model, 7);
            continue;
        }
        let Some(c) = client.as_mut() else { break };
        if let Op::NewChat { label, .. } = op {
            let mut m = model.lock().unwrap();
            m.next_label = m.next_label.max(*label);
        }
        if !run_op(c, &model, op.clone(), &daemon.home.clone()) {
            client = None;
        }
    }
    kinds
}

/// Drops operations while the replay still shows `kind`; the shortest list found in `budget`.
fn shrink(ops: Vec<Op>, kind: &'static str, budget: Duration) -> (Vec<Op>, bool, u32) {
    let began = Instant::now();
    let mut tries = 0u32;
    tries += 1;
    if !replay(&ops, "sh0").contains(kind) {
        return (ops, false, tries);
    }
    let mut best = ops;
    let mut chunk = best.len().div_ceil(2).max(1);
    while chunk >= 1 && began.elapsed() < budget {
        let mut i = 0;
        let mut dropped = false;
        while i < best.len() && began.elapsed() < budget {
            let mut candidate = best.clone();
            let end = (i + chunk).min(candidate.len());
            candidate.drain(i..end);
            // A list must still end in a kill to check anything.
            if !matches!(candidate.last(), Some(Op::Kill)) {
                candidate.push(Op::Kill);
            }
            tries += 1;
            if replay(&candidate, &format!("sh{tries}")).contains(kind) {
                best = candidate;
                dropped = true;
            } else {
                i += chunk;
            }
        }
        if !dropped {
            if chunk == 1 {
                break;
            }
            chunk = chunk.div_ceil(2);
        }
    }
    (best, true, tries)
}

// ------------------------------------------------------------------ the entry points

fn percentile(sorted: &[u64], p: f64) -> u64 {
    if sorted.is_empty() {
        return 0;
    }
    let i = ((sorted.len() as f64 - 1.0) * p).round() as usize;
    sorted[i.min(sorted.len() - 1)]
}

/// Whether this process may run the fuzz (see the module text).
fn enabled() -> bool {
    std::env::var("CMUX_CI_STEP_KEY").is_ok_and(|k| k.contains("fuzz-g"))
        || std::env::var("ACPMUX_FUZZ_SEED").is_ok()
}

fn run(name: &str, seeds: &[u64], rounds: u32) {
    if !enabled() {
        println!(
            "FUZZ-G SKIP {name}: runs only in a fleet step keyed fuzz-g or with ACPMUX_FUZZ_SEED"
        );
        return;
    }
    let seeds: Vec<u64> = match std::env::var("ACPMUX_FUZZ_SEED").ok().and_then(|s| s.parse().ok())
    {
        Some(seed) => vec![seed],
        None => seeds.to_vec(),
    };
    let rounds =
        std::env::var("ACPMUX_FUZZ_ROUNDS").ok().and_then(|s| s.parse().ok()).unwrap_or(rounds);
    let mut totals = Totals::default();
    for &seed in &seeds {
        let had = totals.violations.len();
        let notes_had = totals.notes.len();
        let log = fuzz_seed(seed, rounds, Duration::from_secs(70), &mut totals);
        let mut seen = BTreeSet::new();
        for f in &totals.notes[notes_had..] {
            if !seen.insert((f.kind, f.what.clone())) {
                continue;
            }
            println!(
                "FUZZ-G NOTE seed={seed} step={} op={} what={}: {} (not promised)",
                f.step, f.op, f.kind, f.what
            );
        }
        let new: Vec<Finding> = totals.violations[had..].to_vec();
        for f in &new {
            println!(
                "FUZZ-G VIOLATION seed={seed} step={} op={} what={}: {}",
                f.step, f.op, f.kind, f.what
            );
        }
        // Shrink the first durability violation (a stall is a timing, not a sequence).
        if let Some(f) = new.iter().find(|f| f.kind != "stall") {
            let upto: Vec<Op> = log.clone();
            let (min, reproduced, tries) = shrink(upto, f.kind, Duration::from_secs(90));
            println!(
                "FUZZ-G SHRUNK seed={seed} what={} reproduced_sequentially={reproduced} tries={tries} ops={}",
                f.kind,
                min.len()
            );
            for (n, op) in min.iter().enumerate() {
                println!("FUZZ-G SHRUNK-OP {n}: {op:?}");
            }
        }
    }
    let mut lat = totals.latencies.clone();
    lat.sort_unstable();
    let mut restart = totals.restart_ms.clone();
    restart.sort_unstable();
    println!(
        "FUZZ-G SUMMARY test={name} seeds={} ops={} kills={} cut_in_flight={} violations={} notes={} latency_ms p50={} p95={} p99={} max={} restart_ms p50={} max={} checked={:?}",
        seeds.len(),
        totals.ops,
        totals.kills,
        totals.cut,
        totals.violations.len(),
        totals.notes.len(),
        percentile(&lat, 0.50),
        percentile(&lat, 0.95),
        percentile(&lat, 0.99),
        lat.last().copied().unwrap_or(0),
        percentile(&restart, 0.50),
        restart.last().copied().unwrap_or(0),
        CHECKED.lock().unwrap(),
    );
    let idle = work_findings(totals.ops, totals.kills, &CHECKED.lock().unwrap());
    for why in &idle {
        println!("FUZZ-G NO-WORK test={name} {why}");
    }
    assert!(idle.is_empty(), "FUZZ-G: the run proves nothing: {idle:?}");
    assert!(
        totals.violations.is_empty(),
        "FUZZ-G: {} violations (see the VIOLATION lines)",
        totals.violations.len()
    );
}

/// Candidate g3: seed 26401 alone, the seed whose restart once exited 75 (lock held). Its
/// own name (`fuzz_g3_`), so a run of row g does not run it twice.
#[test]
fn fuzz_g3_seed_26401_restart_lock() {
    run("g3_seed_26401", &[0x6721], 12);
}

#[test]
fn fuzz_g_crash_durable_seed_a() {
    run("seed_a", &[0x6701, 0x6711, 0x6721], 12);
}

#[test]
fn fuzz_g_crash_durable_seed_b() {
    run("seed_b", &[0x6702, 0x6712, 0x6722], 12);
}

#[test]
fn fuzz_g_crash_durable_seed_c() {
    run("seed_c", &[0x6703, 0x6713, 0x6723], 12);
}

#[test]
fn fuzz_g_crash_durable_seed_d() {
    run("seed_d", &[0x6704, 0x6714, 0x6724], 12);
}

// ------------------------------------------------------------------ the oracle's own tests
//
// No daemon: each builds the model state a fault leaves and asserts the oracle reports it.
// They run in every test run (they are quick), unlike the fuzz above.

fn oracle_chat() -> ChatModel {
    ChatModel { id: Some("s".into()), ..ChatModel::default() }
}

fn queued(pids: &[&str]) -> String {
    json!(pids.iter().map(|p| json!({"promptId": p})).collect::<Vec<_>>()).to_string()
}

/// Review 1: a `queue_remove` answered `removed: false` settles the request, so a later loss
/// of that prompt is reported, not excused.
#[test]
fn fuzz_g_oracle_a_removal_answered_false_excuses_no_loss() {
    let mut c = oracle_chat();
    c.accepted.insert("p1".into());
    c.remove_sent.insert("p1".into());
    c.remove_answered("p1", false);
    let v = classify_prompts(&c, &queued(&[]), "[]");
    assert_eq!(v.lost, vec!["p1".to_owned()], "a lost prompt passed: {v:?}");
}

/// Review 1: a removal whose answer the kill cut, and that the check found landed (the prompt
/// is gone), turns into a removal: from then on the prompt must never come back.
#[test]
fn fuzz_g_oracle_a_cut_removal_that_landed_is_held_to_it() {
    let mut m = Model::default();
    let mut c = oracle_chat();
    c.accepted.insert("p1".into());
    c.remove_sent.insert("p1".into());
    m.chats.insert(1, c);
    let v = classify_prompts(&m.chats[&1], &queued(&[]), "[]");
    assert_eq!(v.cut, vec!["p1".to_owned()]);
    assert!(v.lost.is_empty(), "{v:?}");
    settle(&mut m, &[Seen { label: 1, prompts: v, ..Seen::default() }], Instant::now());
    let c = &m.chats[&1];
    assert!(c.remove_sent.is_empty() && !c.accepted.contains("p1") && c.removed.contains("p1"));
    let later = classify_prompts(c, &queued(&["p1"]), "[]");
    assert_eq!(later.back, vec!["p1".to_owned()], "a prompt came back unreported: {later:?}");
}

/// Review 1: a cut removal that the check found did not land stops excusing the prompt.
#[test]
fn fuzz_g_oracle_a_cut_removal_that_did_not_land_excuses_nothing_later() {
    let mut m = Model::default();
    let mut c = oracle_chat();
    c.accepted.insert("p1".into());
    c.remove_sent.insert("p1".into());
    m.chats.insert(1, c);
    let v = classify_prompts(&m.chats[&1], &queued(&["p1"]), "[]");
    assert_eq!(v.kept, vec!["p1".to_owned()]);
    settle(&mut m, &[Seen { label: 1, prompts: v, ..Seen::default() }], Instant::now());
    let later = classify_prompts(&m.chats[&1], &queued(&[]), "[]");
    assert_eq!(later.lost, vec!["p1".to_owned()], "a later loss passed: {later:?}");
}

/// Review 2: a removed prompt that ran (its `user_message` is in the log) is a lost removal.
#[test]
fn fuzz_g_oracle_a_removed_prompt_that_ran_is_reported() {
    let mut c = oracle_chat();
    c.removed.insert("p1".into());
    let ran = json!([{"msg": {"promptId": "p1"}}]).to_string();
    let v = classify_prompts(&c, &queued(&[]), &ran);
    assert_eq!(v.back, vec!["p1".to_owned()], "a run of a removed prompt passed: {v:?}");
}

/// Review 3: a request the kill cut, or one that timed out, still counts its wait; over
/// `STALL_MS` it is a stall.
#[test]
fn fuzz_g_oracle_a_cut_or_timed_out_request_can_stall() {
    let issued =
        |outcome, ms| Issued { op: Op::MarkUnread { chat: 1 }, outcome, latency_ms: Some(ms) };
    let found = stall_findings(&[
        issued("dead", STALL_MS + 1),
        issued("timeout", 20_000),
        issued("ok", 10),
    ]);
    assert_eq!(found.len(), 2, "{found:?}");
    let model = Mutex::new(Model::default());
    let sent = Instant::now()
        .checked_sub(Duration::from_millis(2_500))
        .expect("a monotonic clock 2.5 s old");
    model.lock().unwrap().killed_at = Some(sent + Duration::from_millis(2_400));
    let ms = cut_ms(&model, sent);
    assert!((2_350..=2_450).contains(&ms), "a cut request waited until the kill, not {ms} ms");
}

/// Review 4: a run that did no work, killed nothing or checked no prompt or draft fails.
#[test]
fn fuzz_g_oracle_a_run_with_no_work_proves_nothing() {
    let none = BTreeMap::new();
    assert_eq!(work_findings(0, 0, &none).len(), 4);
    let mut some = BTreeMap::new();
    some.insert("prompts", 3);
    some.insert("drafts", 2);
    assert!(work_findings(10, 1, &some).is_empty());
    some.insert("drafts", 0);
    assert_eq!(work_findings(10, 1, &some), vec!["no drafts were checked after a restart"]);
}

/// Review 5: an unanswered write from an earlier epoch is no longer an allowed value once a
/// restart check has seen a newer one: a rollback to it is reported.
#[test]
fn fuzz_g_oracle_an_old_unanswered_write_is_not_allowed_after_a_check() {
    let t0 = Instant::now();
    let mut m = Model::default();
    let mut c = oracle_chat();
    c.drafts.push(RegWrite { value: Some("old".into()), sent: t0, acked: None, seq: 1 });
    c.drafts.push(RegWrite {
        value: Some("new".into()),
        sent: t0,
        acked: Some(t0 + Duration::from_millis(1)),
        seq: 2,
    });
    m.chats.insert(1, c);
    assert!(allowed(&m.chats[&1].drafts).unwrap().contains(&Some("old".into())));
    let seen = Seen { label: 1, draft: Some(Some("new".into())), ..Seen::default() };
    settle(&mut m, &[seen], t0 + Duration::from_millis(5));
    let ok = allowed(&m.chats[&1].drafts).unwrap();
    assert_eq!(ok, vec![Some("new".to_owned())], "a rollback to the old draft passed");
}

/// Review 6: an answer finds its own write by number, also when two writes have one `sent`.
#[test]
fn fuzz_g_oracle_an_answer_acks_its_own_write() {
    let t0 = Instant::now();
    let mut m = Model::default();
    let mut c = oracle_chat();
    c.drafts.push(RegWrite { value: Some("a".into()), sent: t0, acked: None, seq: 7 });
    c.drafts.push(RegWrite { value: Some("b".into()), sent: t0, acked: None, seq: 8 });
    m.chats.insert(1, c);
    ack_last(&mut m, 1, Reg::Draft, 7);
    let d = &m.chats[&1].drafts;
    assert!(d[0].acked.is_some() && d[1].acked.is_none(), "the answer acked another write");
}

/// Review 7: two daemons of one process with one tag get two homes.
#[test]
fn fuzz_g_oracle_two_daemons_with_one_tag_get_two_homes() {
    let (a, b) = (Daemon::new("same"), Daemon::new("same"));
    assert_ne!(a.home, b.home);
}

/// A request the daemon dropped by exiting by itself (no kill in this epoch) waited until it
/// learned that, not 0 ms: the last kill was an earlier epoch's, before the request was sent.
/// Review note (d) of #29103.
#[test]
fn fuzz_g_oracle_a_request_cut_by_a_self_exit_keeps_its_wait() {
    let model = Mutex::new(Model::default());
    let sent = Instant::now()
        .checked_sub(Duration::from_millis(2_500))
        .expect("a monotonic clock 2.5 s old");
    model.lock().unwrap().killed_at = sent.checked_sub(Duration::from_secs(10));
    assert!(model.lock().unwrap().killed_at.is_some(), "the monotonic clock is not 12.5 s old");
    let ms = cut_ms(&model, sent);
    assert!(ms >= 2_400, "a cut request with an older kill counted {ms} ms");
}

/// Review note (a) of #29103: a verdict with a cut removal that seems to have landed is read
/// again, as one with a loss is.
#[test]
fn fuzz_g_oracle_a_cut_removal_is_read_again() {
    let landed = PromptVerdict { cut: vec!["p1".into()], ..PromptVerdict::default() };
    assert!(!landed.settled(), "a cut removal was accepted on one read");
    let kept = PromptVerdict { kept: vec!["p1".into()], ..PromptVerdict::default() };
    assert!(kept.settled());
}

/// Review note (b) of #29103: a chat with no `draft_set` does not count as a checked draft,
/// also after a restart check rebased its draft register.
#[test]
fn fuzz_g_oracle_a_chat_with_no_draft_set_is_no_draft_check() {
    let mut m = Model::default();
    m.chats.insert(1, oracle_chat());
    let seen = Seen { label: 1, draft: Some(None), ..Seen::default() };
    settle(&mut m, &[seen], Instant::now());
    let c = &m.chats[&1];
    assert!(allowed(&c.drafts).is_some(), "the rebased register has an acknowledged write");
    assert!(!counts_as_draft_check(c), "a chat with no draft_set counts as a draft check");
    let mut written = c.clone();
    written.draft_written = true;
    assert!(counts_as_draft_check(&written), "a chat with a draft_set is no draft check");
}

/// Review of #30647, item 1: two reads in a row that agree end the re-read, also when they
/// show a cut removal; only a changing read is read again.
#[test]
fn fuzz_g_oracle_two_agreeing_reads_end_the_reread() {
    let landed = || PromptVerdict { cut: vec!["p1".into()], ..PromptVerdict::default() };
    assert!(read_again(0, &landed(), None), "one read of a cut removal is not enough");
    assert!(!read_again(1, &landed(), Some(&landed())), "two equal reads were read again");
    let moved = PromptVerdict { kept: vec!["p1".into()], ..PromptVerdict::default() };
    assert!(!read_again(1, &moved, Some(&landed())), "a settled read was read again");
    let lost = PromptVerdict { lost: vec!["p2".into()], ..PromptVerdict::default() };
    assert!(read_again(1, &lost, Some(&landed())), "a changed read was not read again");
    assert!(!read_again(5, &lost, Some(&landed())), "the sixth read is the last");
}
