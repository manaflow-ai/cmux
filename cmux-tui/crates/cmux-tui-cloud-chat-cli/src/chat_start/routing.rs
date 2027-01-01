use super::*;

/// Where target `on` runs a chat (module docs). A device is checked by the SDK's
/// [`cmux::resolve_chat_target`] against the catalog read now; a name that names exactly one
/// device is read as its id, and the id is what the check sees.
pub(crate) fn route<C, S, L, P>(on: Option<&str>, reads: Reads<C, S, L, P>) -> Result<Route, Value>
where
    C: FnOnce() -> Result<Value, Value>,
    S: FnOnce() -> Result<bool, Value>,
    L: FnOnce() -> Result<Value, Value>,
    P: FnOnce() -> Result<Value, String>,
{
    let Some(on) = on else { return Ok(Route::Here) };
    if on == "here" {
        return Ok(Route::Here);
    }
    // `cloud` is cmux Cloud's choice of place, never a question (module docs); `vm` is my VM.
    if on == "cloud" || on == "vm" {
        if let Err(refusal) = cmux::resolve_chat_target("cloud", &Value::Null, (reads.signed_in)()?)
        {
            return Err(refused(&refusal));
        }
        let listed = (reads.cloud_machines)()?;
        let auto_cloud = crate::host::acpmux_auto_cloud_on();
        return if on == "cloud" { cloud_vm(&listed, auto_cloud) } else { my_vm(&listed) }
            .map(Route::Cloud);
    }
    if let Some(vm) = on.strip_prefix("vm:") {
        if vm == "new" {
            return Ok(Route::Cloud(Machine::New));
        }
        // `vm:new:NAME`: the VM with that name, made when none has it (`cloud start-chat --name`).
        if let Some(name) = vm.strip_prefix("new:") {
            let name = name.trim();
            if name.is_empty() {
                return Err(refusal(
                    "chat_target.unknown_vm",
                    "--on vm:new: needs a name".to_owned(),
                    "use --on vm:new, or --on vm:new:NAME",
                    json!({}),
                ));
            }
            return Ok(Route::Cloud(Machine::Named(name.to_owned())));
        }
        let vm = crate::vm_words::bare_id(vm);
        let listed = (reads.cloud_machines)()?;
        // Signed out, the app lists no VMs: say to sign in, not that the VM is unknown.
        if listed.pointer("/account/signed_in") == Some(&Value::Bool(false)) {
            return Err(refused(&ChatTargetRefusal::SignedOut));
        }
        // Not loaded yet, the app lists no VMs: say to retry, not that the VM is unknown.
        if let Some(error) = not_loaded(&listed) {
            return Err(error);
        }
        return existing_vm(vm, Some(vm), &listed).map(Route::Cloud).map_err(|found| {
            refusal(
                "chat_target.unknown_vm",
                format!("no one VM of yours has the id or name {vm}"),
                LIST_VMS,
                json!({"vm": vm, "matches": found}),
            )
        });
    }
    let catalog = (reads.catalog)()?;
    match device_route(on, &catalog, reads.signed_in, reads.cloud_machines) {
        // The catalog has no route there: the acpmux peer of that name, if there is one.
        Err(refusal) if peer_may_answer(&refusal) => peer_route(on, (reads.peers)(), refusal),
        answer => answer,
    }
}

/// The catalog refusals a peer of the same name answers instead: no catalog device has that id or
/// name, or the one it names has no route of its own. A refusal of the device itself (not
/// permitted, not running, two of that name, signed out) stands: the selector named that device.
pub(crate) fn peer_may_answer(refusal: &Value) -> bool {
    matches!(
        refusal.get("code").and_then(Value::as_str),
        Some("chat_target.unknown_device" | "chat_target.no_route")
    )
}

