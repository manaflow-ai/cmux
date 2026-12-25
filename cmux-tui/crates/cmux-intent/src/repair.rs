//! `repair`: what an argv a clap `Command` refuses meant. Edits are generated in class order (table
//! alias, synonym, spelling, glued, placement, order, missing verb, close match), each kept only if
//! the whole argv then parses (a trial parse), up to `MAX_EDITS` composed.

use crate::close::close_matches;
use crate::report::show_words;
use crate::table::{Table, exact_prefix_len};
use crate::walk::{self, Opts, Walk, has_sub_name, is_number, options, sub_names};
use clap::Command;
use clap::error::{ContextKind, ContextValue, ErrorKind};
use std::collections::{HashSet, VecDeque};

pub const CUTOFF: f64 = 0.75;
pub const MAX_STATES: usize = 40;
pub const MAX_EDITS: usize = 4;
pub const MAX_SHOWN: usize = 3;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Candidate {
    pub argv: Vec<String>,
    pub notes: Vec<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    /// The argv parses: nothing to repair.
    Ok,
    /// One form meant: `argv` is it, to run.
    Ran,
    /// Two or three forms could be meant: listed, nothing runs.
    Candidates,
    /// One form meant but it is destructive or outward: its exact form is needed, nothing runs.
    Exact,
    /// Nothing clear was meant.
    None,
}

impl Kind {
    pub fn name(self) -> &'static str {
        match self {
            Kind::Ok => "ok",
            Kind::Ran => "ran",
            Kind::Candidates => "candidates",
            Kind::Exact => "exact",
            Kind::None => "none",
        }
    }
}

#[derive(Debug, Clone)]
pub struct Repair {
    pub outcome: Kind,
    /// The argv to run (Ran), else the argv as given.
    pub argv: Vec<String>,
    pub candidates: Vec<Candidate>,
    /// The refusal that started it.
    pub error: String,
    /// The destructive or outward word (Exact).
    pub word: Option<String>,
}

