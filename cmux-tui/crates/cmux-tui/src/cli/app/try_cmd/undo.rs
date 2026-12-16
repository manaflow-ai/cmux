//! `cmux app try undo`: puts back what the last try changed (split out of try_cmd.rs, over the
//! godfile budget, scripts/cmux-next/check-no-godfiles.sh).

use super::*;

pub(super) fn undo(global: &GlobalArgs, store: &Store, dry_run: bool) -> i32 {
    let messages = messages();
    let started = Instant::now();
    let last = store.last();
    if let Some(code) = replaced::undo_if_replaced(global, store, last.as_ref(), dry_run) {
        return code;
    }
    let Some(last) = last
        .filter(|last| last.get_str("action") == Some("try") && last.get_bool("ok") == Some(true))
    else {
        return failure("try.nothing_to_undo", messages.nothing_to_undo, global.output);
    };
    let commit = last.get_str("commit").unwrap_or_default().to_owned();
    let app = PathBuf::from(last.get_str("app").unwrap_or_default());
    if last.get_str("path") == Some("app") {
        return undo_app(global, store, &last, &commit, &app, dry_run);
    }
    if last.get_str("path") == Some("full") {
        let from = last.get_str("from_build").unwrap_or_default().to_owned();
        let text = messages.undo_full.replace("{build}", &from);
        if dry_run || from.is_empty() {
            if global.output == OutputMode::Human {
                println!("{text}");
                return i32::from(from.is_empty());
            }
            return super::super::super::wire::print_local_success(
                &json!({ "path": "full", "build": from }),
                global.output,
            );
        }
        let mut stream = match super::super::connect_command(global) {
            Ok(stream) => stream,
            Err(error) => {
                return super::super::super::wire::print_local_error(&error, global.output, 3);
            }
        };
        let listing = match read_builds(Some(&mut stream)) {
            Ok(listing) => listing,
            Err(error) => return failure("app.transport", &error, global.output),
        };
        let build = match nightly::pick(
            &listing,
            &Target::Build(from),
            &crate::localization::catalog().app_control.nightly,
        ) {
            Ok(build) => build.clone(),
            Err((code, message)) => return failure(code, &message, global.output),
        };
        if global.output == OutputMode::Human {
            println!("{text}");
        }
        let code = switch(global, &mut stream, &build);
        let receipt = json!({ "schema": 1, "action": "undo", "path": "full", "commit": commit, "build": build.get("build"), "app": app.to_string_lossy(), "at": now(), "ok": code == 0 });
        // As for a try: only a switch that went through replaces the receipt.
        let _ = if code == 0 { store.record(&receipt) } else { store.append_history(&receipt) };
        return code;
    }
    let files = last
        .get("undo")
        .and_then(|undo| undo.get("files"))
        .and_then(Value::as_object)
        .cloned()
        .unwrap_or_default();
    // Locked before the files are checked, so no other try or undo moves them in between.
    let _lock = match (dry_run, store.lock()) {
        (true, _) => None,
        (false, Ok(lock)) => Some(lock),
        (false, Err(error)) => return failure("try.state", &error, global.output),
    };
    let changes = match live::undo_changes(&app, &last) {
        Ok(changes) => changes,
        Err(error) => return failure("try.undo_refused", &error, global.output),
    };
    if dry_run {
        let helper = last.pointer("/undo/screen_sharing_helper").cloned().unwrap_or(Value::Null);
        let value = json!({ "path": "live", "app": app.to_string_lossy(), "commit": commit, "files": files, "screen_sharing_helper": helper });
        if global.output == OutputMode::Human {
            println!(
                "{}",
                messages
                    .undo_plan
                    .replace("{count}", &changes.len().to_string())
                    .replace("{app}", &app.to_string_lossy())
            );
            println!("{}", messages.dry_run);
            return 0;
        }
        return super::super::super::wire::print_local_success(&value, global.output);
    }
    let mut phases = Phases::default();
    let daemon = app_daemon(&app);
    let helper = undo_helper(&last);
    let result = apply_with_helper(&app, &changes, &helper, store, &daemon, &mut phases);
    let receipt = json!({ "schema": 1, "action": "undo", "path": "live", "commit": commit, "app": app.to_string_lossy(), "at": now() });
    finish(global, store, receipt, result, phases, started, &commit, &app, None)
}

/// Undoes an in-place app try: the kept original goes back the way the try went in (a detached swap), unless
/// an update already replaced the try.
pub(super) fn undo_app(
    global: &GlobalArgs,
    store: &Store,
    last: &Value,
    commit: &str,
    app: &Path,
    dry_run: bool,
) -> i32 {
    if let Some(code) = replaced::undo_if_replaced(global, store, Some(last), dry_run) {
        return code;
    }
    let messages = messages();
    let original =
        app_build::receipt_original(last).unwrap_or_else(|| app_build::original_path(store, app));
    let text = messages
        .undo_app
        .replace("{original}", &original.to_string_lossy())
        .replace("{app}", &app.to_string_lossy());
    if global.output == OutputMode::Human {
        println!("{text}");
    }
    if dry_run {
        if global.output == OutputMode::Human {
            println!("{}", messages.dry_run);
            return 0;
        }
        return super::super::super::wire::print_local_success(
            &json!({ "path": "app", "app": app.to_string_lossy(), "original": original.to_string_lossy() }),
            global.output,
        );
    }
    let socket = super::super::connect_command(global)
        .ok()
        .and_then(|mut stream| app_socket(Some(&mut stream)))
        .or_else(|| last.get_nonempty_str("socket").map(PathBuf::from));
    let Some(socket) = socket else {
        return failure("app.transport", "no app answers on its control socket", global.output);
    };
    let receipt = json!({ "schema": 1, "action": "undo", "path": "app", "commit": commit, "app": app.to_string_lossy(), "original": original.to_string_lossy(), "socket": socket.to_string_lossy(), "at": now() });
    let spec = app_build::Spec {
        mode: "undo".to_owned(),
        app: app.to_path_buf(),
        original,
        staged: None,
        stage_root: None,
        replaces_try: false,
        store: store.root.clone(),
        socket,
        receipt,
    };
    match app_build::spawn(&spec) {
        Ok(()) if global.output == OutputMode::Human => 0,
        Ok(()) => super::super::super::wire::print_local_success(
            &json!({ "path": "app", "swapping": true, "message": text }),
            global.output,
        ),
        Err(error) => failure("try.failed", &error, global.output),
    }
}

/// The helper swap that puts back what the try `last` replaced. A helper that cannot go back
/// (an update replaced it since, its copy is gone) is left as it is and says why; the `bin/`
/// files still go back.
fn undo_helper(last: &Value) -> Prepared {
    match helper::undo(last) {
        Ok(Some(swap)) => Prepared::Swap(swap),
        Ok(None) => Prepared::Untouched("the try changed no Screen Sharing helper".to_owned()),
        Err(why) => Prepared::Untouched(why),
    }
}

/// Undoes the last live try into `app` with `daemon` (the testable core of `undo`).
#[cfg(test)]
pub(super) fn undo_live(store: &Store, daemon: &dyn Daemon) -> Result<live::Applied, String> {
    let last = store.last().ok_or("no receipt")?;
    let app = PathBuf::from(last.get_str("app").unwrap_or_default());
    let changes = live::undo_changes(&app, &last)?;
    let helper = undo_helper(&last);
    apply_with_helper(&app, &changes, &helper, store, daemon, &mut Phases::default())
}
