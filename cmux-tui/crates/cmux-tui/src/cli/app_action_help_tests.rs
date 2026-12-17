use super::*;

#[test]
fn a_scope_lists_its_offered_verbs_one_line_each_with_the_title() {
    let text = section("tab").expect("tab has app verbs");
    let row = text.lines().find(|line| line.trim_start().starts_with("new-mac-screen "));
    let row = row.expect("new-mac-screen is listed");
    assert!(row.ends_with("Screen Sharing"), "{row}");
    assert!(text.lines().any(|line| line.trim_start().starts_with("new-browser ")));
    assert!(text.lines().any(|line| line.trim_start().starts_with("stop-mac-screen-viewing ")));
    assert_eq!(section("cloud"), None, "cloud keeps its own help");
    assert_eq!(section("no-such-scope"), None);
}

#[test]
fn titles_start_in_one_column_per_scope() {
    for scope in scopes().filter(|scope| has_section(scope)) {
        let text = section(scope).expect("section");
        let rows = text.lines().skip(3).collect::<Vec<_>>();
        assert_eq!(rows.len(), verbs(scope).count(), "{scope}: one line per verb");
        // Rows follow the sorted verbs; a verb may be several words (`chat channel create`).
        let columns = rows
            .iter()
            .zip(offered()[scope].iter())
            .filter_map(|(line, (verb, title))| {
                let rest = line.strip_prefix("  ")?.strip_prefix(verb.as_str())?;
                (verb.len() <= VERB_COLUMN && !title.is_empty())
                    .then(|| 2 + verb.len() + rest.len() - rest.trim_start().len())
            })
            .collect::<std::collections::BTreeSet<_>>();
        assert!(columns.len() <= 1, "{scope}: titles start at columns {columns:?}");
    }
}

/// `cmux remote disconnect --help` and every other offered verb get their own help (the Cloud and
/// remote command matrix): usage with the catalog's arguments, never the scope's whole help.
#[test]
fn every_offered_verb_has_its_own_help() {
    let open = verb_help("remote", "open-terminal-here").expect("offered");
    assert!(
        open.starts_with(
            "usage: cmux remote open-terminal-here --machine <machine> [--direction right|down|left|up] [--cwd <value>]\n"
        ),
        "{open}"
    );
    assert!(open.contains("`cmux action describe \"remote open-terminal-here\" --json`"), "{open}");
    let forget = verb_help("remote", "forget").expect("offered");
    assert!(forget.starts_with("usage: cmux remote forget [--confirm]\n"), "{forget}");
    for scope in scopes().filter(|scope| has_section(scope)) {
        for verb in verbs(scope) {
            let text = verb_help(scope, verb).unwrap_or_else(|| panic!("{scope} {verb}"));
            assert!(text.contains(&format!("cmux {scope} {verb}")), "{text}");
        }
    }
    assert_eq!(verb_help("cloud", "new"), None);
    assert_eq!(verb_help("remote", "no-such-verb"), None);
}

#[test]
fn compact_catalog_preserves_help_and_argument_metadata_in_source_order() {
    let doc: Value = serde_json::from_str(&ACTION_SURFACES.inflate()).expect("embedded catalog");
    let original = doc["actions"].as_array().expect("actions");
    let projected = catalog();
    assert_eq!(projected.len(), original.len());
    assert!(std::ptr::eq(projected, catalog()), "projection is reused");
    for (row, entry) in original.iter().zip(projected) {
        assert_eq!(entry.id.as_deref(), row["id"].as_str());
        assert_eq!(entry.cli_name.as_deref(), row["cli_name"].as_str());
        assert_eq!(entry.offered, row["cli"] == "offered");
        assert_eq!(entry.title, row["title"].as_str().unwrap_or_default());
        assert_eq!(entry.usage_suffix, usage_line("", row));
        let args: Vec<&str> = row["args"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|arg| arg["name"].as_str())
            .collect();
        let required: Vec<&str> = row["args"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|arg| arg["required"].as_bool() == Some(true))
            .filter_map(|arg| arg["name"].as_str())
            .collect();
        assert_eq!(entry.arguments.iter().map(String::as_str).collect::<Vec<_>>(), args);
        assert_eq!(entry.required.iter().map(String::as_str).collect::<Vec<_>>(), required);
    }
}
