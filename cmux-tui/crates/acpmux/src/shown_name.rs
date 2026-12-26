//! Names other machines gave themselves (a host name in a heartbeat, a title), before a person
//! reads them: a machine may name itself with an escape sequence that drives the terminal, or
//! with a bidirectional mark that shows one name as another.

use serde_json::Value;

/// `text` on one line, without control characters and without the marks nobody sees: line
/// breaks and tabs are spaces, everything else of the kind is left out.
pub fn clean(text: &str) -> String {
    let shown: String = text
        .chars()
        .map(|c| if matches!(c, '\n' | '\r' | '\t' | '\u{2028}' | '\u{2029}') { ' ' } else { c })
        .filter(|c| !c.is_control() && !is_hidden(*c))
        .collect();
    shown.trim().to_owned()
}

/// Bidirectional embeddings, overrides, isolates and marks, invisible separators and tags.
/// The joiners U+200C and U+200D stay: scripts and emoji need them.
fn is_hidden(c: char) -> bool {
    matches!(
        c,
        '\u{061C}'
            | '\u{180E}'
            | '\u{200B}'
            | '\u{200E}'
            | '\u{200F}'
            | '\u{202A}'..='\u{202E}'
            | '\u{2060}'..='\u{206F}'
            | '\u{FEFF}'
            | '\u{E0000}'..='\u{E007F}'
    )
}

/// Every text in `value` as [`clean`] has it: the rows of a list, whichever field a name is in.
pub fn clean_all(value: &mut Value) {
    match value {
        Value::String(text) => {
            if text
                .chars()
                .any(|c| c.is_control() || is_hidden(c) || matches!(c, '\u{2028}' | '\u{2029}'))
            {
                *text = clean(text);
            }
        }
        Value::Array(items) => items.iter_mut().for_each(clean_all),
        Value::Object(fields) => fields.values_mut().for_each(clean_all),
        _ => {}
    }
}

/// `book` with every host name as [`clean`] has it, so no reader of it sees another. A host with
/// nothing left to show is named by its id.
pub(crate) fn clean_hosts(mut book: crate::mesh::AddressBook) -> crate::mesh::AddressBook {
    let shown = |host: &mut String, id: &str| {
        let name = clean(host);
        *host = if name.is_empty() && !host.is_empty() { id.to_owned() } else { name };
    };
    for daemon in &mut book.daemons {
        shown(&mut daemon.host, &daemon.daemon_id);
    }
    for session in &mut book.sessions {
        shown(&mut session.host, &session.daemon_id);
    }
    book
}

#[cfg(all(test, acpmux_tests_rest))]
mod tests {
    use serde_json::json;

    /// `cmux machine list` printed a host name as the machine sent it: `mac\x1b[2J` cleared the
    /// reader's screen, and `\u{202E}` turned the rest of the row around.
    #[test]
    fn a_host_name_drives_no_terminal() {
        assert_eq!(super::clean("mac\u{1b}[2J\u{1b}]0;x\u{7}"), "mac[2J]0;x");
        assert_eq!(super::clean("\u{202E}oidu\u{2066}ts\u{200F}\n b\u{9b}"), "oiduts  b");
        assert_eq!(super::clean("Studio de Zoé 👩‍💻"), "Studio de Zoé 👩‍💻");
        let mut rows = json!([{"name": "a\u{202E}b", "savedAs": ["c\u{7}"], "n": 1}]);
        super::clean_all(&mut rows);
        assert_eq!(rows, json!([{"name": "ab", "savedAs": ["c"], "n": 1}]));
    }

    #[test]
    fn the_address_book_holds_no_raw_host_name() {
        let book = serde_json::from_value(json!({
            "daemons": [{"daemonId": "k", "host": "mac\u{1b}[2J"}, {"daemonId": "k2", "host": "\u{7}"}],
            "sessions": [{"name": "s", "sessionId": "1", "host": "mac\u{1b}[2J", "daemonId": "k"}],
        }));
        let book = super::clean_hosts(book.unwrap());
        let hosts: Vec<&str> = book.daemons.iter().map(|d| d.host.as_str()).collect();
        assert_eq!((hosts, book.sessions[0].host.as_str()), (vec!["mac[2J", "k2"], "mac[2J"));
    }
}