/// Peer `on` of the `_acpmux/peers` answer `peers`, by its exact name, as the composer's
/// Environment picker lists it (`AgentChatPeer`): a connected one is the route, one not connected
/// is refused (retryable) with its state. A machine only the mesh hub reaches (`via: hub`) is no
/// peer a chat can start on. No such peer, or no answer, leaves `fallback`, the catalog's refusal.
pub(crate) fn peer_route(
    on: &str,
    peers: Result<Value, String>,
    mut fallback: Value,
) -> Result<Route, Value> {
    let listed = match peers {
        Ok(listed) => listed,
        Err(error) => {
            if let Some(details) = fallback.get_mut("details").and_then(Value::as_object_mut) {
                details.insert("peers_unread".to_owned(), json!(error));
            }
            return Err(fallback);
        }
    };
    let rows = listed.get("peers").and_then(Value::as_array).map_or(&[][..], Vec::as_slice);
    let Some(peer) = rows.iter().find(|row| on != "local" && row.get_str("name") == Some(on))
    else {
        return Err(fallback);
    };
    if peer.get_str("via") == Some("hub") {
        return Err(refusal(
            "chat_target.no_route",
            format!("{on} is reached only through the hub, and the CLI cannot start a chat there"),
            "open a workspace on it in the cmux app and start the chat there",
            json!({"device": on, "origin": "hub"}),
        ));
    }
    let state = peer.get_str("state").filter(|state| !state.is_empty());
    let ready = match state {
        Some(state) => state == "connected",
        None => peer.get("connected") != Some(&Value::Bool(false)),
    };
    if !ready {
        let status = state.unwrap_or("offline").to_owned();
        return Err(retryable(refused(&ChatTargetRefusal::Unavailable {
            id: on.to_owned(),
            status,
        })));
    }
    Ok(Route::Peer(on.to_owned()))
}

/// Where catalog device `on` runs a chat: this Mac, or a Cloud VM; refused otherwise.
pub(crate) fn device_route<S, L>(
    on: &str,
    catalog: &Value,
    signed_in: S,
    cloud_machines: L,
) -> Result<Route, Value>
where
    S: FnOnce() -> Result<bool, Value>,
    L: FnOnce() -> Result<Value, Value>,
{
    let id = device_id(on, catalog)?;
    let record =
        machines(catalog).iter().find(|machine| machine.get_str("id") == Some(id.as_str()));
    let origin = record.and_then(|machine| machine.get_str("origin")).unwrap_or("local");
    let signed_in = origin == "cloud" && signed_in()?;
    match cmux::resolve_chat_target(&id, catalog, signed_in) {
        Err(refusal) => Err(refused(&refusal)),
        Ok(ChatTarget::Cloud) => Ok(Route::Cloud(Machine::New)),
        Ok(ChatTarget::Device { local: true, .. }) => Ok(Route::Here),
        Ok(ChatTarget::Device { id, local: false }) => match (origin, record) {
            ("cloud", Some(machine)) => {
                let listed = cloud_machines()?;
                // Not loaded yet, the app lists no VMs: say to retry, as `vm` and `vm:NAME` do.
                if let Some(error) = not_loaded(&listed) {
                    return Err(error);
                }
                existing_vm(&id, machine.get_str("name"), &listed).map(Route::Cloud).map_err(
                    |found| {
                        refusal(
                            "chat_target.unavailable",
                            format!("device {id} is a Cloud VM the app does not list as one VM"),
                            LIST_VMS,
                            json!({"device": id, "matches": found}),
                        )
                    },
                )
            }
            _ => Err(refusal(
                "chat_target.no_route",
                format!(
                    "device {id} ({origin}) runs agent chats, but the CLI starts them only here, \
                     on a Cloud VM or on a machine New Agent Chat lists, and none of those is {on}"
                ),
                "open a workspace on it in the cmux app and start the chat there",
                json!({"device": id, "origin": origin}),
            )),
        },
    }
}

/// A retryable refusal when the app has not loaded its VM list yet (`loaded: false`).
pub(crate) fn not_loaded(listed: &Value) -> Option<Value> {
    // A list with the app's `last_error` is as unread as an unloaded one (cloud_machines::Lookup).
    crate::host::cloud_machines_unread_why(listed).map(|why| {
        retryable(refusal(
            "chat_target.unavailable",
            format!("can't read your Cloud VMs yet: {why}"),
            "run this command again in a moment",
            json!({}),
        ))
    })
}

/// `error`, marked retryable.
pub(crate) fn retryable(mut error: Value) -> Value {
    if let Some(map) = error.as_object_mut() {
        map.insert("retryable".to_owned(), json!(true));
    }
    error
}

/// The app's existing Cloud VM with machine id `id`, else the one VM titled `name`, from its
/// `cloud list-machines` answer. Err: the ids that matched (none, or several).
pub(crate) fn existing_vm(
    id: &str,
    name: Option<&str>,
    listed: &Value,
) -> Result<Machine, Vec<String>> {
    let rows = listed.get("machines").and_then(Value::as_array).map_or(&[][..], Vec::as_slice);
    if rows.iter().any(|row| row.get_str("machine_id") == Some(id)) {
        return Ok(Machine::Target(id.to_owned()));
    }
    let titled: Vec<String> = rows
        .iter()
        .filter(|row| name.is_some() && row.get_str("title") == name)
        .filter_map(|row| row.get_str("machine_id").map(str::to_owned))
        .collect();
    match titled.as_slice() {
        [machine] => Ok(Machine::Target(machine.clone())),
        _ => Err(titled),
    }
}

