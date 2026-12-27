//! `terminal.get`: one terminal's row, with the two facts only a get carries.

use super::*;

/// `terminal.get`: the value `session.snapshot` lists for the terminal, read
/// from its own rows (its host, its durable record, the tabs that show it,
/// its live surface). Never the whole session snapshot: the bundled screen
/// detector reads one terminal per output burst, and a snapshot of every
/// workspace, screen and tab (each decorated from SQLite) per read held the
/// projection lock that every command of the session waits on, so a large
/// session's commands slowed with its size (a classic migration of 512
/// workspaces went O(n²)).
/// The selector resolves as `terminal.wait_exit`'s does, so the get also reads
/// an ended terminal with no tab, which `terminal.list` gives until a close.
pub(super) fn get_terminal(
    mux: &Mux,
    selectors: &ResourceSelectors,
) -> Result<Value, ResourceError> {
    let terminal_id = resolve_terminal_wait_exit_id(mux, selectors)?;
    // The snapshot publishes every terminal's pending directory before it
    // reads; this one's is enough. Outside the projection lock, as there:
    // publishing takes the state lock itself.
    let surface = mux.with_state(|state| state.terminal_catalog.get(&terminal_id).cloned());
    if let Some(surface) = &surface {
        surface.publish_pending_directory();
    }
    let mut terminal = mux
        .with_resource_projection(|registry, state| {
            Ok(terminal_value_locked(mux, registry, state, &terminal_id)?.map(|(value, _)| value))
        })
        .map_err(operation_failed)?
        .ok_or_else(|| ResourceError::not_found("terminal", terminal_id.as_str()))?;
    // Only a get carries the output end: in lists and change events it would
    // move with every byte of output. The output store's own lock only, after
    // the projection's; absent when this daemon holds no stream for it.
    if let Some((_, end)) = mux.output_store.stream_cursor(&terminal_id)
        && let Some(fields) = terminal.as_object_mut()
    {
        fields.insert("output_end_offset".into(), Value::String(end.to_string()));
    }
    // Only a get says whether any client's input, a person's keys included,
    // reached the terminal since this daemon has it: lists compare rows.
    if let Some(surface) = surface.filter(|surface| surface.kind() == crate::SurfaceKind::Pty)
        && let Some(fields) = terminal.as_object_mut()
        && let Some(extra) = fields.entry("extra").or_insert_with(|| json!({})).as_object_mut()
    {
        extra.insert("typed".into(), Value::Bool(surface.input_starts() > 0));
    }
    Ok(terminal)
}
