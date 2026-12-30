//! App and VM API transports and command routing for machine and snapshot cleanup.

use super::*;
use crate::block_on::BlockOnErased as _;

fn text<'a>(value: &'a Value, keys: &[&str]) -> Option<&'a str> {
    keys.iter().find_map(|key| value.get(*key).and_then(Value::as_str))
}

fn next_cursor(page: &Value) -> Option<String> {
    text(page, &["next_cursor", "nextCursor"]).map(str::to_owned)
}

fn rows<'a>(page: &'a Value, key: &str) -> &'a [Value] {
    page.get(key).and_then(Value::as_array).map_or(&[][..], Vec::as_slice)
}

fn machine_row(row: &Value) -> Option<MachineRow> {
    Some(MachineRow {
        id: text(row, &["id", "machine_id"])?.to_owned(),
        name: text(row, &["name", "title", "displayName"]).map(str::to_owned),
        status: text(row, &["status", "state"]).unwrap_or("unknown").to_owned(),
    })
}

fn snapshot_row(row: &Value) -> Option<SnapshotRow> {
    let archive_of = row.get("archive_of").filter(|value| value.is_object());
    Some(SnapshotRow {
        id: text(row, &["id"])?.to_owned(),
        machine: text(row, &["machine", "sourceVmId"])
            .or_else(|| archive_of.and_then(|of| text(of, &["machine"])))
            .map(str::to_owned),
        name: text(row, &["name", "displayName"]).map(str::to_owned),
        status: text(row, &["status"]).map(str::to_owned),
        created_at: row
            .get("created_at")
            .or_else(|| row.get("createdAt"))
            .cloned()
            .unwrap_or(Value::Null),
        archive: archive_of.is_some(),
    })
}

/// The app's route: the Cloud app's reads through `cmux apps run`, its destructive actions for the
/// deletes, each as this binary ([`Runner`]).
pub(in super::super) struct AppApi<'a> {
    pub(in super::super) runner: &'a mut dyn Runner,
}

impl AppApi<'_> {
    fn op(&mut self, op: &str, args: Value) -> Result<Value, Value> {
        let words: Vec<String> = ["apps", "run", APP, op, "--args"]
            .iter()
            .map(|word| (*word).to_owned())
            .chain([args.to_string()])
            .collect();
        step_result(&self.runner.cmux(&words))
    }

    fn action(&mut self, words: &[&str]) -> Result<(), Value> {
        let words: Vec<String> = words.iter().map(|word| (*word).to_owned()).collect();
        step_result(&self.runner.cmux(&words)).map(|_| ())
    }
}

fn page_args(cursor: Option<&str>) -> Value {
    let mut args = Map::new();
    args.insert("limit".into(), json!(PAGE));
    if let Some(cursor) = cursor {
        args.insert("cursor".into(), json!(cursor));
    }
    Value::Object(args)
}

impl Backend for AppApi<'_> {
    fn route(&self) -> &'static str {
        "app"
    }

    fn machine_page(
        &mut self,
        cursor: Option<&str>,
    ) -> Result<(Vec<MachineRow>, Option<String>), Value> {
        let page = self.op("cloud.machine.list", page_args(cursor))?;
        Ok((rows(&page, "machines").iter().filter_map(machine_row).collect(), next_cursor(&page)))
    }

    fn machine_status(&mut self, id: &str) -> Result<Option<String>, Value> {
        match self.op("cloud.machine.get", json!({"machine": id})) {
            Ok(machine) => {
                let machine = machine.get("machine").filter(|m| m.is_object()).unwrap_or(&machine);
                Ok(Some(text(machine, &["status"]).unwrap_or("unknown").to_owned()))
            }
            Err(error) if is_not_found(&error) => Ok(None),
            Err(error) => Err(error),
        }
    }

    fn snapshot_page(
        &mut self,
        cursor: Option<&str>,
    ) -> Result<(Vec<SnapshotRow>, Option<String>), Value> {
        // `cloud.snapshot.list` answers the team's snapshots in one page today.
        let args = cursor.map_or_else(|| json!({}), |cursor| json!({"cursor": cursor}));
        let page = self.op("cloud.snapshot.list", args)?;
        Ok((rows(&page, "snapshots").iter().filter_map(snapshot_row).collect(), next_cursor(&page)))
    }

    fn delete_snapshot(&mut self, id: &str, via: Option<&str>) -> Result<(), Value> {
        let Some(via) = via else { return Err(needs_machine(id)) };
        let target = format!("machine:{via}");
        self.action(&[
            "cloud",
            "delete-snapshot",
            "--target",
            &target,
            "--snapshot",
            id,
            "--confirm",
            "--json",
        ])
    }

    fn delete_machine(&mut self, id: &str) -> Result<(), Value> {
        let target = format!("machine:{id}");
        self.action(&["cloud", "kill-machine", "--target", &target, "--confirm", "--json"])
    }

    fn needs_via(&self) -> bool {
        true
    }

    fn pause(&mut self, duration: Duration) {
        self.runner.pause(duration);
    }

    fn now(&mut self) -> Instant {
        self.runner.now()
    }
}

