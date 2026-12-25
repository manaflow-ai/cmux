//! An MCP server started through `npx`, as npm renames it (part of `sidecar_census.rs`'s
//! accounting, `accounting.rs` `is_server`).
//!
//! npm sets its own `process.title` to `npm` and its positional args (`lib/npm.js`, "set using
//! only the positional args" so a secret in an option is never shown), and Node writes that title
//! over the process's argv: the kernel then reads `npm exec chrome-devtools-mcp@latest` followed
//! by empty words, never `node /usr/local/bin/npx -y chrome-devtools-mcp@latest`. Matched word by
//! word (`runs`), the server the harness started for `npx -y PKG` was therefore never its server:
//! it and everything under it (the package's own `node`, the headless Chrome it launched) read as
//! work the harness left running, and every idle session with such a server was refused
//! `not_idle (process)` for good. A customer's 45 finished Chief helpers, each with
//! `chrome-devtools-mcp` (whose install line is `npx chrome-devtools-mcp@latest`), kept 34
//! `claude` and 21 server-plus-Chrome trees (about 14 GB) up for days.
//!
//! So a direct child of the harness is the `npx` server too when its executable is the
//! interpreter the server's `npx` script runs (its `#!` line), its argv is one word, npm's title
//! for exactly the server's args (`npx_title`), then only empty words: what Node leaves of argv
//! after writing the title. Only a server whose program is npm's `npx` is read so.

use super::super::*;

/// The options of `npx` that take the next word as their value (`bin/npx-cli.js`, `opts`); one
/// written `--name=value` takes none.
const VALUE_OPTS: &[&str] =
    &["package", "p", "cache", "userconfig", "call", "c", "shell", "npm", "node-arg", "n"];

/// npm's title for `npx ARGS`: `npm exec`, then the positional args. `npx-cli.js` puts `--` before
/// the first word that is not an option (or keeps the `--` given), so it and every word after it
/// are positional; the options before it, with their values, are not in the title.
pub(super) fn npx_title(args: &[String]) -> String {
    let mut words = args.iter().map(String::as_str);
    let mut title = vec!["npm", "exec"];
    while let Some(word) = words.next() {
        if word == "--" {
            break;
        }
        if let Some(option) = word.strip_prefix('-').filter(|o| !o.is_empty()) {
            let name = option.trim_start_matches('-');
            if !name.contains('=') && VALUE_OPTS.contains(&name) {
                words.next();
            }
            continue;
        }
        title.push(word);
        break;
    }
    title.extend(words);
    title.join(" ")
}

/// Whether `s`'s program is npm's `npx`: its command, or the program `PATH` runs for it, is a
/// file named `npx`, or links to npm's `npx-cli.js`.
fn is_npx(s: &Sidecar) -> bool {
    let named = |p: &Path| p.file_name().is_some_and(|n| n == "npx" || n == "npx-cli.js");
    let program = s.resolved.as_deref().unwrap_or(&s.command);
    named(Path::new(program))
        || std::fs::canonicalize(program).ok().is_some_and(|real| named(&real))
}

/// Whether `who` is server `s`, an `npx` server, after npm renamed it (module docs).
pub(super) fn retitled(who: &crate::agent_host::tree::Identity, s: &Sidecar) -> bool {
    let Some(interpreter) = s.interpreter.as_deref() else { return false };
    let [title, rest @ ..] = who.argv.as_slice() else { return false };
    // The interpreter the `#!` line runs, or the same one moved (`moved_interpreter`).
    let runs_interpreter = runs_file(who, interpreter)
        || program_key(&who.exe).is_some_and(|key| interpreter_keys(interpreter).contains(&key));
    is_npx(s)
        && runs_interpreter
        && rest.iter().all(String::is_empty)
        && title.trim_end() == npx_title(&s.args)
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "npm_title_tests.rs"]
mod tests;
