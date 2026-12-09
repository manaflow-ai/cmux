//! `acpmux resume-here SESSION`: the terminal half of Toggle Terminal and Chat for a chat no
//! terminal runs. It shows the chat's running turn as plain text (as `acpmux attach --plain`),
//! asks the daemon to hand the conversation over (`_acpmux/release_to_watch`, answered once the
//! chat is idle: the turn is never cut off), then becomes the harness's own resume command in
//! this terminal. The chat goes on as a watch of this terminal's transcript, and what is sent from
//! it goes into this terminal's harness (`hub/bridge.rs`): two live views of one session.

use super::resume_report::{CMUX_CLI, CMUX_SOCKET, Report};
use crate::client::Client;
use crate::rpc::method;
use anyhow::{Result, anyhow};
use serde_json::{Value, json};
use std::sync::Arc;

/// The resume command a release answered: `{argv, cwd, env, report}`.
#[derive(Debug, PartialEq)]
pub(crate) struct Resume {
    pub argv: Vec<String>,
    pub cwd: Option<String>,
    pub env: Vec<(String, String)>,
    /// What tells this terminal's cmux which conversation the command runs, for a harness that
    /// does not say so itself on a resume (`hub/release_to_watch.rs` `resume_report`).
    pub report: Option<Report>,
}

impl Resume {
    pub(crate) fn from_answer(answer: &Value) -> Result<Self> {
        let r = answer.get("resume").ok_or_else(|| anyhow!("the daemon sent no resume command"))?;
        let argv: Vec<String> = r
            .get("argv")
            .and_then(Value::as_array)
            .map(|a| a.iter().filter_map(Value::as_str).map(str::to_owned).collect())
            .unwrap_or_default();
        if argv.is_empty() {
            return Err(anyhow!("the daemon sent an empty resume command"));
        }
        let cwd = r.get("cwd").and_then(Value::as_str).map(str::to_owned);
        let env = r
            .get("env")
            .and_then(Value::as_object)
            .map(|m| {
                m.iter()
                    .filter_map(|(k, v)| v.as_str().map(|v| (k.clone(), v.to_owned())))
                    .collect()
            })
            .unwrap_or_default();
        let report = r.get("report").and_then(|report| {
            let agent = report.get("agent")?.as_str()?.to_owned();
            Some(Report { agent, payload: report.get("payload")?.clone() })
        });
        Ok(Self { argv, cwd, env, report })
    }

    /// The command as one shell line.
    pub(crate) fn line(&self) -> String {
        let quote = |w: &str| {
            let safe = !w.is_empty()
                && w.chars().all(|c| c.is_ascii_alphanumeric() || "-_.:@/+=".contains(c));
            if safe { w.to_owned() } else { format!("'{}'", w.replace('\'', "'\\''")) }
        };
        let env = self.env.iter().map(|(k, v)| format!("{k}={}", quote(v)));
        env.chain(self.argv.iter().map(|w| quote(w))).collect::<Vec<_>>().join(" ")
    }
}

pub async fn run(
    client: Arc<Client>,
    key: &str,
    print: bool,
    json_out: bool,
    stop_background: bool,
) -> Result<()> {
    let chat = crate::cli::run::session_info(&client, key, true).await?;
    let id = crate::cli::resolve::routed_id(&chat)?;
    // The tab is named after the chat from the start: until the harness runs it would show the
    // line that was typed to get here, for as long as the release waits for the chat's turn.
    if !print && let Some(title) = chat_title(&chat) {
        name_terminal(&title);
    }
    // This process becomes the harness (`exec`, same pid): the chat's prompts go into it while it
    // runs (`hub/bridge.rs`). `--print` runs nothing here, so it names no process.
    let mut params = if print {
        json!({"sessionId": id})
    } else {
        json!({"sessionId": id, "terminalPid": std::process::id()})
    };
    // The person agreed that the agent's background work ends with it (`--stop-background`).
    if stop_background && let Some(fields) = params.as_object_mut() {
        fields.insert("stopsBackground".into(), json!(true));
    }
    if print {
        let answer = client.request(method::MUX_RELEASE_TO_WATCH, params).await?;
        let resume = Resume::from_answer(&answer)?;
        if json_out {
            let env: serde_json::Map<_, _> =
                resume.env.iter().map(|(k, v)| (k.clone(), json!(v))).collect();
            println!("{}", json!({"argv": resume.argv, "cwd": resume.cwd, "env": env}));
        } else {
            println!("{}", resume.line());
        }
        return Ok(());
    }
    let release = client.request(method::MUX_RELEASE_TO_WATCH, params);
    tokio::pin!(release);
    let idle = tokio::select! {
        // An idle chat is released at once, and the harness draws its own conversation when it
        // resumes (checked on Antigravity 1.5.23 with a conversation its own agent wrote):
        // nothing prints here first, or the terminal would show every turn twice.
        answer = &mut release => Some(answer),
        () = tokio::time::sleep(IDLE_GRACE) => None,
    };
    let answer = match idle {
        Some(answer) => answer.map_err(refusal)?,
        None => {
            // The release waits (a turn, background work): the conversation shows here meanwhile,
            // as a person reads it in a terminal agent, with the running turn under it.
            let (printed, history) = tokio::sync::oneshot::channel();
            let shown = crate::cli::plain_attach::plain_attach_as(
                client.clone(),
                &id,
                crate::cli::plain_attach::Plain::HandOff,
                Some(printed),
            );
            tokio::pin!(shown);
            // A stream that ended first (a closed connection, a mesh read) printed what it had.
            let streams = tokio::select! {
                _ = history => true,
                _ = &mut shown => false,
            };
            // A permission the turn waits on is asked and answered here (`resume_here_ask.rs`).
            let asked = crate::cli::resume_here_ask::start(&id);
            let answer = if streams {
                tokio::select! {
                    answer = &mut release => answer,
                    // The stream ended first: wait for the answer alone.
                    _ = &mut shown => release.await,
                }
            } else {
                release.await
            };
            asked.end().await;
            // The wait's copy leaves the terminal, its scrollback too: the harness draws the
            // conversation itself. A refused release keeps it, and says why under it.
            print!("{}", if answer.is_ok() { CLEAR } else { "\n" });
            let _ = std::io::Write::flush(&mut std::io::stdout());
            answer.map_err(refusal)?
        }
    };
    let resume = Resume::from_answer(&answer)?;
    let chat = answer.get("session").cloned().unwrap_or(Value::Null);
    if let Some(report) = &resume.report {
        report
            .send(std::env::var_os(CMUX_CLI).as_deref(), std::env::var_os(CMUX_SOCKET).as_deref());
    }
    name_terminal(&tab_title(&chat, &resume));
    exec(&resume)
}

