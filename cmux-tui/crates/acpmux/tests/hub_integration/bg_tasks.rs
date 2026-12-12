//! Background tasks the daemon owns (`hub/bg_tasks.rs`, `bg_run.rs`). Leo, 2026-10-27: "also
//! when it comes to hibernation...can't you hibernate the agent but not hibernate the bg tasks?"
//! A task an agent starts through `_acpmux/bg/start` (the `acpmux` MCP server's `bg_start`) runs
//! under its own runner: the chat hibernates with it running, it keeps running, and once a prompt
//! wakes the agent, `bg/output` reads what it wrote meanwhile. Its output is bounded.

use super::session_hibernate::{Rig, alive, rig, rig_with_env};
use super::*;

async fn start(r: &mut Rig, id: &str, command: &str) -> Value {
    let params = json!({"sessionId": id, "command": command});
    r.c.request(method::MUX_BG_START, params).await.unwrap()
}

async fn output(r: &mut Rig, id: &str, task: &str, from: Option<u64>) -> Value {
    let params = json!({"sessionId": id, "id": task, "fromByte": from});
    r.c.request(method::MUX_BG_OUTPUT, params).await.unwrap()
}

/// A connection that proved it runs in chat `id` (`hub/person.rs` (a)): its agent's tools.
async fn acpmux_caller(hub: &Arc<Hub>, id: &str) -> TestClient {
    let (tx, in_rx) = tokio::sync::mpsc::channel(64);
    let (out_tx, rx) = tokio::sync::mpsc::channel(4096);
    tokio::spawn(serve_connection(hub.clone(), in_rx, out_tx));
    let mut c = TestClient { tx, rx, next: 0 };
    let token = acpmux::hub::person::caller_token(id);
    let caller = json!({"callerSession": {"sessionId": id, "token": token}});
    c.request("initialize", json!({"protocolVersion": 1, "_meta": {"acpmux": caller}}))
        .await
        .unwrap();
    c
}

fn state(r: &Rig, id: &str, task: &str) -> String {
    let list = r.hub.bg_list(&r.hub.resolve(id).unwrap());
    let t = list["tasks"].as_array().unwrap().iter().find(|t| t["id"] == task).cloned();
    t.map(|t| t["state"].as_str().unwrap().to_owned()).unwrap_or_default()
}

/// The chat hibernates while its task runs (a daemon-owned task keeps no chat awake), the task
/// outlives the harness, and after a prompt wakes the agent it reads the lines the task wrote
/// while it slept. A stop then ends it.
#[cfg(unix)]
#[tokio::test]
async fn a_background_task_outlives_hibernation_and_the_woken_agent_reads_it() {
    let mut r = rig(PermissionPolicy::ApproveAll).await;
    r.hub.set_bg_runner(crate::daemon_env::bg_runner(), acpmux::bg_run::SEGMENT);
    let id = new_session(&mut r.c, "server").await;
    r.c.request(method::SESSION_PROMPT, prompt(&id, "hi", None)).await.unwrap();
    let ticks = "i=0; while :; do i=$((i+1)); echo tick-$i; sleep 0.1; done";
    let task = start(&mut r, &id, ticks).await;
    let (task_id, pid) = (task["id"].as_str().unwrap().to_owned(), task["pid"].as_u64().unwrap());
    assert_eq!(task["state"], "running", "{task}");
    r.hibernate(&id).await;
    assert!(alive(pid as u32), "hibernation ended the background task");
    assert_eq!(state(&r, &id, &task_id), "running");
    let slept = output(&mut r, &id, &task_id, None).await["totalBytes"].as_u64().unwrap();
    // It keeps writing while the agent sleeps.
    let hub = r.hub.clone();
    let grew = || {
        let s = hub.resolve(&id).unwrap();
        hub.bg_output(&s, &task_id, None, Some(1)).unwrap()["totalBytes"].as_u64() > Some(slept)
    };
    r.until("the task wrote nothing while the agent slept", grew).await;
    // A prompt wakes the agent: a new harness, and the task is the same one.
    r.c.request(method::SESSION_PROMPT, prompt(&id, "again", None)).await.unwrap();
    assert_eq!(r.pids("harness").len(), 2, "the prompt did not wake the agent");
    let read = output(&mut r, &id, &task_id, Some(slept)).await;
    assert!(read["text"].as_str().unwrap().contains("tick-"), "{read}");
    assert!(read["nextByte"].as_u64() > Some(slept), "{read}");
    assert_eq!(read["state"], "running");
    let stopped = r.c.request(method::MUX_BG_STOP, json!({"sessionId": id, "id": task_id})).await;
    assert_eq!(stopped.unwrap()["state"], "stopped");
    r.until("the stopped task still runs", || !alive(pid as u32)).await;
}

/// A task that writes past its spool's cap keeps only its newest output, in two segments of at
/// most the cap each; the list's tail and a read from byte 0 say where the kept output starts.
#[cfg(unix)]
#[tokio::test]
async fn a_task_that_writes_past_the_cap_keeps_its_newest_output() {
    let mut r = rig(PermissionPolicy::ApproveAll).await;
    const CAP: u64 = 1024;
    r.hub.set_bg_runner(crate::daemon_env::bg_runner(), CAP);
    let id = new_session(&mut r.c, "noisy").await;
    let lines = "i=0; while [ $i -lt 2000 ]; do echo line-$i; i=$((i+1)); done";
    let task_id = start(&mut r, &id, lines).await["id"].as_str().unwrap().to_owned();
    r.until("the task never exited", || state(&r, &id, &task_id) == "exited").await;
    let whole: usize = (0..2000).map(|i| format!("line-{i}\n").len()).sum();
    let list = r.hub.bg_list(&r.hub.resolve(&id).unwrap());
    let t = &list["tasks"][0];
    assert_eq!(t["exitCode"], 0, "{t}");
    assert_eq!(t["totalBytes"], whole as u64, "{t}");
    assert!(t["tail"].as_str().unwrap().ends_with("line-1999\n"), "{t}");
    let kept_from = t["keptFromByte"].as_u64().unwrap();
    assert!(kept_from >= whole as u64 - 2 * CAP, "{t}");
    let read = output(&mut r, &id, &task_id, Some(0)).await;
    assert_eq!(read["fromByte"], kept_from, "{read}");
    assert_eq!(read["skippedBytes"], kept_from, "{read}");
    assert!(read["text"].as_str().unwrap().ends_with("line-1999\n"));
    let dir = acpmux::config::home().join("bg").join(&id);
    let segments: Vec<_> = std::fs::read_dir(&dir)
        .unwrap()
        .flatten()
        .filter(|f| f.file_name().to_string_lossy().contains(".out."))
        .collect();
    assert_eq!(segments.len(), 2, "{segments:?}");
    for file in segments {
        assert!(file.metadata().unwrap().len() <= CAP, "{:?} passed the cap", file.path());
    }
}

/// A stopped chat starts no task; another chat's caller-token connection cannot reach this
/// chat's tasks; a stop of a task that already ended signals nothing and says how it ended; and
/// output that is not text comes back exactly in `data`.
#[cfg(unix)]
#[tokio::test]
async fn a_task_is_its_chats_only_and_a_stopped_chat_starts_none() {
    use base64::Engine;
    let mut r = rig(PermissionPolicy::ApproveAll).await;
    r.hub.set_bg_runner(crate::daemon_env::bg_runner(), acpmux::bg_run::SEGMENT);
    let id = new_session(&mut r.c, "owner").await;
    let task_id =
        start(&mut r, &id, "printf '\\377\\000ok'").await["id"].as_str().unwrap().to_owned();
    r.until("the task never exited", || state(&r, &id, &task_id) == "exited").await;
    let read = output(&mut r, &id, &task_id, Some(0)).await;
    let bytes = base64::engine::general_purpose::STANDARD.decode(read["data"].as_str().unwrap());
    assert_eq!(bytes.unwrap(), b"\xff\x00ok", "{read}");
    let stopped = r.c.request(method::MUX_BG_STOP, json!({"sessionId": id, "id": task_id})).await;
    assert_eq!(stopped.unwrap()["state"], "exited", "a stop after the end changed nothing");
    let other = new_session(&mut r.c, "other").await;
    let mut caller = acpmux_caller(&r.hub, &other).await;
    let refused = caller.request(method::MUX_BG_LIST, json!({"sessionId": id})).await;
    assert!(refused.unwrap_err().contains("only its own"), "another chat read this chat's tasks");
    r.c.request(method::MUX_KILL, json!({"sessionId": id})).await.unwrap();
    let refused =
        r.c.request(method::MUX_BG_START, json!({"sessionId": id, "command": "true"})).await;
    assert!(refused.unwrap_err().contains("stopped"), "a stopped chat started a task");
}

