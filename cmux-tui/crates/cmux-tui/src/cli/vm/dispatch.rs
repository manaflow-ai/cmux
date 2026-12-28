//! Route machine creation and other VM commands to the selected app or VM API.

use super::*;
use crate::block_on::BlockOnErased as _;

/// `cmux vm …` and its old spelling `cmux machine VERB …` for this module's verbs. `None` for
/// any other command.
pub(in super::super) fn run_if_requested(args: &[String]) -> Option<i32> {
    let (mut global, scope, rest) = prepared(args)?;
    let rest = rest.as_slice();
    if scope == Scope::Machine {
        machine_rename_note(rest);
    }
    if scope == Scope::Vm
        && rest.len() == 1
        && rest.first().is_some_and(|word| matches!(word.as_str(), "-h" | "--help" | "help"))
    {
        print!("{}", vm_help(crate::localization::catalog().is_japanese()));
        return Some(0);
    }
    // `cmux vm resize --help` and `cmux vm ls --help`: the verb's own help, exit 0 (the Cloud and
    // remote command matrix).
    if scope == Scope::Vm
        && let [verb, tail @ ..] = rest
        && verb_asks_help(tail)
    {
        let japanese = crate::localization::catalog().is_japanese();
        match verb_help_note(verb, japanese) {
            Some(HelpNote::Whole(text)) => {
                print!("{text}");
                return Some(0);
            }
            // The VM API's own help follows, from the verb it runs.
            Some(HelpNote::Before(note)) => {
                use std::io::Write as _;
                print!("{note}");
                let _ = std::io::stdout().flush();
            }
            None => {}
        }
    }
    if let Some(words) = cloud_access(rest) {
        return Some(super::super::cloud_client_session::run_words(&global, &words));
    }
    let env = |name: &str| std::env::var(name).ok();
    if scope == Scope::Vm
        && let [verb, tail @ ..] = rest
        && verb == "pool"
    {
        return Some(run_pool(tail, global.output, &env));
    }
    if scope == Scope::Vm
        && let [verb, tail @ ..] = rest
        && verb == "tailnet"
    {
        return Some(super::super::vm_tailnet::run(tail, global.output == OutputMode::Json, &env));
    }
    if let Some(vm_id) = super::super::vm_tailnet::cloned_vm(rest)
        && let Some(refusal) = super::super::vm_tailnet::refuse_clone_of_joined(vm_id, &env)
    {
        eprintln!("{refusal}");
        return Some(2);
    }
    if let [verb, vm_id, ..] = rest
        && matches!(verb.as_str(), "rm" | "delete")
        && !vm_id.starts_with('-')
    {
        super::super::vm_tailnet::leave_before_delete(vm_id, &env);
    }
    if scope == Scope::Vm
        && let [verb, tail @ ..] = rest
        && verb == "runner"
    {
        let mut words = vec!["runner".to_owned()];
        words.extend(tail.iter().cloned());
        return Some(run_pool(&words, global.output, &env));
    }
    if let [verb, tail @ ..] = rest
        && matches!(verb.as_str(), "new" | "create")
    {
        if new_wants_help(tail) {
            print!("{NEW_HELP}");
            return Some(0);
        }
        // `--provider gcp`: our own Compute Engine capacity, headless through the cmux API (vm_gcp.rs);
        // `--provider freestyle` (or none) is the create below, unchanged.
        let (provider, unprovided) = match super::super::vm_gcp::take_provider(tail) {
            Ok(taken) => taken,
            Err(error) => {
                return Some(super::super::app::failure(
                    "usage.invalid",
                    &format!("cmux: {}", error.0),
                    global.output,
                    2,
                ));
            }
        };
        if provider == Some(super::super::vm_gcp::Provider::Gcp) {
            return Some(super::super::vm_gcp::run_new(&global, &unprovided));
        }
        let tail = unprovided.as_slice();
        let pinned = if new_route(tail, true) == NewRoute::App {
            match super::super::vm_short::pin_owner(&mut global) {
                Ok(pinned) => pinned,
                Err(code) => return Some(code),
            }
        } else {
            false
        };
        // A `--socket` counts only when it answers as the app: a daemon's socket would refuse
        // the app action (`socket.wrong_kind`), so the VM API takes it as before.
        let app_present = app_present(
            global.app_socket.is_some(),
            global.socket.is_some(),
            || super::super::app::connect_command(&global).is_ok(),
            super::super::cloud_machines::app_found,
        );
        // `--timings`: the start's `stages` as a table on stderr (start_stages.rs); the app's create never sees it.
        let (words, timings) = super::super::start_stages::take_flag(tail);
        let tail = words.as_slice();
        // `--wait`: the create, then the waits a person does by hand (vm_ready.rs). The app's verbs only.
        if app_present
            && new_route(tail, app_present) == NewRoute::App
            && let Some(code) = super::super::vm_ready::run_if_requested(&global, tail, timings)
        {
            return Some(code);
        }
        // `--json` or `--timings`: the create as one step, its answer with `stages` (the create answered, `total`).
        if app_present
            && new_route(tail, app_present) == NewRoute::App
            && (timings || global.output == OutputMode::Json)
            && let Some(code) = super::super::start_stages::app_create(&global, tail, timings)
        {
            return Some(code);
        }
        if new_route(tail, app_present) == NewRoute::App
            && let Some(code) =
                super::super::app::run_cli_action(&global, "cloud new-machine", tail)
        {
            return Some(code);
        }
        if pinned {
            return Some(super::super::app::failure(
                "app.unreachable",
                "The selected cmux app could not create the machine.",
                global.output,
                3,
            ));
        }
    }
    // The VM API's create: `--size` and `--persistent` become its words, and a bootstrap,
    // machine config or `--wait` runs after it here (vm_bootstrap.rs).
    let headless_rest;
    let mut rest = rest;
    if let [verb, tail @ ..] = rest
        && matches!(verb.as_str(), "new" | "create")
    {
        let home = env("HOME").unwrap_or_default();
        let headless = match super::super::vm_bootstrap::parse(tail, &home) {
            Ok(headless) => headless,
            Err(message) => {
                return Some(super::super::app::failure(
                    "usage.invalid",
                    &format!("cmux: {message}"),
                    global.output,
                    2,
                ));
            }
        };
        if headless.runs_after_create() {
            return Some(run_headless_new(&global, verb, &headless, &env));
        }
        headless_rest = std::iter::once(verb.clone()).chain(headless.create).collect::<Vec<_>>();
        rest = headless_rest.as_slice();
    }
    let plan = match plan_with_globals(rest, &global) {
        Ok(plan) => plan,
        Err(error) => {
            return Some(super::super::app::failure(
                "usage.invalid",
                &format!("cmux: {}", error.0),
                global.output,
                2,
            ));
        }
    };
    if is_token_create(&plan) && !has_own_credential(&env) {
        return Some(mint_through_app(&global, &plan));
    }
    let code = run_in_process(plan, scope, &env);
    if code == 0
        && let [verb, vm_id, ..] = rest
        && matches!(verb.as_str(), "resume" | "start")
        && !vm_id.starts_with('-')
    {
        super::super::vm_tailnet::stand_down_if_moved(vm_id, &env);
    }
    Some(code)
}