/// The id `selector` names: a catalog machine with that id, else the one machine with that name.
pub(crate) fn device_id(selector: &str, catalog: &Value) -> Result<String, Value> {
    let machines = machines(catalog);
    if machines.iter().any(|machine| machine.get_str("id") == Some(selector)) {
        return Ok(selector.to_owned());
    }
    let named: Vec<&str> = machines
        .iter()
        .filter(|machine| machine.get_str("name") == Some(selector))
        .filter_map(|machine| machine.get_str("id"))
        .collect();
    match named.as_slice() {
        [id] => Ok((*id).to_owned()),
        [] => Err(refused(&ChatTargetRefusal::UnknownDevice { id: selector.to_owned() })),
        ids => Err(refusal(
            "chat_target.ambiguous_device",
            format!("{} devices are named {selector}", ids.len()),
            &format!("give one id: {}", ids.join(", ")),
            json!({"name": selector, "ids": ids}),
        )),
    }
}

/// The SDK's refusal, with what to run next.
pub(crate) fn refused(refusal: &ChatTargetRefusal) -> Value {
    let next = match refusal {
        ChatTargetRefusal::SignedOut => "run `cmux login`, then this command again",
        _ => LIST_DEVICES,
    };
    self::refusal(refusal.code(), refusal.to_string(), next, json!({}))
}

/// A refusal whose message and `details.next` say what to run next.
pub(crate) fn refusal(code: &str, message: String, next: &str, mut details: Value) -> Value {
    if let Some(map) = details.as_object_mut() {
        map.insert("next".to_owned(), json!(next));
    }
    json!({"code": code, "message": format!("{message}; {next}"), "details": details,
           "retryable": false})
}

pub(crate) fn machines(catalog: &Value) -> &[Value] {
    cmux::catalog_machines(catalog)
}

/// `first` (the catalog's route, [`route_start`]), then a joined machine (joined.rs) when the
/// catalog knows no device by that name or has no CLI route to it. `joined:ID` names only a
/// joined machine and reads no catalog.
pub(crate) fn route_or_joined<F, H, R>(
    on: Option<&str>,
    first: F,
    sources: joined::Sources<H, R>,
) -> Result<Route, Value>
where
    F: FnOnce() -> Result<Route, Value>,
    H: FnOnce() -> Vec<Value>,
    R: FnOnce() -> Result<Vec<Value>, String>,
{
    if let Some(selector) = on.filter(|on| on.starts_with(joined::PREFIX)) {
        return joined::resolve(selector, sources)
            .unwrap_or_else(|| {
                Err(refused(&ChatTargetRefusal::UnknownDevice { id: selector.to_owned() }))
            })
            .map(Route::Joined);
    }
    let first = first();
    let (Some(selector), Err(error)) = (on, &first) else { return first };
    // No cmux session to read a catalog from (`daemon.unreachable`) is no answer about the
    // name: a machine `cmux device add` joined is still found through acpmux and the account,
    // which need no app (the line device add prints: `cmux chat --on NAME --prompt …`).
    let fallback = matches!(
        error.get("code").and_then(Value::as_str),
        Some("chat_target.unknown_device" | "chat_target.no_route" | "daemon.unreachable")
    );
    if !fallback {
        return first;
    }
    match joined::resolve(selector, sources) {
        Some(found) => found.map(Route::Joined),
        None => first,
    }
}

