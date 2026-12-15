#!/usr/bin/env python3
"""Mutation proof for acpmux-flows: apply each hand mutation, run the contract tests, expect a failure."""
import subprocess, sys, time
from pathlib import Path
ROOT = Path("cmux-tui/crates/acpmux-flows/src")
M = [
 ("M1 picker: sign-in rule ignored (401 retried like a timeout)", "probe_retry.rs", "if (self.needs_person_rule)(reason) {", "if false && (self.needs_person_rule)(reason) {"),
 ("M2 picker: one retry too many", "probe_retry.rs", "} else if episode.count < PROBE_RETRY_DELAYS.len() {", "} else if episode.count <= PROBE_RETRY_DELAYS.len() {"),
 ("M3 picker: reason shown while a retry is pending", "probe_retry.rs", "let reason = if checking { None } else", "let reason = if false { None } else"),
 ("M4 picker: an answer keeps the old reason", "probe_retry.rs", "        self.needs_person.remove(harness);\n        self.errors.remove(harness);", "        self.needs_person.remove(harness);"),
 ("M5 picker: Checking never ends (running never drops)", "probe_retry.rs", "episode.running = episode.running.saturating_sub(1);", "episode.running = episode.running;"),
 ("M6 connect: timeout/offline read as network (Couldn't reach)", "device_poll.rs", "Reply::Unanswered { retryable: true } => {\n                self.interval = (self.interval * 2).min(MAX_INTERVAL);\n                return Step::Continue;", "Reply::Unanswered { retryable: true } => {\n                return Step::Fail(\"network\");"),
 ("M7 connect: 401 access_denied keeps polling", "device_poll.rs", "Some(\"access_denied\") => Step::Fail(\"access_denied\"),", "Some(\"access_denied\") => Step::Continue,"),
 ("M8 connect: no retry of a non-JSON body", "device_poll.rs", "if !self.retried_non_json {", "if false {"),
 ("M9 connect: no back-off after a timeout", "device_poll.rs", "Reply::Unanswered { retryable: true } => {\n                self.interval = (self.interval * 2)", "Reply::Unanswered { retryable: true } => {\n                self.interval = (self.interval * 1)"),
 ("M10 connect: expiry off by one wait", "device_poll.rs", "if wait >= until_deadline {", "if wait > until_deadline {"),
 ("M11 connect: enterprise not special for Copilot", "device_poll.rs", "if self.copilot =>", "if !self.copilot =>"),
 ("M12 login: a CLI that exits is waited out", "offer_wait.rs", "if closed || elapsed >= self.limit {", "if elapsed >= self.limit {"),
 ("M13 login: old Claude Code not told to update", "offer_wait.rs", "    if update_claude {\n        return NoOffer::UpdateClaude;\n    }\n", ""),
 ("M14 login: device stop words dropped", "offer_wait.rs", "Some(stop) => NoOffer::Stopped(stop),", "Some(_) => NoOffer::NoLink,"),
 ("M15 card: a sign-in card never expires", "account.rs", "Some(s) if s.expires_at_ms > now_ms => {", "Some(s) if s.expires_at_ms > 0 => {"),
 ("M16 switch: switching never ends", "account.rs", "State::Switching if now_ms.saturating_sub(mark.at_ms) < SWITCH_MS => {", "State::Switching => {"),
 ("M17 switch: a failed switch reads as done", "account.rs", "(Switching, Event::SwitchFailed { .. }) => Error,", "(Switching, Event::SwitchFailed { .. }) => State::of_files(files),"),
 ("M18 switch: switch allowed while signing in", "account.rs", "        (SigningIn, Event::SwitchStarted) => return Err(busy),\n", ""),
 ("M19 switch: rejected credential not Expired", "account.rs", "(_, Event::AuthRejected { .. }) => Expired,", "(_, Event::AuthRejected { .. }) => from,"),
 ("M20 card: an error never clears", "account.rs", "State::Error if now_ms.saturating_sub(mark.at_ms) < ERROR_MS => {", "State::Error => {"),
]
rows = []
for name, f, old, new in M:
    p = ROOT / f
    src = p.read_text()
    if src.count(old) != 1:
        rows.append((name, "NOT APPLIED (pattern count %d)" % src.count(old), "")); continue
    p.write_text(src.replace(old, new))
    t = time.monotonic()
    r = subprocess.run(["cargo", "test", "--locked", "-q", "-p", "acpmux-flows", "--no-fail-fast"], cwd="cmux-tui", capture_output=True, text=True)
    p.write_text(src)
    out = r.stdout + r.stderr
    failed = sorted({l.split()[1] for l in out.splitlines() if l.startswith("test ") and l.rstrip().endswith("FAILED")})
    verdict = "KILLED" if r.returncode else "SURVIVED"
    if r.returncode and not failed and "error[" in out:
        verdict = "KILLED (compile)"
    rows.append((name, verdict, ", ".join(failed)))
    print(f"MUT {verdict}: {name} :: {', '.join(failed)} ({time.monotonic()-t:.0f}s)", flush=True)
print("\n| Mutation | Result | Failing tests |\n| --- | --- | --- |")
for n, v, f in rows:
    print(f"| {n} | {v} | {f} |")
sys.exit(1 if any(v == "SURVIVED" for _, v, _ in rows) else 0)
