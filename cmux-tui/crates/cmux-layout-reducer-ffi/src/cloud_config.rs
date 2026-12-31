//! `cmux-cloud-config` over the JSON channel: which Cloud the app talks to
//! (`cloud_config_*`), the auth rules around its Keychain I/O (`cloud_auth_*`),
//! the install identity's rules (`cloud_identity_*`) and the VM agent-key mint
//! (`cloud_vm_agent_key_*`). The app reads its bundle,
//! environment, files and the Keychain, sends the facts and acts on the answer;
//! it does the HTTP call itself.

use std::collections::BTreeMap;

use cmux_cloud_config::{agent_key, auth, config, identity, install_key_slots};
use serde::Deserialize;
use serde_json::{Map, Value, json};

use crate::ERR_INVALID;

/// Whether `operation` is one of this module's.
pub(crate) fn handles(operation: &[u8]) -> bool {
    [&b"cloud_config_"[..], b"cloud_auth_", b"cloud_identity_", b"cloud_vm_agent_key_"]
        .iter()
        .any(|prefix| operation.starts_with(prefix))
}

fn read<'a, T: Deserialize<'a>>(request: &'a [u8]) -> Result<T, i32> {
    serde_json::from_slice(request).map_err(|_| ERR_INVALID)
}

pub(crate) fn respond(operation: &[u8], request: &[u8]) -> Result<Vec<u8>, i32> {
    let answer = match operation {
        b"cloud_auth_capture_next" => {
            let request: cmux_cloud_config::capture_auth::Request = read(request)?;
            json!(cmux_cloud_config::capture_auth::next(&request))
        }
        // The shared session store's next state and effects (Team-signed production builds).
        b"cloud_auth_shared_session_next" => {
            let request: cmux_cloud_config::shared_session_store::Request = read(request)?;
            json!(cmux_cloud_config::shared_session_store::next(&request))
        }
        // The build's Cloud from the runtime selection, with its token store's names.
        b"cloud_config_from_selection" => {
            let inputs: config::Inputs = read(request)?;
            json!(config::from_selection(&inputs))
        }
        // The token store names of a configuration made without a selection (the placeholder).
        b"cloud_config_storage_names" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                bundle_id: Option<String>,
            }
            let request: Request = read(request)?;
            json!(config::storage_names(request.bundle_id.as_deref(), None))
        }
        b"cloud_config_sign_in_url" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                auth_web_origin: String,
                callback_scheme: String,
                state: Option<String>,
            }
            let request: Request = read(request)?;
            json!({ "url": config::sign_in_url(&request.auth_web_origin, &request.callback_scheme, request.state.as_deref()) })
        }
        // What the sign-in screens say they sign in to: the configuration's backend, named.
        b"cloud_config_backend_label" => {
            #[derive(Deserialize)]
            struct Request {
                backend: config::Backend,
            }
            let request: Request = read(request)?;
            json!(config::backend_label(&request.backend))
        }
        // Sign-in with no callback (`cli_sign_in`): each request the app sends, and what each answer means.
        b"cloud_auth_cli_sign_in_start" => {
            let project: cmux_cloud_config::cli_sign_in::Project = read(request)?;
            json!({
                "call": cmux_cloud_config::cli_sign_in::start_request(&project),
                "pollIntervalMs": cmux_cloud_config::cli_sign_in::POLL_INTERVAL_MS,
            })
        }
        b"cloud_auth_cli_sign_in_read_start" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                status: u16,
                body: String,
                auth_web_origin: String,
            }
            let request: Request = read(request)?;
            json!(cmux_cloud_config::cli_sign_in::read_start(
                request.status,
                &request.body,
                &request.auth_web_origin
            ))
        }
        b"cloud_auth_cli_sign_in_poll" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                project: cmux_cloud_config::cli_sign_in::Project,
                polling_code: String,
            }
            let request: Request = read(request)?;
            json!({ "call": cmux_cloud_config::cli_sign_in::poll_request(&request.project, &request.polling_code) })
        }
        b"cloud_auth_cli_sign_in_read_poll" => {
            #[derive(Deserialize)]
            struct Request {
                status: u16,
                body: String,
            }
            let request: Request = read(request)?;
            json!(cmux_cloud_config::cli_sign_in::read_poll(request.status, &request.body))
        }
        b"cloud_auth_cli_sign_in_token" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                project: cmux_cloud_config::cli_sign_in::Project,
                refresh_token: String,
            }
            let request: Request = read(request)?;
            json!({ "call": cmux_cloud_config::cli_sign_in::token_request(&request.project, &request.refresh_token) })
        }
        b"cloud_auth_cli_sign_in_read_token" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                status: u16,
                body: String,
                refresh_token: String,
            }
            let request: Request = read(request)?;
            json!(cmux_cloud_config::cli_sign_in::read_token(
                request.status,
                &request.body,
                &request.refresh_token
            ))
        }
        // The install token's owner: use the held token, renew it beside, wait on the mint, or name the stall.
        b"cloud_auth_install_token_lease" => {
            let facts: cmux_cloud_config::signin::LeaseFacts = read(request)?;
            json!(cmux_cloud_config::signin::lease(&facts))
        }
        // How a launch signs in, and which files its account pick reads.
        b"cloud_auth_launch_sign_in" => {
            #[derive(Deserialize)]
            struct Request {
                build: auth::Build,
                environment: BTreeMap<String, String>,
                home: String,
            }
            let request: Request = read(request)?;
            let sign_in = auth::launch_sign_in(&request.build, &request.environment);
            let paths = if sign_in.auto_login {
                auth::credential_paths(&request.environment, &request.home)
            } else {
                Vec::new()
            };
            json!({ "signIn": sign_in, "paths": paths })
        }
        // The account the launch signs in, from the files the app read.
        b"cloud_auth_launch_login" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                sign_in: auth::LaunchSignIn,
                reads: Option<auth::Reads>,
            }
            let request: Request = read(request)?;
            let decision = request.reads.as_ref().map(auth::decide);
            json!(auth::launch_login(&request.sign_in, decision.as_ref()))
        }
        b"cloud_auth_sign_in_window" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                window: auth::SignInWindow,
                default_browser: Option<String>,
            }
            let request: Request = read(request)?;
            json!({ "opensDefaultBrowser": auth::opens_default_browser(request.window, request.default_browser.as_deref()) })
        }
        // Where a sign-in opens: cmux's in-app tab (when the app can open one), the popup or the default browser.
        b"cloud_auth_sign_in_place" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                window: auth::SignInWindow,
                default_browser: Option<String>,
                #[serde(default)]
                in_app: bool,
            }
            let request: Request = read(request)?;
            json!({ "place": auth::sign_in_place(request.window, request.default_browser.as_deref(), request.in_app) })
        }
        // Whether a browser page is cmux's own hosted sign-in: no browser import card offers itself there.
        b"cloud_auth_own_page" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                url: String,
                auth_web_origin: String,
            }
            let request: Request = read(request)?;
            json!({ "own": auth::is_own_auth_page(&request.url, &request.auth_web_origin) })
        }
        b"cloud_auth_creation_scope" => {
            #[derive(Deserialize)]
            struct Request {
                previous: Vec<Option<String>>,
                current: Vec<Option<String>>,
            }
            let request: Request = read(request)?;
            json!({ "survives": auth::creation_survives_scope_change(&request.previous, &request.current) })
        }
        b"cloud_auth_seat_facts" => {
            let inputs: auth::SeatInputs = read(request)?;
            json!(auth::seat_facts(&inputs))
        }
        b"cloud_auth_invite_answer" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                error: Option<String>,
                first_failure_already_member: Option<bool>,
            }
            let request: Request = read(request)?;
            json!({ "answer": auth::invite_answer(request.error.as_deref(), request.first_failure_already_member) })
        }
        // The teams a chat can be shared with (`identity::share_teams`) and, with `requested`, whether
        // a team share token may be minted for it (`identity::share_team_allowed`): `{teams, allowed}`.
        b"cloud_identity_share_teams" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                signed_in: bool,
                #[serde(default)]
                rows: Vec<identity::TeamRow>,
                #[serde(default)]
                requested: Option<String>,
                #[serde(default)]
                active_stack_team: Option<String>,
                #[serde(default)]
                managed_stack_team: Option<String>,
                stack_project_id: String,
            }
            let request: Request = read(request)?;
            let managed = request.managed_stack_team.as_deref();
            json!({
                "teams": identity::share_teams(request.signed_in, &request.rows, managed, &request.stack_project_id),
                "allowed": request.requested.as_deref().map(|team| identity::share_team_allowed(
                    team,
                    request.signed_in,
                    &request.rows,
                    request.active_stack_team.as_deref(),
                    managed,
                    &request.stack_project_id,
                )),
            })
        }
        b"cloud_identity_mint_team" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                requested: Option<String>,
                active_stack_team: Option<String>,
                managed_stack_team: Option<String>,
                stack_project_id: String,
            }
            let request: Request = read(request)?;
            match identity::mint_team(
                request.requested.as_deref(),
                request.active_stack_team.as_deref(),
                request.managed_stack_team.as_deref(),
                &request.stack_project_id,
            ) {
                Ok(team) => json!({ "team": team }),
                Err(refusal) => json!({ "refusal": refusal }),
            }
        }
        // The backend ids of an account and its active team (`identity::worker_user_id`,
        // `personal_team_id`, `team_header`): `{workerUser, personalTeam, teamHeader}`, each null
        // when its input (`stackUser`, `team`) is absent. The app hashes no id itself.
        b"cloud_identity_team_ids" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                project: String,
                #[serde(default)]
                stack_user: Option<String>,
                #[serde(default)]
                team: Option<String>,
            }
            let request: Request = read(request)?;
            let user = request.stack_user.as_deref();
            json!({
                "workerUser": user.map(|user| identity::worker_user_id(&request.project, user)),
                "personalTeam": user.map(|user| identity::personal_team_id(&request.project, user)),
                "teamHeader": request.team.as_deref().map(|team| identity::team_header(&request.project, team)),
            })
        }
        // `{user, expiresAt, team}`, each null when absent: `team` is the backend team an
        // install token names, the one `cmux auth token` mints for with no asked or active team.
        b"cloud_identity_token" => {
            #[derive(Deserialize)]
            struct Request {
                token: String,
            }
            let request: Request = read(request)?;
            json!(identity::claims(&request.token))
        }
        b"cloud_identity_check" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                #[serde(default)]
                team: Option<String>,
                #[serde(default)]
                refusal_code: Option<String>,
            }
            let request: Request = read(request)?;
            json!({
                "isTeam": request.team.as_deref().map(identity::is_team),
                "transient": request.refusal_code.as_deref().map(identity::is_transient),
            })
        }
        // The device hub identity's items (`device_identity_slots`): `{accounts, current}` from
        // the accounts the Keychain listed, and `replacement`, the generation a new identity goes
        // in from the statuses of the deletes a renewal made (none made: generation 1).
        b"cloud_identity_device_slots" => {
            use cmux_cloud_config::device_identity_slots as slots;
            #[derive(Deserialize)]
            struct Request {
                #[serde(default)]
                accounts: Vec<String>,
                #[serde(default)]
                deletes: Vec<slots::Delete>,
            }
            let request: Request = read(request)?;
            let mut answer = json!(slots::slots(&request.accounts));
            answer["replacement"] = json!(slots::replacement(&request.deletes));
            answer
        }
        // The hub's records as physical devices (`device_list`): `{thisDevice, others}` from this
        // device and every record, so a Mac's other builds and stale records list once, or not at all.
        b"cloud_identity_device_list" => {
            use cmux_cloud_config::device_list;
            #[derive(Deserialize)]
            struct Request {
                this: device_list::This,
                #[serde(default)]
                devices: Vec<device_list::Device>,
            }
            let request: Request = read(request)?;
            json!(device_list::listing(&request.this, &request.devices))
        }
        // What Your Devices says while it lists nothing (`device_list::discovery`): "none" only after
        // a device-list read succeeded, else finding or the reason it failed.
        b"cloud_identity_device_discovery" => {
            let request: cmux_cloud_config::device_list::DiscoveryInput = read(request)?;
            json!(cmux_cloud_config::device_list::discovery(&request))
        }
        // Screen Sharing's machine picker (`screen_picker`): `[{id, name, symbol, state, opens, fix}]`
        // from the machines the hub lists, so the menu says why a machine cannot be viewed.
        b"cloud_identity_screen_picker" => {
            use cmux_cloud_config::screen_picker;
            #[derive(Deserialize)]
            struct Request {
                #[serde(default)]
                machines: Vec<screen_picker::Machine>,
            }
            let request: Request = read(request)?;
            json!(screen_picker::rows(&request.machines))
        }
        // The install token mint and revoke (`install_auth`): `{state, event, now_ms}` in,
        // `{state, effect}` out; the app performs the effect and sends what it got back.
        b"cloud_identity_install_auth_step" => {
            #[derive(Deserialize)]
            struct Request {
                #[serde(default)]
                state: Option<cmux_cloud_config::install_auth::State>,
                event: cmux_cloud_config::install_auth::Event,
                now_ms: f64,
            }
            let request: Request = read(request)?;
            let (state, effect) =
                cmux_cloud_config::install_auth::step(request.state, request.event, request.now_ms);
            json!({ "state": state, "effect": effect })
        }
        b"cloud_identity_install_key" => {
            #[derive(Deserialize)]
            struct Request {
                user: String,
            }
            let request: Request = read(request)?;
            json!({ "account": identity::install_key_account(&request.user) })
        }
        // The items of one install key (`install_key_slots`): `{slots, current, next}` from the
        // accounts the Keychain listed, and `replacement`, where a rotation puts the fresh key
        // from the statuses of the deletes it made (null: none stayed, make no key now).
        b"cloud_identity_install_key_slots" => {
            #[derive(Deserialize)]
            struct Request {
                account: String,
                #[serde(default)]
                accounts: Vec<String>,
                #[serde(default)]
                deletes: Vec<install_key_slots::Delete>,
            }
            let request: Request = read(request)?;
            let mut answer = json!(install_key_slots::slots(&request.account, &request.accounts));
            answer["replacement"] =
                json!(install_key_slots::replacement(&request.account, &request.deletes));
            answer
        }
        b"cloud_identity_share_origin" => {
            #[derive(Default, Deserialize)]
            #[serde(default)]
            struct Request {
                url: Option<String>,
                folders: Vec<String>,
            }
            let request: Request = read(request)?;
            json!({
                "origin": request.url.as_deref().and_then(identity::share_origin),
                "folderApis": request.folders.iter().filter_map(|f| identity::share_folder_api(f)).collect::<Vec<_>>(),
            })
        }
        b"cloud_auth_launch_keys" => {
            #[derive(Deserialize)]
            struct Request {
                environment: BTreeMap<String, String>,
            }
            let request: Request = read(request)?;
            json!({ "keys": auth::launch_keys(&request.environment) })
        }
        b"cloud_auth_environment" => {
            #[derive(Deserialize)]
            struct Request {
                process: BTreeMap<String, String>,
                launch: BTreeMap<String, String>,
            }
            let request: Request = read(request)?;
            json!({ "environment": auth::auth_environment(&request.process, &request.launch) })
        }
        b"cloud_auth_credential_paths" => {
            #[derive(Deserialize)]
            struct Request {
                environment: BTreeMap<String, String>,
                home: String,
            }
            let request: Request = read(request)?;
            json!({ "paths": auth::credential_paths(&request.environment, &request.home) })
        }
        b"cloud_auth_credentials" => {
            let reads: auth::Reads = read(request)?;
            json!(auth::decide(&reads))
        }
        b"cloud_auth_mask" => {
            #[derive(Deserialize)]
            struct Request {
                email: String,
            }
            let request: Request = read(request)?;
            json!({ "masked": auth::mask(&request.email) })
        }
        b"cloud_auth_team" => {
            #[derive(Deserialize)]
            struct Request {
                requested: Option<String>,
                resolved: Option<String>,
                #[serde(default)]
                available: Vec<String>,
                managed: Option<String>,
            }
            let request: Request = read(request)?;
            let active = auth::allowed_team_id(
                request.resolved.as_deref(),
                &request.available,
                request.managed.as_deref(),
            );
            let refusal = auth::team_refusal(
                request.requested.as_deref(),
                active.as_deref(),
                request.managed.as_deref(),
            );
            // The account's teams this device may use: only the managed one on a managed device.
            let allowed: Vec<&String> = request
                .available
                .iter()
                .filter(|id| request.managed.as_ref().is_none_or(|managed| managed == *id))
                .collect();
            json!({ "active": active, "refusal": refusal, "allowed": allowed })
        }
        // The account's teams as every team list shows them: whose each is, its plan, the active one.
        b"cloud_auth_team_rows" => {
            #[derive(Deserialize)]
            struct Request {
                #[serde(default)]
                teams: Vec<auth::TeamFacts>,
                active: Option<String>,
                /// The signed-in account's email: its sign-in service default team shows as Personal.
                #[serde(default, rename = "ownEmail")]
                own_email: Option<String>,
            }
            let request: Request = read(request)?;
            let rows = auth::team_rows(
                &request.teams,
                request.active.as_deref(),
                request.own_email.as_deref(),
            );
            json!({ "rows": rows })
        }
        b"cloud_vm_agent_key_request" => {
            #[derive(Deserialize)]
            struct Request {
                backend: config::Backend,
                #[serde(default)]
                params: Map<String, Value>,
            }
            let request: Request = read(request)?;
            match agent_key::request(&request.backend, &request.params) {
                Ok(request) => json!({ "request": request }),
                Err(refusal) => json!({ "refusal": refusal }),
            }
        }
        b"cloud_vm_agent_key_answer" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                status: u16,
                #[serde(default)]
                body: String,
                base_url: String,
                team_id: String,
            }
            let request: Request = read(request)?;
            match agent_key::answer(
                request.status,
                request.body.as_bytes(),
                &request.base_url,
                &request.team_id,
            ) {
                Ok(fields) => json!({ "result": fields }),
                Err(refusal) => json!({ "refusal": refusal }),
            }
        }
        _ => return Err(ERR_INVALID),
    };
    serde_json::to_vec(&answer).map_err(|_| ERR_INVALID)
}