/// The VM API's route: the `cmux-vm` CLI in process (vm.rs), its JSON read back. `call` runs one
/// command line (without the program name); `runner` keeps time.
pub(in super::super) struct VmApi<'a> {
    pub(in super::super) call: &'a mut dyn FnMut(&[String]) -> Ran,
    pub(in super::super) runner: &'a mut dyn Runner,
}

impl VmApi<'_> {
    fn run(&mut self, words: &[&str]) -> Result<Value, Value> {
        let mut args = vec!["--json".to_owned()];
        args.extend(words.iter().map(|word| (*word).to_owned()));
        let ran = (self.call)(args.as_slice());
        if ran.code == 0 {
            return Ok(serde_json::from_str(ran.stdout.trim()).unwrap_or(Value::Null));
        }
        // cmux-vm's exit codes say what the API answered (exit.rs): 14 is a 404.
        let code = if ran.code == cmux_vm::exit::NOT_FOUND {
            "vm_api.not_found".to_owned()
        } else {
            format!("vm_api.exit_{}", ran.code)
        };
        let message = serde_json::from_str::<Value>(ran.stderr.trim())
            .ok()
            .and_then(|error| text(&error, &["message"]).map(str::to_owned))
            .unwrap_or_else(|| ran.stderr.trim().to_owned());
        Err(json!({"code": code, "message": message, "details": {"exit": ran.code},
                   "retryable": false}))
    }
}

impl Backend for VmApi<'_> {
    fn route(&self) -> &'static str {
        "vm_api"
    }

    fn machine_page(
        &mut self,
        cursor: Option<&str>,
    ) -> Result<(Vec<MachineRow>, Option<String>), Value> {
        let limit = PAGE.to_string();
        let mut words = vec!["list", "--limit", limit.as_str()];
        if let Some(cursor) = cursor {
            words.extend(["--cursor", cursor]);
        }
        let page = self.run(&words)?;
        Ok((rows(&page, "items").iter().filter_map(machine_row).collect(), next_cursor(&page)))
    }

    fn machine_status(&mut self, id: &str) -> Result<Option<String>, Value> {
        match self.run(&["get", id]) {
            Ok(vm) => Ok(Some(text(&vm, &["state", "status"]).unwrap_or("unknown").to_owned())),
            Err(error) if is_not_found(&error) => Ok(None),
            Err(error) => Err(error),
        }
    }

    fn snapshot_page(
        &mut self,
        cursor: Option<&str>,
    ) -> Result<(Vec<SnapshotRow>, Option<String>), Value> {
        let limit = PAGE.to_string();
        let mut words = vec!["snapshot", "list", "--limit", limit.as_str()];
        if let Some(cursor) = cursor {
            words.extend(["--cursor", cursor]);
        }
        let page = self.run(&words)?;
        Ok((rows(&page, "items").iter().filter_map(snapshot_row).collect(), next_cursor(&page)))
    }

    fn delete_snapshot(&mut self, id: &str, _via: Option<&str>) -> Result<(), Value> {
        self.run(&["snapshot", "delete", id, "--yes"]).map(|_| ())
    }

    fn delete_machine(&mut self, id: &str) -> Result<(), Value> {
        self.run(&["delete", id, "--yes"]).map(|_| ())
    }

    fn needs_via(&self) -> bool {
        false
    }

    fn pause(&mut self, duration: Duration) {
        self.runner.pause(duration);
    }

    fn now(&mut self) -> Instant {
        self.runner.now()
    }
}

