//! The argument grammar: `--key value`, `--key=value` and bare words, as
//! `mux/host/src/main.ts` parses them.

use std::collections::BTreeMap;

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Flags {
    pub values: BTreeMap<String, String>,
    pub words: Vec<String>,
}

impl Flags {
    pub fn parse(args: &[String]) -> Flags {
        let mut flags = Flags::default();
        let mut i = 0;
        while i < args.len() {
            let arg = &args[i];
            if let Some(rest) = arg.strip_prefix("--") {
                if let Some((key, value)) = rest.split_once('=') {
                    flags.values.insert(key.to_owned(), value.to_owned());
                } else if i + 1 < args.len() {
                    flags.values.insert(rest.to_owned(), args[i + 1].clone());
                    i += 1;
                } else {
                    flags.words.push(arg.clone());
                }
            } else {
                flags.words.push(arg.clone());
            }
            i += 1;
        }
        flags
    }

    pub fn value(&self, key: &str) -> Option<&str> {
        self.values.get(key).map(String::as_str)
    }
}

/// A non-empty environment variable.
pub fn env(key: &str) -> Option<String> {
    std::env::var(key).ok().filter(|v| !v.is_empty())
}

/// The words after a tool command's name (`optchat-chief send --reply-to 7
/// "text"`), from the raw arguments: [`Flags::parse`] would take a tool's own
/// options (`--reply-to ID`, `--cwd DIR`, `--queue`, `--before SEQ`,
/// `--cancel ID`) as global values and drop them from the words. Only the
/// global options the tool commands read (`--socket`, `--mux-home`) are left
/// out, wherever they stand.
pub fn tool_words(args: &[String]) -> Vec<&str> {
    const GLOBAL: [&str; 2] = ["--socket", "--mux-home"];
    let mut words = Vec::new();
    let mut rest = args.iter();
    while let Some(arg) = rest.next() {
        if GLOBAL.contains(&arg.as_str()) {
            rest.next();
        } else if !GLOBAL
            .iter()
            .any(|g| arg.strip_prefix(g).is_some_and(|v| v.starts_with('=')))
        {
            words.push(arg.as_str());
        }
    }
    // The first word is the tool's name.
    words.into_iter().skip(1).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn strings(args: &[&str]) -> Vec<String> {
        args.iter().map(|a| (*a).to_owned()).collect()
    }

    #[test]
    fn tool_words_keep_the_tools_own_options() {
        let args = strings(&["send", "--reply-to", "25747", "Filing an issue."]);
        assert_eq!(
            tool_words(&args),
            ["--reply-to", "25747", "Filing an issue."]
        );
        // Flags::parse drops them: the reason tool_words exists.
        assert_eq!(Flags::parse(&args).words, ["send", "Filing an issue."]);
        let args = strings(&["tell", "--queue", "a3", "and the tests"]);
        assert_eq!(tool_words(&args), ["--queue", "a3", "and the tests"]);
    }

    #[test]
    fn tool_words_leave_out_the_global_options() {
        let args = strings(&[
            "--socket",
            "/tmp/s",
            "send",
            "--mux-home=/h",
            "--reply-to",
            "7",
            "hi",
        ]);
        assert_eq!(tool_words(&args), ["--reply-to", "7", "hi"]);
    }
}