/// A local connection that is neither the person nor the chat's own agent reaches no task.
#[cfg(unix)]
#[tokio::test]
async fn a_connection_that_proved_nothing_reaches_no_task() {
    let mut r = rig(PermissionPolicy::ApproveAll).await;
    let id = new_session(&mut r.c, "private").await;
    let (tx, in_rx) = tokio::sync::mpsc::channel(64);
    let (out_tx, rx) = tokio::sync::mpsc::channel(4096);
    tokio::spawn(serve_connection(r.hub.clone(), in_rx, out_tx));
    let mut anyone = TestClient { tx, rx, next: 0 };
    for (m, params) in [
        (method::MUX_BG_LIST, json!({"sessionId": id})),
        (method::MUX_BG_START, json!({"sessionId": id, "command": "true"})),
    ] {
        let refused = anyone.request(m, params).await.unwrap_err();
        assert!(refused.contains("only its own"), "{m}: {refused}");
    }
}

/// Own tasks first (incident 2026-11-14: a subagent called `acpmux_bg_list`, got every task of
/// its chat, and stopped all ten running ones, none its own). The chat's own agent lists the
/// tasks its caller started (a subagent's, or with no subagent the lead's) and is told how many
/// it left out; `all: true` lists every task with who started it. A stop of another caller's
/// task is refused, names who started it and `force_other_owner`, and signals nothing; with
/// `force_other_owner: true` it stops. The person still lists and stops every task.
#[cfg(unix)]
#[tokio::test]
async fn an_agent_lists_and_stops_only_the_tasks_its_caller_started() {
    let mut r = rig(PermissionPolicy::ApproveAll).await;
    r.hub.set_bg_runner(crate::daemon_env::bg_runner(), acpmux::bg_run::SEGMENT);
    let id = new_session(&mut r.c, "owners").await;
    let mut agent = acpmux_caller(&r.hub, &id).await;
    let a1 = json!({"id": "a1", "type": "general-purpose"});
    let b2 = json!({"id": "b2", "type": "general-purpose"});
    let mut started = Vec::new();
    for (sub, what) in [(Value::Null, "lead watcher"), (a1.clone(), "a1 ci"), (b2.clone(), "b2 ci")]
    {
        let params = json!({"sessionId": id, "command": "sleep 60", "description": what,
            "callerSubagent": sub});
        let task = agent.request(method::MUX_BG_START, params).await.unwrap();
        started.push(task["id"].as_str().unwrap().to_owned());
    }
    let (lead_task, a1_task, b2_task) = (&started[0], &started[1], &started[2]);
    let ids = |list: &Value| -> Vec<String> {
        let tasks = list["tasks"].as_array().unwrap();
        tasks.iter().map(|t| t["id"].as_str().unwrap().to_owned()).collect()
    };

    // b2 sees its own task only, and how many it left out.
    let list = json!({"sessionId": id, "callerSubagent": b2});
    let mine = agent.request(method::MUX_BG_LIST, list).await.unwrap();
    assert_eq!(ids(&mine), vec![b2_task.clone()], "{mine}");
    assert_eq!(mine["otherOwners"], 2, "{mine}");
    // The lead (no subagent; this Codex chat's CLI matched its own thread, `callerLead`) sees
    // its own.
    let list = json!({"sessionId": id, "callerLead": true});
    let lead = agent.request(method::MUX_BG_LIST, list).await.unwrap();
    assert_eq!(ids(&lead), vec![lead_task.clone()], "{lead}");
    // all: true lists every task, each with who started it.
    let list = json!({"sessionId": id, "callerSubagent": b2, "all": true});
    let every = agent.request(method::MUX_BG_LIST, list).await.unwrap();
    assert_eq!(ids(&every).len(), 3, "{every}");
    let a1_view = every["tasks"].as_array().unwrap().iter().find(|t| t["id"] == *a1_task);
    assert_eq!(a1_view.unwrap()["startedBy"], a1, "{every}");

    // b2 stopping a1's task (the incident) is refused and names a1; the task keeps running.
    let stop = json!({"sessionId": id, "id": a1_task, "callerSubagent": b2});
    let refused = agent.request(method::MUX_BG_STOP, stop).await.unwrap_err();
    assert!(refused.contains("started by the general-purpose subagent a1"), "{refused}");
    assert!(refused.contains("force_other_owner: true"), "{refused}");
    assert_eq!(state(&r, &id, a1_task), "running", "a refused stop stopped the task");
    // So is stopping the lead's task, and the lead stopping b2's.
    let stop = json!({"sessionId": id, "id": lead_task, "callerSubagent": b2});
    let refused = agent.request(method::MUX_BG_STOP, stop).await.unwrap_err();
    assert!(refused.contains("lead agent"), "{refused}");
    let stop = json!({"sessionId": id, "id": b2_task, "callerLead": true});
    let refused = agent.request(method::MUX_BG_STOP, stop).await.unwrap_err();
    assert!(refused.contains("general-purpose subagent b2"), "the lead stopped b2's: {refused}");
    assert_eq!(state(&r, &id, lead_task), "running");
    assert_eq!(state(&r, &id, b2_task), "running");

    // Its own task stops; another's stops with force_other_owner: true.
    let stop = json!({"sessionId": id, "id": b2_task, "callerSubagent": b2});
    assert_eq!(agent.request(method::MUX_BG_STOP, stop).await.unwrap()["state"], "stopped");
    let stop =
        json!({"sessionId": id, "id": a1_task, "callerSubagent": b2, "force_other_owner": true});
    assert_eq!(agent.request(method::MUX_BG_STOP, stop).await.unwrap()["state"], "stopped");

    // The person lists and stops every task, as before.
    let every = r.c.request(method::MUX_BG_LIST, json!({"sessionId": id})).await.unwrap();
    assert_eq!(ids(&every).len(), 3, "{every}");
    let stop = json!({"sessionId": id, "id": lead_task});
    assert_eq!(r.c.request(method::MUX_BG_STOP, stop).await.unwrap()["state"], "stopped");
}

/// The task's whole output so far, as text.
fn text(r: &Rig, id: &str, task: &str) -> String {
    let s = r.hub.resolve(id).unwrap();
    let read = r.hub.bg_output(&s, task, Some(0), None).unwrap();
    read["text"].as_str().unwrap_or_default().to_owned()
}

/// Output a child writes after the leader exited is kept (the task runs until the pipe ends);
/// a task that ignores SIGTERM is killed after the grace; a purge stops the chat's tasks and
/// removes their folder.
#[cfg(unix)]
#[tokio::test]
async fn late_output_is_kept_a_stubborn_task_is_killed_and_a_purge_clears_the_folder() {
    let mut r = rig(PermissionPolicy::ApproveAll).await;
    r.hub.set_bg_runner(crate::daemon_env::bg_runner(), acpmux::bg_run::SEGMENT);
    let id = new_session(&mut r.c, "late").await;
    let late = start(&mut r, &id, "(sleep 0.5; echo late) & echo early").await;
    let late = late["id"].as_str().unwrap().to_owned();
    r.until("the task never ended", || state(&r, &id, &late) == "exited").await;
    let read = output(&mut r, &id, &late, Some(0)).await;
    assert_eq!(read["text"], "early\nlate\n", "{read}");
    let stubborn =
        start(&mut r, &id, "trap '' TERM; echo ready; while :; do sleep 0.1; done").await;
    let (task, pid) =
        (stubborn["id"].as_str().unwrap().to_owned(), stubborn["pid"].as_u64().unwrap());
    // Its trap is set before the stop, so only the SIGKILL can end it.
    r.until("the stubborn task never set its trap", || text(&r, &id, &task) == "ready\n").await;
    let stopped = r.c.request(method::MUX_BG_STOP, json!({"sessionId": id, "id": task})).await;
    let stopped = stopped.unwrap();
    assert_eq!(stopped["state"], "stopped");
    assert_eq!(stopped["signal"], libc::SIGKILL, "{stopped}");
    assert!(!alive(pid as u32), "a task that ignored SIGTERM outlived its stop");
    let running = start(&mut r, &id, "sleep 600").await["pid"].as_u64().unwrap();
    r.c.request(method::MUX_KILL, json!({"sessionId": id, "purge": true})).await.unwrap();
    r.until("a purge left its task running", || !alive(running as u32)).await;
    assert!(!acpmux::config::home().join("bg").join(&id).exists(), "a purge left the folder");
}

