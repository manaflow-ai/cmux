//! The smaller window handlers' ops and their tables and refusals, one domain per line
//! (one line each, so slices adding a domain don't conflict):
//! - `window_appearance_*`
//! - `window_browser_*`
//! - `window_classic_import_*`
//! - `window_crash_*`
//! - `window_editors_*`
//! - `window_files_*`
//! - `window_history_*`
//! - `window_keybind_*`
//! - `window_launch_*`
//! - `window_notifications_*`
//! - `window_onboarding_gates_*`
//! - `window_remote_*`
//! - `window_restore_*`
//! - `window_run_banner_*`
//! - `window_server_*`
//! - `window_sidebar_doc_drag_*`
//! - `window_sidebar_group_drag_*`
//! - `window_sidebar_list_drag_*`
//! - `window_tab_drag_session_*`
//! - `window_tab_strip_drag_*`
//! - `window_update_*`

use cmux_window_rules::appearance;
use cmux_window_rules::browser;
use cmux_window_rules::cloud_pairing;
use cmux_window_rules::crash_report;
use cmux_window_rules::editors;
use cmux_window_rules::files;
use cmux_window_rules::history;
use cmux_window_rules::keybind_route;
use cmux_window_rules::launch;
use cmux_window_rules::launch_recovery;
use cmux_window_rules::notification_policy;
use cmux_window_rules::notifications;
use cmux_window_rules::onboarding_classic;
use cmux_window_rules::onboarding_gates;
use cmux_window_rules::remote;
use cmux_window_rules::restore;
use cmux_window_rules::run_banner;
use cmux_window_rules::screen_share;
use cmux_window_rules::server;
use cmux_window_rules::sidebar_doc_drag;
use cmux_window_rules::sidebar_group_drag;
use cmux_window_rules::sidebar_list_drag;
use cmux_window_rules::tab_drag_session;
use cmux_window_rules::tab_strip_drag;
use cmux_window_rules::update_idle;
use serde::Deserialize;
use serde_json::{Value, json};

use crate::ERR_INVALID;

fn read<'a, T: Deserialize<'a>>(request: &'a [u8]) -> Result<T, i32> {
    serde_json::from_slice(request).map_err(|_| ERR_INVALID)
}

