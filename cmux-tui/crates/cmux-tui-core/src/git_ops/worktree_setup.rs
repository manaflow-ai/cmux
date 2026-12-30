//! Thin daemon RPC wrapper over [`cmux_tui_git::git_ops::worktree_setup`],
//! wiring `git.worktree.setup` and `git.worktree.setup.run` to `Mux` and the
//! mutation ledger.

use std::path::Path;
use std::sync::Arc;

use serde_json::{Value, json};

pub(super) use cmux_tui_git::git_ops::worktree_setup::*;

/// `git.worktree.setup`: the recipe of the repository a request names, and
/// the setup of its worktree with the output from `since`.
pub(super) fn dispatch(
    mux: &Arc<crate::Mux>,
    request: &crate::resource_router::ParsedResourceRequest,
) -> Result<Value, crate::resource::ResourceError> {
    const OPERATION: &str = "git.worktree.setup";
    // A decimal string, as every 64-bit number on the wire.
    let since = match request.fields.get("since") {
        Some(Value::String(text)) => text.parse::<u64>().unwrap_or(0),
        Some(value) => value.as_u64().unwrap_or(0),
        None => 0,
    };
    let target = super::mutation::Target::resolve(mux, request, OPERATION)?;
    let main = cmux_git::main_root(target.common_dir()).map(Path::to_path_buf);
    let project = main.clone().unwrap_or_else(|| target.common_dir().to_path_buf());
    let recipe = super::worktree_recipe::resolve(mux, main.as_deref(), &project);
    let root = &resolved(&target.repository.root);
    let mut recipe_value = recipe.value();
    if let Some(fingerprint) = recipe.consent() {
        let approved = approvals::approved(&OwnFolder::open(target.common_dir()), &fingerprint);
        put(
            &mut recipe_value,
            "approval",
            json!({"fingerprint": fingerprint, "approved": approved}),
        );
    }
    let mut value = json!({
        "root": root.to_string_lossy(),
        "recipe": recipe_value,
    });
    if let Some(main) = &main {
        put(&mut value, "main_root", json!(main.to_string_lossy()));
    }
    // The main checkout is set up by its user, not by cmux.
    let linked = main.as_deref().is_none_or(|main| !same_folder(main, root));
    let run = if linked {
        read(root, target.git_dir(), target.common_dir(), since)
    } else {
        json!({"state": "none", "output": "", "output_start": "0", "output_end": "0"})
    };
    put(&mut value, "run", run);
    Ok(value)
}

/// `git.worktree.setup.run`: runs the setup of the linked worktree a
/// request names from its start, after the person read its recipe.
/// `approve`, the fingerprint of the recipe they read (the `approval` of a
/// `git.worktree.setup` read), keeps their yes first; a recipe that changed
/// since is refused with `recipe_changed`, one never approved with
/// `approval_required`, and a setup that runs now with `setup_running`.
pub(super) fn dispatch_run(
    mux: &Arc<crate::Mux>,
    request: &crate::resource_router::ParsedResourceRequest,
) -> Result<Value, crate::resource::ResourceError> {
    use super::checkpoint::ledger;
    use super::mutation::refused;
    const OPERATION: &str = "git.worktree.setup.run";
    let key = super::mutation::key(request);
    let target = super::mutation::Target::resolve(mux, request, OPERATION)?;
    let fingerprint = target.fingerprint(request);
    target.exclusive(OPERATION, || {
        if let Some(replayed) = ledger::prior(mux, &key, OPERATION, &fingerprint)? {
            return Ok(replayed);
        }
        let main = cmux_git::main_root(target.common_dir()).map(Path::to_path_buf);
        let root = resolved(&target.repository.root);
        if main.as_deref().is_none_or(|main| same_folder(main, &root)) {
            let message = "the main checkout is set up by its user: name a worktree cmux made";
            return Err(refused(OPERATION, "not_a_worktree", message, Value::Null));
        }
        let project = main.clone().unwrap_or_else(|| target.common_dir().to_path_buf());
        let resolved_recipe = super::worktree_recipe::resolve(mux, main.as_deref(), &project);
        let place = Place::new(root, main, target.git_dir(), target.common_dir());
        if let Some(consent) = resolved_recipe.consent()
            && !approvals::approved(&place.shared, &consent)
        {
            let extra = json!({"fingerprint": consent});
            match request.fields.get("approve").and_then(Value::as_str) {
                Some(answer) if answer == consent => {
                    if let Err(error) = approvals::approve(&place.shared, &consent) {
                        let message = format!("the answer could not be kept: {error}");
                        return Err(refused(OPERATION, "store_failed", message, extra));
                    }
                }
                Some(_) => {
                    let message = "the recipe changed after it was read: read it again";
                    return Err(refused(OPERATION, "recipe_changed", message, extra));
                }
                None => {
                    let message =
                        "the repository's setup runs once the person approves it (approve)";
                    return Err(refused(OPERATION, "approval_required", message, extra));
                }
            }
        }
        let value = rerun(place, resolved_recipe.recipe).map_err(|NotRun::Running(state)| {
            let message = "a setup runs in this worktree now";
            refused(OPERATION, "setup_running", message, json!({"state": state}))
        })?;
        ledger::commit(mux, &key, OPERATION, &fingerprint, &value, false, &request.actor)
    })
}
