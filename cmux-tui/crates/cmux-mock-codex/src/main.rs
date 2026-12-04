//! `cmux-mock-codex app-server`: a mock `codex app-server` for stress tests (see the library).
//!
//! ```text
//! cmux-mock-codex [GLOBAL OPTIONS] app-server   serve JSON-RPC on stdio
//! cmux-mock-codex login status                  "Logged in" (there is no account)
//! cmux-mock-codex --version
//! ```

use std::io::{BufReader, stdin, stdout};
use std::process::ExitCode;

use cmux_mock_codex::config::Config;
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
                "usage: cmux-mock-codex [-c key=value] app-server | login status | --version"
            );
            ExitCode::from(2)
        }
    }
}