type Edit = (&'static str, Vec<String>, String);

/// Whether clap's refusal is one the layer reads (never help or version).
pub fn eligible(kind: ErrorKind) -> bool {
    matches!(
        kind,
        ErrorKind::UnknownArgument
            | ErrorKind::InvalidSubcommand
            | ErrorKind::InvalidValue
            | ErrorKind::MissingRequiredArgument
            | ErrorKind::MissingSubcommand
            | ErrorKind::WrongNumberOfValues
            | ErrorKind::TooManyValues
            | ErrorKind::TooFewValues
            | ErrorKind::ValueValidation
            | ErrorKind::ArgumentConflict
            | ErrorKind::NoEquals
    )
}

/// `None` when `cmd` takes `argv` (help and version parse), else clap's refusal.
fn trial(cmd: &mut Command, prog: &str, argv: &[String]) -> Option<clap::Error> {
    let full = std::iter::once(prog).chain(argv.iter().map(String::as_str));
    match cmd.try_get_matches_from_mut(full) {
        Ok(_) => None,
        // A group named with no subcommand only prints its help: no form that runs.
        Err(e)
            if eligible(e.kind())
                || e.kind() == ErrorKind::DisplayHelpOnMissingArgumentOrSubcommand =>
        {
            Some(e)
        }
        Err(_) => None,
    }
}

pub(crate) fn norm_flag(name: &str) -> Vec<String> {
    let body = name.trim_start_matches('-');
    let has_upper = body.chars().any(char::is_uppercase);
    let has_under = body.as_bytes().contains(&b'_');

    let mut cands: Vec<String> = Vec::with_capacity(3);
    if has_under {
        cands.push(body.replace('_', "-"));
    } else {
        cands.push(body.to_owned());
    }
    if has_upper {
        let mut snake = String::with_capacity(body.len() + 4);
        for c in body.chars() {
            if c.is_uppercase() {
                snake.push('-');
                snake.extend(c.to_lowercase());
            } else {
                snake.push(c);
            }
        }
        let trimmed = snake.trim_start_matches('-');
        if !cands.iter().any(|c| c == trimmed) {
            cands.push(trimmed.to_owned());
        }
        let lower = body.to_lowercase();
        if !cands.iter().any(|c| c == &lower) {
            cands.push(lower);
        }
    } else {
        let trimmed = body.trim_start_matches('-');
        if !cands.iter().any(|c| c == trimmed) {
            cands.push(trimmed.to_owned());
        }
    }

    let mut out: Vec<String> = Vec::with_capacity(cands.len() * 2);
    for cand in &cands {
        for dashes in ["--", "-"] {
            let mut one = String::with_capacity(dashes.len() + cand.len());
            one.push_str(dashes);
            one.push_str(cand);
            if one != name && !out.contains(&one) {
                out.push(one);
            }
        }
    }
    out
}

fn close(word: &str, known: &[String]) -> Vec<String> {
    close_matches(word, known, MAX_SHOWN, CUTOFF)
}

pub(crate) fn dedup(v: Vec<String>) -> Vec<String> {
    if v.len() <= 1 {
        return v;
    }
    if v.len() <= 8 {
        let mut out = Vec::with_capacity(v.len());
        for x in v {
            if !out.contains(&x) {
                out.push(x);
            }
        }
        return out;
    }
    let mut seen = HashSet::with_capacity(v.len());
    let mut out = Vec::with_capacity(v.len());
    for x in v {
        if seen.insert(x.clone()) {
            out.push(x);
        }
    }
    out
}

// ---- the edits --------------------------------------------------------------------------------------------

/// Edits for the first flag no parser on the way knows.
fn flag_edits(argv: &[String], walk: &Walk<'_>, tbl: &Table) -> Vec<Edit> {
    let Some(&(i, level)) = walk.unknown.first() else { return Vec::new() };
    let Some(tok) = argv.get(i) else { return Vec::new() };
    let (name, eq, value) = match tok.split_once('=') {
        Some((n, v)) => (n, "=", v),
        None => (tok.as_str(), "", ""),
    };
    let mut out: Vec<Edit> = Vec::new();

    let put = |class: &'static str, new_name: &str, at: usize, takes: bool, out: &mut Vec<Edit>| {
        let take = if eq.is_empty() && takes && i + 1 < argv.len() { 2 } else { 1 };
        let mut repl = String::with_capacity(new_name.len() + eq.len() + value.len());
        repl.push_str(new_name);
        repl.push_str(eq);
        repl.push_str(value);
        let (new, note) = if at == level {
            let mut new = Vec::with_capacity(argv.len());
            new.extend(argv.iter().take(i).cloned());
            new.push(repl);
            new.extend(argv.iter().skip(i + 1).cloned());
            (new, format!("{new_name} for {name}"))
        } else {
            let mut chunk = Vec::with_capacity(take);
            chunk.push(repl);
            chunk.extend(argv.iter().skip(i + 1).take(take - 1).cloned());
            let mut rest = Vec::with_capacity(argv.len().saturating_sub(take));
            rest.extend(argv.iter().take(i).cloned());
            rest.extend(argv.iter().skip(i + take).cloned());
            let at_sub = |l: usize| walk.levels.get(l).and_then(|lv| lv.sub).unwrap_or(0);
            if at < level {
                // An ancestor's flag: before that level's subcommand word.
                let pos = at_sub(at);
                let mut new = Vec::with_capacity(argv.len());
                new.extend(rest.iter().take(pos).cloned());
                new.extend(chunk);
                new.extend(rest.iter().skip(pos).cloned());
                let word = argv.get(pos).map_or("", String::as_str);
                let tail = if new_name == name { String::new() } else { format!(" (for {name})") };
                (new, format!("{new_name} moved before `{word}`{tail}"))
            } else {
                // The chosen subcommand's flag typed before it: after the subcommand word.
                let start = walk.levels.get(at).map_or(0, |lv| lv.start);
                let pos = start.saturating_sub(take);
                let mut new = Vec::with_capacity(argv.len());
                new.extend(rest.iter().take(pos).cloned());
                new.extend(chunk);
                new.extend(rest.iter().skip(pos).cloned());
                let word = argv.get(start.saturating_sub(1)).map_or("", String::as_str);
                let tail = if new_name == name { String::new() } else { format!(" (for {name})") };
                (new, format!("{new_name} moved after `{word}`{tail}"))
            }
        };
        out.push((class, new, note));
    };

    // (class, option) NAME may mean among `known`, best class first, one class only.
    let spellings = |known: &Opts| -> Vec<(&'static str, String)> {
        if let Some(n) = norm_flag(name).into_iter().find(|c| known.has(c)) {
            return vec![("spelling", n)];
        }
        if name.starts_with("--") && name.len() > 2 {
            let mut first: Option<&str> = None;
            let mut unique = true;
            for k in known.names() {
                if k.starts_with(name) {
                    if first.is_some() {
                        unique = false;
                        break;
                    }
                    first = Some(k);
                }
            }
            if unique && let Some(one) = first {
                return vec![("spelling", one.to_owned())];
            }
        }
        let syn: Vec<String> =
            tbl.mates(name, true).into_iter().filter(|m| known.has(m)).map(str::to_owned).collect();
        if !syn.is_empty() {
            return dedup(syn).into_iter().map(|m| ("synonym", m)).collect();
        }
        let is_long = name.starts_with("--");
        let same: Vec<&str> = known.names().filter(|k| k.starts_with("--") == is_long).collect();
        close_matches(name, &same, MAX_SHOWN, CUTOFF).into_iter().map(|m| ("close", m)).collect()
    };

    let level_known = walk.levels.get(level).map(|l| options(l.cmd)).unwrap_or_default();
    for (class, opt) in spellings(&level_known) {
        let takes = level_known.get(&opt).unwrap_or(false);
        put(class, &opt, level, takes, &mut out);
    }
    if out.is_empty() {
        // A flag another parser on the way owns, as typed or respelled.
        for at in (0..level).rev().chain(level + 1..walk.levels.len()) {
            let known = walk.levels.get(at).map(|l| options(l.cmd)).unwrap_or_default();
            if let Some(takes) = known.get(name) {
                put("placement", name, at, takes, &mut out);
            } else if let Some((class, opt)) = spellings(&known).into_iter().next()
                && class != "close"
            {
                let takes = known.get(&opt).unwrap_or(false);
                put("placement", &opt, at, takes, &mut out);
            }
            if !out.is_empty() {
                break;
            }
        }
    }
    if out.is_empty()
        && eq.is_empty()
        && level + 1 == walk.levels.len()
        && let Some(lv) = walk.levels.get(level)
    {
        let word = name.trim_start_matches('-');
        if lv.cmd.find_subcommand(word).is_some() {
            // `land --status X`: the flag names the subcommand.
            let mut new = Vec::with_capacity(argv.len());
            new.extend(argv.iter().take(i).cloned());
            new.push(word.to_owned());
            new.extend(argv.iter().skip(i + 1).cloned());
            out.push(("glued", new, format!("subcommand `{word}` for {name}")));
        }
    }
    out
}