/// `cmux vm pool …`: the CI runner pool's surge, idle pause and scheduler. The pool tool is private
/// (manaflow-ai/cmux-platform crates/cmux-vm-pool); this runs its `cmux-vm-pool` binary from PATH with the
/// same words, and says so when it is not installed.
fn run_pool(tail: &[String], output: OutputMode, _env: &dyn Fn(&str) -> Option<String>) -> i32 {
    let mut words = tail.to_vec();
    if output == OutputMode::Json {
        words.push("--json".to_owned());
    }
    match cmux_process::Command::new("cmux-vm-pool").args(&words).status() {
        Ok(status) => status.code().unwrap_or(1),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            eprintln!(
                "cmux: `cmux vm pool` needs the cmux-vm-pool tool on PATH (built from the private platform repository)"
            );
            127
        }
        Err(error) => {
            eprintln!("cmux: cannot start cmux-vm-pool: {error}");
            1
        }
    }
}

/// Headless `vm new` with a bootstrap, a machine config or `--wait`: the create's plan with
/// `--json` (its answer is read here), then vm_bootstrap.rs's setup.
fn run_headless_new(
    global: &GlobalArgs,
    verb: &str,
    headless: &super::super::vm_bootstrap::Headless,
    env: &dyn Fn(&str) -> Option<String>,
) -> i32 {
    let fail = |message: String, code| {
        super::super::app::failure(
            "usage.invalid",
            &format!("cmux: {message}"),
            global.output,
            code,
        )
    };
    let setup = match super::super::vm_bootstrap::Setup::read(headless) {
        Ok(setup) => setup,
        Err(message) => return fail(message, 2),
    };
    let rest: Vec<String> =
        std::iter::once(verb.to_owned()).chain(headless.create.clone()).collect();
    let mut plan = match plan_with_globals(&rest, global) {
        Ok(plan) => plan,
        Err(error) => return fail(error.0, 2),
    };
    if plan.first().map(String::as_str) != Some("--json") {
        plan.insert(0, "--json".to_owned());
    }
    super::super::vm_bootstrap::run(plan, &setup, global.output == OutputMode::Json, env)
}

