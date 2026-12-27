//! git for files that another machine chose. A repository's own settings are not the only ones
//! that name programs: the person's can name one by a path that git reads from the checkout's top
//! (`core.hooksPath = .githooks`), which in such files is the other machine's program. Each script
//! that runs git on them goes through one of these.

use std::process::Command;

/// Starts no program for `core.hooksPath` and `core.fsmonitor`, and none later on its own.
const NONE: [(&str, &str); 5] = [
    ("core.hooksPath", "/dev/null"),
    ("core.fsmonitor", "false"),
    ("core.attributesFile", "/dev/null"),
    ("gc.auto", "0"),
    ("maintenance.auto", "false"),
];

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
    said.push_str(&with(&NONE.map(|(key, value)| (key.to_owned(), value.to_owned()))));
    said.push_str(
        "[ \"$(git config core.hooksPath)\" = /dev/null ] || \
         { echo \"git is too old here for another machine's files\" >&2; exit 7; }\n",
    );
    said.push_str(script);
    said
}

/// The fixed `script` that makes a checkout of a branch that another machine named, from its
/// origin. That needs the person's settings (credentials, Git LFS): all but those that can name a
/// program in the checkout.
pub(super) fn from_origin(script: &str) -> String {
    let listed = Command::new("git")
        .args(["config", "--null", "--get-regexp", r"^filter\..*\.(smudge|process|clean)$"])
        // No repository's settings.
        .current_dir("/")
        .output()
        .map(|out| out.stdout)
        .unwrap_or_default();
    guarded(script, &listed)
}

/// [`from_origin`] for the person's filters `listed`.
fn guarded(script: &str, listed: &[u8]) -> String {
    let mut settings = NONE.map(|(key, value)| (key.to_owned(), value.to_owned())).to_vec();
    settings.extend(filters_off(listed));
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
