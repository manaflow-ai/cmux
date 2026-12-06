//! Layout sizing, fenced resize, tab-split, and close command dispatch extracted from
//! `command_dispatch.rs`.

use super::*;
use cmux_tui_core::Actor;

pub(super) fn dispatch(
    mux: &Arc<Mux>,
    client: u64,
    actor: Actor,
    writer: &MessageWriter,
    cmd: Command,
) -> anyhow::Result<Value> {
    match cmd {
        Command::SetSplitRatio { split, ratio, transaction, expected_layout_revision } => {
            input_qos::note_drag(writer, transaction.is_some() && input_qos::from_app(&actor));
            cmd_panes::set_split_ratio(
                mux,
                client,
                actor,
                split,
                ratio,
                transaction,
                expected_layout_revision,
            )
        }
        Command::SetViewportPaneWidth { pane, width, transaction, expected_layout_revision } => {
            input_qos::note_drag(writer, transaction.is_some() && input_qos::from_app(&actor));
            cmd_panes::set_viewport_pane_width(
                mux,
                client,
                actor,
                pane,
                width,
                transaction,
                expected_layout_revision,
            )
        }
        Command::SetLayoutSizes { values, transaction, expected_layout_revision } => {
            input_qos::note_drag(writer, input_qos::from_app(&actor));
            cmd_panes::set_layout_sizes(
                mux,
                client,
                actor,
                values,
                transaction,
                expected_layout_revision,
            )
        }
        Command::MoveTabToSplit {
            surface,
            pane,
            edge,
            ratio,
            sizing,
            respawn,
            keep_focus,
            transaction,
        } => cmd_tabs::move_tab_to_split(
            mux,
            client,
            surface,
            pane,
            edge,
            ratio,
            sizing,
            respawn,
            keep_focus,
            transaction,
        ),
        Command::MoveTabGroupToSplit { group, pane, edge, ratio, sizing, transaction } => {
            cmd_tabs::move_tab_group_to_split(
                mux,
                actor,
                group,
                pane,
                edge,
                ratio,
                sizing,
                transaction,
            )
        }
        Command::CloseTabGroup { group, end_terminals, close_sizing } => {
            cmd_tabs::close_tab_group(mux, actor, group, end_terminals, close_sizing)
        }
        Command::CloseSurface { surface, close_sizing } => {
            cmd_tabs::close_surface(mux, actor, surface, close_sizing)
        }
        Command::CloseTabs {
            surfaces,
            end_terminals,
            transaction,
            reason,
            close_sizing,
            mutation,
        } => cmd_tabs::close_tabs(
            mux,
            client,
            surfaces,
            end_terminals,
            transaction,
            reason,
            close_sizing,
            mutation,
        ),
        Command::ClosePane { pane, end_terminals, close_sizing } => {
            cmd_panes::close_pane(mux, actor, pane, end_terminals, close_sizing)
        }
        _ => anyhow::bail!("unexpected command in layout dispatch"),
    }
}