/// Edits for a word in a subcommand's place that is no subcommand.
fn sub_edits(argv: &[String], walk: &Walk<'_>, tbl: &Table, prog: &str) -> Vec<Edit> {
    let Some(i) = walk.bad_sub else { return Vec::new() };
    let Some(tok) = argv.get(i) else { return Vec::new() };
    let Some(level) = walk.levels.last() else { return Vec::new() };
    let cmd = level.cmd;
    let choices = sub_names(cmd, true);
    let mut out: Vec<Edit> = Vec::new();
    let swap =
        |class: &'static str, words: &[String], note: String, take: usize, out: &mut Vec<Edit>| {
            let mut new = Vec::with_capacity(argv.len().saturating_sub(take) + words.len());
            new.extend(argv.iter().take(i).cloned());
            new.extend(words.iter().cloned());
            new.extend(argv.iter().skip(i + take).cloned());
            out.push((class, new, note));
        };
    let path = walk::typed_path(walk, argv);
    let entry = tbl.cli_entry(prog);
    for rule in entry.map(|e| e.aliases.as_slice()).unwrap_or_default() {
        let (from, to) = (&rule.from, &rule.to);
        if !from.is_empty()
            && rule.under == path
            && argv.get(i..i + from.len()) == Some(from.as_slice())
        {
            swap(
                "table",
                to,
                format!("`{}` for `{}`", to.join(" "), from.join(" ")),
                from.len(),
                &mut out,
            );
        }
    }
    if !out.is_empty() {
        return out;
    }
    // A synonym may name a hidden subcommand: it still parses (`inspect` -> the hidden top-level `info`).
    let mates = tbl.mates(tok, false);
    if !mates.is_empty() {
        let syn: Vec<String> = mates
            .into_iter()
            .filter(|m| *m != "help" && has_sub_name(cmd, m))
            .map(str::to_owned)
            .collect();
        for m in dedup(syn) {
            swap("synonym", std::slice::from_ref(&m), format!("`{m}` for `{tok}`"), 1, &mut out);
        }
        if !out.is_empty() {
            return out;
        }
    }
    for sep in ['-', '_', ':', '/', '.'] {
        // `land-status` for `land status`
        let Some((head, tail)) = tok.split_once(sep) else { continue };
        if tail.is_empty() {
            continue;
        }
        if choices.iter().any(|c| c == head)
            && cmd.find_subcommand(head).is_some_and(|c| has_sub_name(c, tail))
        {
            swap(
                "glued",
                &[head.to_owned(), tail.to_owned()],
                format!("`{head} {tail}` for `{tok}`"),
                1,
                &mut out,
            );
        }
        if choices.iter().any(|c| c == tail)
            && cmd.find_subcommand(tail).is_some_and(|c| has_sub_name(c, head))
        {
            swap(
                "glued",
                &[tail.to_owned(), head.to_owned()],
                format!("`{tail} {head}` for `{tok}`"),
                1,
                &mut out,
            );
        }
    }
    if !out.is_empty() {
        return out;
    }
    let mut prefixed_one: Option<&String> = None;
    let mut prefixed_unique = true;
    for c in &choices {
        if c.starts_with(tok.as_str()) {
            if prefixed_one.is_some() {
                prefixed_unique = false;
                break;
            }
            prefixed_one = Some(c);
        }
    }
    if prefixed_unique && let Some(one) = prefixed_one {
        swap("spelling", std::slice::from_ref(one), format!("`{one}` for `{tok}`"), 1, &mut out);
        return out;
    }
    for m in close(tok, &choices) {
        swap("close", std::slice::from_ref(&m), format!("`{m}` for `{tok}`"), 1, &mut out);
    }
    if !out.is_empty() {
        return out;
    }
    // A subcommand word typed later: `REPO status`, `pr status` for `status pr`.
    if let Some((j, word)) = walk
        .positionals
        .iter()
        .filter(|&&j| j > i)
        .find_map(|&j| argv.get(j).filter(|w| choices.contains(w)).map(|w| (j, w)))
    {
        let mut moved = Vec::with_capacity(argv.len());
        moved.extend(argv.iter().take(i).cloned());
        moved.push(word.clone());
        moved.extend(argv.iter().skip(i).take(j.saturating_sub(i)).cloned());
        moved.extend(argv.iter().skip(j.saturating_add(1)).cloned());
        out.push(("order", moved, format!("`{word}` moved before `{tok}`")));
    }
    let default = entry.and_then(|e| e.default.as_ref()).and_then(|d| match d {
        serde_json::Value::String(s) => Some(s.clone()),
        serde_json::Value::Object(m) => {
            m.get(&path.join(" ")).and_then(|v| v.as_str()).map(str::to_owned)
        }
        _ => None,
    });
    match default {
        Some(d) if choices.contains(&d) => {
            swap(
                "missing verb",
                std::slice::from_ref(&d),
                format!("`{d}` (the default verb)"),
                0,
                &mut out,
            );
        }
        // A word shaped like a command (letters, `-`, `_`) is a mistyped verb, not the rest a
        // verb takes: `acpmux whoami` never runs `acpmux wait whoami`. The table's default still applies.
        _ if out.is_empty() && !command_shaped(tok) => {
            let mut full = Vec::with_capacity(path.len() + 1);
            full.extend(path);
            for c in cmd.get_subcommands().filter(|c| !c.is_hide_set() && c.get_name() != "help") {
                let name = c.get_name();
                let reads = tbl.reads.iter().any(|r| r == name)
                    || entry.is_some_and(|e| e.safe.iter().any(|s| s == name));
                if reads {
                    let word = name.to_owned();
                    full.push(word);
                    let is_exact = tbl.exact_path(prog, &full);
                    let word = full.pop().unwrap_or_default();
                    if !is_exact {
                        swap(
                            "missing verb",
                            std::slice::from_ref(&word),
                            format!("`{word}` (the one verb that takes the rest)"),
                            0,
                            &mut out,
                        );
                    }
                }
            }
        }
        _ => {}
    }
    out
}