fn value<T: serde::Serialize>(answer: T) -> Result<Value, i32> {
    serde_json::to_value(answer).map_err(|_| ERR_INVALID)
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Unread {
    verb: notifications::Verb,
    #[serde(default)]
    unread: Vec<notifications::UnreadTab>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Arriving {
    #[serde(default)]
    prefs: notification_policy::Prefs,
    arrival: notification_policy::Arrival,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SoundAdmit {
    last: Option<notification_policy::LastSound>,
    event: notification_policy::SoundEvent,
    now_ms: i64,
    #[serde(default)]
    cooldown_ms: i64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SoundChoosing {
    #[serde(default)]
    sounds: notification_policy::SoundPrefs,
    event: notification_policy::SoundEvent,
    #[serde(default)]
    scope: notification_policy::SoundScope,
    #[serde(default)]
    fallback: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SoundOf {
    #[serde(default)]
    source: notification_policy::Source,
    #[serde(default)]
    level: notification_policy::Level,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Prompts {
    #[serde(default)]
    prompts: Vec<u64>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Mute {
    #[serde(default)]
    muted: Vec<String>,
    key: String,
    legacy: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Banners {
    desktop: String,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct Undo {
    confirmation_required: bool,
    revision: Option<u64>,
    closes_panes: Option<usize>,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct Machines {
    target: Option<String>,
    machines: Vec<remote::Machine>,
    active: Option<String>,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct TerminalHere {
    direction: Option<String>,
    same_machine: bool,
    cwd: bool,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct Fit {
    fixed: Option<String>,
    asked: Option<String>,
    current: Option<String>,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct MenuFits {
    fit: bool,
    fit_width: bool,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct Device {
    device: Option<String>,
    orientation: Option<String>,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct Markdown {
    path: Option<String>,
    local: bool,
    shows_chat: bool,
    allows_view_change: bool,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct DiffFailed {
    local: bool,
    allows_view_change: bool,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct EditorActions {
    actions: Vec<files::EditorAction>,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct OpenWith {
    app: Option<String>,
    by_person: bool,
    selection: bool,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct RingStyle {
    style: String,
    was_enabled: bool,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct Keymap {
    preset: String,
    changed: Vec<String>,
}

/// `window_launch_current_registry`: the home's `Library/Application Support` and the daemon session name.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct CurrentRegistry {
    app_support: String,
    session: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RestoreOrder {
    #[serde(default)]
    windows: Vec<restore::SavedWindow>,
    adopted: Option<String>,
}

/// The facts of a `window_sidebar_doc_drag_*` op (each op reads the fields it needs).
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DocDragFacts {
    #[serde(default)]
    slots: Vec<sidebar_doc_drag::Slot>,
    #[serde(default)]
    acceptance: std::collections::HashMap<String, sidebar_doc_drag::Acceptance>,
    x: Option<f64>,
    y: Option<f64>,
    key: Option<String>,
    after: Option<bool>,
    top: Option<f64>,
    bottom: Option<f64>,
    moving_up: Option<bool>,
    gap_y: Option<f64>,
    gap_height: Option<f64>,
    current: Option<sidebar_doc_drag::Target>,
    reversing: Option<bool>,
}

/// The domains whose ops this module answers.
// Sorted, one per line, so slices adding a domain don't conflict.
const DOMAINS: &[&[u8]] = &[
    b"window_appearance_",
    b"window_browser_",
    b"window_classic_import_",
    b"window_crash_",
    b"window_editors_",
    b"window_files_",
    b"window_history_",
    b"window_keybind_",
    b"window_launch_",
    b"window_notifications_",
    b"window_onboarding_gates_",
    b"window_remote_",
    b"window_restore_",
    b"window_run_banner_",
    b"window_server_",
    b"window_sidebar_doc_drag_",
    b"window_sidebar_group_drag_",
    b"window_sidebar_list_drag_",
    b"window_tab_drag_session_",
    b"window_tab_strip_drag_",
    b"window_update_",
];

/// Whether `operation` is one of this module's.
pub(crate) fn handles(operation: &[u8]) -> bool {
    DOMAINS.iter().any(|domain| operation.starts_with(domain))
}

/// One op of the smaller window handlers.
pub(crate) fn respond_misc(operation: &[u8], request: &[u8]) -> Result<Vec<u8>, i32> {
    let answer = match operation {
        // Which saved windows a launch makes now (the front one) and which follow, one per turn.
        b"window_restore_order" => {
            let request: RestoreOrder = read(request)?;
            value(restore::order(&request.windows, request.adopted.as_deref()))?
        }
        // Which unread tabs a notification verb acknowledges and opens.
        b"window_notifications_plan" => {
            let request: Unread = read(request)?;
            value(notifications::plan(request.verb, &request.unread))?
        }
        // The prompted tab whose agent was prompted last.
        b"window_notifications_last_prompt" => {
            match notifications::last_prompt(&read::<Prompts>(request)?.prompts) {
                Ok(index) => json!({ "index": index }),
                Err(refusal) => json!({ "refusal": refusal }),
            }
        }
        // What an arriving notification does: read on sight, ring, banner, bounce, timeout, sound.
        b"window_notifications_decide" => {
            let request: Arriving = read(request)?;
            value(notification_policy::decide(&request.prefs, &request.arrival))?
        }
        // Each dismissal mode's clearing triggers; the app asks once and keeps the table.
        b"window_notifications_clears_table" => value(notification_policy::clears_table())?,
        // The burst cooldown: whether a sound plays, and the new last sound when it does.
        b"window_notifications_sound_admit" => {
            let request: SoundAdmit = read(request)?;
            match notification_policy::admit(
                request.last,
                request.event,
                request.now_ms,
                request.cooldown_ms,
            ) {
                Some(last) => json!({ "admitted": true, "last": last }),
                None => json!({ "admitted": false }),
            }
        }
        // The sound an event plays in a scope, and the level that chose it (none: silent).
        b"window_notifications_sound_choice" => {
            let request: SoundChoosing = read(request)?;
            json!({ "choice": request.sounds.choice(request.event, &request.scope, &request.fallback) })
        }
        // What a notification from a source at a level is about, for its sound.
        b"window_notifications_sound_event" => {
            let request: SoundOf = read(request)?;
            json!({ "event": notification_policy::SoundEvent::of(request.source, request.level) })
        }
        b"window_notifications_toggle_mute" => {
            let request: Mute = read(request)?;
            json!({ "muted": notifications::toggle_mute(&request.muted, &request.key, request.legacy.as_deref()) })
        }
        b"window_notifications_toggle_banners" => {
            json!({ "desktop": notifications::toggle_banners(&read::<Banners>(request)?.desktop) })
        }
        b"window_history_actions" => value(history::actions())?,
        b"window_history_undo_reply" => {
            let request: Undo = read(request)?;
            value(history::undo_reply(
                request.confirmation_required,
                request.revision,
                request.closes_panes,
            ))?
        }
        // The SSH machine a remote action acts on.
        b"window_remote_machine" => {
            let request: Machines = read(request)?;
            match remote::machine(
                request.target.as_deref(),
                &request.machines,
                request.active.as_deref(),
            ) {
                Ok(index) => json!({ "index": index }),
                Err(refusal) => value(refusal)?,
            }
        }
        b"window_remote_terminal_here" => {
            let request: TerminalHere = read(request)?;
            value(remote::terminal_here(
                request.direction.as_deref(),
                request.same_machine,
                request.cwd,
            ))?
        }
        b"window_remote_connect_step" => value(remote::connect_step(read(request)?))?,
        b"window_remote_screen_share" => value(screen_share::plan(&read(request)?))?,
        b"window_browser_fit_actions" => json!({ "actions": browser::fit_actions() }),
        b"window_browser_fit" => {
            let request: Fit = read(request)?;
            value(browser::fit(
                request.fixed.as_deref(),
                request.asked.as_deref(),
                request.current.as_deref(),
            ))?
        }
        b"window_browser_menu_fits" => {
            let request: MenuFits = read(request)?;
            json!({ "fits": browser::menu_fits(request.fit, request.fit_width) })
        }
        b"window_browser_device" => {
            let request: Device = read(request)?;
            value(browser::device(request.device.as_deref(), request.orientation.as_deref()))?
        }
        b"window_browser_pip_page" => value(browser::pip_page(read(request)?))?,
        b"window_browser_pip_row" => value(browser::pip_row(read(request)?))?,
        b"window_files_open_markdown" => {
            let request: Markdown = read(request)?;
            value(files::open_markdown(
                request.path.as_deref(),
                request.local,
                request.shows_chat,
                request.allows_view_change,
            ))?
        }
        b"window_files_open_diff" => value(files::open_diff(read(request)?))?,
        b"window_files_diff_failed" => {
            let request: DiffFailed = read(request)?;
            json!({ "failed": files::diff_failed(request.local, request.allows_view_change) })
        }
        b"window_files_editor_bindings" => {
            json!({ "bindings": files::editor_bindings(&read::<EditorActions>(request)?.actions) })
        }
        b"window_files_vscode" => value(files::vscode_open(read(request)?))?,
        b"window_files_open_with" => {
            let request: OpenWith = read(request)?;
            value(files::open_with(request.app.as_deref(), request.by_person, request.selection))?
        }
        b"window_appearance_verb" => value(appearance::appearance(read(request)?))?,
        b"window_appearance_focus_ring_style" => {
            let request: RingStyle = read(request)?;
            json!({ "edits": appearance::focus_ring_style(&request.style, request.was_enabled) })
        }
        b"window_appearance_keymap_toast" => {
            let request: Keymap = read(request)?;
            value(appearance::keymap_toast(&request.preset, &request.changed))?
        }
        // Whether the launch snapshot drawn before the daemon answered is stale (cmuxterm-hq#12660).
        // How this launch follows the previous run (`launch_recovery::plan`); no `previous`: none.
        b"window_launch_recovery" => {
            #[derive(Deserialize)]
            struct Request {
                #[serde(default)]
                previous: Option<launch_recovery::PreviousRun>,
            }
            let request: Request = read(request)?;
            value(launch_recovery::plan(request.previous.as_ref()))?
        }
        // The registry action a Ghostty keybind runs (`keybind_route::route`); `route` null: unbound.
        b"window_keybind_route" => {
            let action: keybind_route::Action = read(request)?;
            json!({ "route": keybind_route::route(&action) })
        }
        // One step of Add Server…'s headless approval (`server::approval_step`).
        b"window_server_approval_step" => {
            #[derive(Deserialize)]
            struct Request {
                #[serde(default)]
                state: Option<server::Approval>,
                event: server::ApprovalEvent,
            }
            let request: Request = read(request)?;
            let (state, effect) =
                server::approval_step(request.state.unwrap_or_default(), request.event);
            json!({ "state": state, "effect": effect })
        }
        // A health check's allowlisted fixes and the app's own Fix button for it.
        b"window_server_fixes" => {
            #[derive(Deserialize)]
            struct Request {
                check: String,
            }
            let request: Request = read(request)?;
            json!({
                "fixes": server::fixes_for(&request.check),
                "localFix": server::local_fix(&request.check),
            })
        }
        // What the fix ledger file holds (`text` null: missing) and what Stop Serving reverts.
        b"window_server_ledger" => {
            #[derive(Deserialize)]
            struct Request {
                #[serde(default)]
                text: Option<String>,
            }
            let contents = server::ledger(read::<Request>(request)?.text.as_deref());
            json!({ "toRevert": contents.to_revert(), "contents": contents })
        }
        // The ledger text to write after a record, clear or reset (`text` null: nothing to write).
        b"window_server_ledger_edit" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                #[serde(default)]
                text: Option<String>,
                edit: server::LedgerEdit,
                #[serde(default)]
                fix: String,
                #[serde(default)]
                now_ms: i64,
            }
            let request: Request = read(request)?;
            json!({ "text": server::ledger_edit(request.text.as_deref(), request.edit, &request.fix, request.now_ms) })
        }
        // A cloud pairing call's Worker path and body (`cloud_pairing::call`).
        b"window_server_pairing_call" => {
            let request: cloud_pairing::Request = read(request)?;
            value(cloud_pairing::call(&request))?
        }
        // How a Worker reply reads: its value, or the owner's error; `teamEnsures`: a forbidden team read
        // runs `user.ensure` once and reads again.
        b"window_server_pairing_reply" => {
            let reply = cloud_pairing::reply(&read::<Value>(request)?);
            let ensures = matches!(&reply, cloud_pairing::Reply::Owner { code, .. } if cloud_pairing::team_read_ensures(code));
            let mut answer = value(reply)?;
            answer["teamEnsures"] = json!(ensures);
            answer
        }
        // The team a team read names (`team` null: a bad reply).
        b"window_server_pairing_team" => {
            #[derive(Deserialize)]
            struct Request {
                #[serde(default)]
                value: Value,
                #[serde(default)]
                account: String,
            }
            let request: Request = read(request)?;
            json!({ "team": cloud_pairing::team(&request.value, &request.account) })
        }
        // An approve's enrolled host (`approved` null: a bad reply).
        b"window_server_pairing_approved" => {
            json!({ "approved": cloud_pairing::approved(&read::<Value>(request)?) })
        }
        // After `team.hosts.list` page `index`: read `next`, done, or too many pages.
        b"window_server_pairing_hosts_next" => {
            #[derive(Deserialize)]
            struct Request {
                index: u32,
                #[serde(default)]
                next: Option<String>,
            }
            let request: Request = read(request)?;
            value(cloud_pairing::hosts_next(request.index, request.next.as_deref()))?
        }
        // The refusal a failed pairing call shows.
        b"window_server_pairing_refusal" => {
            #[derive(Deserialize)]
            struct Request {
                stage: cloud_pairing::Stage,
                failure: cloud_pairing::Failure,
            }
            let request: Request = read(request)?;
            value(cloud_pairing::refusal(request.stage, &request.failure))?
        }
        // A crash report's file name (`<bundle>-<name>-<stamp>.json`).
        b"window_crash_file_name" => {
            #[derive(Deserialize)]
            struct Request {
                bundle: String,
                name: String,
                date: crash_report::Stamp,
            }
            let request: Request = read(request)?;
            json!({ "name": crash_report::file_name(&request.bundle, &request.name, &request.date) })
        }
        // The reports to delete so the folder keeps `retain` (default 100).
        b"window_crash_prune" => {
            #[derive(Deserialize)]
            struct Request {
                #[serde(default)]
                files: Vec<crash_report::Listed>,
                #[serde(default)]
                retain: Option<usize>,
            }
            let request: Request = read(request)?;
            json!({ "delete": crash_report::prune(&request.files, request.retain.unwrap_or(crash_report::RETAIN)) })
        }
        // The newest macOS report of `executable` written since `afterMs` (`name` null: none).
        b"window_crash_system_log" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                #[serde(default)]
                files: Vec<crash_report::Listed>,
                executable: String,
                after_ms: i64,
            }
            let request: Request = read(request)?;
            json!({ "name": crash_report::system_log(&request.files, &request.executable, request.after_ms) })
        }
        // What Show Crash Logs opens.
        b"window_crash_log_target" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                #[serde(default)]
                previous_system_log: bool,
                #[serde(default)]
                previous_report: bool,
                #[serde(default)]
                system_logs: Vec<crash_report::Listed>,
                #[serde(default)]
                reports: Vec<crash_report::Listed>,
                executable: String,
            }
            let r: Request = read(request)?;
            value(crash_report::log_target(
                r.previous_system_log,
                r.previous_report,
                &r.system_logs,
                &r.reports,
                &r.executable,
            ))?
        }
        // A Chromium failure's report object and file name part; `version` joins the bundle's two versions.
        b"window_crash_chromium_report" => {
            #[derive(Deserialize)]
            struct Request {
                record: crash_report::Chromium,
                writer: crash_report::Writer,
            }
            let request: Request = read(request)?;
            let (report, name) = crash_report::chromium_report(&request.record, &request.writer);
            json!({ "report": report, "name": name })
        }
        // An app crash's report object.
        b"window_crash_app_report" => {
            #[derive(Deserialize)]
            struct Request {
                crash: crash_report::AppCrash,
                writer: crash_report::Writer,
            }
            let request: Request = read(request)?;
            json!({ "report": crash_report::app_report(&request.crash, &request.writer) })
        }
        // The writer's version (`unknown` when the bundle names none).
        b"window_crash_version" => {
            #[derive(Deserialize)]
            struct Request {
                #[serde(default)]
                short: Option<String>,
                #[serde(default)]
                build: Option<String>,
            }
            let request: Request = read(request)?;
            json!({ "version": crash_report::version(request.short.as_deref(), request.build.as_deref()) })
        }
        // A crash's cause line (`cause` null: none) and the restart notice's cut of it.
        b"window_crash_cause" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                #[serde(default)]
                exception_summary: Option<String>,
                #[serde(default)]
                signal: Option<i32>,
                #[serde(default)]
                signal_name: Option<String>,
                #[serde(default)]
                home: String,
            }
            let r: Request = read(request)?;
            let cause = crash_report::cause(
                r.exception_summary.as_deref(),
                r.signal,
                r.signal_name.as_deref(),
                &r.home,
            );
            let notice = cause.as_deref().map(crash_report::notice_cause);
            json!({ "cause": cause, "notice": notice })
        }
        // The crashed build the Report button names.
        b"window_crash_build" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                #[serde(default)]
                marker_version: Option<String>,
                #[serde(default)]
                marker_commit: Option<String>,
                #[serde(default)]
                system_version: Option<String>,
                running_version: String,
                #[serde(default)]
                running_commit: Option<String>,
            }
            let r: Request = read(request)?;
            value(crash_report::crashed_build(
                r.marker_version.as_deref(),
                r.marker_commit.as_deref(),
                r.system_version.as_deref(),
                &r.running_version,
                r.running_commit.as_deref(),
            ))?
        }
        b"window_launch_snapshot_verdict" => {
            let facts: launch::SnapshotFacts = read(request)?;
            json!({ "verdict": launch::verdict(&facts) })
        }
        // The registry id this home last saw live (`launch::current_registry_id`): one file read of at most
        // 257 bytes, so the app asks off the main thread (the launch read's files lane).
        b"window_launch_current_registry" => {
            let request: CurrentRegistry = read(request)?;
            let id = launch::current_registry_id(
                std::path::Path::new(&request.app_support),
                &request.session,
            );
            json!({ "registryId": id })
        }
        // Where the launch's front window lands: the last workspace and tab, or Home (Leo ask-b7aac8d3f9).
        b"window_launch_landing" => {
            let facts: launch::LandingFacts = read(request)?;
            value(launch::landing(&facts))?
        }
        // A Home landing that waits for Home's workspace: wait, land in the saved front window, or stop.
        // Where the relaunch's front saved window lands, read off its record; null: its own top page.
        b"window_launch_front_landing" => {
            let facts: launch::FrontFacts = read(request)?;
            json!({ "landing": launch::front_landing(&facts) })
        }
        b"window_launch_pending_home" => {
            let facts: launch::PendingHome = read(request)?;
            value(launch::pending_home(&facts))?
        }
        // The editors Open in Editor knows, and which installed one opens a folder.
        b"window_editors_table" => json!({ "editors": editors::EDITORS }),
        b"window_editors_pick" => value(editors::pick(&read(request)?))?,
        // What a launch opens fresh: Home, a New Tab workspace, nothing until Home is ensured, or the saved windows.
        b"window_launch_fresh_landing" => {
            let facts: launch::FreshFacts = read(request)?;
            value(launch::fresh_landing(&facts))?
        }
        // Update when idle (`updates.installWhenIdle`): whether a staged app update installs now, or why it waits.
        b"window_update_idle_install" => {
            let facts: update_idle::IdleFacts = read(request)?;
            value(update_idle::decide(&facts))?
        }
        // Settings > Updates' Next Check: seconds from now until the updater's next scheduled check.
        b"window_update_next_check" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                seconds_since_last_check: Option<f64>,
                interval_seconds: f64,
            }
            let facts: Facts = read(request)?;
            json!({ "inSeconds": update_idle::next_check_in(facts.seconds_since_last_check, facts.interval_seconds) })
        }
        // The sidebar document drag's drop rules (the app's `SidebarDragGeometry`): the slot under a point.
        b"window_sidebar_doc_drag_hit" => {
            let facts: DocDragFacts = read(request)?;
            let geometry = sidebar_doc_drag::Geometry::new(&facts.slots, facts.acceptance);
            json!({ "hit": geometry.hit(facts.x.unwrap_or_default(), facts.y.unwrap_or_default()) })
        }
        // A drop right before or after one named slot, if accepted there.
        b"window_sidebar_doc_drag_beside" => {
            let facts: DocDragFacts = read(request)?;
            let geometry = sidebar_doc_drag::Geometry::new(&facts.slots, facts.acceptance);
            json!({ "hit": geometry.beside(facts.key.as_deref().unwrap_or_default(), facts.after.unwrap_or(false)) })
        }
        // The base y a dragged card is hit-tested at (null: the drop stays as it was).
        b"window_sidebar_doc_drag_edge_y" => {
            let facts: DocDragFacts = read(request)?;
            let geometry = sidebar_doc_drag::Geometry::new(&facts.slots, facts.acceptance);
            json!({ "y": geometry.edge_y(
                facts.top.unwrap_or_default(),
                facts.bottom.unwrap_or_default(),
                facts.x.unwrap_or_default(),
                facts.moving_up.unwrap_or(false),
                facts.gap_y,
                facts.gap_height.unwrap_or_default(),
                facts.current.as_ref(),
                facts.reversing.unwrap_or(false),
            ) })
        }
        // A dragged sidebar group's drop rules (the app's `SidebarGroupDragPlan`): the list's top-level blocks.
        b"window_sidebar_group_drag_blocks" => {
            #[derive(Deserialize)]
            struct Facts {
                rows: Vec<sidebar_group_drag::Row>,
            }
            let facts: Facts = read(request)?;
            json!({ "blocks": sidebar_group_drag::blocks_of(&facts.rows) })
        }
        // Where a whole group entering the list from another window lands (null for an empty list).
        b"window_sidebar_group_drag_external_drop" => {
            #[derive(Deserialize)]
            struct Facts {
                blocks: Vec<sidebar_group_drag::Block>,
                y: f64,
            }
            let facts: Facts = read(request)?;
            json!({ "drop": sidebar_group_drag::external_drop(facts.y, &facts.blocks) })
        }
        // The lifted card's height: the group cut to its header and `maxRows` rows (default 3).
        b"window_sidebar_group_drag_card_height" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                rows: Vec<sidebar_group_drag::Range>,
                top: f64,
                full: f64,
                max_rows: Option<usize>,
            }
            let facts: Facts = read(request)?;
            let max_rows = facts.max_rows.unwrap_or(sidebar_group_drag::MAX_CARD_ROWS);
            json!({ "height": sidebar_group_drag::card_height(&facts.rows, facts.top, facts.full, max_rows) })
        }
        // A drag's plan: the origin slot, the accepted slots, the gap, every slot's landing top, and the slot a card centre takes.
        b"window_sidebar_group_drag_plan" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                blocks: Vec<sidebar_group_drag::Block>,
                group_top: f64,
                card: f64,
                lead: f64,
                trail: f64,
                allowed: Option<Vec<bool>>,
                card_centre: Option<f64>,
            }
            let facts: Facts = read(request)?;
            let plan = sidebar_group_drag::Plan::new(
                facts.blocks,
                facts.group_top,
                facts.card,
                facts.lead,
                facts.trail,
                facts.allowed,
            );
            json!({
                "origin": plan.origin,
                "allowed": plan.allowed,
                "gap": plan.gap(),
                "tops": (0..=plan.blocks.len()).map(|slot| plan.top_of(slot)).collect::<Vec<_>>(),
                "slot": facts.card_centre.map(|centre| plan.slot(centre)),
            })
        }
        // The tab drag session's decisions (the app's `TabDragSession`, `TabDragSession+Commit`): pointer velocity, commit path, gap slot, refusal and reveal rules.
        b"window_tab_drag_session_sample_velocity" => {
            #[derive(Deserialize)]
            struct Facts {
                previous: tab_drag_session::Velocity,
                last: Option<tab_drag_session::Sample>,
                now: tab_drag_session::Sample,
            }
            let facts: Facts = read(request)?;
            json!({ "velocity": tab_drag_session::sample_velocity(facts.previous, facts.last, facts.now) })
        }
        b"window_tab_drag_session_release_velocity" => {
            #[derive(Deserialize)]
            struct Facts {
                velocity: tab_drag_session::Velocity,
                last: Option<tab_drag_session::Sample>,
                time: f64,
            }
            let facts: Facts = read(request)?;
            json!({ "velocity": tab_drag_session::release_velocity(facts.velocity, facts.last, facts.time) })
        }
        b"window_tab_drag_session_commit_path" => {
            #[derive(Deserialize)]
            struct Facts {
                item: tab_drag_session::Item,
                outcome: tab_drag_session::Outcome,
            }
            let facts: Facts = read(request)?;
            json!({ "commit": tab_drag_session::commit_path(facts.item, facts.outcome) })
        }
        b"window_tab_drag_session_gap_slot" => {
            #[derive(Deserialize)]
            struct Facts {
                #[serde(default)]
                last: Option<tab_drag_session::LastDrop>,
            }
            let facts: Facts = read(request)?;
            json!({ "slot": tab_drag_session::gap_slot(facts.last) })
        }
        b"window_tab_drag_session_refuses_generic" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                ok: bool,
                outcome: tab_drag_session::Outcome,
                shown_before: u64,
                shown_now: u64,
            }
            let facts: Facts = read(request)?;
            json!({ "refuses": tab_drag_session::refuses_generic(facts.ok, facts.outcome, facts.shown_before, facts.shown_now) })
        }
        b"window_tab_drag_session_restores_early_reveal" => {
            let facts: tab_drag_session::EarlyReveal = read(request)?;
            json!({ "restores": tab_drag_session::restores_early_reveal(facts) })
        }
        b"window_tab_drag_session_reveals_landed" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                landed_on_other_machine: bool,
            }
            let facts: Facts = read(request)?;
            json!({ "reveals": tab_drag_session::reveals_landed(facts.landed_on_other_machine) })
        }
        // The strip's in-strip drag rules (the app's `TabStripView+Drag`): tear-off distance, trailing limit, held reorder, autoscroll, settled order.
        b"window_tab_strip_drag_past_tear_off" => {
            #[derive(Deserialize)]
            struct Facts {
                x: f64,
                y: f64,
                width: f64,
                height: f64,
                distance: f64,
            }
            let facts: Facts = read(request)?;
            json!({ "past": tab_strip_drag::past_tear_off(facts.x, facts.y, facts.width, facts.height, facts.distance) })
        }
        b"window_tab_strip_drag_trailing_limit" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                is_pinned: bool,
                region_end: f64,
                viewport_end: f64,
            }
            let facts: Facts = read(request)?;
            json!({ "limit": tab_strip_drag::trailing_limit(facts.is_pinned, facts.region_end, facts.viewport_end) })
        }
        b"window_tab_strip_drag_held_index" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                index: usize,
                current_index: usize,
                group_changed: bool,
                other_widths: Vec<f64>,
                dragged_width: f64,
                content_x: f64,
                last_move_x: f64,
                /// The density's reorder threshold at its max tab width, and that max (0 = no threshold).
                reorder_threshold: f64,
                max_width: f64,
            }
            let facts: Facts = read(request)?;
            let threshold = |width: f64| {
                if facts.max_width > 0.0 {
                    facts.reorder_threshold * width / facts.max_width
                } else {
                    0.0
                }
            };
            json!({ "index": tab_strip_drag::held_index(
                facts.index,
                facts.current_index,
                facts.group_changed,
                &facts.other_widths,
                facts.dragged_width,
                facts.content_x,
                facts.last_move_x,
                threshold,
            ) })
        }
        b"window_tab_strip_drag_autoscroll_speed" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                local: f64,
                band: f64,
                edge: f64,
                viewport_width: f64,
                gain: f64,
            }
            let facts: Facts = read(request)?;
            json!({ "speed": tab_strip_drag::autoscroll_speed(facts.local, facts.band, facts.edge, facts.viewport_width, facts.gain) })
        }
        b"window_tab_strip_drag_reordered_ids" => {
            #[derive(Deserialize)]
            struct Facts {
                ids: Vec<String>,
                id: String,
                index: i64,
            }
            let facts: Facts = read(request)?;
            json!({ "ids": tab_strip_drag::reordered_ids(&facts.ids, &facts.id, facts.index) })
        }
        // The workspace list drag's rules (the app's `SidebarListDrag`, `SidebarListView+Drag`): the card's drop probe.
        b"window_sidebar_list_drag_probe" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                card: sidebar_list_drag::Rect,
                head_height: Option<f64>,
                y: f64,
                last_y: f64,
                moving_up: bool,
            }
            let facts: Facts = read(request)?;
            let card = sidebar_list_drag::probe_card(facts.card, facts.head_height);
            let up = sidebar_list_drag::moving_up(facts.y, facts.last_y, facts.moving_up);
            let (leading, centre) = sidebar_list_drag::probe_points(card, up);
            json!({ "card": card, "movingUp": up, "leading": leading, "centre": centre })
        }
        // The probe's record: the card point that decided, and where in its row the base y falls.
        b"window_sidebar_list_drag_probe_edge" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                used_centre: bool,
                moving_up: bool,
                centre: f64,
                leading: f64,
                base_y: Option<f64>,
                row_y: Option<f64>,
                row_height: Option<f64>,
            }
            let facts: Facts = read(request)?;
            let (edge, display_y) = sidebar_list_drag::probe_edge(
                facts.used_centre,
                facts.moving_up,
                facts.centre,
                facts.leading,
            );
            let fraction = match (facts.base_y, facts.row_y, facts.row_height) {
                (Some(y), Some(row_y), Some(height)) => {
                    Some(sidebar_list_drag::row_fraction(y, row_y, height))
                }
                _ => None,
            };
            json!({ "edge": edge, "displayY": display_y, "fraction": fraction })
        }
        // A document drag's hit y, whether its card is back over its home slot, and whether a refused hit keeps the gap.
        b"window_sidebar_list_drag_doc_point" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                rest_centred: bool,
                pointer_y: f64,
                grab_offset_y: f64,
                rest: sidebar_list_drag::Rect,
                lift_height: f64,
                probe_mid_y: f64,
            }
            let facts: Facts = read(request)?;
            let y = sidebar_list_drag::doc_card_y(
                facts.rest_centred,
                facts.pointer_y,
                facts.grab_offset_y,
                facts.rest.height,
                facts.lift_height,
                facts.probe_mid_y,
            );
            json!({ "y": y })
        }
        b"window_sidebar_list_drag_over_home" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                display_y: f64,
                rest: sidebar_list_drag::Rect,
            }
            let facts: Facts = read(request)?;
            json!({ "home": sidebar_list_drag::over_home(facts.display_y, facts.rest) })
        }
        b"window_sidebar_list_drag_keeps_gap" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                hit_accepted: bool,
                had_doc_target: bool,
                shows_gap: bool,
            }
            let facts: Facts = read(request)?;
            json!({ "keeps": sidebar_list_drag::keeps_last_gap(facts.hit_accepted, facts.had_doc_target, facts.shows_gap) })
        }
        // The lifted card at the lift: its rest shape, whether it morphs, its count badge.
        b"window_sidebar_list_drag_lift" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                row: sidebar_list_drag::Rect,
                inset: f64,
                lifted_rows: usize,
                stacked: bool,
                shown: usize,
                dragged: usize,
            }
            let facts: Facts = read(request)?;
            json!({
                "rest": sidebar_list_drag::rest_frame(facts.row, facts.inset),
                "morphs": sidebar_list_drag::morphs(facts.lifted_rows, facts.stacked),
                "count": sidebar_list_drag::lift_count(facts.stacked, facts.shown, facts.dragged),
            })
        }
        // One morph of the card toward the drop's shape (null: it has that shape).
        b"window_sidebar_list_drag_morph" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                old: sidebar_list_drag::Rect,
                shape: sidebar_list_drag::Rect,
                rest: bool,
                group_step_in: Option<f64>,
                inset: f64,
                pointer_x: f64,
                pointer_y: f64,
                grab_offset_x: f64,
                grab_offset_y: f64,
            }
            let facts: Facts = read(request)?;
            json!({ "morph": sidebar_list_drag::morph_step(
                facts.old,
                facts.shape,
                facts.rest,
                facts.group_step_in,
                facts.inset,
                facts.pointer_x,
                facts.pointer_y,
                facts.grab_offset_x,
                facts.grab_offset_y,
            ) })
        }
        // The landing's row picks: a row under a card, the rows a drag look moves, a landing needing no retarget.
        b"window_sidebar_list_drag_under_card" => {
            #[derive(Deserialize)]
            struct Facts {
                frame: sidebar_list_drag::Rect,
                cards: Vec<sidebar_list_drag::Rect>,
            }
            let facts: Facts = read(request)?;
            json!({ "under": sidebar_list_drag::is_under_card(facts.frame, &facts.cards) })
        }
        b"window_sidebar_list_drag_look_rows" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                with_views: Vec<usize>,
                row_tops: Vec<f64>,
                realize_top: Option<f64>,
                realize_bottom: Option<f64>,
            }
            let facts: Facts = read(request)?;
            let realize = facts.realize_top.zip(facts.realize_bottom);
            json!({ "rows": sidebar_list_drag::look_rows(&facts.with_views, &facts.row_tops, realize) })
        }
        b"window_sidebar_list_drag_same_frame" => {
            #[derive(Deserialize)]
            struct Facts {
                frame: sidebar_list_drag::Rect,
                other: sidebar_list_drag::Rect,
            }
            let facts: Facts = read(request)?;
            json!({ "same": sidebar_list_drag::is_same_frame(facts.frame, facts.other) })
        }
        // The words of a finished Run's and hand-off's banner (the app's `SandboxRunNotices.text`, `HandoffNotices.text`); the caller sends its localized labels.
        b"window_run_banner_run_text" => {
            #[derive(Deserialize)]
            struct Facts {
                task: String,
                outcome: run_banner::Outcome,
                labels: run_banner::RunLabels,
            }
            let facts: Facts = read(request)?;
            value(run_banner::run_text(&facts.task, facts.outcome, &facts.labels))?
        }
        b"window_run_banner_handoff_summary" => {
            #[derive(Deserialize)]
            struct Facts {
                snapshot: String,
            }
            let facts: Facts = read(request)?;
            json!({ "summary": run_banner::handoff_summary(&facts.snapshot) })
        }
        b"window_run_banner_handoff_text" => {
            #[derive(Deserialize)]
            struct Facts {
                summary: Option<String>,
                task: String,
                outcome: run_banner::Outcome,
                chat: Option<String>,
                labels: run_banner::HandoffLabels,
            }
            let facts: Facts = read(request)?;
            value(run_banner::handoff_text(
                facts.summary.as_deref(),
                &facts.task,
                facts.outcome,
                facts.chat.as_deref(),
                &facts.labels,
            ))?
        }
        // One classic workspace's import (the app's `AppOnboardingServices+ClassicSessions`, `ClassicImportSummary`):
        // what it leaves in classic, its tabs and blueprint, its renames and chats; the layout is the daemon's own JSON.
        b"window_classic_import_open_plan" => {
            let facts: onboarding_classic::WorkspaceFacts = read(request)?;
            value(onboarding_classic::open_plan(&facts))?
        }
        b"window_classic_import_renames" => {
            #[derive(Deserialize)]
            struct Facts {
                layout: onboarding_classic::Layout,
                placed: usize,
            }
            let facts: Facts = read(request)?;
            json!({ "renames": onboarding_classic::renames(&facts.layout, facts.placed) })
        }
        b"window_classic_import_chats" => {
            #[derive(Deserialize)]
            struct Facts {
                layout: onboarding_classic::Layout,
                placed: usize,
                local: bool,
            }
            let facts: Facts = read(request)?;
            json!({ "chats": onboarding_classic::chats(&facts.layout, facts.placed, facts.local) })
        }
        b"window_classic_import_merge" => {
            #[derive(Deserialize)]
            struct Facts {
                run: onboarding_classic::Summary,
                workspace: onboarding_classic::Summary,
            }
            let mut facts: Facts = read(request)?;
            facts.run.merge(&facts.workspace);
            value(facts.run)?
        }
        b"window_classic_import_ssh_destination" => {
            #[derive(Deserialize)]
            struct Facts {
                destination: String,
                port: Option<i64>,
            }
            let facts: Facts = read(request)?;
            json!({ "destination": onboarding_classic::ssh_destination(&facts.destination, facts.port) })
        }
        b"window_classic_import_progress" => {
            #[derive(Deserialize)]
            struct Facts {
                handled: usize,
                total: usize,
            }
            let facts: Facts = read(request)?;
            json!({ "progress": onboarding_classic::progress(facts.handled, facts.total) })
        }
        // The session question's text on one line, at most `limit` characters.
        b"window_onboarding_gates_clean" => {
            #[derive(Deserialize)]
            struct Facts {
                text: String,
                limit: usize,
            }
            let facts: Facts = read(request)?;
            json!({ "text": onboarding_gates::clean(&facts.text, facts.limit) })
        }
        // A session link's subject, cleaned, with its name and detail lines.
        b"window_onboarding_gates_session_subject" => {
            #[derive(Deserialize)]
            struct Facts {
                id: String,
                title: Option<String>,
                harness: Option<String>,
                host: String,
            }
            let facts: Facts = read(request)?;
            let subject = onboarding_gates::Subject::new(
                &facts.id,
                facts.title.as_deref(),
                facts.harness.as_deref(),
                &facts.host,
            );
            json!({ "name": subject.name(), "details": subject.details(), "subject": subject })
        }
        // The next thing a session link does.
        b"window_onboarding_gates_session_step" => {
            value(onboarding_gates::session_step(&read(request)?))?
        }
        // Whether the session question opens the tab.
        b"window_onboarding_gates_session_answer" => {
            json!({ "open": onboarding_gates::session_answer(&read(request)?) })
        }
        // The next thing an ssh:// link does.
        b"window_onboarding_gates_ssh_step" => value(onboarding_gates::ssh_step(&read(request)?))?,
        // The SSH question's answer.
        b"window_onboarding_gates_ssh_answer" => {
            value(onboarding_gates::ssh_answer(&read(request)?))?
        }
        // The acpmux peers' ssh:// URLs as trust keys.
        b"window_onboarding_gates_peer_hosts" => {
            #[derive(Deserialize)]
            struct Facts {
                urls: Vec<String>,
            }
            let facts: Facts = read(request)?;
            json!({ "hosts": onboarding_gates::peer_hosts(&facts.urls) })
        }
        // Every default-handler claim with its schemes and types; the app asks once.
        b"window_onboarding_gates_claims_table" => {
            let claims: Vec<Value> = onboarding_gates::CLAIMS
                .iter()
                .map(|claim| {
                    json!({ "claim": claim, "schemes": claim.schemes(), "contentTypes": claim.content_types() })
                })
                .collect();
            json!({ "claims": claims, "terminal": onboarding_gates::TERMINAL_CLAIMS })
        }
        // Whether a claim is cmux's, and which terminal claims Make Default Terminal still makes.
        b"window_onboarding_gates_is_claimed" => {
            #[derive(Deserialize)]
            struct Facts {
                handlers: Vec<bool>,
            }
            let facts: Facts = read(request)?;
            json!({ "claimed": onboarding_gates::is_claimed(&facts.handlers) })
        }
        b"window_onboarding_gates_terminal_claims" => {
            #[derive(Deserialize)]
            struct Facts {
                claimed: Vec<onboarding_gates::Claim>,
            }
            let facts: Facts = read(request)?;
            json!({ "claims": onboarding_gates::terminal_claims_to_make(&facts.claimed) })
        }
        b"window_onboarding_gates_is_this_app" => {
            #[derive(Deserialize)]
            struct Facts {
                handler: onboarding_gates::AppIdentity,
                this: onboarding_gates::AppIdentity,
            }
            let facts: Facts = read(request)?;
            json!({ "thisApp": onboarding_gates::is_this_app(&facts.handler, &facts.this) })
        }
        // Where a URL macOS hands cmux goes.
        b"window_onboarding_gates_opened_url" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                auth_callback: bool,
                opened: Option<bool>,
            }
            let facts: Facts = read(request)?;
            json!({ "step": onboarding_gates::opened_url(facts.auth_callback, facts.opened) })
        }
        // The Make cmux Yours choices the settings make (none: the recommended ones).
        b"window_onboarding_gates_current_choices" => {
            #[derive(Deserialize)]
            struct Facts {
                settings: Option<onboarding_gates::ChoiceSettings>,
            }
            let facts: Facts = read(request)?;
            value(onboarding_gates::current_choices(facts.settings.as_ref()))?
        }
        // The settings writes a pick makes.
        b"window_onboarding_gates_choice_writes" => {
            #[derive(Deserialize)]
            struct Facts {
                new: onboarding_gates::Choices,
                old: onboarding_gates::Choices,
            }
            let facts: Facts = read(request)?;
            json!({ "writes": onboarding_gates::choice_writes(&facts.new, &facts.old) })
        }
        // The paths the walk reads and may write.
        b"window_onboarding_gates_walk_paths" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                shelf: bool,
                with_picks: bool,
            }
            let facts: Facts = read(request)?;
            json!({ "paths": onboarding_gates::walk_paths(facts.shelf, facts.with_picks) })
        }
        // Whether the walk's writes may go, and the work style they pick.
        b"window_onboarding_gates_walk_check" => {
            #[derive(Deserialize)]
            struct Facts {
                writes: Vec<onboarding_gates::Write>,
                shelf: bool,
            }
            let facts: Facts = read(request)?;
            value(onboarding_gates::walk_check(&facts.writes, facts.shelf))?
        }
        // The settings writer's queue after the step opened, a pick, or Skip.
        b"window_onboarding_gates_queue" => {
            #[derive(Deserialize)]
            #[serde(tag = "event", rename_all = "camelCase")]
            enum Event {
                Opened,
                Writes {
                    writes: Vec<onboarding_gates::Write>,
                },
                #[serde(rename_all = "camelCase")]
                Restore {
                    capture_asked: bool,
                    capture_failed: bool,
                },
            }
            #[derive(Deserialize)]
            struct Facts {
                queue: Vec<onboarding_gates::Work>,
                #[serde(flatten)]
                event: Event,
            }
            let mut facts: Facts = read(request)?;
            let restored = match facts.event {
                Event::Opened => {
                    onboarding_gates::queue_opened(&mut facts.queue);
                    None
                }
                Event::Writes { writes } => {
                    onboarding_gates::queue_writes(&mut facts.queue, writes);
                    None
                }
                Event::Restore { capture_asked, capture_failed } => {
                    Some(onboarding_gates::queue_restore(
                        &mut facts.queue,
                        capture_asked,
                        capture_failed,
                    ))
                }
            };
            json!({ "queue": facts.queue, "restored": restored })
        }
        // Whether a finished page shows the Import Cookies banner.
        b"window_onboarding_gates_offer" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                state: onboarding_gates::OfferState,
                page: onboarding_gates::OfferPage,
                now: f64,
                import_enabled: Option<bool>,
                banner_on: Option<bool>,
            }
            let facts: Facts = read(request)?;
            json!({
                "offers": onboarding_gates::is_offered(facts.import_enabled, facts.banner_on, facts.state.imported)
                    && facts.state.offers(&facts.page, facts.now),
            })
        }
        // Whether a tab is the person's own, and whether this launch offers the card.
        b"window_onboarding_gates_offer_launch" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                no_activate: Option<bool>,
                bundle_id: Option<String>,
                forced: bool,
            }
            let facts: Facts = read(request)?;
            json!({
                "offers": onboarding_gates::launch_offers(facts.no_activate, facts.bundle_id.as_deref(), facts.forced),
                "sideInstance": onboarding_gates::is_side_instance(facts.bundle_id.as_deref()),
            })
        }
        b"window_onboarding_gates_offer_personal" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                off_the_record: bool,
                agent_driven: bool,
                profile: String,
            }
            let facts: Facts = read(request)?;
            json!({
                "personal": onboarding_gates::is_personal(facts.off_the_record, facts.agent_driven, &facts.profile),
            })
        }
        // The banner's record after a show, Not Now, Show Again or an import.
        b"window_onboarding_gates_offer_record" => {
            #[derive(Deserialize)]
            #[serde(tag = "event", rename_all = "camelCase")]
            enum Event {
                Shown { profile: Option<String> },
                NotNow { now: f64 },
                AskAgain,
                Imported { cookies: i64 },
            }
            #[derive(Deserialize)]
            struct Facts {
                state: onboarding_gates::OfferState,
                #[serde(flatten)]
                event: Event,
            }
            let mut facts: Facts = read(request)?;
            match facts.event {
                Event::Shown { profile } => facts.state.record_shown(profile.as_deref()),
                Event::NotNow { now } => facts.state.record_not_now(now),
                Event::AskAgain => facts.state.ask_again(),
                Event::Imported { cookies } => facts.state.record_import(cookies),
            }
            value(facts.state)?
        }
        // What the card's answer does.
        b"window_onboarding_gates_offer_answer" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                choice: onboarding_gates::OfferChoice,
                import_enabled: Option<bool>,
            }
            let facts: Facts = read(request)?;
            json!({ "action": onboarding_gates::offer_answer(facts.choice, facts.import_enabled) })
        }
        // A password Replace's totals, and whether it failed.
        b"window_onboarding_gates_password_replace" => {
            #[derive(Deserialize)]
            struct Facts {
                batches: Vec<onboarding_gates::ReplaceBatch>,
            }
            let facts: Facts = read(request)?;
            value(onboarding_gates::replace_total(&facts.batches))?
        }
        _ => return Err(ERR_INVALID),
    };
    serde_json::to_vec(&answer).map_err(|_| ERR_INVALID)
}
