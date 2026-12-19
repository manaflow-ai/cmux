use super::{candidates, options, rows, verbs};

const ROOT: &str = "USAGE\n  cmux attach\n\nYOU\n  chat          Start a chat\n  vm            Your VMs\n  workspace     Your workspaces\n  --json        Print JSON\n";
const VM: &str = "QUICK START\n  cmux vm ls | status | pause [NAME]\n  cmux vm exec dev -- uname -a\nMACHINES\n  list-machines   List them\n";

fn help(args: &[&str]) -> Option<String> {
    match args {
        [] => Some(ROOT.to_owned()),
        ["vm"] => Some(VM.to_owned()),
        ["workspace"] => {
            Some("  list   List workspaces\n  create   Create a workspace\n".to_owned())
        }
        ["vm", "exec"] => Some("usage: cmux vm exec [--json] [--timeout-ms MS]".to_owned()),
        _ => None,
    }
}

fn complete(words: &[&str]) -> Vec<String> {
    let words: Vec<String> = words.iter().map(|word| (*word).to_owned()).collect();
    candidates(&words, &help)
}

#[test]
fn scopes_verbs_and_options_complete_from_the_help() {
    assert_eq!(complete(&["v"]), ["vm"]);
    assert!(complete(&[""]).contains(&"chat".to_owned()));
    assert!(complete(&[""]).contains(&"completion".to_owned()));
    assert_eq!(complete(&["vm", "l"]), ["list-machines", "ls"]);
    assert_eq!(complete(&["vm", "ex"]), ["exec"]);
    assert_eq!(complete(&["vm", "exec", "--t"]), ["--timeout-ms"]);
    assert_eq!(complete(&["--socket", "/tmp/s", "vm", "p"]), ["pause"]);
    assert_eq!(complete(&["completion", ""]), ["bash", "fish", "zsh"]);
    // Bash's words for `cmux --session=dev vm p`.
    assert_eq!(complete(&["--session", "=", "dev", "vm", "p"]), ["pause"]);
    assert_eq!(complete(&["--session=dev", "vm", "p"]), ["pause"]);
    assert!(complete(&["nope", ""]).is_empty());
}

#[test]
fn the_readers_take_rows_usage_lines_and_options() {
    assert_eq!(rows(ROOT), ["chat", "vm", "workspace"]);
    assert!(verbs("vm", VM).contains(&"pause".to_owned()));
    assert_eq!(options("[--json] --timeout-ms MS, --Bad x--y --a-"), ["--json", "--timeout-ms"]);
}

#[test]
fn completion_understands_help_topics_and_interleaved_output_flags() {
    assert_eq!(complete(&["help", "work"]), ["workspace"]);
    for topic in ["start", "shorthands", "keys"] {
        assert!(complete(&["help", ""]).contains(&topic.to_owned()));
    }
    for flag in ["--json", "--jsonl", "--quiet"] {
        assert_eq!(complete(&["workspace", flag, "li"]), ["list"]);
        assert_eq!(complete(&[flag, "workspace", "li"]), ["list"]);
    }
    // A forwarding separator ends cmux's command words; an option value
    // must not be treated as a scope.
    assert!(complete(&["workspace", "--", "li"]).is_empty());
    assert!(complete(&["--session", "work"]).is_empty());
}


#[test]
fn each_completion_reads_a_help_topic_at_most_once() {
    use std::cell::RefCell;

    for (words, expected_calls) in [
        (&["vm", "exec", "--t"][..], vec![vec![], vec!["vm"], vec!["vm", "exec"]]),
        (&["vm", "pause", "--"][..], vec![vec![], vec!["vm"], vec!["vm", "pause"]]),
        (&["vm", "unknown", "--"][..], vec![vec![], vec!["vm"]]),
        (&["vm", "p"][..], vec![vec![], vec!["vm"]]),
        (&["unknown", "--"][..], vec![vec![]]),
    ] {
        let calls = RefCell::new(Vec::new());
        let read = |args: &[&str]| {
            calls.borrow_mut().push(args.iter().map(|arg| (*arg).to_owned()).collect::<Vec<_>>());
            help(args)
        };
        let input: Vec<String> = words.iter().map(|word| (*word).to_owned()).collect();
        assert_eq!(candidates(&input, &read), complete(words), "{words:?}");
        assert_eq!(*calls.borrow(), expected_calls, "{words:?}");
    }
}
