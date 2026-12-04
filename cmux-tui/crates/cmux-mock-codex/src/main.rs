//! `cmux-mock-codex app-server`: a mock `codex app-server` for stress tests (see the library).
//!
//! ```text
//! cmux-mock-codex [GLOBAL OPTIONS] app-server   serve JSON-RPC on stdio
//! cmux-mock-codex exec [OPTIONS] [PROMPT | -]   a made-up title, also to --output-last-message
//! cmux-mock-codex login status                  "Logged in" (there is no account)
//! cmux-mock-codex --version
//! ```

use std::io::{BufReader, Read, stdin, stdout};
use std::process::ExitCode;

use cmux_mock_codex::config::Config;
use cmux_mock_codex::exec::{Exec, answer, record};
use cmux_mock_codex::server::Server;
use cmux_mock_codex::{Command, VERSION_LINE, command};

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match command(&args) {
        Command::AppServer => {
            // The only sign it is a mock: this line in acpmux's harness log, never in what a UI shows.
            eprintln!(
                "cmux-mock-codex {}: a mock codex app-server (no model, no network, no account)",
                env!("CARGO_PKG_VERSION")
            );
            let server = Server::new(stdout(), Config::from_env());
            server.serve(BufReader::new(stdin().lock()));
            ExitCode::SUCCESS
        }
        Command::Exec(rest) => {
            // acpmux's own completions (chat titles, the prompt coach): a made-up title.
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
                "usage: cmux-mock-codex [-c key=value] app-server | exec [OPTIONS] [PROMPT | -] | login status | --version"
            );
            ExitCode::from(2)
        }
    }
}
