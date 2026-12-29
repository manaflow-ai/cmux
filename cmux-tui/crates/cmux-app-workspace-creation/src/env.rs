//! The environment of a new workspace's first terminal (`WorkspaceSpawn.terminalEnvironment`) and the
//! placement keys agent hooks and the `cmux` CLI read in it (`DaemonConnection.placementEnvironment`).

use std::collections::BTreeMap;

/// The terminal's tab id, in the old app's form.
pub const SURFACE_KEY: &str = "CMUX_SURFACE_ID";
/// The same id under the old app's second name.
pub const PANEL_KEY: &str = "CMUX_PANEL_ID";
/// The workspace key, in the old app's form; only when the workspace is known.
pub const WORKSPACE_KEY: &str = "CMUX_WORKSPACE_ID";

/// Lookup table mapping ASCII hex bytes to uppercase ASCII hex, and all other bytes to `0`.
const UPPER_HEX: [u8; 256] = [
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, b'0', b'1', b'2', b'3', b'4', b'5', b'6', b'7',
    b'8', b'9', 0, 0, 0, 0, 0, 0, 0, b'A', b'B', b'C', b'D', b'E', b'F', 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, b'A', b'B', b'C', b'D', b'E', b'F', 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
];

/// Uppercase 8-4-4-4-12 form of a UUID or 32-hex id (the old app's ids); any other `raw` comes back
/// as it is. Dashes anywhere are dropped first, so a dashed UUID and its bare hex give one form.
pub fn uuid_form(raw: &str) -> String {
    if raw.len() < 32 {
        return raw.to_owned();
    }
    let mut buf = [b'-'; 36];
    let mut hex_count = 0usize;
    let mut out_pos = 0usize;
    for &b in raw.as_bytes() {
        if b == b'-' {
            continue;
        }
        let upper = UPPER_HEX.get(usize::from(b)).copied().unwrap_or(0);
        if upper == 0 || hex_count == 32 {
            return raw.to_owned();
        }
        if matches!(hex_count, 8 | 12 | 16 | 20) {
            out_pos += 1;
        }
        if let Some(slot) = buf.get_mut(out_pos) {
            *slot = upper;
        }
        out_pos += 1;
        hex_count += 1;
    }
    if hex_count != 32 {
        return raw.to_owned();
    }
    String::from_utf8(buf.to_vec()).unwrap_or_else(|_| raw.to_owned())
}

fn insert_placement_environment(
    env: &mut BTreeMap<String, String>,
    workspace: Option<&str>,
    terminal: &str,
) {
    let surface = uuid_form(terminal);
    env.insert(SURFACE_KEY.to_owned(), surface.clone());
    env.insert(PANEL_KEY.to_owned(), surface);
    if let Some(workspace) = workspace {
        env.insert(WORKSPACE_KEY.to_owned(), uuid_form(workspace));
    }
}

/// The placement keys for a terminal with id `terminal`: `CMUX_SURFACE_ID` and `CMUX_PANEL_ID`, and
/// `CMUX_WORKSPACE_ID` only when `workspace` is known.
pub fn placement_environment(workspace: Option<&str>, terminal: &str) -> BTreeMap<String, String> {
    let mut env = BTreeMap::new();
    insert_placement_environment(&mut env, workspace, terminal);
    env
}

/// The first terminal's environment: `app` (this Mac's launch identity; empty on a Cloud machine),
/// then the room's `room`, then the caller's `caller`, then the placement keys of `workspace` and
/// `terminal`; a later one wins.
pub fn terminal_environment(
    app: &BTreeMap<String, String>,
    room: Option<&BTreeMap<String, String>>,
    caller: &BTreeMap<String, String>,
    workspace: &str,
    terminal: &str,
) -> BTreeMap<String, String> {
    let mut vars = app.clone();
    if let Some(room) = room {
        for (k, v) in room {
            vars.insert(k.clone(), v.clone());
        }
    }
    for (k, v) in caller {
        vars.insert(k.clone(), v.clone());
    }
    insert_placement_environment(&mut vars, Some(workspace), terminal);
    vars
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn uuid_form_dashes_32_hex() {
        assert_eq!(
            uuid_form("0123456789abcdef0123456789abcdef"),
            "01234567-89AB-CDEF-0123-456789ABCDEF"
        );
        assert_eq!(
            uuid_form("01234567-89ab-cdef-0123-456789abcdef"),
            "01234567-89AB-CDEF-0123-456789ABCDEF"
        );
        assert_eq!(uuid_form("ws-1"), "ws-1");
        assert_eq!(
            uuid_form("0123456789abcdef0123456789abcdeg"),
            "0123456789abcdef0123456789abcdeg"
        );
        assert_eq!(uuid_form(""), "");
        assert_eq!(
            uuid_form("--01234567--89ab--cdef--0123--456789abcdef--"),
            "01234567-89AB-CDEF-0123-456789ABCDEF"
        );
        // 31 and 33 hex digits return raw verbatim.
        assert_eq!(uuid_form("0123456789abcdef0123456789abcde"), "0123456789abcdef0123456789abcde");
        assert_eq!(
            uuid_form("0123456789abcdef0123456789abcdef0"),
            "0123456789abcdef0123456789abcdef0"
        );
        // Multi-byte UTF-8 input >= 32 bytes returns raw verbatim.
        let utf8 = "éééééééééééééééééééééééééééééééé";
        assert_eq!(uuid_form(utf8), utf8);
    }

    #[test]
    fn terminal_environment_precedence_and_direct_placement() {
        let mut app = BTreeMap::new();
        app.insert("A".into(), "app".into());
        app.insert(SURFACE_KEY.into(), "old".into());
        let mut room = BTreeMap::new();
        room.insert("A".into(), "room".into());
        room.insert("B".into(), "room".into());
        let mut caller = BTreeMap::new();
        caller.insert("B".into(), "caller".into());
        let env = terminal_environment(
            &app,
            Some(&room),
            &caller,
            "0123456789abcdef0123456789abcdef",
            "fedcba9876543210fedcba9876543210",
        );
        assert_eq!(env.get("A").map(String::as_str), Some("room"));
        assert_eq!(env.get("B").map(String::as_str), Some("caller"));
        assert_eq!(
            env.get(SURFACE_KEY).map(String::as_str),
            Some("FEDCBA98-7654-3210-FEDC-BA9876543210")
        );
        assert_eq!(
            env.get(PANEL_KEY).map(String::as_str),
            Some("FEDCBA98-7654-3210-FEDC-BA9876543210")
        );
        assert_eq!(
            env.get(WORKSPACE_KEY).map(String::as_str),
            Some("01234567-89AB-CDEF-0123-456789ABCDEF")
        );
    }
}
