//! Which machine's rows a section takes, and whole-machine moves: sending another machine's rows home, gathering a
//! machine's rows, and forgetting a machine.

use super::model::*;
use super::reduce::{Tx, ensure_machine_section, place};

/// Whether a workspace of `session` may sit in `section` at `parent`. A
/// machine section lists its own machine's rows, and loose workspaces of other
/// machines: the sidebar draws the machines as one list, where `cmux ssh` puts
/// its workspace right below the current one, as Cmd-N does. A group holds one
/// machine's workspaces, and a remote group (`host_group`) only its host's.
pub(crate) fn takes_workspace(section: &Section, parent: Option<&str>, session: &str) -> bool {
    section
        .kind
        .machine()
        .is_none_or(|owner| owner == session || (parent.is_none() && !section.host_group))
}

/// Puts every other machine's loose workspace of machine section `id` last in
/// its own machine's section, in order.
pub(super) fn send_guests_home(tx: &mut Tx, id: &str) -> Result<(), Refusal> {
    let Some(owner) = tx.doc.section(id).and_then(|s| s.kind.machine()).map(str::to_string) else {
        return Ok(());
    };
    let guests: Vec<(ItemId, String)> = tx
        .doc
        .list(id, None)
        .filter_map(|item| Some((item.id.clone(), item.body.workspace()?.session_id.clone())))
        .filter(|(_, session)| *session != owner)
        .collect();
    for (item, session) in guests {
        let home = ensure_machine_section(tx, &session);
        place(tx, std::slice::from_ref(&item), &Target::end(&home))?;
    }
    Ok(())
}

/// Puts `session`'s loose workspaces that other machines' lists hold last in its own section `home`, in order.
pub(super) fn bring_rows_home(tx: &mut Tx, session: &str, home: &str) -> Result<(), Refusal> {
    let lists: Vec<SectionId> = tx
        .doc
        .sections()
        .iter()
        .filter(|section| section.kind.machine().is_some_and(|owner| owner != session))
        .map(|section| section.id.clone())
        .collect();
    let mut away: Vec<ItemId> = Vec::new();
    for list in &lists {
        let rows = tx.doc.list(list, None);
        away.extend(
            rows.filter(|item| item.body.workspace().is_some_and(|r| r.session_id == session))
                .map(|item| item.id.clone()),
        );
    }
    place(tx, &away, &Target::end(home))
}

/// [`Op::MachineForget`]: the machine section of `session` with everything
/// in it, and each item that places one of its workspaces in another section,
/// with the groups there that it leaves empty. One pass over the items: it
/// runs once per machine that went away, never per interaction.
pub(super) fn forget_machine(tx: &mut Tx, session: &str) -> Result<(), Refusal> {
    let section = tx.doc.machine_section(session).map(|section| section.id.clone());
    if let Some(section) = &section {
        send_guests_home(tx, section)?;
    }
    let mut gone: Vec<ItemId> = Vec::new();
    let mut parents: Vec<(SectionId, ItemId)> = Vec::new();
    for item in tx.doc.items_unordered() {
        let in_section = section.as_deref() == Some(item.section.as_str());
        let placed_elsewhere =
            item.body.workspace().is_some_and(|reference| reference.session_id == session);
        if !in_section && !placed_elsewhere {
            continue;
        }
        gone.push(item.id.clone());
        if !in_section && let Some(parent) = &item.parent {
            parents.push((item.section.clone(), parent.clone()));
        }
    }
    gone.sort_unstable();
    for id in &gone {
        tx.remove_item(id);
    }
    // Each group outside the machine section that it leaves empty goes, up the tree.
    for (section, parent) in parents {
        let mut emptied = Some(parent);
        while let Some(parent) = emptied {
            let Some(group) = tx.doc.item(&parent) else { break };
            if tx.doc.list_len(&section, Some(parent.as_str())) != 0 {
                break;
            }
            emptied = group.parent.clone();
            tx.remove_item(&parent);
        }
    }
    if let Some(id) = section {
        tx.remove_section(&id);
    }
    Ok(())
}

/// Where a new group of `items` goes when asked to form at `target`: a group
/// holds one machine's workspaces, so one formed from a row another machine's
/// list holds goes to that row's own machine's section.
pub(super) fn group_home(tx: &mut Tx, items: &[ItemId], target: Target) -> Target {
    let session = items.first().and_then(|id| tx.doc.item(id)).and_then(|item| {
        let session = &item.body.workspace()?.session_id;
        let list = tx.doc.section(&target.section)?;
        let guest = item.section == target.section && item.parent.is_none();
        (guest && !takes_workspace(list, Some(""), session)).then(|| session.clone())
    });
    match session {
        Some(session) => Target::end(&ensure_machine_section(tx, &session)),
        None => target,
    }
}