pub(crate) fn run(global: &GlobalArgs, mut start: Start) -> i32 {
    if let Err(error) = brief::settle(&mut start, brief::read_file, read_stdin) {
        return usage_failure(&error, global.output);
    }
    // `--on auto` asks by name for what a start naming no target gets (auto_place.rs).
    if start.on.as_deref().is_some_and(|on| on.trim().eq_ignore_ascii_case("auto")) {
        start.on = None;
    }
    let reads = Reads {
        catalog: || read_catalog(global),
        signed_in: || cloud_start_chat::sign_in::app_signed_in(global),
        cloud_machines: || cloud_start_chat::app_machines(global),
        peers: || crate::host::agents_chat_peers(global),
    };
    // Refused before any target is read, so a signed-out or ambiguous Cloud target says this.
    if start.on.as_deref().is_some_and(names_cloud)
        && let Some(error) = start.repo.as_ref().and_then(cloud_repo_refused)
    {
        return usage_failure(&error, global.output);
    }
    let sources = joined::Sources { hub: joined::hub_peers, rows: || joined::account_rows(global) };
    let route = match route_or_joined(start.on.as_deref(), || route_start(&start, reads), sources) {
        Ok(route) => route,
        Err(error) => return crate::host::print_local_error(&error, global.output, 1),
    };
    let route = match in_environment(&start, route) {
        Ok(route) => route,
        Err(error) => return usage_failure(&error, global.output),
    };
    // A machine Auto placed the chat on (not one the person named) yields it to its owner
    // (`--placed-by autoCloud`, acpmux `hub/owner_return.rs`).
    let (route, auto_placed) = match route {
        Route::Here => {
            let route = match crate::host::auto_place_route(global, &start) {
                crate::host::AutoPlaceRoute::Here => Route::Here,
                crate::host::AutoPlaceRoute::CloudNew => Route::Cloud(Machine::New),
                crate::host::AutoPlaceRoute::CloudTarget(id) => Route::Cloud(Machine::Target(id)),
                crate::host::AutoPlaceRoute::Peer(peer) => Route::Peer(peer),
            };
            let placed = matches!(route, Route::Peer(_));
            (route, placed)
        }
        route => (route, false),
    };
    if route == Route::Here && start.from_folder.is_some() {
        return usage_failure(&UsageError::new(FROM_FOLDER_CLOUD_ONLY), global.output);
    }
    if start.no_folder && !matches!(route, Route::Cloud(_)) {
        return usage_failure(&UsageError::new(NO_FOLDER_CLOUD_ONLY), global.output);
    }
    if (start.account.is_some()
        || start.make_room
        || start.size.is_some()
        || start.snapshot.is_some()
        || start.team.is_some())
        && !matches!(route, Route::Cloud(_))
    {
        return usage_failure(&UsageError::new(CLOUD_START_ONLY), global.output);
    }
    if matches!(route, Route::Cloud(_))
        && start.from_folder.is_none()
        && start.cwd.is_none()
        && !start.no_folder
        && global.output == OutputMode::Human
    {
        eprintln!("{EMPTY_CLOUD_FOLDER}");
    }
    let start = match route {
        // A dry run clones nothing; it reports where the clone would go (dry_run.rs).
        Route::Here if start.dry_run => start,
        // Every other argument is checked before anything is cloned.
        // So are the files `--attach` names: the start below refuses the same ones.
        Route::Here
            if start.repo.is_some()
                && (here_preflight(&start).is_err()
                    || crate::host::agents_chat_control_checked_attachments(&start.attach)
                        .is_err()) =>
        {
            start
        }
        Route::Here => match in_repo(start, global.output) {
            Ok(start) => start,
            Err(Failure::Usage(error)) => return usage_failure(&error, global.output),
            Err(Failure::Repo(error)) => {
                return crate::host::print_local_error(&error, global.output, 1);
            }
        },
        Route::Cloud(_) => match start.repo.as_ref().and_then(cloud_repo_refused) {
            Some(error) => return usage_failure(&error, global.output),
            None => start,
        },
        Route::Peer(_) => start,
        // A joined machine runs the chat in its own folders: no clone or copy from here.
        Route::Joined(_)
            if start.repo.is_some() || start.from_folder.is_some() || !start.attach.is_empty() =>
        {
            return usage_failure(&UsageError::new(JOINED_OWN_FOLDERS), global.output);
        }
        Route::Joined(_) => start,
    };
    if start.dry_run {
        return dry_run::run(global, &start, &route);
    }
    match route {
        Route::Here => match here_wait(&start) {
            // `--wait`: start, wait for the turn and print the reply (agents/turn.rs).
            Ok(Some(timeout)) => match new_args(&start) {
                Ok(args) => crate::host::agents_turn_report(
                    &crate::host::agents_turn_run(global, &Begin::New(args), timeout),
                    global.output,
                ),
                Err(error) => usage_failure(&error, global.output),
            },
            Ok(None) => match here_words(&global_words(global), &start) {
                Ok(words) => crate::host::agents_run_if_requested(&words).unwrap_or(2),
                Err(error) => usage_failure(&error, global.output),
            },
            Err(error) => usage_failure(&error, global.output),
        },
        // Leo, 2026-11-23: "start them all in parallel, in tandem": here at once, then Cloud.
        Route::Cloud(machine) => match hybrid_start::start(global, &start, &machine) {
            Some(code) => code,
            None => cloud_start(global, &start, &machine),
        },
        // As a chat here starts, with the peer named; its tab shows here.
        Route::Peer(peer) => match peer_words(&global_words(global), &start, &peer) {
            Ok(mut words) => {
                if auto_placed {
                    placed_by_autocloud(&mut words);
                }
                crate::host::agents_run_if_requested(&words).unwrap_or(2)
            }
            Err(error) => usage_failure(&error, global.output),
        },
        Route::Joined(machine) => joined::run(global, &start, &machine),
    }
}

