//! git for files that another machine chose. A repository's own settings are not the only ones
//! that name programs: the person's can name one by a path that git reads from the checkout's top
//! (`core.hooksPath = .githooks`), which in such files is the other machine's program. Each script
//! that runs git on them goes through one of these.

use std::process::Command;

/// Starts no program for `core.hooksPath` and `core.fsmonitor`, and none later on its own. A
/// submodule is never fetched or written along.
const NONE: [(&str, &str); 7] = [
    ("core.hooksPath", "/dev/null"),
    ("core.fsmonitor", "false"),
    ("core.attributesFile", "/dev/null"),
    ("gc.auto", "0"),
    ("maintenance.auto", "false"),
    ("submodule.recurse", "false"),
    ("fetch.recurseSubmodules", "false"),
];

/// The attributes of a repository's files that make git write one otherwise than it keeps it: a
/// few bytes of it can stand for many (`ident`, `working-tree-encoding`), or name a filter. This
/// file is read before each `.gitattributes`.
pub(super) const ATTRIBUTES: &str = ".git/info/attributes";
const AS_KEPT: &str = "* -text -ident !filter !working-tree-encoding";
/// What stays of it in a repository that names `working-tree-encoding`: its files are here as git
/// keeps them, and are read so too.
pub(super) const UTF8: &str = "* !working-tree-encoding\n";

/// The most that one file may be here (`ulimit -f`, in blocks of 512 or 1024 bytes).
const BLOCKS: u64 = super::pack::MAX_UNPACKED / 512;

/// The most memory that git takes for one object (`GIT_ALLOC_LIMIT`). It holds each file of up to
/// 512 MiB whole (`core.bigFileThreshold`), and every other object of any size.
const ALLOC: &str = "1g";

/// Adds one setting for each git that the script starts, over every settings file.
const ADD: &str = r#"acpmux_git() {
  export "GIT_CONFIG_KEY_$acpmux_n=$1" "GIT_CONFIG_VALUE_$acpmux_n=$2"
  acpmux_n=$((acpmux_n + 1)); export GIT_CONFIG_COUNT=$acpmux_n
}
"#;

/// The fixed `script` for files that another machine sent: its git reads no settings but the
/// repository's, which was made here, so it knows no hooks, filters, templates or attributes of
/// the person. It ends at once when this machine's git is too old to be told so. A Git LFS file
/// stays a pointer.
pub(super) fn alone(script: &str) -> String {
    let mut said = String::from(
        "unset $(git rev-parse --local-env-vars) GIT_EXTERNAL_DIFF GIT_ATTR_SOURCE\n\
         export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_ATTR_NOSYSTEM=1 \
         GIT_TEMPLATE_DIR=\nacpmux_n=0\n",
    );
    said.push_str(&format!("export GIT_ALLOC_LIMIT={ALLOC}\n"));
    // Kept as the pack that it is: written one by one, its objects would take what they stand for.
    // One thread, since each holds objects of its own.
    let packed = [("fetch.unpackLimit", "1"), ("transfer.unpackLimit", "1"), ("pack.threads", "1")];
    let settings = NONE.iter().chain(&packed);
    said.push_str(&with(
        &settings.map(|(key, value)| ((*key).to_owned(), (*value).to_owned())).collect::<Vec<_>>(),
    ));
    said.push_str(
        "[ \"$(git config core.hooksPath)\" = /dev/null ] || \
         { echo \"git is too old here for another machine's files\" >&2; exit 7; }\n",
    );
    said.push_str(&format!(
        "ulimit -f {BLOCKS} 2>/dev/null || :\nacpmux_as_kept() {{\n  \
         mkdir -p -- \"$1/.git/info\" && printf '%s\\n' '{AS_KEPT}' >\"$1/{ATTRIBUTES}\"\n}}\n",
    ));
    said.push_str(script);
    said
}

