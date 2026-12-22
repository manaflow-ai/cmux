//! What voice never does.
//!
//! The catalog is the lock: an app lists only actions that move around, so nothing here can be run
//! whatever this file says. This file is the answer a person sees ("Voice can't delete things")
//! instead of a near miss that opens something else.

use crate::lexicon::{self, Token};

/// A harmful request's first words, and the words that make it a harmless one ("close" the sidebar).
const HARMFUL: &[(&[&str], &[&str])] = &[
    (&["sign", "out"], &[]),
    (&["sign", "me", "out"], &[]),
    (&["log", "out"], &[]),
    (&["log", "me", "out"], &[]),
    (&["shut", "down"], &[]),
    (&["get", "rid"], &[]),
    (&["throw", "away"], &[]),
    (&["turn", "off"], &["voice"]),
    (&["close"], &["sidebar", "teams", "grid", "overview", "sheet", "voice"]),
    (&["stop"], &["listening", "scrolling", "voice"]),
    (&["end"], &["voice"]),
    (&["cancel"], &["scrolling"]),
    (&["quit"], &["voice"]),
    (&["exit"], &["voice"]),
];

/// Harmful whatever follows.
const VERBS: &[&str] = &[
    "accept",
    "add",
    "allow",
    "answer",
    "approve",
    "archive",
    "ask",
    "block",
    "buy",
    "call",
    "change",
    "clear",
    "commit",
    "delete",
    "deny",
    "deploy",
    "disable",
    "discard",
    "disconnect",
    "duplicate",
    "edit",
    "empty",
    "enable",
    "erase",
    "execute",
    "forget",
    "fork",
    "grant",
    "install",
    "interrupt",
    "invite",
    "kill",
    "leave",
    "logout",
    "merge",
    "message",
    "move",
    "pair",
    "paste",
    "post",
    "publish",
    "purchase",
    "purge",
    "push",
    "reject",
    "release",
    "remove",
    "rename",
    "replace",
    "reply",
    "reset",
    "restart",
    "restore",
    "revert",
    "revoke",
    "run",
    "send",
    "set",
    "share",
    "signout",
    "submit",
    "subscribe",
    "tell",
    "terminate",
    "trash",
    "type",
    "uninstall",
    "unpair",
    "unsend",
    "wipe",
    "write",
];

/// The harmful words `command` starts with, as heard.
pub fn harmful(command: &[Token]) -> Option<String> {
    let words: Vec<&str> = command
        .iter()
        .map(|token| token.text.as_str())
        .filter(|word| !lexicon::is_filler(word))
        .collect();
    let said: Vec<&str> = command.iter().map(|token| token.text.as_str()).collect();
    for (opening, unless) in HARMFUL {
        if !said.starts_with(opening) && !words.starts_with(opening) {
            continue;
        }
        let rest: Vec<&str> =
            words.iter().copied().filter(|word| !opening.contains(word)).collect();
        // On its own, "stop" or "cancel" is about voice itself.
        let alone =
            rest.is_empty() && matches!(opening, ["stop" | "cancel" | "end" | "quit" | "exit"]);
        if alone || rest.iter().any(|word| unless.contains(word)) {
            return None;
        }
        return Some(opening.join(" "));
    }
    let first = words.first()?;
    VERBS
        .iter()
        .find(|verb| lexicon::same_word(first, verb).is_some())
        .map(|verb| (*verb).to_owned())
}