/// The Cloud start, as `cloud start-chat` runs it.
pub(crate) fn cloud_start(global: &GlobalArgs, start: &Start, machine: &Machine) -> i32 {
    match cloud_words(start, machine) {
        Ok(words) => match cloud_start_chat::parse(&words, read_stdin) {
            Ok(cloud_start_chat::Parsed::Run(request)) => cloud_start_chat::start(global, &request),
            Ok(cloud_start_chat::Parsed::Help) => {
                print!("{}", USAGE.get());
                0
            }
            Err(error) => usage_failure(&error, global.output),
        },
        Err(error) => usage_failure(&error, global.output),
    }
}

/// Whether target `on` is a Cloud selector (`cloud`, `vm`, `vm:…`), never a chat here.
pub(crate) fn names_cloud(on: &str) -> bool {
    on == "cloud" || on == "vm" || on.starts_with("vm:")
}

/// Why [`in_repo`] started nothing.
pub(crate) enum Failure {
    Usage(UsageError),
    Repo(Value),
}

pub(crate) const NO_FOLDER_WITH_FOLDER: &str = "--no-folder starts a Cloud chat in a fresh folder of its own; \
     not with --cwd, --from-folder or --repo";

pub(crate) const NO_FOLDER_CLOUD_ONLY: &str = "--no-folder is a Cloud chat's: a fresh folder of its own on \
     the VM; a chat here or on another machine runs in a folder there (--cwd DIR), so add --on \
     cloud";

pub(crate) const FROM_FOLDER_CLOUD_ONLY: &str = "--from-folder copies a folder to a Cloud chat's VM; a chat \
     here runs in its own folder: give --cwd DIR, or add --on vm:new";

/// Said (human output only) when a Cloud chat starts with neither `--from-folder` nor `--cwd`:
/// nothing on this Mac goes with it, and a person in a project folder would otherwise not know.
pub(crate) const EMPTY_CLOUD_FOLDER: &str = "cmux: the Cloud chat starts in a new empty folder on the VM; \
     add --from-folder . to take this folder with it";

pub(crate) const JOINED_OWN_FOLDERS: &str = "--repo, --from-folder and --attach carry this Mac's files to a \
     chat here or in Cloud; a chat on a joined machine starts in that machine's folders \
     (--cwd DIR there)";

/// Why a Cloud chat can't start in a clone of `repo`: the machine clones from GitHub with the access
/// it has (chat_cd.rs), so a repository elsewhere is refused.
pub(crate) fn cloud_repo_refused(repo: &Repo) -> Option<UsageError> {
    if !repo.is_github() {
        return Some(UsageError::new(format!(
            "--repo {}: a Cloud chat clones from GitHub (OWNER/NAME); start this one here, \
             without --on",
            repo.spec()
        )));
    }
    None
}