/// Whether `word` reads as a command name: letters joined by `-` or `_`, no digits, paths or
/// addresses (`whoami`, `send_status`; not `11296`, `lane-1`, `o/r#1`).
fn command_shaped(word: &str) -> bool {
    word.chars().any(char::is_alphabetic)
        && word.chars().all(|c| c.is_alphabetic() || c == '-' || c == '_')
}

fn context_string(e: &clap::Error, kind: ContextKind) -> Option<String> {
    match e.get(kind)? {
        ContextValue::String(s) => Some(s.clone()),
        ContextValue::Strings(v) => v.first().cloned(),
        _ => None,
    }
}

fn permutations(n: usize) -> Vec<Vec<usize>> {
    fn go(left: &mut Vec<usize>, cur: &mut Vec<usize>, out: &mut Vec<Vec<usize>>) {
        if left.is_empty() {
            out.push(cur.clone());
            return;
        }
        for k in 0..left.len() {
            let x = left.remove(k);
            cur.push(x);
            go(left, cur, out);
            cur.pop();
            left.insert(k, x);
        }
    }
    let mut out = Vec::new();
    go(&mut (0..n).collect(), &mut Vec::new(), &mut out);
    out
}

/// Edits for a refusal the argv's shape does not show: a value outside its choices, positionals out of order.
fn message_edits(argv: &[String], walk: &Walk<'_>, err: &clap::Error, tbl: &Table) -> Vec<Edit> {
    let mut out: Vec<Edit> = Vec::new();
    if err.kind() == ErrorKind::InvalidValue
        && let Some(tok) = context_string(err, ContextKind::InvalidValue)
    {
        let choices: &[String] = match err.get(ContextKind::ValidValue) {
            Some(ContextValue::Strings(v)) => v.as_slice(),
            _ => &[],
        };
        let at = argv.iter().position(|a| {
            *a == tok || a.strip_suffix(tok.as_str()).is_some_and(|head| head.ends_with('='))
        });
        if let (Some(i), false) = (at, choices.is_empty()) {
            let mut class = "synonym";
            let mut cands: Vec<String> = tbl
                .mates(&tok, false)
                .into_iter()
                .filter(|m| choices.iter().any(|c| c == m))
                .map(str::to_owned)
                .collect();
            if cands.is_empty() {
                class = "spelling";
                let mut first: Option<&String> = None;
                let mut unique = true;
                for c in choices {
                    if c.starts_with(tok.as_str()) {
                        if first.is_some() {
                            unique = false;
                            break;
                        }
                        first = Some(c);
                    }
                }
                if unique && let Some(one) = first {
                    cands.push(one.clone());
                }
            }
            if cands.is_empty() {
                class = "close";
                cands = close(&tok, choices);
            }
            for m in dedup(cands) {
                let mut new = argv.to_vec();
                if let Some(slot) = new.get_mut(i) {
                    *slot = match slot.strip_suffix(tok.as_str()) {
                        Some(head) if head.ends_with('=') => format!("{head}{m}"),
                        _ => m.clone(),
                    };
                }
                out.push((class, new, format!("`{m}` for `{tok}`")));
            }
        }
    }
    if out.is_empty() {
        let start = walk.levels.last().map_or(0, |l| l.start);
        let pos: Vec<usize> = walk.positionals.iter().copied().filter(|&i| i >= start).collect();
        if (2..=4).contains(&pos.len()) {
            for perm in permutations(pos.len()) {
                if perm.iter().enumerate().any(|(a, b)| a != *b) {
                    let mut new = argv.to_vec();
                    for (slot, src) in pos.iter().zip(&perm) {
                        let word = pos.get(*src).and_then(|&p| argv.get(p));
                        if let (Some(dst), Some(word)) = (new.get_mut(*slot), word) {
                            dst.clone_from(word);
                        }
                    }
                    if new != argv {
                        out.push(("order", new, "positionals reordered".to_owned()));
                    }
                }
            }
        }
    }
    out
}