/// `text` of another machine as a terminal shows it: no character of it is an instruction.
pub(super) fn shown(text: &str) -> String {
    let odd = |c: char| {
        (c.is_control() && !matches!(c, '\n' | '\t'))
            || matches!(c, '\u{200e}' | '\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
    };
    if !text.contains(odd) {
        return text.to_owned();
    }
    text.chars()
        .map(|c| if odd(c) { c.escape_default().to_string() } else { c.to_string() })
        .collect()
}

/// What of the person's settings [`guarded`] has to know.
const LISTED: [&str; 4] =
    ["config", "--null", "--get-regexp", r"^(filter\..*\.(smudge|process|clean)|hook\..*\..*)$"];

/// The fixed `script` that makes a checkout of a branch that another machine named, from its
/// origin. That needs the person's settings (credentials, Git LFS): all but those that can name a
/// program in the checkout, and its hooks.
pub(super) fn from_origin(script: &str) -> String {
    match listing(&mut Command::new("git")) {
        Some(listed) => guarded(script, &listed),
        None => UNLISTED.to_owned(),
    }
}

/// In place of a checkout, when nobody knows what of the person's settings must be off.
const UNLISTED: &str = "echo \"git did not list your settings here, so no checkout was made. \
     To see why, run: git config --list\" >&2; exit 7";

/// What `git` answers for [`LISTED`]; `None` when it did not answer.
fn listing(git: &mut Command) -> Option<Vec<u8>> {
    // No repository's settings.
    let out = git.args(LISTED).current_dir("/").output().ok()?;
    // Exit 1 with no words: no setting has such a name.
    let none = out.status.code() == Some(1) && out.stdout.is_empty();
    (out.status.success() || none).then_some(out.stdout)
}

/// [`from_origin`] for the person's filters and hooks `listed`.
fn guarded(script: &str, listed: &[u8]) -> String {
    let mut settings = NONE.map(|(key, value)| (key.to_owned(), value.to_owned())).to_vec();
    settings.extend(filters_off(listed));
    settings.extend(hooks_off(listed));
    format!(
        "unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_CONFIG_PARAMETERS\n\
         acpmux_n=${{GIT_CONFIG_COUNT:-0}}\n{}{script}",
        with(&settings)
    )
}

fn with(settings: &[(String, String)]) -> String {
    let quoted = |text: &str| format!("'{}'", text.replace('\'', r"'\''"));
    let mut said = ADD.to_owned();
    for (key, value) in settings {
        said.push_str(&format!("acpmux_git {} {}\n", quoted(key), quoted(value)));
    }
    said
}

/// The settings that turn off each filter of `listed` (`git config --null`) that names a file by
/// a path in the checkout.
fn filters_off(listed: &[u8]) -> Vec<(String, String)> {
    let listed = String::from_utf8_lossy(listed);
    let mut off = Vec::new();
    for row in listed.split('\0') {
        let Some((key, command)) = row.split_once('\n') else { continue };
        let Some((filter, _)) = key.rsplit_once('.') else { continue };
        if in_the_checkout(command) {
            for (name, value) in
                [("smudge", ""), ("process", ""), ("clean", ""), ("required", "false")]
            {
                off.push((format!("{filter}.{name}"), value.to_owned()));
            }
        }
    }
    off
}

/// The settings that turn off each hook that settings name (`hook.<name>.command`, git 2.54 and
/// later): `core.hooksPath` does not reach those.
fn hooks_off(listed: &[u8]) -> Vec<(String, String)> {
    let listed = String::from_utf8_lossy(listed);
    let names: std::collections::BTreeSet<_> = listed
        .split('\0')
        .filter_map(|row| row.split('\n').next()?.strip_prefix("hook.")?.rsplit_once('.'))
        .map(|(name, _)| name)
        .collect();
    names.into_iter().map(|name| (format!("hook.{name}.enabled"), "false".to_owned())).collect()
}

/// Whether a word of `command` is a path that is read from where the command runs: it has a `/`
/// and does not start at the root, the home folder or a variable, or it is a script's name.
fn in_the_checkout(command: &str) -> bool {
    command.split(|c: char| c.is_whitespace() || "=;|&()".contains(c)).any(|word| {
        let word = word.trim_matches(['\'', '"']);
        let script = [".sh", ".bash", ".zsh", ".py", ".pl", ".rb", ".js", ".mjs", ".ts"]
            .iter()
            .any(|end| word.ends_with(end));
        !word.starts_with(['/', '~', '$', '%']) && (word.contains('/') || script)
    })
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "session_move_quiet_tests.rs"]
mod tests;
