//! The lead sentence of each generated tool's description.

/// The lead sentence of a tool description.
pub(super) fn summary(wire: &str, target: &str) -> String {
    let mut parts = wire.split('.');
    let _resource = parts.next();
    let action = parts.collect::<Vec<_>>().join(" ").replace('_', " ");
    match action.as_str() {
        "list" => format!("List the session's {target}s"),
        "get" => format!("Show one {target}"),
        "create" => format!("Create a {target}"),
        "close" => format!("Close a {target}"),
        "rename" => format!("Rename a {target}"),
        "update" => format!("Change a {target}'s properties"),
        "move" => format!("Move a {target}"),
        "focus" => format!("Focus a {target} in the session"),
        "delete" => format!("Delete a {target}"),
        "pin" | "unpin" => format!("{} a {target}", capitalized(&action)),
        "set" => format!("Set the {target}"),
        "clear" => format!("Clear the {target}"),
        "append" => format!("Append a line to the {target}"),
        "reopen" => format!("Reopen a {target}"),
        "run" => format!("Run a command in a new terminal of the {target}"),
        "create terminal" => "Open a terminal tab in a pane".into(),
        "create browser" => "Open a browser tab in a pane".into(),
        "open url" => "Open a web link on a workspace's right side, reusing its browser tab".into(),
        "split" => "Split a pane and open a new one beside it".into(),
        "swap" => "Swap two panes".into(),
        "zoom" => "Zoom or unzoom a pane".into(),
        "neighbor get" => "Find the pane next to a pane in a direction".into(),
        "focus direction" => "Focus the neighboring pane in a direction".into(),
        "split ratio set" => "Set the ratio of a split".into(),
        "viewport width set" => "Set a pane's column width".into(),
        "input write" => format!("Type text or bytes into a {target}"),
        "input keys" => format!("Send key presses to a {target}"),
        "input mouse" => format!("Send a mouse event to a {target}"),
        "input focus" => format!("Send a focus-in or focus-out event to a {target}"),
        "input key" => format!("Send a key press to a {target}"),
        "input text" => format!("Type text into a {target}"),
        "input wheel" => format!("Send a scroll-wheel event to a {target}"),
        "screen read" => "Read a terminal's visible screen as text".into(),
        "history read" => "Read a terminal's scrollback history".into(),
        "history clear" => "Clear a terminal's scrollback history".into(),
        "output read" => "Read a terminal's output after a cursor".into(),
        "state read" => "Read a terminal's modes and cursor state".into(),
        "process get" => "Show the process that runs in a terminal".into(),
        "wait" => "Wait until text appears on a terminal's screen, or the timeout".into(),
        "wait exit" => "Wait until a terminal's process exits, or the timeout".into(),
        "copy" => "Copy text from a terminal's screen or history".into(),
        "viewport scroll" => "Scroll a terminal's viewport".into(),
        "project" => "Show a terminal in another tab".into(),
        "layout apply" => "Replace a workspace's layout".into(),
        "layout export" => "Export a screen's layout".into(),
        "layout undo" => "Undo the last layout change of a screen".into(),
        "place" => "Place a workspace in a window or room".into(),
        "placement list" => "List where workspaces are placed".into(),
        "add tabs" | "remove tabs" | "add screens" | "remove screens" => {
            format!("{} of a {target}", capitalized(&action))
        }
        "ungroup" => format!("Dissolve a {target}, keeping its members"),
        "save" => format!("Save a {target}"),
        "follow" => format!("Follow a {target}"),
        "ack" => "Mark notifications read".into(),
        "report" => "Report an agent's state for a terminal".into(),
        "navigate" => "Navigate a browser to a URL".into(),
        "back" | "forward" => format!("Go {action} in a browser's history"),
        // retry-prompt-ok: what the browser_reload tool does, for agents; no prompt
        "reload" => "Reload a browser's page".into(),
        "activate" => format!("Activate a {target}"),
        "profile list" => "List the browser profiles: names and ids, never their data".into(),
        "profile create" => "Create an empty browser profile".into(),
        "profile open" => "Open a browser tab in a browser profile".into(),
        "tab set profile" => "Move a browser tab to another browser profile".into(),
        _ => format!("{} a {target}", capitalized(&action)),
    }
}

fn capitalized(text: &str) -> String {
    let mut characters = text.chars();
    match characters.next() {
        Some(first) => first.to_uppercase().chain(characters).collect(),
        None => String::new(),
    }
}
