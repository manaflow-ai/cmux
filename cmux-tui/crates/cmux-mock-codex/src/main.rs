//! `cmux-mock-codex app-server`: a mock `codex app-server` for stress tests (see the library).
//!
//! ```text
//! cmux-mock-codex [GLOBAL OPTIONS] app-server   serve JSON-RPC on stdio
//! cmux-mock-codex app-server --listen unix://PATH   serve many clients on a Unix socket
//! cmux-mock-codex app-server --help             with CMUX_MOCK_CODEX_POOL=1: says so
//! cmux-mock-codex exec [OPTIONS] [PROMPT | -]   a made-up title, also to --output-last-message
//! cmux-mock-codex login status                  "Logged in" (there is no account)
//! cmux-mock-codex --version
//! ```

use std::io::{BufReader, Read, stdin, stdout};
use std::process::ExitCode;

use cmux_mock_codex::config::Config;
use cmux_mock_codex::exec::{Exec, answer, record};
use cmux_mock_codex::server::Server;
use cmux_mock_codex::{Command, HELP, Serving, VERSION_LINE, command, serving};

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match command(&args) {
        Command::AppServer(rest) => {
            let cfg = Config::from_env();
            let how = serving(&rest, cfg.pool);
            if how == Serving::Help {
                println!("{HELP}");
                return ExitCode::SUCCESS;
            }
            // The only sign it is a mock: this line in acpmux's harness log, never in what a UI shows.
            eprintln!(
                "cmux-mock-codex {}: a mock codex app-server (no model, no network, no account)",
                env!("CARGO_PKG_VERSION")
            );
            match how {
                Serving::Listen(path) => listen(&path, cfg),
                Serving::Refused(why) => {
                    eprintln!("cmux-mock-codex app-server: {why}");
                    ExitCode::from(2)
                }
                Serving::Stdio | Serving::Help => {
                    let server = Server::new(stdout(), cfg);
                    server.serve(BufReader::new(stdin().lock()));
                    ExitCode::SUCCESS
                }
            }
        }
        Command::Exec(rest) => {
            // acpmux's own completions (chat titles, task names): a made-up title.
            let exec = Exec::parse(&rest);
            let prompt = exec.prompt.unwrap_or_else(|| {
                let mut text = String::new();
                let _ = stdin().lock().read_to_string(&mut text);
                text
            });
            let title = answer(&prompt);
            // Best effort: the answer matters more than its log line.
            if let Ok(program) = std::env::current_exe() {
                let _ = record(&Config::from_env().scratch, &program, &prompt, title);
            }
            if let Some(file) = &exec.output_last_message
                && let Err(e) = std::fs::write(file, format!("{title}\n"))
            {
                eprintln!("cmux-mock-codex exec: could not write {}: {e}", file.display());
                return ExitCode::FAILURE;
            }
            println!("{title}");
            ExitCode::SUCCESS
        }
        Command::LoginStatus => {
            // acpmux's sign-in probe: answer as a signed-in Codex, which it is not; no account exists.
            println!("Logged in using cmux-mock-codex (no account, no model)");
            ExitCode::SUCCESS
        }
        Command::Version => {
            println!("{VERSION_LINE}");
            ExitCode::SUCCESS
        }
        Command::Usage => {
            eprintln!(
                "usage: cmux-mock-codex [-c key=value] app-server [--listen unix://PATH] | exec [OPTIONS] [PROMPT | -] | login status | --version"
            );
            ExitCode::from(2)
        }
    }
}

/// `app-server --listen unix://PATH`: the shared server, until acpmux's keeper ends it.
#[cfg(unix)]
fn listen(path: &std::path::Path, cfg: Config) -> ExitCode {
    eprintln!("cmux-mock-codex app-server: listening on unix://{}", path.display());
    match cmux_mock_codex::listen::serve(path, cfg) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("cmux-mock-codex app-server: {}: {e}", path.display());
            ExitCode::FAILURE
        }
    }
}

#[cfg(not(unix))]
fn listen(path: &std::path::Path, _cfg: Config) -> ExitCode {
    eprintln!("cmux-mock-codex app-server: no Unix socket here for {}", path.display());
    ExitCode::from(2)
}