/// The word that makes `argv` destructive or outward (its form must be exact), else None.
fn unsafe_in_walk(walk: &Walk<'_>, argv: &[String], tbl: &Table, prog: &str) -> Option<String> {
    let typed = walk::typed_path(walk, argv);
    let canon = walk::canonical_path(walk);
    let entry = tbl.cli_entry(prog);
    let exact = entry.map(|e| e.exact.as_slice()).unwrap_or_default();
    if !exact.is_empty() {
        for path in [&typed, &canon] {
            let mut best: Option<(usize, &str)> = None;
            for e in exact {
                if let Some(n) = exact_prefix_len(e, path)
                    && best.is_none_or(|(bn, _)| n > bn)
                {
                    best = Some((n, e.as_str()));
                }
            }
            if let Some((_, head)) = best {
                return Some(head.to_owned());
            }
        }
    }
    let safe = entry.map(|e| e.safe.as_slice()).unwrap_or_default();
    for path in [&typed, &canon] {
        let leaf_read = path.len() > 1 && path.last().is_some_and(|w| tbl.reads.contains(w));
        if !leaf_read {
            for w in path {
                if !safe.contains(w) && tbl.unsafe_word(w) {
                    return Some(w.clone());
                }
            }
        }
    }
    let end = argv.iter().position(|a| a == "--").unwrap_or(argv.len());
    argv.iter()
        .take(end)
        .find(|t| t.starts_with('-') && !is_number(t) && tbl.unsafe_word(t))
        .cloned()
}

