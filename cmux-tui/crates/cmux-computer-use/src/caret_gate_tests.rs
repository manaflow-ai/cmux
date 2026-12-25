//! Reads the macOS engine's source, on every platform: a field the person types in is never
//! written behind their back. It reads the whole folder, so code that moves to another file
//! stays covered.

use std::path::Path;

/// Every source file of `platform/macos` but its tests: its path there (with `/`) and its text.
fn sources() -> Vec<(String, String)> {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("src/platform/macos");
    let mut folders = vec![root.clone()];
    let mut files = Vec::new();
    while let Some(folder) = folders.pop() {
        for entry in std::fs::read_dir(&folder).expect("the macOS sources") {
            let path = entry.expect("a folder entry").path();
            let name =
                path.strip_prefix(&root).expect("inside").to_string_lossy().replace('\\', "/");
            if path.is_dir() {
                folders.push(path);
            } else if name.ends_with(".rs") && !name.ends_with("tests.rs") {
                files.push((name, std::fs::read_to_string(&path).expect("a source file")));
            }
        }
    }
    files
}

/// Whether `line` starts a function, whatever comes before its `fn`.
fn fn_start(line: &str) -> bool {
    let mut rest = line.trim_start();
    if let Some(after) = rest.strip_prefix("pub") {
        rest = match after.strip_prefix('(') {
            Some(scope) => scope.split_once(')').map_or("", |(_, after)| after),
            None => after,
        }
        .trim_start();
    }
    for word in ["const ", "async ", "unsafe ", "extern \"C\" "] {
        rest = rest.strip_prefix(word).unwrap_or(rest);
    }
    rest.starts_with("fn ")
}

/// Every targeted write into a field (its value, selected text, selection
/// or focus, or an attribute named at run time) in any file of
/// `platform/macos` goes through the one caret gate (`persons_caret_write`), or
/// through `gated`, which refuses the person's app outright, or carries a
/// `caret-gate:` note saying why it is not a field write (each listed
/// here). `focus_and_select` is called only inside `gated`. A new write
/// site must be added here, gated.
#[test]
fn every_targeted_field_write_goes_through_the_caret_gate() {
    let files = sources();
    let writes = [
        "set(\"AXSelectedText\"",
        "set(\"AXValue\"",
        "set_selected_range(",
        "set(\"AXFocused\"",
        "set(attr",
    ];
    // Inside a gate call: the write is on the call's line, or in a block
    // (its closure) opened on a line that makes the call.
    let gate = |l: &str| {
        l.contains("persons_caret_write(")
            || l.contains("gated(d, t,")
            || l.contains("gated(d, &t,")
    };
    let mut sites = Vec::new();
    let mut exempt = Vec::new();
    for (file, src) in &files {
        let lines: Vec<&str> = src.lines().collect();
        for (i, line) in lines.iter().enumerate() {
            if line.trim_start().starts_with("//")
                || fn_start(line)
                || !writes.iter().any(|w| line.contains(w))
            {
                continue;
            }
            let start = (0..=i).rev().find(|&j| fn_start(lines[j])).expect("an enclosing fn");
            let after_fn = lines[start].split("fn ").nth(1).unwrap_or("");
            let name: String =
                after_fn.chars().take_while(|c| c.is_alphanumeric() || *c == '_').collect();
            if line.contains("// caret-gate:") {
                exempt.push(format!("{file}:{name}"));
                continue;
            }
            let mut gated = gate(line);
            let mut depth = 0i32;
            for j in (start..i).rev() {
                let l = lines[j];
                depth += l.matches('}').count() as i32 - l.matches('{').count() as i32;
                if depth < 0 {
                    // A block enclosing the write opens on line j.
                    if gate(l) {
                        gated = true;
                        break;
                    }
                    depth = 0;
                }
            }
            sites.push((format!("{file}:{name}"), gated, i + 1));
        }
        for (i, line) in lines.iter().enumerate() {
            if line.contains("focus_and_select(")
                && !fn_start(line)
                && !line.trim_start().starts_with("//")
            {
                assert!(
                    line.contains("gated(d, t,"),
                    "{file}:{}: focus_and_select outside gated",
                    i + 1
                );
            }
        }
    }
    for (name, gated, line) in &sites {
        assert!(
            *gated || name == "actions.rs:focus_and_select",
            "{name} (line {line}) writes outside the caret gate"
        );
    }
    let mut names: Vec<&str> = sites.iter().map(|(n, _, _)| n.as_str()).collect();
    names.sort_unstable();
    names.dedup();
    assert_eq!(
        names,
        [
            "actions.rs:focus_and_select",
            "actions.rs:type_text",
            "actions/insert.rs:ax_insert",
            "actions/slider.rs:ax_scroll_run",
            "actions/slider.rs:slider_drag",
            "actions/values.rs:set_value",
            "actions/values.rs:write_attribute",
            "actions/web_field.rs:caret_off_and_back",
            "actions/web_field.rs:web_focus",
            "actions/web_field.rs:web_value_write",
        ],
        "a new field write site: route it through persons_caret_write and list it here"
    );
    exempt.sort_unstable();
    assert_eq!(
        exempt,
        [
            "actions/values.rs:write_attribute",
            "actions/web_field.rs:show_web_content",
            "mod.rs:restore_focus"
        ],
        "a new caret-gate exemption: say why it is not a field write and list it here"
    );
}
