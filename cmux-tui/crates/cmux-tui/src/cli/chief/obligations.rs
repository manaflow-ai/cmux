//! `cmux chief obligations [list|add|claim|hold|done|ingest|feed] [--json]`
//! and `cmux chief obligate KEY TEXT… [--source S]`: the Chief's obligation
//! ledger, every red and ask with exactly one owner and a clock
//! (optchat-chief brain/obligations.rs). The running host owns the rows;
//! this finds the Chief home as `cmux chief` does and the `optchat-chief`
//! this CLI ships with (`usage::find_tool`), and runs it.

use std::path::{Path, PathBuf};

use super::GlobalArgs;
use super::home::ChiefHome;
use crate::cli::OutputMode;

/// The first words routed here.
pub(super) const WORDS: [&str; 2] = ["obligations", "obligate"];

/// The `optchat-chief` arguments for `args` (starting at the verb) on the
/// Chief home `home`: `--chief ID` picks one Chief under it.
pub(super) fn invocation(args: &[String], home: &Path, json: bool) -> Result<Vec<String>, String> {
    let mut out = Vec::new();
    let mut chief = None;
    let mut json = json;
    let mut i = 0;
    while i < args.len() {
        let (flag, inline) = match args[i].split_once('=') {
            Some((flag, value)) if flag.starts_with("--") => {
                (flag.to_owned(), Some(value.to_owned()))
            }
            _ => (args[i].clone(), None),
        };
        let mut value = || -> Result<String, String> {
            if let Some(value) = &inline {
                return Ok(value.clone());
            }
            i += 1;
            args.get(i).cloned().ok_or_else(|| format!("{flag} needs a value"))
        };
        match flag.as_str() {
            "--json" => json = true,
            "--chief-home" => {
                value()?;
            }
            "--chief" => chief = Some(value()?),
            "--source" | "--minutes" => {
                let v = value()?;
                out.push(flag.clone());
                out.push(v);
            }
            _ => out.push(args[i].clone()),
        }
        i += 1;
    }
    let dir = match chief.as_deref() {
        Some(id) if id != "default" => cmux_tui_core::chief_brains::brain_home(home, id),
        _ => home.to_path_buf(),
    };
    out.extend(["--mux-home".to_owned(), dir.display().to_string()]);
    if json {
        out.push("--json".to_owned());
    }
    Ok(out)
}

pub(super) fn run(global: &GlobalArgs, args: &[String]) -> i32 {
    let m = super::messages();
    let env = |key: &str| std::env::var(key).ok();
    let user_home = std::env::var_os("HOME").map(PathBuf::from).unwrap_or_else(|| "/".into());
    let cwd = std::env::current_dir().unwrap_or_else(|_| "/".into());
    let home =
        ChiefHome::resolve(super::usage::explicit_home(args).as_deref(), env, &user_home, &cwd);
    let exe_dir = std::env::current_exe().ok().and_then(|p| p.parent().map(Path::to_path_buf));
    let Some(tool) = super::usage::find_tool(&env, exe_dir.as_deref()) else {
        eprintln!("cmux: {}", m.usage_no_tool);
        return 1;
    };
    let json = matches!(global.output, OutputMode::Json);
    let args = match invocation(args, &home.root, json) {
        Ok(args) => args,
        Err(error) => {
            eprintln!("cmux: {error} (cmux chief obligations --help)");
            return 2;
        }
    };
    match cmux_process::Command::new(&tool).args(&args).status() {
        Ok(status) => status.code().unwrap_or(1),
        Err(error) => {
            eprintln!("cmux: {}: {error}", tool.display());
            1
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn s(words: &[&str]) -> Vec<String> {
        words.iter().map(|w| (*w).to_owned()).collect()
    }

    #[test]
    fn passes_the_verb_and_its_words_to_the_host_home() {
        let args = s(&["obligate", "red-ci", "CI", "is", "red", "--source=now-red"]);
        let out = invocation(&args, Path::new("/h"), false).unwrap();
        assert_eq!(
            out,
            s(&[
                "obligate",
                "red-ci",
                "CI",
                "is",
                "red",
                "--source",
                "now-red",
                "--mux-home",
                "/h"
            ])
        );
        let out =
            invocation(&s(&["obligations", "--chief-home", "/x"]), Path::new("/h"), true).unwrap();
        assert_eq!(out, s(&["obligations", "--mux-home", "/h", "--json"]));
    }
}
