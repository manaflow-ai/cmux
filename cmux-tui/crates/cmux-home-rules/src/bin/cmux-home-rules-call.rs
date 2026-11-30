//! `cmux-home-rules-call`: the Home rules ops over stdin and stdout, for the Swift package tests that
//! run without the app's or the phones' Rust library (CmuxHomeCore `HomeChatRules`, `swift test` on
//! Linux and the Mac). One request per line, `OP<TAB>JSON`; one answer per line, `ok<TAB>JSON` or
//! `err<TAB>REASON`. The answers are `cmux_home_rules::call_json`'s, the same the Mac's
//! `cmux_home_call` and the phones' `home_json` give.

use std::io::{BufRead, Write};

fn main() {
    let stdin = std::io::stdin();
    let mut out = std::io::stdout().lock();
    for line in stdin.lock().lines() {
        let Ok(line) = line else { break };
        let (op, request) = line.split_once('\t').unwrap_or((line.as_str(), "{}"));
        let answer = match cmux_home_rules::call_json(op, request.as_bytes()) {
            Ok(bytes) => format!("ok\t{}", String::from_utf8_lossy(&bytes).replace('\n', " ")),
            Err(cmux_home_rules::OpError::Unknown) => format!("err\tunknown op {op}"),
            Err(cmux_home_rules::OpError::Invalid(detail)) => {
                format!("err\t{}", detail.replace('\n', " "))
            }
        };
        if writeln!(out, "{answer}").and_then(|()| out.flush()).is_err() {
            break;
        }
    }
}