/// A child that ignores SIGTERM and sends its output elsewhere holds no pipe, so the pipe ends
/// when the stop's SIGTERM ends the shell: the stop still SIGKILLs the child.
#[cfg(unix)]
#[tokio::test]
async fn a_stop_kills_a_child_that_ignores_sigterm_and_holds_no_pipe() {
    let mut r = rig(PermissionPolicy::ApproveAll).await;
    r.hub.set_bg_runner(crate::daemon_env::bg_runner(), acpmux::bg_run::SEGMENT);
    let id = new_session(&mut r.c, "quiet").await;
    // The subshell's own pid, also in macOS's /bin/bash 3.2, which has no $BASHPID: the
    // substitution's process becomes `sh`, whose parent is the subshell.
    let quiet = "(trap '' TERM; echo child-$(exec sh -c 'echo $PPID'); exec >/dev/null 2>&1; \
        while :; do sleep 0.1; done) & wait";
    let task = start(&mut r, &id, quiet).await["id"].as_str().unwrap().to_owned();
    r.until("the child never said its pid", || text(&r, &id, &task).ends_with('\n')).await;
    let said = text(&r, &id, &task);
    let child: u32 = said.trim().strip_prefix("child-").unwrap().parse().unwrap();
    let stopped = r.c.request(method::MUX_BG_STOP, json!({"sessionId": id, "id": task})).await;
    assert_eq!(stopped.unwrap()["state"], "stopped");
    r.until("a child that ignored SIGTERM outlived the stop", || !alive(child)).await;
}

/// A task that ends on SIGTERM stops at once: the stop waits out no fixed grace (it took 5 s
/// a stop, every stop, while the runner slept the whole grace before looking).
#[cfg(unix)]
#[tokio::test]
async fn a_stop_of_a_task_that_ends_on_sigterm_returns_well_inside_the_grace() {
    let mut r = rig(PermissionPolicy::ApproveAll).await;
    r.hub.set_bg_runner(crate::daemon_env::bg_runner(), acpmux::bg_run::SEGMENT);
    let id = new_session(&mut r.c, "quick").await;
    let task = start(&mut r, &id, "echo up; sleep 600").await["id"].as_str().unwrap().to_owned();
    r.until("the task never started", || text(&r, &id, &task).ends_with('\n')).await;
    let at = std::time::Instant::now();
    let stopped = r.c.request(method::MUX_BG_STOP, json!({"sessionId": id, "id": task})).await;
    assert_eq!(stopped.unwrap()["state"], "stopped");
    assert!(at.elapsed() < acpmux::bg_run::GRACE / 2, "the stop took {:?}", at.elapsed());
}

/// The processes under `root` (pid, process group, command name), from `ps`.
#[cfg(unix)]
fn under(root: u32) -> Vec<(u32, u32, String)> {
    let out = std::process::Command::new("ps").args(["-axo", "pid=,ppid=,pgid=,comm="]).output();
    let table: Vec<(u32, u32, u32, String)> = String::from_utf8_lossy(&out.unwrap().stdout)
        .lines()
        .filter_map(|line| {
            let mut f = line.split_whitespace();
            let (pid, ppid, pgid) =
                (f.next()?.parse().ok()?, f.next()?.parse().ok()?, f.next()?.parse().ok()?);
            Some((pid, ppid, pgid, f.collect::<Vec<_>>().join(" ")))
        })
        .collect();
    let (mut found, mut frontier) = (Vec::new(), vec![root]);
    while let Some(parent) = frontier.pop() {
        for (pid, _, pgid, comm) in table.iter().filter(|p| p.1 == parent) {
            found.push((*pid, *pgid, comm.clone()));
            frontier.push(*pid);
        }
    }
    found
}