fn unsafe_in(root: &Command, argv: &[String], tbl: &Table, prog: &str) -> Option<String> {
    let walk = walk::walk(root, argv);
    unsafe_in_walk(&walk, argv, tbl, prog)
}

fn error_text(e: &clap::Error) -> String {
    e.render().to_string().lines().next().unwrap_or_default().to_owned()
}

/// What `argv` (the words after the program name), which `cmd` refuses, meant.
pub fn repair(cmd: &Command, prog: &str, argv: &[String], tbl: &Table) -> Repair {
    // `prog` is the CLI's key in the table's `cli` part; the trial parses name the command as it is.
    let mut built = cmd.clone();
    built.build();
    let name = cmd.get_name().to_owned();
    let name = name.as_str();
    let mut trial_cmd = built.clone();
    let argv = argv.to_vec();
    let Some(first) = trial(&mut trial_cmd, name, &argv) else {
        return Repair {
            outcome: Kind::Ok,
            argv,
            candidates: Vec::new(),
            error: String::new(),
            word: None,
        };
    };
    let first_text = error_text(&first);
    let mut seen: HashSet<Vec<String>> = HashSet::with_capacity(MAX_STATES);
    seen.insert(argv.clone());
    let mut queue = VecDeque::from([(argv.clone(), Vec::<String>::new(), first)]);
    let mut parsed: Vec<Candidate> = Vec::new();
    let mut tried = 0;
    while let Some((cur, notes, err)) = queue.pop_front() {
        if tried >= MAX_STATES {
            break;
        }
        if notes.len() >= MAX_EDITS {
            continue;
        }
        let w = walk::walk(&built, &cur);
        let edits = if !w.unknown.is_empty() {
            flag_edits(&cur, &w, tbl)
        } else if w.bad_sub.is_some()
            && matches!(
                err.kind(),
                ErrorKind::InvalidSubcommand
                    | ErrorKind::MissingRequiredArgument
                    | ErrorKind::MissingSubcommand
            )
        {
            sub_edits(&cur, &w, tbl, prog)
        } else {
            message_edits(&cur, &w, &err, tbl)
        };
        let Some(best) = edits.first().map(|e| e.0) else { continue };
        for (class, new, note) in edits {
            if class != best || !seen.insert(new.clone()) {
                continue;
            }
            tried += 1;
            let mut notes = notes.clone();
            notes.push(note);
            match trial(&mut trial_cmd, name, &new) {
                None => parsed.push(Candidate { argv: new, notes }),
                Some(again) => queue.push_back((new, notes, again)),
            }
        }
    }
    if parsed.is_empty() {
        return Repair {
            outcome: Kind::None,
            argv,
            candidates: Vec::new(),
            error: first_text,
            word: None,
        };
    }
    let fewest = parsed.iter().map(|p| p.notes.len()).min().unwrap_or(0);
    parsed.retain(|p| p.notes.len() == fewest);
    // Two names of one command (`whoelse`, `who-else`) are one meaning, not a choice: a name the
    // layer supplied is the command's own; a name the person typed (`peer` for `machine`) stays.
    let mut seen_canon: HashSet<Vec<String>> = HashSet::with_capacity(parsed.len());
    parsed.retain_mut(|p| {
        let key = canonical_argv(&built, &p.argv);
        let fresh = seen_canon.insert(key.clone());
        for (slot, now) in p.argv.iter_mut().zip(&key) {
            if slot == now || argv.contains(slot) {
                continue;
            }
            let from_pat = format!("`{slot}`");
            let to_pat = format!("`{now}`");
            for n in &mut p.notes {
                if n.contains(&from_pat) {
                    *n = n.replace(&from_pat, &to_pat);
                }
            }
            now.clone_into(slot);
        }
        fresh
    });
    parsed.truncate(MAX_SHOWN);
    if let [only] = parsed.as_slice() {
        let word = unsafe_in(&built, &only.argv, tbl, prog)
            .or_else(|| argv.iter().find(|w| w.starts_with('-') && tbl.unsafe_word(w)).cloned())
            .or_else(|| supplied_write(&built, &argv, &only.argv, tbl, prog));
        if let Some(word) = word {
            return Repair {
                outcome: Kind::Exact,
                argv,
                candidates: parsed,
                error: first_text,
                word: Some(word),
            };
        }
        return Repair {
            outcome: Kind::Ran,
            argv: only.argv.clone(),
            candidates: parsed,
            error: first_text,
            word: None,
        };
    }
    if let Some(first_parsed) = parsed.first().cloned()
        && parsed.iter().all(|p| read_only(&built, &p.argv, tbl, prog))
        && !argv.iter().take_while(|a| *a != "--").any(|w| w.starts_with('-') && tbl.unsafe_word(w))
    {
        let also = parsed
            .iter()
            .skip(1)
            .map(|p| format!("`{}`", show_words(prog, &p.argv)))
            .collect::<Vec<_>>()
            .join(", ");
        let mut best = first_parsed;
        best.notes.push(format!("the best of {} read-only forms; also {also}", parsed.len()));
        return Repair {
            outcome: Kind::Ran,
            argv: best.argv.clone(),
            candidates: vec![best],
            error: first_text,
            word: None,
        };
    }
    Repair { outcome: Kind::Candidates, argv, candidates: parsed, error: first_text, word: None }
}