/// Runs the cmux-vm CLI on its own runtime, with this process's stdio.
pub(super) fn run_in_process(
    plan: Vec<String>,
    scope: Scope,
    env: &dyn Fn(&str) -> Option<String>,
) -> i32 {
    let runtime = match client_runtime() {
        Ok(runtime) => runtime,
        Err(error) => {
            eprintln!("cmux: cannot start the VM client: {error}");
            return 1;
        }
    };
    let name = match scope {
        Scope::Machine => "cmux machine",
        Scope::Vm => "cmux vm",
    };
    let args = std::iter::once(name.to_owned()).chain(plan);
    runtime.block_on_erased(cmux_vm::run(
        args,
        env,
        &mut cmux_vm::StdinPrompt,
        &mut std::io::stdout().lock(),
        &mut std::io::stderr().lock(),
    ))
}

/// A runtime for the cmux-vm client. reqwest rides cmux's rustls without a
/// provider of its own (cmux-vm's default-tls feature is off here): install
/// ring, as the other HTTPS verbs do.
pub(in super::super) fn client_runtime() -> std::io::Result<tokio::runtime::Runtime> {
    let _ = rustls::crypto::ring::default_provider().install_default();
    tokio::runtime::Builder::new_multi_thread().enable_all().build()
}

/// `token create` that the app may mint. With an explicit issuer or team
/// (`--config`, `--base-url`, `--team`) or `-h`/`--help`, cmux-vm handles it
/// in process instead: the app mints only at its own signed-in issuer and team.
pub(in super::super) fn is_token_create(plan: &[String]) -> bool {
    let words: Vec<&str> =
        plan.iter().map(String::as_str).filter(|word| *word != "--json").collect();
    let in_process = |word: &&str| {
        matches!(*word, "-h" | "--help")
            || ["--config", "--base-url", "--team"].iter().any(|flag| {
                *word == *flag || word.strip_prefix(flag).is_some_and(|rest| rest.starts_with('='))
            })
    };
    matches!(words.as_slice(), ["token", "create", ..]) && !words.iter().any(in_process)
}

