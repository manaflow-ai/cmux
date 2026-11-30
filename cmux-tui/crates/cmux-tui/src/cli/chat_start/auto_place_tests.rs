mod tests {
use super::*;
use serde_json::json;

fn start(list: &[&str]) -> Start {
    let words: Vec<String> = list.iter().map(|w| (*w).to_owned()).collect();
    match super::super::parse(&words, None).unwrap() {
        super::super::Parsed::Run(start) => start,
        super::super::Parsed::Help => panic!("help"),
    }
}

fn verdict(busy: bool) -> Value {
    json!({"hosts": [{"name": "mac", "local": true, "room": if busy { 0.0 } else { 3.0 },
        "load": busy, "refused": busy.then_some("no room: RAM is the limit")}]})
}

fn signed_in() -> Account {
    Account { signed_in: true, flag: Some(true), ..Account::default() }
}

/// A chat nobody placed: here with room (the account is never read), a new Cloud VM when
/// this Mac is busy and Cloud takes it, here when it cannot or acpmux gave no verdict.
#[test]
fn auto_starts_here_with_room_else_on_a_new_cloud_vm() {
    let (route, why) = pick(Ok(verdict(false)), || panic!("read the account with room"), false);
    assert_eq!(route, None);
    assert_eq!(why, "this Mac has room (for 3 more)");
    let (route, why) = pick(Ok(verdict(true)), signed_in, false);
    assert_eq!(route, Some(Route::Cloud(Machine::New)));
    assert!(why.starts_with("this Mac is busy (no room: RAM is the limit)"), "{why}");
    assert_eq!(pick(Ok(verdict(true)), Account::default, false).0, None);
    let disabled = || Account { cloud_disabled: true, ..signed_in() };
    assert_eq!(pick(Ok(verdict(true)), disabled, false).0, None);
    // No daemon: Cloud when signed in, else here with both fixes named.
    let (route, why) = pick(Err("no acpmux daemon".into()), signed_in, false);
    assert_eq!(route, Some(Route::Cloud(Machine::New)));
    assert_eq!(why, "no acpmux daemon here, so it starts in Cloud");
    let (route, why) = pick(Err("no acpmux daemon".into()), Account::default, false);
    assert_eq!(route, None);
    assert!(why.contains("acpmux daemon") && why.contains("sign in"), "{why}");
    let off = || Account { cloud_disabled: true, ..signed_in() };
    assert_eq!(pick(Err("no acpmux daemon".into()), off, false).0, None);
    let no_hybrid = || Account { flag: Some(false), ..signed_in() };
    let (route, why) = pick(Ok(verdict(true)), no_hybrid, false);
    assert_eq!(route, None);
    assert!(why.contains("hybrid chats are not on"), "{why}");
}

fn verdict_enrolled() -> Value {
    json!({"hosts": [
        {"name": "mac", "local": true, "room": 0.0, "load": true,
         "refused": "no room: RAM is the limit"},
        {"name": "studio", "local": false, "room": 6.0, "load": false,
         "autoCloud": {"v": 1, "enrolled": true, "accepting": true, "caps": ["macos"]}},
        {"name": "desk", "local": false, "room": 9.0, "load": false,
         "autoCloud": {"v": 1, "enrolled": true, "accepting": false,
            "why": "owner active (away 4s of 600s)", "caps": ["macos"]}}]})
}

/// AutoCloud on: a busy Mac's chat goes to the enrolled, idle peer (never the one whose
/// owner is at it) before Cloud, with no account read needed for it. Off: as before.
#[test]
fn auto_with_autocloud_on_places_on_an_enrolled_idle_peer() {
    let (route, why) = pick(Ok(verdict_enrolled()), signed_in, true);
    assert_eq!(route, Some(Route::Peer("studio".into())), "{why}");
    assert!(why.contains("enrolled in AutoCloud and idle"), "{why}");
    let (route, _) = pick(Ok(verdict_enrolled()), signed_in, false);
    assert_eq!(route, Some(Route::Cloud(Machine::New)));
    // An older acpmux's verdict (no autoCloud on any row): as before.
    let (route, _) = pick(Ok(verdict(true)), signed_in, true);
    assert_eq!(route, Some(Route::Cloud(Machine::New)));
}

fn machines() -> Result<Value, Value> {
    Ok(json!({"loaded": true, "account": {"signed_in": true, "user": "user_me"},
        "machines": [{"machine_id": "m_agent", "title": "cloud-chats", "status": "running",
            "created_by": "user_me", "last_active_at": "2026-11-29T09:00:00Z"}]}))
}

/// AutoCloud on: two Auto starts from a busy Mac land on the one agent VM, never a new VM
/// each. Off: a new VM as before, and the list is never read.
#[test]
fn two_auto_starts_with_autocloud_on_land_on_the_same_agent_vm() {
    let start = || {
        let (route, why) = pick(Ok(verdict(true)), signed_in, true);
        on_agent_vm(route, why, true, false, machines)
    };
    let (first, why) = start();
    assert_eq!(first, Some(Route::Cloud(Machine::Target("m_agent".into()))), "{why}");
    assert!(why.ends_with("on your agent VM"), "{why}");
    assert_eq!(start().0, first);
    let (route, why) = pick(Ok(verdict(true)), signed_in, false);
    let off =
        on_agent_vm(route, why, false, false, || panic!("read the list with AutoCloud off"));
    assert_eq!(off.0, Some(Route::Cloud(Machine::New)));
    // Room here: here, and the list is never read.
    let (route, why) = pick(Ok(verdict(false)), || panic!("account"), true);
    assert_eq!(on_agent_vm(route, why, true, false, || panic!("list")).0, None);
    // An enrolled peer stays the peer.
    let (route, why) = pick(Ok(verdict_enrolled()), signed_in, true);
    let peer = on_agent_vm(route, why, true, false, || panic!("list"));
    assert_eq!(peer.0, Some(Route::Peer("studio".into())));
}

/// A lane start (`--brief`) keeps a machine of its own (RFD 0063), so the list is never read.
#[test]
fn a_lane_start_with_autocloud_on_keeps_its_own_new_vm() {
    let (route, why) = pick(Ok(verdict(true)), signed_in, true);
    let lane = on_agent_vm(route, why, true, true, || panic!("a lane read the list"));
    assert_eq!(lane.0, Some(Route::Cloud(Machine::New)));
}

/// `--on cloud` with AutoCloud on: the agent VM, paused too; none while one is being made.
#[test]
fn on_cloud_with_autocloud_on_names_the_agent_vm_even_paused() {
    let paused = json!({"loaded": true, "account": {"signed_in": true, "user": "u"},
        "machines": [{"machine_id": "m_nap", "title": "cloud-chats", "status": "paused",
            "created_by": "u"}]});
    assert_eq!(agent_vm_for_cloud(&paused), Some(Machine::Target("m_nap".into())));
    let making = json!({"loaded": true, "machines": [], "creating": [{"status": "creating"}]});
    assert_eq!(agent_vm_for_cloud(&making), None);
    let none = json!({"loaded": true, "machines": []});
    assert_eq!(agent_vm_for_cloud(&none), Some(Machine::New));
}

/// AutoCloud on and the agent VM still being made: the chat starts here, not on a second VM.
/// A list Auto cannot read: a new VM as before (the Cloud start refuses it with its reason).
#[test]
fn an_agent_vm_being_made_keeps_the_chat_here() {
    let making =
        || Ok(json!({"loaded": true, "machines": [], "creating": [{"status": "creating"}]}));
    let (route, why) = pick(Ok(verdict(true)), signed_in, true);
    let (route, why) = on_agent_vm(route, why, true, false, making);
    assert_eq!(route, None);
    assert!(why.contains("still being made"), "{why}");
    let (route, why) = pick(Ok(verdict(true)), signed_in, true);
    let unread =
        on_agent_vm(route, why, true, false, || Err(json!({"code": "app.unavailable"})));
    assert_eq!(unread.0, Some(Route::Cloud(Machine::New)));
}

/// Every Auto choice is said, a start here too, so a signed-out host's caller learns why it
/// stayed here: a line for a person, a `progress` object for `--json`, nothing when quiet.
#[test]
fn auto_says_why_it_starts_here() {
    let (route, why) = pick(Ok(verdict(true)), Account::default, false);
    assert_eq!(route, None);
    let line = said(OutputMode::Human, &why).unwrap();
    assert!(line.starts_with("Auto: this Mac is busy"), "{line}");
    assert!(line.contains("cloud needs you signed in"), "{line}");
    let progress: Value = serde_json::from_str(&said(OutputMode::Json, &why).unwrap()).unwrap();
    assert!(progress["progress"].as_str().unwrap().starts_with("auto: "), "{progress}");
    assert_eq!(said(OutputMode::Quiet, &why), None);
}

/// Auto weighs only a start a Cloud VM runs the same: no target named, nothing of this
/// Mac's own in it.
#[test]
fn auto_weighs_only_a_start_with_nothing_of_this_macs_own() {
    assert!(applies(&start(&["--prompt", "hi"])));
    assert!(applies(&start(&[])));
    assert!(!applies(&start(&["--on", "here", "--prompt", "hi"])));
    assert!(!applies(&start(&["--on", "vm:new", "--prompt", "hi"])));
    assert!(!applies(&start(&["--cwd", "/tmp", "--prompt", "hi"])));
    assert!(!applies(&start(&["--environment", "env_1", "--prompt", "hi"])));
}