/// A stop ends every process the task started, also those that left its process group: GNU
/// `timeout` puts itself and its child in a group of their own (setpgid), and a shell with job
/// control (`set -m`, where there is no `timeout`) does the same for each background job. A bg_stop
/// that signalled only the task's group left such `timeout` children running `glaeda-gh wait`
/// and `gh` loops, polling GitHub's REST API until someone killed them by hand.
#[cfg(unix)]
#[tokio::test]
async fn a_stop_ends_processes_that_left_the_tasks_process_group() {
    let mut r = rig(PermissionPolicy::ApproveAll).await;
    r.hub.set_bg_runner(crate::daemon_env::bg_runner(), acpmux::bg_run::SEGMENT);
    let id = new_session(&mut r.c, "regroup").await;
    let command = "if command -v timeout >/dev/null 2>&1; then t='timeout 300'; else set -m; t=; fi; \
        $t sleep 300 & $t sh -c 'sleep 300; :' & echo started; wait";
    let task = start(&mut r, &id, command).await;
    let (task_id, leader) =
        (task["id"].as_str().unwrap().to_owned(), task["pid"].as_u64().unwrap() as u32);
    let sleeping = || under(leader).iter().filter(|p| p.2.ends_with("sleep")).count() == 2;
    r.until("the task never started both of its sleeps", sleeping).await;
    let started = under(leader);
    let regrouped: Vec<_> = started.iter().filter(|p| p.1 != leader).collect();
    assert!(regrouped.len() >= 2, "nothing left the task's group: {started:?}");
    let stopped = r.c.request(method::MUX_BG_STOP, json!({"sessionId": id, "id": task_id})).await;
    assert_eq!(stopped.unwrap()["state"], "stopped");
    // Within a moment of the stop's answer, not 20 s: each one left is still polling.
    let deadline = std::time::Instant::now() + Duration::from_secs(3);
    loop {
        let left: Vec<_> = started.iter().filter(|p| alive(p.0)).collect();
        if left.is_empty() {
            break;
        }
        assert!(std::time::Instant::now() < deadline, "the stop left {left:?} of {started:?}");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
}

/// A task runs in the environment the chat's agent runs with, built by the daemon from the
/// agent's launch (or, before one, as a launch would build it), not from whatever its MCP server
/// was passed: here the session's own id, which the start request never carried.
#[cfg(unix)]
#[tokio::test]
async fn a_task_sees_the_agents_environment() {
    let mut r = rig(PermissionPolicy::ApproveAll).await;
    r.hub.set_bg_runner(crate::daemon_env::bg_runner(), acpmux::bg_run::SEGMENT);
    let id = new_session(&mut r.c, "env").await;
    for launched in [false, true] {
        if launched {
            r.c.request(method::SESSION_PROMPT, prompt(&id, "hi", None)).await.unwrap();
        }
        let task = start(&mut r, &id, "echo \"$ACPMUX_SESSION_ID\"").await;
        let task = task["id"].as_str().unwrap().to_owned();
        r.until("the task never ended", || state(&r, &id, &task) == "exited").await;
        assert_eq!(text(&r, &id, &task), format!("{id}\n"), "launched: {launched}");
    }
}

/// A record of another generation of the chat's folder (a runner that outlived a purge, writing
/// under the old path) is neither listed nor reached.
#[cfg(unix)]
#[tokio::test]
async fn a_record_from_an_earlier_folder_of_the_id_is_not_the_chats() {
    let mut r = rig(PermissionPolicy::ApproveAll).await;
    r.hub.set_bg_runner(crate::daemon_env::bg_runner(), acpmux::bg_run::SEGMENT);
    let id = new_session(&mut r.c, "generations").await;
    let task = start(&mut r, &id, "true").await["id"].as_str().unwrap().to_owned();
    r.until("the task never ended", || state(&r, &id, &task) == "exited").await;
    let dir = acpmux::config::home().join("bg").join(&id);
    let mut old = acpmux::bg_run::read_record(&dir, &task).unwrap();
    old.id = "bg-0ld0ld0ld0ld".into();
    old.generation = "an-earlier-folder".into();
    acpmux::bg_run::write_record(&dir, &old).unwrap();
    let list = r.hub.bg_list(&r.hub.resolve(&id).unwrap());
    let ids: Vec<_> = list["tasks"].as_array().unwrap().iter().map(|t| t["id"].clone()).collect();
    assert_eq!(ids, [json!(task)], "{list}");
    let stop = r.c.request(method::MUX_BG_STOP, json!({"sessionId": id, "id": old.id})).await;
    assert!(stop.is_err(), "an earlier folder's task was reached");
}

/// A purge never waits for a task that ignores SIGTERM: the chat is gone at once, the task is
/// killed after the grace, and its moved folder goes once it exited.
#[cfg(unix)]
#[tokio::test]
async fn a_purge_does_not_wait_for_a_stubborn_task_and_clears_its_files_after() {
    let mut r = rig(PermissionPolicy::ApproveAll).await;
    r.hub.set_bg_runner(crate::daemon_env::bg_runner(), acpmux::bg_run::SEGMENT);
    let id = new_session(&mut r.c, "stubborn-purge").await;
    let task = start(&mut r, &id, "trap '' TERM; echo ready; while :; do sleep 0.1; done").await;
    let (task_id, pid) = (task["id"].as_str().unwrap().to_owned(), task["pid"].as_u64().unwrap());
    r.until("the task never set its trap", || text(&r, &id, &task_id) == "ready\n").await;
    let at = std::time::Instant::now();
    r.c.request(method::MUX_KILL, json!({"sessionId": id, "purge": true})).await.unwrap();
    assert!(at.elapsed() < acpmux::bg_run::GRACE, "the purge waited for the task");
    let home = acpmux::config::home().join("bg");
    assert!(!home.join(&id).exists(), "a purge left the folder");
    r.until("the stubborn task outlived the purge", || !alive(pid as u32)).await;
    let moved = || {
        std::fs::read_dir(home.join(".purged"))
            .into_iter()
            .flatten()
            .flatten()
            .any(|e| e.file_name().to_string_lossy().starts_with(&format!("{id}-")))
    };
    r.until("the moved folder stayed after its task exited", || !moved()).await;
}

/// A purge stops a task whose record cannot be read: it finds tasks by their files.
#[cfg(unix)]
#[tokio::test]
async fn a_purge_stops_a_task_whose_record_is_unreadable() {
    let mut r = rig(PermissionPolicy::ApproveAll).await;
    r.hub.set_bg_runner(crate::daemon_env::bg_runner(), acpmux::bg_run::SEGMENT);
    let id = new_session(&mut r.c, "unreadable").await;
    let task = start(&mut r, &id, "sleep 600").await;
    let (task_id, pid) = (task["id"].as_str().unwrap().to_owned(), task["pid"].as_u64().unwrap());
    let dir = acpmux::config::home().join("bg").join(&id);
    std::fs::write(dir.join(format!("{task_id}.json")), "not json").unwrap();
    r.c.request(method::MUX_KILL, json!({"sessionId": id, "purge": true})).await.unwrap();
    r.until("a purge left a task with an unreadable record running", || !alive(pid as u32)).await;
}

/// A runner of an earlier folder of the chat id, whose stop FIFO sits in a later folder of that
/// id (a purge moved its folder aside while it started), is never stopped by the later chat: its
/// stops carry the later folder's generation, which the runner ignores. A stop that carries the
/// runner's own generation still ends it.
#[cfg(unix)]
#[tokio::test]
async fn a_purge_never_stops_a_runner_of_another_generation() {
    let mut r = rig(PermissionPolicy::ApproveAll).await;
    r.hub.set_bg_runner(crate::daemon_env::bg_runner(), acpmux::bg_run::SEGMENT);
    let id = new_session(&mut r.c, "other-generation").await;
    let task = start(&mut r, &id, "sleep 600").await;
    let (task_id, pid) = (task["id"].as_str().unwrap().to_owned(), task["pid"].as_u64().unwrap());
    let dir = acpmux::config::home().join("bg").join(&id);
    let own = acpmux::bg_run::read_record(&dir, &task_id).unwrap().generation;
    // The folder is now a later one of this id; the runner still belongs to the earlier one.
    std::fs::write(dir.join(".generation"), "a-later-folder").unwrap();
    assert!(acpmux::bg_run::request_stop(&dir, &task_id, "a-later-folder"));
    r.c.request(method::MUX_KILL, json!({"sessionId": id, "purge": true})).await.unwrap();
    let aside = acpmux::config::home().join("bg").join(".purged");
    let moved = std::fs::read_dir(&aside)
        .unwrap()
        .flatten()
        .map(|e| e.path())
        .find(|p| p.file_name().unwrap().to_string_lossy().starts_with(&format!("{id}-")))
        .expect("the purge moved no folder aside");
    // The runner's one reader took both stops off the FIFO, and a stop it acted on would have
    // sent SIGTERM right then (a plain `sleep` ends at once); the margin covers that.
    let ctl = acpmux::bg_run::ctl_path(&moved, &task_id);
    r.until("the runner never read the stops", || unread(&ctl) == Some(0)).await;
    tokio::time::sleep(Duration::from_millis(500)).await;
    assert!(alive(pid as u32), "a stop of another generation ended the task");
    // Its own generation stops it, in the folder the purge moved aside.
    assert!(acpmux::bg_run::request_stop(&moved, &task_id, &own), "the runner left its FIFO");
    r.until("a stop of the runner's own generation did not end it", || !alive(pid as u32)).await;
}

/// The bytes written to the FIFO at `path` that its reader has not read yet (`None`: no reader).
#[cfg(unix)]
fn unread(path: &std::path::Path) -> Option<usize> {
    use std::os::fd::AsRawFd;
    use std::os::unix::fs::OpenOptionsExt;
    let f =
        std::fs::OpenOptions::new().write(true).custom_flags(libc::O_NONBLOCK).open(path).ok()?;
    let mut n: libc::c_int = 0;
    // SAFETY: FIONREAD into a c_int this function owns, on a descriptor it holds.
    let r = unsafe { libc::ioctl(f.as_raw_fd(), libc::FIONREAD as _, &mut n) };
    (r == 0).then_some(n as usize)
}

/// The ends of background tasks that reached chat `id`: the prompts the daemon sent it
/// (`hub/bg_notify.rs`), by their text.
fn ends(hub: &Hub, id: &str) -> Vec<String> {
    let events = hub.events(id, 0, 10_000).unwrap();
    events
        .iter()
        .filter(|e| e.kind == "user_message")
        .filter_map(|e| e.msg["text"].as_str())
        .filter(|t| t.contains("Background command"))
        .map(str::to_owned)
        .collect()
}

/// A task started with `notify` brings its end to its chat once: its summary line (the
/// description names it), how it ended and its last lines; one without `notify` brings none.
/// Every view carries the one-line summary and the status.
#[cfg(unix)]
#[tokio::test]
async fn a_task_with_notify_tells_its_chat_once_when_it_ends() {
    let mut r = rig(PermissionPolicy::ApproveAll).await;
    r.hub.set_bg_runner(crate::daemon_env::bg_runner(), acpmux::bg_run::SEGMENT);
    let id = new_session(&mut r.c, "notified").await;
    let quiet = json!({"sessionId": id, "command": "echo quiet; exit 0", "notify": false});
    let quiet = r.c.request(method::MUX_BG_START, quiet).await.unwrap();
    let quiet = quiet["id"].as_str().unwrap().to_owned();
    // The task holds its end until the test has read the start's answer: the answer reads the
    // task's state when it is built, and a bare `seq 1 30` had often ended by then on a loaded
    // runner, so the answer said "failed".
    let go = acpmux::config::home().join("loud-may-end");
    let command = format!("seq 1 30; until [ -e '{}' ]; do sleep 0.01; done; exit 3", go.display());
    let loud = json!({"sessionId": id, "command": command,
        "description": "count to thirty", "notify": true});
    let task = r.c.request(method::MUX_BG_START, loud).await.unwrap();
    assert_eq!((task["status"].as_str(), task["notify"].as_bool()), (Some("running"), Some(true)));
    assert_eq!(task["summary"], "Background command running: count to thirty", "{task}");
    let loud = task["id"].as_str().unwrap().to_owned();
    std::fs::write(&go, "").unwrap();
    r.until("the quiet task never ended", || state(&r, &id, &quiet) == "exited").await;
    r.until("the task's end never reached its chat", || ends(&r.hub, &id).len() == 1).await;
    let dir = acpmux::config::home().join("bg").join(&id);
    r.until("the sent end was never marked", || {
        acpmux::bg_run::notified_path(&dir, &loud).exists()
    })
    .await;
    // Time for a second send or one for the quiet task, which must not come.
    tokio::time::sleep(Duration::from_millis(500)).await;
    let ends = ends(&r.hub, &id);
    assert_eq!(ends.len(), 1, "{ends:?}");
    let end = &ends[0];
    assert!(end.contains("Background command finished: count to thirty (exit 3)"), "{end}");
    assert!(end.contains("\n30") && end.contains("\n11\n") && !end.contains("\n10\n"), "{end}");
    assert!(!acpmux::bg_run::notified_path(&dir, &quiet).exists());
    let list = r.hub.bg_list(&r.hub.resolve(&id).unwrap());
    let statuses: Vec<_> = list["tasks"].as_array().unwrap().iter().map(|t| &t["status"]).collect();
    assert_eq!(statuses, [&json!("ok"), &json!("failed")], "{list}");
}

/// A command whose exit is its last stage's, not its work's (2026-11-11: `cmux-ci test -- ... >
/// log 2>&1; echo "cmux-ci exit $?" >> log` failed with exit 1 and its end said exit 0), still
/// runs, and its start and its end say the exit may not be its own (`bg_exit_masking.rs`). A
/// command that keeps its exit says nothing.
#[cfg(unix)]
#[tokio::test]
async fn a_command_that_hides_its_exit_runs_and_its_end_says_so() {
    let mut r = rig(PermissionPolicy::ApproveAll).await;
    r.hub.set_bg_runner(crate::daemon_env::bg_runner(), acpmux::bg_run::SEGMENT);
    let id = new_session(&mut r.c, "masked").await;
    let masked = json!({"sessionId": id, "notify": true, "description": "wrapped run",
        "command": "false > /dev/null 2>&1; echo \"run exit $?\""});
    let task = r.c.request(method::MUX_BG_START, masked).await.unwrap();
    assert_eq!(task["exitWarning"], "last stage is echo", "{task}");
    let masked = task["id"].as_str().unwrap().to_owned();
    let clean = start(&mut r, &id, "set -o pipefail; false | cat").await;
    assert!(clean.get("exitWarning").is_none(), "{clean}");
    let clean = clean["id"].as_str().unwrap().to_owned();
    r.until("the masked task's end never reached its chat", || ends(&r.hub, &id).len() == 1).await;
    r.until("the clean task never ended", || state(&r, &id, &clean) == "exited").await;
    let end = &ends(&r.hub, &id)[0];
    assert!(
        end.contains("Background command finished: wrapped run (exit 0; this command's exit may not be its own: last stage is echo)"),
        "{end}"
    );
    assert!(end.contains("run exit 1"), "{end}");
    let list = r.hub.bg_list(&r.hub.resolve(&id).unwrap());
    let tasks = list["tasks"].as_array().unwrap();
    let of = |task: &str| tasks.iter().find(|t| t["id"] == task).cloned().unwrap();
    assert_eq!(of(&masked)["status"], "ok", "{list}");
    assert_eq!(
        of(&clean)["summary"],
        "Background command finished: set -o pipefail; false | cat (exit 1)",
        "{list}"
    );
}

/// A task that dies under nobody's stop still brings its end to its chat: one SIGKILLed from
/// outside says it was killed and by which signal, and one whose runner itself was SIGKILLed (no
/// exit is ever written) says it was lost. The watch learns both from the runner's lock, which
/// the kernel frees when the runner dies; nothing polls. Leo, 2026-10-24: "dont we have hooks
/// that can listen on success/fails? you guys know how to do background processes"
#[cfg(unix)]
#[tokio::test]
async fn a_task_that_dies_tells_its_chat_how_it_died() {
    let mut r = rig(PermissionPolicy::ApproveAll).await;
    r.hub.set_bg_runner(crate::daemon_env::bg_runner(), acpmux::bg_run::SEGMENT);
    let id = new_session(&mut r.c, "dead-tasks").await;
    let dir = acpmux::config::home().join("bg").join(&id);
    let start = |description: &str| {
        // `exec`: the record's pid is the sleep itself, so a SIGKILL to it ends the task's
        // output pipe too.
        json!({"sessionId": id, "command": "echo up; exec sleep 300",
            "description": description, "notify": true})
    };
    let killed = r.c.request(method::MUX_BG_START, start("killed task")).await.unwrap();
    let killed = killed["id"].as_str().unwrap().to_owned();
    let lost = r.c.request(method::MUX_BG_START, start("lost task")).await.unwrap();
    let lost = lost["id"].as_str().unwrap().to_owned();
    let pid = |task: &str| acpmux::bg_run::read_record(&dir, task).map(|t| t.pid).unwrap_or(0);
    r.until("the tasks never recorded their pids", || pid(&killed) > 0 && pid(&lost) > 0).await;

    // SAFETY: kill on pids this test's tasks recorded.
    assert_eq!(unsafe { libc::kill(pid(&killed) as i32, libc::SIGKILL) }, 0);
    r.until("the killed task's end never reached its chat", || ends(&r.hub, &id).len() == 1).await;
    let end = ends(&r.hub, &id).remove(0);
    let expected = format!("Background command killed: killed task (signal {})", libc::SIGKILL);
    assert!(end.contains(&expected), "{end}");

    // The lost task's runner is its parent; kill it, then its orphaned sleep.
    let task = pid(&lost);
    let ppid = std::process::Command::new("ps")
        .args(["-o", "ppid=", "-p", &task.to_string()])
        .output()
        .unwrap();
    let runner: i32 = String::from_utf8_lossy(&ppid.stdout).trim().parse().unwrap();
    assert!(runner > 1, "the task's runner was not its parent: {runner}");
    // SAFETY: kill on the runner this test's task named as its parent, then on that task.
    assert_eq!(unsafe { libc::kill(runner, libc::SIGKILL) }, 0);
    r.until("the lost task's end never reached its chat", || ends(&r.hub, &id).len() == 2).await;
    unsafe { libc::kill(task as i32, libc::SIGKILL) };
    let end = ends(&r.hub, &id).remove(1);
    assert!(end.contains("Background command lost: lost task"), "{end}");
    assert!(end.contains("its runner ended without recording an exit"), "{end}");
    for task in [&killed, &lost] {
        r.until("a dead task's end was never marked sent", || {
            acpmux::bg_run::notified_path(&dir, task).exists()
        })
        .await;
    }
    let list = r.hub.bg_list(&r.hub.resolve(&id).unwrap());
    let statuses: Vec<_> = list["tasks"].as_array().unwrap().iter().map(|t| &t["status"]).collect();
    assert_eq!(statuses, [&json!("failed"), &json!("failed")], "{list}");
}

/// A task its own agent stops brings no end to the chat: the stop's answer told that agent how it
/// ended, and the notice only woke the chat to say it again (hq#15820: 45 of 115 such notices in
/// 48 h started a turn with no tool call). A stop by the person still brings the end, once.
#[cfg(unix)]
#[tokio::test]
async fn a_task_its_own_agent_stops_tells_the_chat_nothing_more() {
    let mut r = rig(PermissionPolicy::ApproveAll).await;
    r.hub.set_bg_runner(crate::daemon_env::bg_runner(), acpmux::bg_run::SEGMENT);
    let id = new_session(&mut r.c, "self-stopped").await;
    let mut agent = acpmux_caller(&r.hub, &id).await;
    let start = |what: &str| json!({"sessionId": id, "command": "sleep 60", "description": what, "notify": true});
    let own = agent.request(method::MUX_BG_START, start("own stop")).await.unwrap();
    let own = own["id"].as_str().unwrap().to_owned();
    let theirs = agent.request(method::MUX_BG_START, start("person's stop")).await.unwrap();
    let theirs = theirs["id"].as_str().unwrap().to_owned();
    // The lead stops it (this Codex chat's CLI matched its own thread: `callerLead`).
    let stop = json!({"sessionId": id, "id": own, "callerLead": true});
    let stopped = agent.request(method::MUX_BG_STOP, stop).await;
    assert_eq!(stopped.unwrap()["state"], "stopped", "the stop's answer carries the end");
    let stopped = r.c.request(method::MUX_BG_STOP, json!({"sessionId": id, "id": theirs})).await;
    assert_eq!(stopped.unwrap()["state"], "stopped");
    r.until("the person's stop never reached the chat", || ends(&r.hub, &id).len() == 1).await;
    // Time for the own stop's end to come, which must not.
    tokio::time::sleep(Duration::from_millis(500)).await;
    let ends = ends(&r.hub, &id);
    assert_eq!(ends.len(), 1, "{ends:?}");
    assert!(ends[0].contains("Background command stopped: person's stop"), "{ends:?}");
    let dir = acpmux::config::home().join("bg").join(&id);
    assert!(acpmux::bg_run::notified_path(&dir, &own).exists(), "a restart would owe it");
}

/// A task end its own agent read while its turn ran wakes the chat to nothing: the read showed
/// how it ended, so the notice waiting behind the turn leaves the queue and no restart owes it
/// (hq#15820: notices "I'd already acted on"). An end the agent read only part of, or did not
/// read, still comes once the turn ends.
#[cfg(unix)]
#[tokio::test]
async fn a_task_end_its_agent_read_mid_turn_brings_no_notice_after_it() {
    let mut r = rig(PermissionPolicy::ApproveAll).await;
    r.hub.set_bg_runner(crate::daemon_env::bg_runner(), acpmux::bg_run::SEGMENT);
    let id = new_session(&mut r.c, "read-mid-turn").await;
    let mut agent = acpmux_caller(&r.hub, &id).await;
    r.c.send(
        method::SESSION_PROMPT,
        json!({"sessionId": id, "prompt": [{"type": "text", "text": "until-cancel"}]}),
    )
    .await;
    r.c.wait_for(method::SESSION_UPDATE, |p| p["update"]["content"]["text"] == "running").await;
    let start = |what: &str| json!({"sessionId": id, "command": "seq 1 5", "description": what, "notify": true});
    let read = agent.request(method::MUX_BG_START, start("read whole")).await.unwrap();
    let read = read["id"].as_str().unwrap().to_owned();
    let part = agent.request(method::MUX_BG_START, start("read in part")).await.unwrap();
    let part = part["id"].as_str().unwrap().to_owned();
    let session = r.hub.resolve(&id).unwrap();
    let queued = |task: &str| {
        let want = format!("bg-done-{task}");
        session.queue().iter().any(|q| q.prompt_id == want)
    };
    r.until("the ends never queued behind the turn", || queued(&read) && queued(&part)).await;
    // The lead reads them (this Codex chat's CLI matched its own thread: `callerLead`); a read
    // by a caller no one can tell claims no end.
    let whole = json!({"sessionId": id, "id": read, "callerLead": true});
    let whole = agent.request(method::MUX_BG_OUTPUT, whole).await;
    assert_eq!(whole.unwrap()["state"], "exited");
    let first =
        json!({"sessionId": id, "id": part, "fromByte": 0, "maxBytes": 2, "callerLead": true});
    assert_eq!(agent.request(method::MUX_BG_OUTPUT, first).await.unwrap()["text"], "1\n");
    assert!(!queued(&read), "the end its agent read still waits to wake the chat");
    assert!(queued(&part), "a part read took the end's notice");
    r.hub.cancel(&session).await.unwrap();
    r.until("the part-read end never reached the chat", || ends(&r.hub, &id).len() == 1).await;
    tokio::time::sleep(Duration::from_millis(500)).await;
    let ends = ends(&r.hub, &id);
    assert_eq!(ends.len(), 1, "{ends:?}");
    assert!(ends[0].contains("read in part"), "{ends:?}");
    let dir = acpmux::config::home().join("bg").join(&id);
    assert!(acpmux::bg_run::notified_path(&dir, &read).exists(), "a restart would owe it");
}

/// fake_agent.py runs a turn whose prompt holds this until it is cancelled: an agent's message
/// carries a sender line after its words, so it is no bare "until-cancel".
#[cfg(unix)]
const HOLD: (&str, &str) = ("FAKE_UNTIL_CANCEL_IN", "hold-this-turn");

/// Starts a turn in chat `id` that another agent's message started (no agent's message steers
/// into the person's own turn, `inbox.rs`), running until it is cancelled; returns that agent's
/// connection, which must outlive the turn.
#[cfg(unix)]
async fn agents_turn(r: &mut Rig, id: &str) -> TestClient {
    let lead = new_session(&mut r.c, "lead").await;
    let mut from = acpmux_caller(&r.hub, &lead).await;
    from.send(
        method::SESSION_PROMPT,
        json!({"sessionId": id, "prompt": [{"type": "text", "text": "hold-this-turn"}]}),
    )
    .await;
    let session = r.hub.resolve(id).unwrap();
    r.until("the agent's turn never started", || session.turn().is_some_and(|t| !t.persons)).await;
    from
}

/// A task that ends while its chat's turn runs goes into that turn, read at its next tool step,
/// instead of a turn of its own once the turn ends: 92 of 382 such turns in a day did nothing
/// (cmuxterm-hq `tools/transcript-analytics/tx_noop_turns.py`, 2026-11-24). It is sent once and
/// marked sent, and the turn runs on.
#[cfg(unix)]
#[tokio::test]
async fn a_task_that_ends_mid_turn_steers_into_that_turn() {
    let mut r =
        rig_with_env(PermissionPolicy::ApproveAll, &[("FAKE_CLAUDE_STEER", "1"), HOLD]).await;
    r.hub.set_bg_runner(crate::daemon_env::bg_runner(), acpmux::bg_run::SEGMENT);
    let id = new_session(&mut r.c, "steered-end").await;
    let mut agent = acpmux_caller(&r.hub, &id).await;
    let _lead = agents_turn(&mut r, &id).await;
    let start =
        json!({"sessionId": id, "command": "seq 1 5", "description": "mid-turn", "notify": true});
    let task = agent.request(method::MUX_BG_START, start).await.unwrap();
    let task = task["id"].as_str().unwrap().to_owned();
    r.until("the end never reached the running turn", || ends(&r.hub, &id).len() == 1).await;
    let session = r.hub.resolve(&id).unwrap();
    assert!(session.turn().is_some(), "the turn ended before the end went in");
    let events = r.hub.events(&id, 0, 10_000).unwrap();
    let end = events
        .iter()
        .find(|e| e.kind == "user_message" && e.msg["promptId"] == format!("bg-done-{task}"))
        .expect("the end's prompt");
    assert_eq!(end.msg["steer"], true, "the end waited behind the turn: {:?}", end.msg);
    let dir = acpmux::config::home().join("bg").join(&id);
    r.until("the steered end was never marked sent", || {
        acpmux::bg_run::notified_path(&dir, &task).exists()
    })
    .await;
    r.hub.cancel(&session).await.unwrap();
    // No turn of its own after the turn: the end went in once.
    tokio::time::sleep(Duration::from_millis(500)).await;
    assert_eq!(ends(&r.hub, &id).len(), 1);
    assert!(session.queue().is_empty(), "{:?}", session.queue().len());
}

/// A steered end the turn never read (it ended first) comes as a turn of its own after it,
/// once: nothing is lost by steering.
#[cfg(unix)]
#[tokio::test]
async fn a_task_end_the_turn_never_read_comes_after_it() {
    let env = [("FAKE_CLAUDE_STEER", "1"), ("FAKE_STEER_NO_TURN_AT_END", "1"), HOLD];
    let mut r = rig_with_env(PermissionPolicy::ApproveAll, &env).await;
    r.hub.set_bg_runner(crate::daemon_env::bg_runner(), acpmux::bg_run::SEGMENT);
    let id = new_session(&mut r.c, "unread-end").await;
    let mut agent = acpmux_caller(&r.hub, &id).await;
    let _lead = agents_turn(&mut r, &id).await;
    let start =
        json!({"sessionId": id, "command": "seq 1 5", "description": "unread", "notify": true});
    let task = agent.request(method::MUX_BG_START, start).await.unwrap();
    let task = task["id"].as_str().unwrap().to_owned();
    r.until("the end was never steered", || ends(&r.hub, &id).len() == 1).await;
    let session = r.hub.resolve(&id).unwrap();
    r.hub.cancel(&session).await.unwrap();
    let dir = acpmux::config::home().join("bg").join(&id);
    r.until("the unread end never ran as a turn of its own", || {
        let events = r.hub.events(&id, 0, 10_000).unwrap();
        events.iter().any(|e| {
            e.kind == "user_message"
                && e.msg["promptId"] == format!("bg-done-{task}")
                && e.msg["steer"] != true
        })
    })
    .await;
    r.until("the end was never marked sent", || {
        acpmux::bg_run::notified_path(&dir, &task).exists()
    })
    .await;
}

/// A task an agent starts while the daemon is still starting (an agent that outlived a restart
/// asks at once) waits for the startup, as a spawn does, so its environment has the login PATH:
/// 2026-11-11, two tasks started 20 s and 1 s before a restarted daemon's "startup complete" got
/// its bare systemd PATH, and `glaeda-gh` and `cmux-ci` exited 127.
#[cfg(unix)]
#[tokio::test]
async fn a_task_started_during_the_daemons_startup_waits_for_it() {
    let mut r = rig(PermissionPolicy::ApproveAll).await;
    r.hub.set_bg_runner(crate::daemon_env::bg_runner(), acpmux::bg_run::SEGMENT);
    let id = new_session(&mut r.c, "restarted").await;
    let session = r.hub.resolve(&id).unwrap();
    // The chat's agent asks through its own connection, as its MCP server does.
    let mut agent = acpmux_caller(&r.hub, &id).await;
    // A restarted daemon: its login environment is not read yet.
    r.hub.begin_startup(false);
    let params = json!({"sessionId": id, "command": "echo started"});
    let start = tokio::spawn(async move { agent.request(method::MUX_BG_START, params).await });
    tokio::time::sleep(Duration::from_millis(500)).await;
    assert!(!start.is_finished(), "a task started before the daemon's startup ended");
    let list = r.hub.bg_list(&session);
    assert_eq!(list["tasks"].as_array().map(Vec::len), Some(0), "{list}");
    r.hub.finish_startup().await;
    let task = start.await.unwrap().expect("the task starts once the startup ended");
    let task = task["id"].as_str().unwrap().to_owned();
    r.until("the task never ended", || state(&r, &id, &task) == "exited").await;
    assert_eq!(text(&r, &id, &task), "started\n");
}

/// One request with no deadline of its own (`TestClient::request` gives up at 20 s), for a test on
/// a paused clock that measures how long the daemon takes to answer.
async fn request_unbounded(c: &mut TestClient, m: &str, params: Value) -> Result<Value, String> {
    c.next += 1;
    let id = c.next;
    c.tx.send(Message::request(id, m, params).to_line()).await.unwrap();
    loop {
        let line = c.rx.recv().await.expect("connection closed");
        if let Message::Response { id: rid, result, error } = Message::parse(&line).unwrap()
            && rid == id
        {
            return match error {
                Some(e) => Err(e.message),
                None => Ok(result.unwrap_or(Value::Null)),
            };
        }
    }
}

/// A start behind a startup slower than its caller's deadline (Codex's MCP tool timeout, 60 s)
/// answers a retryable "still starting" error before that deadline and launches nothing, so the
/// caller never gave up on a task that then ran. Its retries with the same idempotencyKey, on
/// the agent's connection or another, are one task that ran once; the key with another command
/// is refused.
#[cfg(unix)]
#[tokio::test]
async fn a_start_behind_a_slow_startup_fails_retryably_and_a_keyed_retry_is_one_task() {
    let mut r = rig(PermissionPolicy::ApproveAll).await;
    r.hub.set_bg_runner(crate::daemon_env::bg_runner(), acpmux::bg_run::SEGMENT);
    let id = new_session(&mut r.c, "keyed").await;
    let session = r.hub.resolve(&id).unwrap();
    let mut agent = acpmux_caller(&r.hub, &id).await;
    let keyed =
        |command: &str| json!({"sessionId": id, "command": command, "idempotencyKey": "retry-1"});
    // A startup that does not end within the caller's deadline.
    r.hub.begin_startup(false);
    tokio::time::pause();
    let asked = tokio::time::Instant::now();
    let error = request_unbounded(&mut agent, method::MUX_BG_START, keyed("echo once")).await;
    let waited = asked.elapsed();
    tokio::time::resume();
    let error = error.expect_err("a start behind the startup launched");
    assert!(waited < Duration::from_secs(50), "it answered after the caller gave up: {waited:?}");
    assert!(error.contains("daemon startup"), "{error}");
    assert!(error.contains("still starting and no task was started"), "{error}");
    assert!(error.contains("retry with the same idempotencyKey"), "{error}");
    let list = r.hub.bg_list(&session);
    assert_eq!(list["tasks"].as_array().map(Vec::len), Some(0), "{list}");
    r.hub.finish_startup().await;
    let first = agent.request(method::MUX_BG_START, keyed("echo once")).await.unwrap();
    let again = agent.request(method::MUX_BG_START, keyed("echo once")).await.unwrap();
    assert_eq!(first["id"], again["id"], "a retry started a second task");
    let by_person = r.c.request(method::MUX_BG_START, keyed("echo once")).await.unwrap();
    assert_eq!(by_person["id"], first["id"], "a retry on another connection started a second task");
    let task = first["id"].as_str().unwrap().to_owned();
    r.until("the task never ended", || state(&r, &id, &task) == "exited").await;
    assert_eq!(text(&r, &id, &task), "once\n", "the keyed task ran more than once");
    let list = r.hub.bg_list(&session);
    assert_eq!(list["tasks"].as_array().map(Vec::len), Some(1), "{list}");
    let other = json!({"sessionId": id, "command": "echo twice", "idempotencyKey": "retry-1"});
    let other = r.c.request(method::MUX_BG_START, other).await;
    assert!(other.unwrap_err().contains("another command"), "a key started two commands");
}

/// A command the shell does not find (exit 127) ends saying so, naming it from its "command
/// not found" line, never as a plain `(exit 127)` that reads like the command's own failure.
#[cfg(unix)]
#[tokio::test]
async fn a_command_that_is_not_found_ends_naming_it() {
    let mut r = rig(PermissionPolicy::ApproveAll).await;
    r.hub.set_bg_runner(crate::daemon_env::bg_runner(), acpmux::bg_run::SEGMENT);
    let id = new_session(&mut r.c, "missing").await;
    let missing = json!({"sessionId": id, "notify": true, "description": "ci run",
        "command": "set -o pipefail; acpmux-no-such-tool test | cat"});
    let task = r.c.request(method::MUX_BG_START, missing).await.unwrap();
    let task = task["id"].as_str().unwrap().to_owned();
    r.until("the task's end never reached its chat", || ends(&r.hub, &id).len() == 1).await;
    let end = &ends(&r.hub, &id)[0];
    let title =
        "Background command finished: ci run (exit 127: command not found: acpmux-no-such-tool)";
    assert!(end.contains(title), "{end}");
    let list = r.hub.bg_list(&r.hub.resolve(&id).unwrap());
    let t = list["tasks"].as_array().unwrap().iter().find(|t| t["id"] == task).cloned().unwrap();
    assert_eq!((t["summary"].as_str(), t["status"].as_str()), (Some(title), Some("failed")), "{t}");
    assert_eq!(t["commandNotFound"], "acpmux-no-such-tool", "{t}");
}

/// Waits up to 20 s for `done`.
async fn until_true(what: &str, done: impl Fn() -> bool) {
    let deadline = std::time::Instant::now() + Duration::from_secs(20);
    while !done() {
        assert!(std::time::Instant::now() < deadline, "{what}");
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
}

/// A task's end is sent once across daemon restarts: one that ended while no daemon ran is sent
/// by the next one, and one already sent is not sent again.
#[cfg(unix)]
#[tokio::test]
async fn a_task_end_is_sent_once_across_a_restart() {
    let dir = std::env::temp_dir().join(format!("acpmux-bg-notify-{}", uuid::Uuid::now_v7()));
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let profile = HarnessProfile {
        kind: Default::default(),
        argv: vec!["python3".into(), fake.into()],
        env: BTreeMap::new(),
        description: None,
        fallback: None,
        family: None,
        models: vec![],
        model: None,
        effort: None,
        policy: None,
    };
    let mut cfg = Config {
        harnesses: BTreeMap::from([("fake".to_owned(), profile)]),
        default_harness: Some("fake".into()),
        ..Default::default()
    };
    cfg.store.mode = StoreMode::Local;
    cfg.permission_policy = PermissionPolicy::ApproveAll;
    let hub = Hub::new(cfg.clone(), acpmux::store::open(&cfg.store, &dir).unwrap());
    hold_person_key(&hub);
    hub.set_bg_runner(crate::daemon_env::bg_runner(), acpmux::bg_run::SEGMENT);
    let mut c = connect(&hub).await;
    let id = new_session(&mut c, "restarted").await;
    let start = |command: &str| json!({"sessionId": id, "command": command, "notify": true});
    let first = c.request(method::MUX_BG_START, start("echo first")).await.unwrap();
    let first = first["id"].as_str().unwrap().to_owned();
    let bg = acpmux::config::home().join("bg").join(&id);
    until_true("the first end was never sent", || {
        acpmux::bg_run::notified_path(&bg, &first).exists() && ends(&hub, &id).len() == 1
    })
    .await;
    // The second ends while no daemon runs. It fails: an exit-0 end in a chat that is idle
    // after a turn waits a short while in its inbox (`bg_notify.rs` `end_hold`, #59782), while a
    // failure is sent at once, so the restart's send is what this reads.
    let second =
        c.request(method::MUX_BG_START, start("sleep 1; echo second; exit 3")).await.unwrap();
    let second = second["id"].as_str().unwrap().to_owned();
    hub.shutdown_all().await;
    drop(c);
    drop(hub);
    until_true("the second task never ended", || {
        acpmux::bg_run::read_record(&bg, &second).is_some_and(|r| r.ended_at.is_some())
    })
    .await;
    let hub = Hub::new(cfg.clone(), acpmux::store::open(&cfg.store, &dir).unwrap());
    until_true("the end that came while no daemon ran was never sent", || {
        ends(&hub, &id).len() == 2
    })
    .await;
    tokio::time::sleep(Duration::from_millis(500)).await;
    let ends = ends(&hub, &id);
    assert_eq!(ends.len(), 2, "{ends:?}");
    assert!(ends[0].contains("echo first") && ends[1].contains("echo second"), "{ends:?}");
    assert!(acpmux::bg_run::notified_path(&bg, &second).exists());
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&dir);
}

/// A chat runs as many tasks as it starts: no count cap refuses one (Leo, 2026-11-22, on
/// "acpmux background task cap of 32": "shouldn't have these arbitrary caps yo"). Twice the old
/// cap of 32 run at once, half of them with `notify`, whose watch threads (a small stack each)
/// still bring every end to the chat once.
#[cfg(unix)]
#[tokio::test]
async fn a_chat_runs_past_the_old_cap_of_32_tasks_and_every_end_is_sent() {
    let mut r = rig(PermissionPolicy::ApproveAll).await;
    r.hub.set_bg_runner(crate::daemon_env::bg_runner(), acpmux::bg_run::SEGMENT);
    let id = new_session(&mut r.c, "many").await;
    let go = acpmux::config::home().join("many-may-end");
    let command = format!("until [ -e '{}' ]; do sleep 0.05; done; echo done", go.display());
    const TASKS: usize = 64;
    let mut ids = Vec::new();
    for i in 0..TASKS {
        let params = json!({"sessionId": id, "command": command, "notify": i % 2 == 0});
        let task = r.c.request(method::MUX_BG_START, params).await;
        let task = task.unwrap_or_else(|e| panic!("start {i} of {TASKS} was refused: {e:?}"));
        assert_eq!(task["state"], "running", "start {i}: {task}");
        ids.push(task["id"].as_str().unwrap().to_owned());
    }
    let list = r.hub.bg_list(&r.hub.resolve(&id).unwrap());
    let running = list["tasks"].as_array().unwrap().iter().filter(|t| t["state"] == "running");
    assert_eq!(running.count(), TASKS, "{list}");
    std::fs::write(&go, "").unwrap();
    r.until("not every task ended", || ids.iter().all(|t| state(&r, &id, t) == "exited")).await;
    // 32 ends at once outrun the chat's reply period, so the receiver's surge rate holds most
    // of them in its inbox (`hub/inbox_surge.rs`) instead of running a turn each: an end has
    // reached its chat when a turn or a held inbox message names its task.
    let notified: Vec<&String> = ids.iter().step_by(2).collect();
    r.until("not every notify task's end reached its chat", || {
        let seen = reached(&r.hub, &id);
        notified.iter().all(|t| seen.iter().any(|text| text.contains(t.as_str())))
    })
    .await;
    let seen = reached(&r.hub, &id);
    for quiet in ids.iter().skip(1).step_by(2) {
        assert!(
            !seen.iter().any(|t| t.contains(quiet.as_str())),
            "{quiet} had no notify: {seen:?}"
        );
    }
    let bg = acpmux::config::home().join("bg").join(&id);
    for (i, task) in ids.iter().enumerate() {
        let marked = acpmux::bg_run::notified_path(&bg, task).exists();
        assert_eq!(
            marked,
            i % 2 == 0,
            "{task}: a notify task's end is marked sent, a quiet one's is not"
        );
    }
}

/// The task ends chat `id` took: as a turn's message, or held in its inbox, by the surge rate or,
/// once the chat ran a turn, as its own exit-0 end (`bg_notify.rs` `OWN_END_HOLD_MS`, #59782).
fn reached(hub: &Hub, id: &str) -> Vec<String> {
    let events = hub.events(id, 0, 10_000).unwrap();
    let held = |e: &&acpmux::store::EventRecord| e.kind == "inbox";
    events
        .iter()
        .filter(|e| e.kind == "user_message" || held(e))
        .filter_map(|e| e.msg["text"].as_str())
        .filter(|t| t.contains("Background command"))
        .map(str::to_owned)
        .collect()
}

/// `running: true` and `ids` narrow a list to what a hook asks after (a chat had run 8,594
/// tasks, so every whole list answered about 10 MB): the running task, or the named one,
/// with `filteredOut` counting the rest. A list without them still answers every task.
#[cfg(unix)]
#[tokio::test]
async fn a_list_narrowed_to_running_or_ids_answers_only_those() {
    let mut r = rig(PermissionPolicy::ApproveAll).await;
    r.hub.set_bg_runner(crate::daemon_env::bg_runner(), acpmux::bg_run::SEGMENT);
    let id = new_session(&mut r.c, "server").await;
    let done = start(&mut r, &id, "echo done").await["id"].as_str().unwrap().to_owned();
    let live = start(&mut r, &id, "sleep 30").await["id"].as_str().unwrap().to_owned();
    r.until("the task never exited", || state(&r, &id, &done) == "exited").await;
    let ids = |v: &Value| -> Vec<String> {
        v["tasks"].as_array().unwrap().iter().map(|t| t["id"].as_str().unwrap().into()).collect()
    };
    let list = |extra: Value| {
        let mut params = extra;
        params["sessionId"] = json!(id);
        params
    };
    let every = r.c.request(method::MUX_BG_LIST, list(json!({}))).await.unwrap();
    assert_eq!(ids(&every), vec![done.clone(), live.clone()], "{every}");
    assert!(every.get("filteredOut").is_none(), "{every}");
    let running = r.c.request(method::MUX_BG_LIST, list(json!({"running": true}))).await.unwrap();
    assert_eq!(ids(&running), vec![live.clone()], "{running}");
    assert_eq!(running["filteredOut"], 1, "{running}");
    let one = r.c.request(method::MUX_BG_LIST, list(json!({"ids": [done]}))).await.unwrap();
    assert_eq!(ids(&one), vec![done.clone()], "{one}");
    assert_eq!(one["tasks"][0]["state"], "exited", "{one}");
    let bad = r.c.request(method::MUX_BG_LIST, list(json!({"ids": "x"}))).await;
    assert!(bad.is_err(), "{bad:?}");
    r.c.request(method::MUX_BG_STOP, json!({"sessionId": id, "id": live})).await.unwrap();
}