/// `start` with `--repo`'s clone made (or found) and its folder as the chat's `--cwd`; without
/// `--repo`, `start` as it is. `--cwd` with `--repo` names where the clone goes.
pub(crate) fn in_repo(mut start: Start, output: OutputMode) -> Result<Start, Failure> {
    let Some(repo) = start.repo.clone() else { return Ok(start) };
    let dir = repo_dir(&start, &repo).map_err(Failure::Usage)?;
    if output == OutputMode::Human {
        eprintln!("cmux: {} in {}", repo.display(), dir.display());
    }
    local_repo::ensure(&repo.url(), repo.r#ref.as_deref(), &dir).map_err(Failure::Repo)?;
    start.cwd = Some(dir.to_string_lossy().into_owned());
    Ok(start)
}

/// The folder `repo`'s clone goes in: `--cwd` (absolute), else ~/cmux/repos/HOST/OWNER/NAME.
pub(crate) fn repo_dir(start: &Start, repo: &Repo) -> Result<std::path::PathBuf, UsageError> {
    match &start.cwd {
        Some(cwd) if std::path::Path::new(cwd).is_absolute() => Ok(std::path::PathBuf::from(cwd)),
        Some(cwd) => Err(UsageError::new(format!(
            "--cwd {cwd}: give the clone's folder as an absolute path"
        ))),
        None => {
            let Some(home) = std::env::var_os("HOME").filter(|home| !home.is_empty()) else {
                return Err(UsageError::new(
                    "--repo clones into ~/cmux/repos, but HOME is not set; give --cwd DIR",
                ));
            };
            Ok(local_repo::default_dir(std::path::Path::new(&home), repo))
        }
    }
}

/// Where `start` runs. An environment makes the chat's machine, so `--on cloud --environment`
/// (cmux Cloud's choice of place) is a new machine in it, decided before any VM of yours is
/// looked at: the VMs `--on cloud` would otherwise pick from (or refuse as several) are not its
/// choice then. Only the sign-in is checked first. Anything else is [`route`]'s.
pub(crate) fn route_start<C, S, L, P>(
    start: &Start,
    reads: Reads<C, S, L, P>,
) -> Result<Route, Value>
where
    C: FnOnce() -> Result<Value, Value>,
    S: FnOnce() -> Result<bool, Value>,
    L: FnOnce() -> Result<Value, Value>,
    P: FnOnce() -> Result<Value, String>,
{
    if start.environment.is_some() && start.on.as_deref() == Some("cloud") {
        if let Err(refusal) = cmux::resolve_chat_target("cloud", &Value::Null, (reads.signed_in)()?)
        {
            return Err(refused(&refusal));
        }
        return Ok(Route::Cloud(Machine::New));
    }
    route(start.on.as_deref(), reads)
}

/// The route once `--environment` is read: `--on cloud` and `--on vm:new` make the chat's machine
/// in it ([`route_start`]). A chat here or on a machine that exists has no environment to pick:
/// refused, never dropped. Without `--environment` the route is unchanged.
pub(crate) fn in_environment(start: &Start, route: Route) -> Result<Route, UsageError> {
    if start.environment.is_none() {
        return Ok(route);
    }
    match route {
        Route::Cloud(Machine::New) => Ok(Route::Cloud(Machine::New)),
        Route::Cloud(_) => Err(UsageError::new(
            "--environment makes a new machine; with --on cloud or --on vm:new, not a VM that \
             already has its environment",
        )),
        Route::Here | Route::Peer(_) | Route::Joined(_) => {
            Err(UsageError::new("--environment picks a Cloud chat's environment; add --on cloud"))
        }
    }
}

/// The daemon's machine catalog, read now through the SDK (`machine.list`, `catalog: true`).
pub(crate) fn read_catalog(global: &GlobalArgs) -> Result<Value, Value> {
    let (socket, _) = crate::host::wire_resolve_socket_with_origin(global).map_err(|error| {
        json!({"code": "daemon.unreachable",
               "message": error,
               "details": {}, "retryable": true})
    })?;
    let unreachable = |error: cmux::Error| {
        json!({"code": "daemon.unreachable", "message": error.to_string(), "details": {},
               "retryable": true})
    };
    let client =
        cmux::Client::connect(cmux::Config::from_socket_path(socket).with_timeout(CATALOG_TIMEOUT))
            .map_err(unreachable)?;
    client.call("machine.list", CallKind::Read, json!({"catalog": true})).map_err(unreachable)
}

/// The global options `global` holds, as words: the chat here runs with them wherever they were
/// typed (`cmux chat --prompt hi --json`, `cmux --socket S chat hi`).
pub(crate) fn global_words(global: &GlobalArgs) -> Vec<String> {
    let mut words = Vec::new();
    let paths = [("--socket", &global.socket), ("--app-socket", &global.app_socket)];
    for (flag, value) in paths {
        if let Some(value) = value {
            words.extend([flag.to_owned(), value.to_string_lossy().into_owned()]);
        }
    }
    let texts = [
        ("--session", &global.session),
        ("--machine", &global.machine),
        ("--idempotency-key", &global.idempotency_key),
    ];
    for (flag, value) in texts {
        words.extend(value.iter().flat_map(|value| [flag.to_owned(), value.clone()]));
    }
    if global.all_sessions {
        words.push("--all-sessions".to_owned());
    }
    match global.output {
        OutputMode::Human => {}
        OutputMode::Json => words.push("--json".to_owned()),
        OutputMode::JsonLines => words.push("--jsonl".to_owned()),
        OutputMode::Quiet => words.push("--quiet".to_owned()),
    }
    words
}

/// How long a chat here waits for its turn: None without `--wait`. `--timeout` is seconds, as
/// a Cloud chat takes it (default 900, at most 4 h), and goes only with `--wait`.
pub(crate) fn here_wait(start: &Start) -> Result<Option<Duration>, UsageError> {
    if !start.wait {
        return match start.timeout {
            Some(_) => Err(UsageError::new("--timeout says how long --wait waits; add --wait")),
            None => Ok(None),
        };
    }
    let Some(text) = &start.timeout else { return Ok(Some(crate::host::TURN_DEFAULT_TIMEOUT)) };
    Ok(Some(crate::chat_send::timeout_value(text)?.min(crate::host::TURN_MAX_TIMEOUT)))
}

/// Every check a chat here makes of its arguments before it starts, run before `--repo` clones
/// anything: the wait's, and `agents chat new`'s own (`parse_new`). The prompt is not read from
/// stdin for it; the start reads it once.
pub(crate) fn here_preflight(start: &Start) -> Result<(), UsageError> {
    here_wait(start)?;
    let mut checked = start.clone();
    if checked.cwd.is_none() && checked.repo.is_some() {
        // The clone's folder, which is absolute: `--repo`'s own.
        checked.cwd = Some("/".to_owned());
    }
    let words = new_words(&checked, checked.prompt.clone())?;
    let words: Vec<&str> = words.iter().map(String::as_str).collect();
    crate::host::agents_chat_control_parse_new(&words).map(drop)
}

/// `agents chat new --peer PEER …` for a chat on peer `peer`, after the same globals. What a chat
/// there cannot take is refused, never dropped: `--wait` (it follows a chat of this session's
/// workspaces, and a peer's chat carries no workspace: `chat_control::session_meta`), `--repo`
/// (it clones on this Mac) and `--from-folder` (it copies to a Cloud VM).
pub(crate) fn peer_words(
    prefix: &[String],
    start: &Start,
    peer: &str,
) -> Result<Vec<String>, UsageError> {
    if start.wait || start.timeout.is_some() {
        return Err(UsageError::new(format!(
            "a chat on {peer} shows here but runs there, so --wait cannot follow it; start it \
             without --wait and read it in the cmux app"
        )));
    }
    if start.repo.is_some() {
        return Err(UsageError::new(format!(
            "--repo clones on this Mac; a chat on {peer} takes --cwd DIR, a folder there"
        )));
    }
    if start.from_folder.is_some() {
        return Err(UsageError::new(FROM_FOLDER_CLOUD_ONLY));
    }
    let mut words = prefix.to_vec();
    words.extend(["agents", "chat", "new", "--peer"].map(str::to_owned));
    words.push(peer.to_owned());
    words.extend(new_args(start)?);
    let checked: Vec<&str> = words.iter().skip(prefix.len() + 3).map(String::as_str).collect();
    crate::host::agents_chat_control_parse_new(&checked)?;
    Ok(words)
}

/// `--placed-by autoCloud` among `agents chat new`'s flags (before a `--` prompt): the chat's
/// meta says AutoCloud placed it (acpmux `autocloud_enroll::PLACED_BY_AUTOCLOUD`).
pub(crate) fn placed_by_autocloud(words: &mut Vec<String>) {
    let at = words.iter().position(|w| w == "--peer").map_or(words.len(), |i| i + 2);
    let at = at.min(words.len());
    words.splice(at..at, ["--placed-by", "autoCloud"].map(str::to_owned));
}

/// `agents chat new …` with this start's settings, after the same globals.
pub(crate) fn here_words(prefix: &[String], start: &Start) -> Result<Vec<String>, UsageError> {
    let mut words = prefix.to_vec();
    words.extend(["agents", "chat", "new"].map(str::to_owned));
    words.extend(new_args(start)?);
    Ok(words)
}

/// The words after `agents chat new` for this start (`-` read from stdin now).
pub(crate) fn new_args(start: &Start) -> Result<Vec<String>, UsageError> {
    let prompt = match &start.prompt {
        Some(prompt) if prompt == "-" => Some(read_stdin().map_err(UsageError::new)?),
        prompt => prompt.clone(),
    };
    new_words(start, prompt)
}

/// [`new_args`] with `prompt` as the prompt's text.
pub(crate) fn new_words(start: &Start, prompt: Option<String>) -> Result<Vec<String>, UsageError> {
    if start.force {
        return Err(UsageError::new(
            "--force is a Cloud chat's: a name another chat on its VM holds takes NAME-2 to NAME-9 \
             there; a chat here is started with --name as it is",
        ));
    }
    let mut words = Vec::new();
    for (flag, value) in [
        ("--harness", &start.agent),
        ("--model", &start.model),
        ("--effort", &start.effort),
        ("--mode", &start.mode),
        ("--cwd", &start.cwd),
        ("--name", &start.name),
    ] {
        words.extend(value.iter().flat_map(|value| [flag.to_owned(), value.clone()]));
    }
    // Inline, so a path that starts with `-` stays a path.
    words.extend(start.attach.iter().map(|file| format!("--attach={file}")));
    topic::role_words(&mut words, start.topic.as_deref());
    if let Some(prompt) = prompt {
        words.extend(["--".to_owned(), prompt]);
    }
    Ok(words)
}

/// The `cloud start-chat` words for this start on `machine`.
pub(crate) fn cloud_words(start: &Start, machine: &Machine) -> Result<Vec<String>, UsageError> {
    if start.force && start.name.is_none() {
        return Err(UsageError::new(
            "--force takes a chat name another chat holds: give --name NAME",
        ));
    }
    // Refused, never dropped: a Cloud chat's first prompt is text only (`cloud start-chat`).
    if !start.attach.is_empty() {
        return Err(UsageError::new(
            "--attach sends files with a chat here; a Cloud chat's first prompt is text only, so \
             nothing was started (put the files in the VM's folder, or start the chat here)",
        ));
    }
    let Some(prompt) = &start.prompt else {
        return Err(UsageError::new("a Cloud chat needs a first prompt: --prompt TEXT"));
    };
    let mut words = vec!["--prompt".to_owned(), prompt.clone()];
    match machine {
        Machine::Named(name) => words.extend(["--name".to_owned(), name.clone()]),
        Machine::Target(id) => words.extend(["--target".to_owned(), format!("machine:{id}")]),
        Machine::New => {}
    }
    for (flag, value) in [
        ("--agent", &start.agent),
        // The machine's agent starts on it (`cloud start-session --model`).
        ("--model", &start.model),
        ("--effort", &start.effort),
        ("--mode", &start.mode),
        ("--cwd", &start.cwd),
        ("--from-folder", &start.from_folder),
        ("--environment", &start.environment),
        ("--timeout", &start.timeout),
        ("--account", &start.account),
        ("--topic", &start.topic),
        ("--size", &start.size),
        ("--snapshot", &start.snapshot),
        ("--team", &start.team),
    ] {
        words.extend(value.iter().flat_map(|value| [flag.to_owned(), value.clone()]));
    }
    for (on, flag) in [
        (start.no_focus, "--no-focus"),
        (start.make_room, "--make-room"),
        (start.wait, "--wait"),
        (start.allow_large, "--allow-large"),
        (start.timings, "--timings"),
        (start.no_folder, "--no-folder"),
    ] {
        if on {
            words.push(flag.to_owned());
        }
    }
    // The clone on the machine before the first prompt (`cloud start-chat --repo`).
    if let Some(repo) = &start.repo {
        if let Some(error) = cloud_repo_refused(repo) {
            return Err(error);
        }
        words.extend(["--repo".to_owned(), repo.display()]);
        if let Some(reference) = &repo.r#ref {
            words.extend(["--ref".to_owned(), reference.clone()]);
        }
    }
    // The chat's name, apart from the machine's (`--on vm:NAME` is `--name` there).
    if let Some(name) = &start.name {
        words.extend(["--chat-name".to_owned(), name.clone()]);
    }
    if start.force {
        words.push("--force".to_owned());
    }
    Ok(words)
}

pub(crate) fn read_stdin() -> Result<String, String> {
    use std::io::Read as _;
    let mut text = String::new();
    std::io::stdin().read_to_string(&mut text).map(|_| text).map_err(|error| error.to_string())
}

pub(crate) fn usage_failure(error: &UsageError, output: OutputMode) -> i32 {
    if let Some(code) = cloud_start_chat::folder_refused(error, output) {
        return code;
    }
    crate::host::app_failure(
        "usage.invalid",
        &format!("cmux: {}\n{}", error.0, USAGE.get()),
        output,
        2,
    )
}
