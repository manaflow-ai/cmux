//! `cmux-cloud-start-core::moves` over the JSON channel (ops `cloud_move_*`): Move to Cloud, Bring
//! Back Local and a chat start's machine steps. The app runs the cmux-tui CLIs and git, reads its
//! defaults and the disk, observes its main-actor state, and asks here what each means.

use cmux_cloud_start_core::moves::{
    asks, autosize, chat_moves, cli, failure, folder, handoff, ledger, machine_update, pin,
    progress, promote, seed, session_transfer, settle, sync_back, targets, wait,
};
use serde::Deserialize;
use serde_json::Value;

use crate::ERR_INVALID;
use crate::json_out::{OutputSlice, write_json, write_obj};

#[path = "cloud_move_place.rs"]
mod place_ops;

/// Whether `operation` is one of this module's.
pub(crate) fn handles(operation: &[u8]) -> bool {
    operation.starts_with(b"cloud_move_")
}

fn read<'a, T: Deserialize<'a>>(request: &'a [u8]) -> Result<T, i32> {
    serde_json::from_slice(request).map_err(|_| ERR_INVALID)
}

fn to_value<T: serde::Serialize>(value: T) -> Result<Value, i32> {
    serde_json::to_value(value).map_err(|_| ERR_INVALID)
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Account {
    #[serde(default)]
    account: Vec<Option<String>>,
}

pub(crate) fn respond_into(
    operation: &[u8],
    request: &[u8],
    out: &mut OutputSlice<'_>,
) -> Result<(), i32> {
    match operation {
        // The CLIs: the arguments of a call, and what its output means.
        b"cloud_move_cli_invocation" => {
            let call: cli::Call = read(request)?;
            write_json(out, &cli::invocation(&call))
        }
        b"cloud_move_cli_read" => {
            #[derive(Deserialize)]
            struct Request {
                reading: cli::Reading,
                #[serde(flatten)]
                output: cli::Output,
            }
            let request: Request = read(request)?;
            write_json(out, &cli::read(request.reading, &request.output))
        }
        // The working toast's second line while a move runs: its step, why it waits, about how long is left.
        b"cloud_move_chat_move" => {
            #[derive(Deserialize)]
            struct Request {
                prior: Option<chat_moves::Move>,
                event: chat_moves::Event,
            }
            let request: Request = read(request)?;
            write_obj!(out, { "next" => chat_moves::step(request.prior, request.event) })
        }
        b"cloud_move_progress" => {
            let facts: progress::Facts = read(request)?;
            write_json(out, &progress::line(&facts))
        }
        b"cloud_move_failure" => {
            let request: failure::Request = read(request)?;
            write_json(out, &failure::classify(&request))
        }
        b"cloud_move_restarted_daemon" => {
            let answer: cli::Answer = read(request)?;
            write_obj!(out, { "restarted" => answer.may_have_restarted_daemon() })
        }
        b"cloud_move_legacy_update" => {
            #[derive(Deserialize)]
            struct Request {
                #[serde(flatten)]
                run: cli::ExecRun,
                #[serde(default)]
                commit: String,
            }
            let request: Request = read(request)?;
            write_obj!(out, {
                "answer" => request.run.legacy_update_answer(&request.commit),
                "failureDetail" => request.run.failure_detail(),
                "lastLine" => request.run.last_line(),
            })
        }
        // A machine update's outcome for the shared update policy, held to the build it asked for.
        b"cloud_move_machine_update_outcome" => {
            let ran: machine_update::Ran = read(request)?;
            write_json(out, &machine_update::checked(&ran))
        }
        // The build `machine_update_unsupported` judged older: the exec update runs only then.
        b"cloud_move_machine_update_legacy_judged" => {
            let answer: cli::Answer = read(request)?;
            write_obj!(out, { "judged" => machine_update::legacy_judged(&answer) })
        }
        // The "Update Machine" button's stop for its answer.
        b"cloud_move_machine_update_stop" => {
            let answer: cli::Answer = read(request)?;
            write_json(out, &machine_update::stop(&answer))
        }
        // The legacy exec update's run: `plan` starts it; each exec's answer (`ran`, none when it
        // threw) with the `state` it carried gives the next exec or the answer.
        b"cloud_move_legacy_run" => {
            #[derive(Deserialize)]
            struct Request {
                #[serde(default)]
                plan: Option<machine_update::Plan>,
                #[serde(default)]
                state: Option<machine_update::State>,
                #[serde(default)]
                ran: Option<cli::ExecRun>,
            }
            let request: Request = read(request)?;
            match (request.plan, request.state) {
                (_, Some(state)) => {
                    write_json(out, &machine_update::advance(state, request.ran.as_ref()))
                }
                (Some(plan), None) => write_json(out, &machine_update::begin(&plan)),
                (None, None) => Err(ERR_INVALID),
            }
        }
        b"cloud_move_legacy_commands" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                pin: pin::Pin,
                #[serde(default)]
                script: String,
                nonce: String,
                #[serde(default)]
                directory: Option<String>,
                #[serde(default)]
                wait_seconds: Option<u64>,
                #[serde(default)]
                expected: Option<String>,
            }
            let request: Request = read(request)?;
            let directory = request.directory.as_deref().unwrap_or(machine_update::DIRECTORY);
            write_obj!(out, {
                "install" => machine_update::install_command(&request.pin),
                "start" => machine_update::start_command(&request.pin, &request.script, &request.nonce, directory, request.expected.as_deref()),
                "unit" => machine_update::unit(&request.nonce),
                "url" => machine_update::url(&request.pin),
                "wait" => machine_update::wait_command(&request.nonce, directory, request.wait_seconds.unwrap_or(machine_update::WAIT_SECONDS)),
            })
        }
        // Moving sessions between builds: a classic workspace's split tree.
        b"cloud_move_transfer_layout" => {
            #[derive(Deserialize)]
            struct Request {
                #[serde(default)]
                layout: Value,
                #[serde(default)]
                terminals: usize,
            }
            let request: Request = read(request)?;
            write_obj!(out, {
                "layout" => session_transfer::Layout::parse(&request.layout, request.terminals),
            })
        }
        // A classic peer's `surface.list` surfaces as movable items (the others dropped).
        b"cloud_move_transfer_classic_items" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                #[serde(default)]
                surfaces: Vec<Value>,
                workspace: String,
                #[serde(default)]
                fallback_cwd: Option<String>,
            }
            let request: Request = read(request)?;
            let items: Vec<_> = request
                .surfaces
                .iter()
                .filter_map(|surface| {
                    session_transfer::classic_item(
                        surface,
                        &request.workspace,
                        request.fallback_cwd.as_deref(),
                    )
                })
                .collect();
            write_obj!(out, { "items" => items })
        }
        // A peer's `system.identify` answer; `identity` null for this build itself.
        b"cloud_move_transfer_identity" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                #[serde(default)]
                answer: Value,
                own_pid: i64,
            }
            let request: Request = read(request)?;
            write_obj!(out, {
                "identity" => session_transfer::identity(&request.answer, request.own_pid),
            })
        }
        // A chat move: its acpmux arguments, its session here, what its failure means.
        b"cloud_move_transfer_chat" => {
            #[derive(Deserialize)]
            struct Request {
                session: String,
                to: String,
                #[serde(default)]
                interrupt: bool,
                #[serde(default)]
                cwd: Option<String>,
            }
            let request: Request = read(request)?;
            write_obj!(out, {
                "arguments" => session_transfer::transfer_arguments(
                    &request.session,
                    &request.to,
                    request.interrupt,
                    request.cwd.as_deref(),
                ),
            })
        }
        b"cloud_move_transfer_chat_result" => {
            #[derive(Deserialize)]
            struct Request {
                session: String,
                #[serde(default)]
                status: i32,
                #[serde(default)]
                stdout: String,
                #[serde(default)]
                stderr: String,
            }
            let request: Request = read(request)?;
            if request.status == 0 {
                write_obj!(out, {
                    "session" => session_transfer::moved_session(&request.stdout, &request.session),
                })
            } else {
                write_obj!(out, {
                    "failure" => session_transfer::acpmux_failure(&request.stderr, request.status),
                })
            }
        }
        // Reopening a terminal: the SSH command, and whether a peer's error means an older build.
        b"cloud_move_transfer_ssh_command" => {
            #[derive(Deserialize)]
            struct Request {
                target: String,
            }
            let request: Request = read(request)?;
            write_obj!(out, { "command" => session_transfer::ssh_command(&request.target) })
        }
        b"cloud_move_transfer_missing_method" => {
            #[derive(Deserialize)]
            struct Request {
                code: String,
            }
            let request: Request = read(request)?;
            write_obj!(out, {
                "missing" => session_transfer::is_missing_transfer_method(&request.code),
            })
        }
        // Move to Cloud's ask card (CloudMoveAsks): a new ask, a started, ended or unfinished
        // move, an answer and whether an agent's target is its own chat.
        b"cloud_move_ask_open" => write_json(out, &asks::open(read(request)?)),
        b"cloud_move_ask_started" => {
            #[derive(Deserialize)]
            struct Request {
                always: bool,
            }
            let request: Request = read(request)?;
            write_json(out, &asks::started(request.always))
        }
        b"cloud_move_ask_ended" => {
            #[derive(Deserialize)]
            struct Request {
                failed: bool,
                #[serde(default)]
                retry: bool,
            }
            let request: Request = read(request)?;
            write_obj!(out, { "card" => asks::ended(request.failed, request.retry) })
        }
        b"cloud_move_ask_unfinished" => {
            #[derive(Deserialize)]
            struct Request {
                show: bool,
            }
            let request: Request = read(request)?;
            write_json(out, &asks::unfinished(request.show))
        }
        b"cloud_move_ask_answer" => write_json(out, &asks::answer(read(request)?)),
        b"cloud_move_ask_own_target" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                kind: Option<String>,
                id: Option<String>,
                tab: String,
                resource: Option<String>,
            }
            let request: Request = read(request)?;
            write_obj!(out, {
                "own" => asks::own_target(
                    request.kind.as_deref(),
                    request.id.as_deref(),
                    &request.tab,
                    request.resource.as_deref(),
                ),
            })
        }
        // Transfer to This Mac's menu row and `path`, and a hand-off turn's pane and refusal codes.
        b"cloud_move_transfer_hidden" => {
            #[derive(Deserialize)]
            struct Request {
                host: Option<String>,
                session: Option<String>,
                #[serde(default)]
                moved: bool,
            }
            let request: Request = read(request)?;
            write_obj!(out, {
                "hidden" => handoff::transfer_hidden(
                    request.host.as_deref(),
                    request.session.as_deref(),
                    request.moved,
                ),
            })
        }
        b"cloud_move_transfer_folder" => {
            #[derive(Deserialize)]
            struct Request {
                path: Option<String>,
                home: String,
            }
            let request: Request = read(request)?;
            write_json(out, &handoff::transfer_folder(request.path.as_deref(), &request.home))
        }
        b"cloud_move_handoff_owns" => {
            #[derive(Deserialize)]
            struct Request {
                recorded: Option<String>,
                asked: String,
            }
            let request: Request = read(request)?;
            write_obj!(out, {
                "owns" => handoff::owns_session(request.recorded.as_deref(), &request.asked),
            })
        }
        b"cloud_move_handoff_refusal" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                cloud_allowed: bool,
                signed_in: bool,
                loaded_current: bool,
                code: Option<String>,
            }
            let request: Request = read(request)?;
            write_obj!(out, {
                "refusal" => handoff::refusal(request.cloud_allowed, request.signed_in, request.loaded_current),
                "storeCode" => handoff::store_code(request.code.as_deref()),
            })
        }
        // The legacy update's pin: the bundled manifest's for `build`, else the CLI's answer.
        b"cloud_move_pin" => {
            #[derive(Default, Deserialize)]
            #[serde(default)]
            struct Request {
                manifest: Option<String>,
                answer: Option<String>,
                build: Option<String>,
            }
            let request: Request = read(request)?;
            match request.manifest.as_deref().and_then(pin::from_manifest) {
                Some(bundled) => {
                    let pin = match request.build.as_deref() {
                        Some(build) => pin::for_build(build, bundled),
                        None => Some(bundled),
                    };
                    write_obj!(out, { "bundled" => true, "pin" => pin, "target" => pin::TARGET })
                }
                None => write_obj!(out, {
                    "bundled" => false,
                    "pin" => request.answer.as_deref().and_then(pin::from_answer),
                    "target" => pin::TARGET,
                }),
            }
        }
        b"cloud_move_is_hex" => {
            #[derive(Deserialize)]
            struct Request {
                text: String,
                count: usize,
            }
            let request: Request = read(request)?;
            write_obj!(out, { "hex" => pin::is_hex(&request.text, request.count) })
        }
        // The folder a chat moves with: its working copy (found on this disk), else itself.
        b"cloud_move_folder" => {
            #[derive(Deserialize)]
            struct Request {
                chat: String,
            }
            let request: Request = read(request)?;
            let found = folder::move_folder(&request.chat, |folder| {
                std::path::Path::new(folder).join(".git").exists()
            });
            write_obj!(out, { "folder" => found })
        }
        b"cloud_move_folder_remote" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                root: String,
                #[serde(default)]
                subpath: String,
                work_root: String,
            }
            let request: Request = read(request)?;
            write_json(out, &folder::remote(&request.root, &request.subpath, &request.work_root))
        }
        b"cloud_move_new_workspace_route" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                #[serde(default)]
                unavailable_reason: Option<String>,
                signed_in: bool,
                has_window: bool,
            }
            let request: Request = read(request)?;
            write_json(
                out,
                &folder::route(
                    request.unavailable_reason.as_deref(),
                    request.signed_in,
                    request.has_window,
                ),
            )
        }
        b"cloud_move_new_workspace_plan" => {
            let toggle: folder::Toggle = read(request)?;
            match folder::plan(&toggle) {
                Some(source) => write_obj!(out, { "cloud" => true, "source" => source }),
                None => write_obj!(out, { "cloud" => false }),
            }
        }
        b"cloud_move_copy_step" => {
            #[derive(Deserialize)]
            struct Request {
                #[serde(flatten)]
                answer: folder::CopyAnswer,
                last: bool,
            }
            let request: Request = read(request)?;
            write_json(out, &folder::copy_step(&request.answer, request.last))
        }
        b"cloud_move_new_workspace_machine" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                #[serde(default)]
                named: Option<String>,
                by_person: bool,
                #[serde(default)]
                focused: Option<String>,
            }
            let request: Request = read(request)?;
            write_json(
                out,
                &folder::new_workspace_machine(
                    request.named.as_deref(),
                    request.by_person,
                    request.focused.as_deref(),
                ),
            )
        }
        // The ledgers, as stored in the app's defaults.
        b"cloud_move_retries" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                #[serde(default)]
                stored: Option<String>,
                #[serde(default)]
                tab: String,
                /// Set (or clear, with none) `tab`'s retry; else read the ledger.
                #[serde(default)]
                set: bool,
                #[serde(default)]
                retry: Option<ledger::Retry>,
            }
            let request: Request = read(request)?;
            if request.set {
                match ledger::set_retry(request.stored.as_deref(), &request.tab, request.retry) {
                    Some(value) => write_obj!(out, { "changed" => true, "stored" => value }),
                    None => write_obj!(out, { "changed" => false }),
                }
            } else {
                write_obj!(out, { "retries" => ledger::retries(request.stored.as_deref()) })
            }
        }
        // RFD 0211: whether anything may come back into a folder here (Bring Back Local hides when
        // not). The files are cmux-tui's (`cmux link project sync-back|read-only`, the policy).
        b"cloud_move_sync_back" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                state_dir: Option<std::path::PathBuf>,
                folder: std::path::PathBuf,
            }
            let request: Request = read(request)?;
            let state = request.state_dir.as_deref();
            let text = |name: &str| {
                state
                    .and_then(|state| std::fs::read_to_string(state.join(name)).ok())
                    .unwrap_or_default()
            };
            let policy_path = match std::env::var_os(sync_back::POLICY_ENV) {
                Some(path) if !path.is_empty() => Some(std::path::PathBuf::from(path)),
                _ => state.map(|state| state.join(sync_back::POLICY_FILE)),
            };
            let policy: Option<Value> = policy_path
                .and_then(|path| std::fs::read(path).ok())
                .and_then(|bytes| serde_json::from_slice(&bytes).ok());
            let folder = std::fs::canonicalize(&request.folder).unwrap_or(request.folder);
            let off = text(sync_back::SYNC_BACK_OFF_LIST);
            let read_only = text(sync_back::READ_ONLY_LIST);
            write_json(out, &sync_back::answer(policy.as_ref(), &off, &read_only, &folder))
        }
        // RFD 0206 option 3: a folder's promotion row (its line and action), from what the app read
        // of the seed record and the machine's partial note; this side checks the disk.
        b"cloud_move_promote_row" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                local: std::path::PathBuf,
                #[serde(default)]
                record: bool,
                #[serde(default)]
                partial_reason: Option<String>,
                #[serde(default)]
                promoted: bool,
                #[serde(default)]
                missing: Option<u64>,
            }
            let request: Request = read(request)?;
            let facts = promote::Facts {
                record: request.record,
                local_exists: request.local.exists(),
                partial_reason: request.partial_reason,
                promoted: request.promoted,
                partial_file: request.local.join(promote::PARTIAL_FILE).exists(),
                missing: request.missing,
            };
            write_json(out, &promote::row(&facts))
        }
        // Where a promoted folder comes back (a new folder, never over what is there).
        b"cloud_move_promote_target" => {
            #[derive(Deserialize)]
            struct Request {
                folder: std::path::PathBuf,
            }
            let request: Request = read(request)?;
            write_obj!(out, { "target" => promote::target(&request.folder, |path| path.exists()) })
        }
        b"cloud_move_moved_chats" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                #[serde(flatten)]
                ledgers: ledger::MovedChats,
                action: String,
                #[serde(default)]
                host: String,
                #[serde(default)]
                session: String,
                #[serde(default)]
                remote_chat: Option<String>,
                #[serde(default)]
                harness: Option<String>,
                #[serde(default)]
                entry: Option<ledger::Moved>,
            }
            let request: Request = read(request)?;
            let ledgers = &request.ledgers;
            match (request.action.as_str(), request.entry) {
                ("entry", _) => {
                    write_obj!(out, { "entry" => ledgers.entry(&request.host, &request.session) })
                }
                ("all", _) => write_obj!(out, { "entries" => ledgers.all() }),
                ("record", Some(entry)) => write_obj!(out, { "write" => ledgers.record(entry) }),
                ("copied", Some(entry)) => write_obj!(out, { "write" => ledgers.copied(entry) }),
                ("started", _) => {
                    let (started, write) = ledgers.started(
                        &request.host,
                        &request.session,
                        request.remote_chat.as_deref(),
                        request.harness.as_deref(),
                    );
                    write_obj!(out, { "started" => started, "write" => write })
                }
                ("forget", _) => {
                    write_obj!(out, { "write" => ledgers.forget(&request.host, &request.session) })
                }
                _ => Err(ERR_INVALID),
            }
        }
        b"cloud_move_grants" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                #[serde(default)]
                stored: Option<String>,
                action: String,
                #[serde(default, rename = "userID")]
                user_id: Option<String>,
                #[serde(default, rename = "teamID")]
                team_id: Option<String>,
                #[serde(default)]
                cloud_origin: String,
                #[serde(default)]
                folder: String,
                #[serde(default)]
                always: bool,
                #[serde(default)]
                grants: Vec<ledger::Grant>,
            }
            let request: Request = read(request)?;
            let scope = ledger::Scope::new(
                request.user_id.as_deref(),
                request.team_id.as_deref(),
                &request.cloud_origin,
            );
            let stored = request.stored.as_deref();
            match request.action.as_str() {
                "scope" => write_obj!(out, { "valid" => scope.is_some() }),
                "contains" => {
                    write_obj!(out, { "granted" => ledger::granted(stored, scope.as_ref(), &request.folder) })
                }
                "remember" => write_obj!(out, {
                    "stored" => ledger::remember(stored, scope.as_ref(), &request.folder, request.always),
                }),
                "list" => write_obj!(out, { "grants" => ledger::grants(stored) }),
                "store" => write_obj!(out, { "stored" => ledger::store_grants(request.grants) }),
                _ => Err(ERR_INVALID),
            }
        }
        // A seed's progress lines.
        b"cloud_move_seed_read" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                /// The reader's memory; none parses the line alone.
                #[serde(default)]
                reader: Option<seed::Reader>,
                line: String,
                #[serde(default)]
                now_ms: f64,
            }
            let request: Request = read(request)?;
            match request.reader {
                Some(mut reader) => {
                    let progress = reader.read(&request.line, request.now_ms);
                    write_obj!(out, { "progress" => progress, "reader" => reader })
                }
                None => write_obj!(out, { "progress" => seed::parse(&request.line) }),
            }
        }
        // The chat's machine pick.
        b"cloud_move_task_kind" => {
            #[derive(Deserialize)]
            struct Request {
                #[serde(default)]
                text: Option<String>,
            }
            let request: Request = read(request)?;
            write_obj!(out, { "kind" => autosize::task_kind(request.text.as_deref()) })
        }
        b"cloud_move_autosize_body" => {
            let request: autosize::Autosize = read(request)?;
            write_obj!(out, { "body" => request.body() })
        }
        b"cloud_move_work_pick_remote" => {
            #[derive(Deserialize)]
            struct Request {
                upstream: String,
            }
            let request: Request = read(request)?;
            write_obj!(out, { "name" => autosize::remote_name(&request.upstream) })
        }
        b"cloud_move_work_pick" => {
            let facts: autosize::Facts = read(request)?;
            write_json(out, &autosize::work_pick(&facts))
        }
        // The waits' rules.
        b"cloud_move_deadlines" => write_json(out, &wait::DEADLINES),
        b"cloud_move_settle" => {
            // One machine's transient states for every caller that needs it running (ask-259986a6c4).
            let mut look: settle::SettleLook = read(request)?;
            look.killed |= settle::killed(std::env::var(settle::KILL_SWITCH).ok().as_deref());
            let act = settle::settle(look);
            let mut answer = to_value(act)?;
            if let Value::Object(fields) = &mut answer {
                fields.insert("waking".to_owned(), Value::Bool(act.waking()));
            }
            write_json(out, &answer)
        }
        b"cloud_move_link_look" => {
            let look: wait::LinkLook = read(request)?;
            let (done, cleared) = wait::link_look(look);
            write_obj!(out, { "cleared" => cleared, "done" => done })
        }
        b"cloud_move_start_redial" => {
            let look: wait::RedialLook = read(request)?;
            write_obj!(out, { "redial" => wait::start_redial(look) })
        }
        b"cloud_move_rereads_record" => {
            let look: wait::RecordLook = read(request)?;
            write_obj!(out, { "rereads" => wait::rereads_record(look) })
        }
        b"cloud_move_relinked" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                #[serde(default)]
                before: Option<String>,
                #[serde(default)]
                now: Option<String>,
                #[serde(default)]
                refused_counts: bool,
            }
            let request: Request = read(request)?;
            write_obj!(out, {
                "relinked" => wait::relinked(
                    request.before.as_deref(),
                    request.now.as_deref(),
                    request.refused_counts,
                ),
            })
        }
        b"cloud_move_link_dropped" => {
            let failure: wait::StartFailure = read(request)?;
            write_obj!(out, { "dropped" => wait::link_dropped(&failure) })
        }
        b"cloud_move_restart_pauses" => {
            let failure: wait::StartFailure = read(request)?;
            write_obj!(out, { "pausesMs" => wait::restart_pauses_ms(&failure) })
        }
        b"cloud_move_link_stale" => {
            let failure: wait::StartFailure = read(request)?;
            write_obj!(out, { "stale" => wait::link_stale(&failure) })
        }
        b"cloud_move_outdated_refusal" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                ok: bool,
                #[serde(default)]
                error_code: Option<String>,
                #[serde(default)]
                side: Option<String>,
            }
            let request: Request = read(request)?;
            write_obj!(out, {
                "updates" => wait::updates_before_copying_again(
                    request.ok,
                    request.error_code.as_deref(),
                    request.side.as_deref(),
                ),
            })
        }
        b"cloud_move_runs" => {
            #[derive(Deserialize)]
            struct Request {
                #[serde(default)]
                kept: Vec<wait::KeptRun>,
                keeping: usize,
            }
            let request: Request = read(request)?;
            write_obj!(out, { "drop" => wait::runs_to_drop(&request.kept, request.keeping) })
        }
        b"cloud_move_run_reusable" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                age_ms: u64,
            }
            let request: Request = read(request)?;
            write_obj!(out, { "reusable" => wait::run_reusable(request.age_ms) })
        }
        // Move to…: where a started chat can go.
        b"cloud_move_targets" => {
            let chat: targets::Chat = read(request)?;
            write_obj!(out, { "targets" => targets::targets(&chat) })
        }
        // Move to… an SSH machine: the `acpmux session move` call, then what its answer means.
        b"cloud_move_ssh_move" => {
            let request: targets::SshMove = read(request)?;
            match targets::ssh_move(&request) {
                Ok(call) => write_obj!(out, { "call" => call }),
                Err(refusal) => write_obj!(out, { "refusal" => refusal }),
            }
        }
        b"cloud_move_ssh_move_outcome" => {
            #[derive(Deserialize)]
            struct Request {
                #[serde(default)]
                stdout: String,
                #[serde(default)]
                stderr: String,
                status: i32,
            }
            let request: Request = read(request)?;
            write_json(
                out,
                &targets::ssh_move_result(&request.stdout, &request.stderr, request.status),
            )
        }
        // What the move means for the tab: the session it opens, the one question, or the failure.
        b"cloud_move_ssh_move_run" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                #[serde(default)]
                stdout: String,
                #[serde(default)]
                stderr: String,
                status: i32,
                #[serde(default)]
                moved: String,
                destination: String,
                #[serde(default)]
                dry_run: bool,
            }
            let request: Request = read(request)?;
            let result = targets::ssh_move_result(&request.stdout, &request.stderr, request.status);
            write_json(
                out,
                &targets::ssh_move_run(
                    &request.moved,
                    &request.destination,
                    request.dry_run,
                    &result,
                ),
            )
        }
        b"cloud_move_list_current" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                #[serde(default)]
                loaded_ago_ms: Option<u64>,
                #[serde(default)]
                loaded_for: Option<Vec<Option<String>>>,
                #[serde(default)]
                account: Vec<Option<String>>,
                within_ms: u64,
            }
            let request: Request = read(request)?;
            let current = wait::list_current(
                request.loaded_ago_ms,
                request.loaded_for.as_deref(),
                &request.account,
                request.within_ms,
            );
            write_obj!(out, { "current" => current })
        }
        // The start's own words.
        b"cloud_move_starts_as_person" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                by_person: bool,
                delegated: bool,
            }
            let request: Request = read(request)?;
            write_obj!(out, {
                "person" => wait::starts_as_person(request.by_person, request.delegated),
            })
        }
        b"cloud_move_copies_through_store" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                #[serde(flatten)]
                account: Account,
                production_auth: bool,
            }
            let request: Request = read(request)?;
            write_obj!(out, {
                "store" => wait::copies_through_store(&request.account.account, request.production_auth),
            })
        }
        b"cloud_move_shell_quoted" => {
            #[derive(Deserialize)]
            struct Request {
                text: String,
            }
            let request: Request = read(request)?;
            write_obj!(out, { "word" => wait::shell_quoted(&request.text) })
        }
        b"cloud_move_plan_request" => {
            let facts: wait::PlanFacts = read(request)?;
            write_obj!(out, { "request" => wait::plan_request(&facts) })
        }
        _ => place_ops::respond_into(operation, request, out),
    }
}