/// Runs `command` on `b`.
pub(in super::super) fn execute(b: &mut dyn Backend, command: &Command) -> Result<Value, Value> {
    match command {
        Command::Help(_) => Ok(Value::Null),
        Command::Snapshots { orphaned } => snapshots(b, *orphaned),
        Command::SnapshotRm { ids, timeout } => snapshot_rm(b, ids, *timeout),
        Command::Rm(request) => rm(b, request),
    }
}

/// What a person reads for a success. Every string in it but the usage is a server's or the
/// command line's: each is printed inert ([`clean`]), its controls never reach the terminal.
pub(in super::super) fn human(command: &Command, value: &Value) -> String {
    let list = |key: &str| -> Vec<String> {
        value
            .get(key)
            .and_then(Value::as_array)
            .map(|ids| ids.iter().filter_map(Value::as_str).map(clean).collect())
            .unwrap_or_default()
    };
    match command {
        Command::Help(usage) => (*usage).to_owned(),
        Command::Snapshots { orphaned } => {
            let rows =
                value.get("snapshots").and_then(Value::as_array).map_or(&[][..], Vec::as_slice);
            if rows.is_empty() {
                let empty = if *orphaned { "no orphaned snapshots\n" } else { "no snapshots\n" };
                return empty.to_owned();
            }
            let mut out = format!("{:<34} {:<34} {:<9} NAME\n", "ID", "FROM VM", "STATUS");
            for row in rows {
                let field =
                    |key: &str| row.get(key).and_then(Value::as_str).map_or("-".into(), clean);
                let mut from = field("machine_id");
                if row.get("orphaned") == Some(&Value::Bool(true)) {
                    from.push_str(" (gone)");
                }
                let mut name = field("name");
                if row.get("archive") == Some(&Value::Bool(true)) {
                    name.push_str(" [archive]");
                }
                out.push_str(&format!(
                    "{:<34} {from:<34} {:<9} {name}\n",
                    field("id"),
                    field("status")
                ));
            }
            if let Some(next) = value.get("next").and_then(Value::as_str) {
                out.push_str(&format!("\nremove them: {}\n", clean(next)));
            }
            out
        }
        Command::SnapshotRm { .. } => {
            let deleted = list("deleted");
            format!("deleted {} snapshot(s): {}\n", deleted.len(), deleted.join(" "))
        }
        Command::Rm(request) => {
            let id = clean(value.get("machine_id").and_then(Value::as_str).unwrap_or_default());
            let named = clean(&request.named);
            let mut out = if value.get("already_gone") == Some(&Value::Bool(true)) {
                format!("VM {named} (vm:{id}) was already gone")
            } else if request.wait {
                format!("VM {named} (vm:{id}) is deleted")
            } else {
                format!("VM {named} (vm:{id}) is being deleted; `cmux vm ls` shows when it is gone")
            };
            if request.with_snapshots {
                let deleted = value
                    .pointer("/snapshots/deleted")
                    .and_then(Value::as_array)
                    .map_or(0, Vec::len);
                out.push_str(&format!(", with {deleted} snapshot(s)"));
                if request.wait {
                    out.push_str("; nothing left behind");
                }
            }
            out.push_str(".\n");
            out
        }
    }
}

/// A string for human output with its terminal controls made inert (wire.rs).
fn clean(text: &str) -> String {
    super::super::wire::sanitize_remote_cell(text)
}

/// Prints the answer: `--json` the object, else [`human`]; an error as the app's verbs print one.
fn print(global: &GlobalArgs, command: &Command, result: Result<Value, Value>) -> i32 {
    match result {
        Ok(value) if global.output == OutputMode::Human => {
            print!("{}", human(command, &value));
            0
        }
        Ok(value) => super::super::wire::print_local_success(&value, global.output),
        Err(error) => super::super::wire::print_local_error(&error, global.output, 1),
    }
}