/// A refused release as this terminal says it. For a conversation another process runs
/// (`adopt.live`) the hub names the ways on that a chat has ("fork it, or open it anyway"); a
/// terminal has one, and the person reads this line, not a chat's buttons.
pub(crate) fn refusal(e: anyhow::Error) -> anyhow::Error {
    let data = e.downcast_ref::<crate::client::DaemonError>().and_then(|d| d.0.data.as_ref());
    if data.and_then(|d| d.get("reason")).and_then(Value::as_str) != Some("adopt.live") {
        return e;
    }
    let pid = data.and_then(|d| d.pointer("/details/pid")).and_then(Value::as_u64);
    let held = pid.map(|pid| format!(" (pid {pid})")).unwrap_or_default();
    anyhow!(
        "this conversation already runs in another terminal or app{held}. Quit it there, then switch again."
    )
}

/// How long a release may take before the terminal shows the conversation while it waits. An
/// idle chat answers well inside it: its harness stops at once.
const IDLE_GRACE: std::time::Duration = std::time::Duration::from_millis(600);

/// Clears the terminal's screen and its scrollback, and puts the cursor at the top.
const CLEAR: &str = "\x1b[H\x1b[2J\x1b[3J";

/// The title of the terminal's tab while the harness runs: the chat's own title, else the
/// harness's command. Without it the tab keeps the line that was typed to get here (this
/// command, with its environment), which says nothing to the person. A harness that names its
/// terminal itself replaces it.
pub(crate) fn tab_title(chat: &Value, resume: &Resume) -> String {
    chat_title(chat).unwrap_or_else(|| one_line(&resume.argv.join(" ")))
}

/// The chat's own title (its row from `_acpmux/info` or a release's answer), as a tab shows it.
pub(crate) fn chat_title(chat: &Value) -> Option<String> {
    let own = ["displayName", "title"].iter().find_map(|key| chat.get(key)?.as_str());
    let titled = own.or_else(|| chat.get("lane")?.get("title")?.as_str());
    titled.map(str::trim).filter(|t| !t.is_empty()).map(one_line)
}

/// No control character reaches the terminal, and a title stays one short line.
fn one_line(title: &str) -> String {
    title.chars().filter(|c| !c.is_control()).take(TAB_TITLE_CHARS).collect()
}

/// The most characters of a tab title: a tab shows fewer.
const TAB_TITLE_CHARS: usize = 80;

/// Sets the terminal's title (OSC 2), when this runs in one.
fn name_terminal(title: &str) {
    use std::io::{IsTerminal as _, Write as _};
    let mut out = std::io::stdout();
    if out.is_terminal() && !title.is_empty() {
        let _ = write!(out, "\x1b]2;{title}\x07");
        let _ = out.flush();
    }
}

#[cfg(unix)]
fn exec(resume: &Resume) -> Result<()> {
    use std::os::unix::process::CommandExt as _;
    let mut cmd = std::process::Command::new(&resume.argv[0]);
    cmd.args(&resume.argv[1..]);
    if let Some(cwd) = resume.cwd.as_deref().filter(|c| std::path::Path::new(c).is_dir()) {
        cmd.current_dir(cwd);
    }
    for (k, v) in &resume.env {
        cmd.env(k, v);
    }
    // Only returns on failure.
    let error = cmd.exec();
    Err(anyhow!("could not run `{}`: {error}", resume.line()))
}

#[cfg(not(unix))]
fn exec(resume: &Resume) -> Result<()> {
    Err(anyhow!("run `{}` in this terminal", resume.line()))
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "resume_here_tests.rs"]
mod tests;