/// Whether cmux-vm already has a credential that can mint (an API key in the
/// environment or a config file). Without one, the app mints.
pub(in super::super) fn has_own_credential(env: &dyn Fn(&str) -> Option<String>) -> bool {
    let set = |name: &str| env(name).is_some_and(|value| !value.is_empty());
    if set("CMUX_VM_API_KEY") || set("CMUX_VM_CONFIG") {
        return true;
    }
    // cmux-vm's own default (a DEV build's `CMUX_VM_DEFAULT_CONFIG`, else `vm.json` in the config folder).
    let empty_is_unset = |name: &str| env(name).filter(|value| !value.is_empty());
    let Some(text) =
        cmux_vm::default_config_path(&empty_is_unset).and_then(|path| std::fs::read(path).ok())
    else {
        return false;
    };
    // A file with no API key (only a base URL or team) leaves the app to
    // mint; one that cannot be parsed is cmux-vm's to report.
    match serde_json::from_slice::<Value>(&text) {
        Ok(file) => file["apiKey"].as_str().is_some_and(|key| !key.is_empty()),
        Err(_) => true,
    }
}

/// The `vm.agent_key.create` params for `token create`'s flags.
pub(in super::super) fn mint_params(plan: &[String]) -> Result<Map<String, Value>, UsageError> {
    let mut params = Map::new();
    let mut words = plan.iter().filter(|word| *word != "--json").skip(2);
    while let Some(word) = words.next() {
        let (name, value) = match word.split_once('=') {
            Some((name, value)) => (name.to_owned(), value.to_owned()),
            None => (
                word.clone(),
                words
                    .next()
                    .cloned()
                    .ok_or_else(|| UsageError::new(format!("{word} needs a value")))?,
            ),
        };
        match name.as_str() {
            "--name" => {
                params.insert("name".into(), json!(value));
            }
            "--ttl" => {
                let seconds = cmux_vm::token::parse_ttl(&value)
                    .map_err(|_| UsageError::new("--ttl takes 1m to 24h (90s, 30m, 8h, 1d)"))?;
                params.insert("ttlSeconds".into(), json!(seconds));
            }
            "--max-vms" => {
                let vms: u32 = value
                    .parse()
                    .ok()
                    .filter(|n| (1..=20).contains(n))
                    .ok_or_else(|| UsageError::new("--max-vms takes 1 to 20"))?;
                params.insert("maxVms".into(), json!(vms));
            }
            "--max-usd-per-hour" => {
                let usd: f64 =
                    value.parse().ok().filter(|n| *n > 0.0 && *n <= 50.0).ok_or_else(|| {
                        UsageError::new("--max-usd-per-hour takes more than 0 and at most 50")
                    })?;
                params.insert("maxUsdPerHour".into(), json!(usd));
            }
            other => {
                return Err(UsageError::new(format!(
                    "unknown key new option {other} (cmux's own options, like --app-socket, go before `vm`)"
                )));
            }
        }
    }
    params.entry("ttlSeconds").or_insert(json!(cmux_vm::token::DEFAULT_TTL_SECONDS));
    params.entry("maxVms").or_insert(json!(cmux_vm::token::DEFAULT_MAX_VMS));
    params.entry("maxUsdPerHour").or_insert(json!(cmux_vm::token::DEFAULT_MAX_USD_PER_HOUR));
    Ok(params)
}

/// The exit code for an app mint error: the VM CLI's own codes for what the
/// service answered (401 11, 402 12, 403 13, 429 16, 503 18, no answer 3), so
/// scripts tell the cases apart the same way on either mint path.
pub(in super::super) fn mint_exit(code: &str, status: Option<u64>) -> i32 {
    use cmux_cloud_config::agent_key::{Outcome, outcome};
    use cmux_vm::exit;
    // What each refusal means is the app's and this CLI's shared rule (cmux-cloud-config).
    match outcome(code, status) {
        Outcome::Network => exit::NETWORK,
        Outcome::Unauthenticated => exit::UNAUTHENTICATED,
        Outcome::PaymentRequired => exit::PAYMENT_REQUIRED,
        Outcome::Forbidden => exit::FORBIDDEN,
        Outcome::QuotaExceeded => exit::QUOTA_EXCEEDED,
        Outcome::Usage => exit::USAGE,
        Outcome::MethodNotFound => 5,
        Outcome::ServiceUnavailable => exit::SERVICE_UNAVAILABLE,
        Outcome::Status(status) => exit::for_status(status),
        Outcome::Unexpected => exit::UNEXPECTED,
    }
}