/// The cmux app answers for Cloud VMs here (signed in), as `vm_short.rs` decides it.
fn app_signed_in(global: &GlobalArgs) -> bool {
    let present = super::super::vm::app_present(
        global.app_socket.is_some(),
        global.socket.is_some(),
        || super::super::app::connect_command(global).is_ok(),
        super::super::cloud_machines::app_found,
    );
    present
        && super::super::cloud_start_chat::app_machines(global)
            .is_ok_and(|listed| listed.pointer("/account/signed_in") != Some(&Value::Bool(false)))
}

/// One `cmux-vm` command line in process, its output kept.
fn vm_api_call(runtime: &tokio::runtime::Runtime, args: &[String]) -> Ran {
    let env = |name: &str| std::env::var(name).ok();
    let (mut stdout, mut stderr) = (Vec::new(), Vec::new());
    let words = std::iter::once("cmux vm".to_owned()).chain(args.iter().cloned());
    let code = runtime.block_on_erased(cmux_vm::run(
        words,
        &env,
        &mut cmux_vm::StdinPrompt,
        &mut stdout,
        &mut stderr,
    ));
    Ran {
        code,
        stdout: String::from_utf8_lossy(&stdout).into_owned(),
        stderr: String::from_utf8_lossy(&stderr).into_owned(),
    }
}

/// Runs `command` on the VM API.
fn run_vm_api(runner: &mut dyn Runner, command: &Command) -> Result<Value, Value> {
    let runtime = super::super::vm::client_runtime().map_err(|error| {
        refusal("vm.client", format!("cannot start the VM client: {error}"), json!({}))
    })?;
    let mut call = |args: &[String]| vm_api_call(&runtime, args);
    let mut api = VmApi { call: &mut call, runner };
    execute(&mut api, command)
}

/// `Some(exit code)` for `vm snapshots`, `vm snapshot rm … --confirm` and
/// `vm rm … --wait|--with-snapshots`; `None` for any other command.
pub(in super::super) fn run_if_requested(args: &[String]) -> Option<i32> {
    let (mut global, scope, raw) = super::super::vm::split_raw(args)?;
    if scope != super::super::vm::Scope::Vm {
        return None;
    }
    let (rest, json) = super::super::vm::without_json(raw);
    let command = parse(&rest)?;
    if json {
        global.output = OutputMode::Json;
    }
    let command = match command {
        Ok(command) => command,
        Err(message) => {
            return Some(super::super::app::failure(
                "usage.invalid",
                &format!("cmux: {message}"),
                global.output,
                2,
            ));
        }
    };
    if let Command::Help(usage) = command {
        print!("{usage}");
        return Some(0);
    }
    let pinned = match super::super::vm_short::pin_cleanup(&mut global) {
        Ok(pinned) => pinned,
        Err(code) => return Some(code),
    };
    let mut runner = super::super::cloud_start_chat::self_runner(&global);
    let result = if pinned {
        execute(&mut AppApi { runner: &mut runner }, &command)
    } else if app_signed_in(&global) {
        let result = execute(&mut AppApi { runner: &mut runner }, &command);
        // A `vm_…` id the app does not list may be a VM API VM (as vm_short.rs sends it there).
        let env = |name: &str| std::env::var(name).ok();
        let gone =
            matches!(&result, Ok(value) if value.get("already_gone") == Some(&Value::Bool(true)));
        let unlisted = not_listed(&result);
        if !super::super::vm::has_own_credential(&env) {
            result
        } else if let (Command::SnapshotRm { timeout, .. }, false) = (&command, unlisted.is_empty())
        {
            // So do snapshot ids the app does not list.
            let rest = Command::SnapshotRm { ids: unlisted.clone(), timeout: *timeout };
            with_vm_api(result, &unlisted, run_vm_api(&mut runner, &rest))
        } else if gone {
            run_vm_api(&mut runner, &command)
        } else {
            result
        }
    } else {
        run_vm_api(&mut runner, &command)
    };
    Some(print(&global, &command, result))
}