/// `argv` with each subcommand word as its command's own name (an alias as what it names).
fn canonical_argv(root: &Command, argv: &[String]) -> Vec<String> {
    let walk = walk::walk(root, argv);
    let mut out = argv.to_vec();
    for (k, level) in walk.levels.iter().enumerate() {
        if let (Some(i), Some(next)) = (level.sub, walk.levels.get(k + 1))
            && let Some(slot) = out.get_mut(i)
        {
            next.cmd.get_name().clone_into(slot);
        }
    }
    out
}

fn reading(word: &str, prog: &str, tbl: &Table) -> bool {
    tbl.reads.iter().any(|r| r == word)
        || tbl.cli_entry(prog).is_some_and(|e| e.safe.iter().any(|s| s == word))
}

/// The word the layer would supply that is not a known read, else None. A word it puts in (a subcommand or a
/// choice: `docs pull` -> `docs sync`, `keepupp` -> `keepup`) runs only when it is a read (the table's `reads` or
/// the CLI's `safe`), or sits in a subcommand path that ends in one (`land-status` -> `land status`): a write's
/// verb is never supplied. Flags and reordering supply no new word, and neither does respelling a typed word's
/// separators or case (`who_else` -> `who-else`): the person typed it. Twin of `_supplied_write` in
/// tools/intent.py.
fn supplied_write(
    root: &Command,
    typed: &[String],
    new: &[String],
    tbl: &Table,
    prog: &str,
) -> Option<String> {
    let mut added: Vec<String> =
        new.iter().filter(|t| !t.starts_with('-')).map(|t| bare(t)).collect();
    for t in typed.iter().filter(|t| !t.starts_with('-')) {
        let bt = bare(t);
        if let Some(i) = added.iter().position(|a| *a == bt) {
            added.remove(i);
        }
    }
    if added.is_empty() {
        return None;
    }
    let w = walk::walk(root, new);
    let subs: Vec<usize> = w.levels.iter().filter_map(|l| l.sub).collect();
    let reads = |i: usize| new.get(i).is_some_and(|w| reading(w, prog, tbl));
    let reads_at = subs.iter().copied().find(|&i| reads(i));
    let leaf_reads = subs.last().is_some_and(|&i| reads(i));
    let ok =
        |i: usize| reads(i) || leaf_reads || reads_at.is_some_and(|r| !subs.contains(&i) || i > r);
    for (i, word) in new.iter().enumerate() {
        if word.starts_with('-') {
            continue;
        }
        let bw = bare(word);
        if let Some(k) = added.iter().position(|a| *a == bw) {
            added.remove(k);
            if !ok(i) {
                return Some(word.clone());
            }
        }
    }
    None
}

/// `word` without its separators or case: `who_else`, `who-else` and `WhoElse` are one typed word.
fn bare(word: &str) -> String {
    if word.is_ascii() {
        let mut out = String::with_capacity(word.len());
        for b in word.bytes() {
            if b != b'-' && b != b'_' {
                out.push(char::from(b.to_ascii_lowercase()));
            }
        }
        return out;
    }
    word.chars().filter(|c| *c != '-' && *c != '_').flat_map(char::to_lowercase).collect()
}

/// Whether `argv` runs a subcommand that only reads: its last subcommand word is in `reads` or the CLI's
/// `safe`, it is not exact, and it holds no unsafe word. A CLI with no subcommand is never read-only.
fn read_only(root: &Command, argv: &[String], tbl: &Table, prog: &str) -> bool {
    let walk = walk::walk(root, argv);
    let path = walk::typed_path(&walk, argv);
    let Some(last) = path.last() else { return false };
    if tbl.exact_path(prog, &path) || unsafe_in_walk(&walk, argv, tbl, prog).is_some() {
        return false;
    }
    tbl.reads.contains(last) || tbl.cli_entry(prog).is_some_and(|e| e.safe.contains(last))
}