/// `cmux vm key new` (`cmux vm token create`) through the app: it mints with the signed-in
/// session; the key goes straight to the store and is never printed.
fn mint_through_app(global: &GlobalArgs, plan: &[String]) -> i32 {
    let fail = |code: &str, message: &str, exit: i32| {
        super::super::app::failure(code, &format!("cmux: {message}"), global.output, exit)
    };
    let params = match mint_params(plan) {
        Ok(params) => params,
        Err(error) => return fail("usage.invalid", &error.0, 2),
    };
    let env = |name: &str| std::env::var(name).ok();
    // Held until the new key is stored or revoked (see begin_create).
    let _lock = match cmux_vm::token::begin_create(&env, cmux_vm::token::now_unix()) {
        Ok(lock) => lock,
        Err(error) => return fail("vm.token_stored", error.message(), error.exit_code()),
    };
    let mut stream = match super::super::app::connect_command(global) {
        Ok(stream) => stream,
        Err(_) => {
            return fail(
                "app.unreachable",
                "cmux vm key new needs the cmux app (signed in) when no CMUX_VM_API_KEY is set; run it in a cmux terminal",
                3,
            );
        }
    };
    let created = match super::super::app::request(
        &mut stream,
        "vm.agent_key.create",
        Value::Object(params),
        MINT_TIMEOUT,
    ) {
        Ok(Ok(created)) => created,
        Ok(Err(error)) => {
            let code =
                error.get("code").and_then(Value::as_str).unwrap_or("vm.token_failed").to_owned();
            let message = error
                .get("message")
                .and_then(Value::as_str)
                .unwrap_or("the app could not mint a VM token")
                .to_owned();
            let status = error.get("data").and_then(|data| data["status"].as_u64());
            let exit = mint_exit(&code, status);
            if code == "method_not_found" {
                return fail(
                    &code,
                    "this cmux app has no vm.agent_key.create; set CMUX_VM_API_KEY, or run `cmux vm key new --config ISSUER.json`",
                    exit,
                );
            }
            return fail(&code, &message, exit);
        }
        // The app may have minted before its answer was lost. The service
        // takes no idempotency key for agent keys, so that key cannot be
        // found again; it was never shown, has no VMs and expires within its
        // --ttl (the same window as a lost answer on the API path).
        Err(message) => {
            return fail(
                "app.transport",
                &format!(
                    "{message}; if the app minted a key, it was never shown, has no VMs and expires within its --ttl"
                ),
                cmux_vm::exit::NETWORK,
            );
        }
    };
    let text = |name: &str| created.get(name).and_then(Value::as_str).map(str::to_owned);
    let body = serde_json::to_vec(&created).unwrap_or_default();
    let runtime = match client_runtime() {
        Ok(runtime) => runtime,
        // Nothing can revoke the key without a client: say what was left.
        Err(error) => {
            return fail(
                "vm.token_failed",
                &format!(
                    "cannot start the VM client ({error}); the minted key was never shown and expires within its --ttl"
                ),
                1,
            );
        }
    };
    let json_output = global.output == OutputMode::Json;
    // A key that cannot be kept (an unreadable answer, a failed store)
    // revokes itself, so it never outlives this command.
    match runtime.block_on_erased(cmux_vm::token::keep_minted(
        &body,
        text("teamId"),
        text("baseUrl"),
        &env,
        json_output,
        &mut std::io::stdout().lock(),
    )) {
        Ok(()) => 0,
        Err(error) => fail("vm.token_failed", error.message(), 1),
    }
}
