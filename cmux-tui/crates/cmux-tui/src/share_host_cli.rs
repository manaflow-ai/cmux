//! `cmux share-host …` and `cmux share screens|start|stop|move …`: Share This Mac, served with
//! the app closed by `cmux share-host serve` (crate cmux-share-host, moved out of acpmux).
//! The node home is [`crate::node_home::path`], the folder the share host always used.

use clap::Parser;

#[derive(Parser)]
#[command(name = "cmux share-host", about = "This Mac's screen sharing, with the app closed")]
struct Args {
    /// Print JSON.
    #[arg(long, global = true)]
    json: bool,
    #[command(subcommand)]
    cmd: Cmd,
}

#[derive(clap::Subcommand)]
enum Cmd {
    /// Run the share host until stopped (launchd or a user systemd unit runs it).
    Serve {
        /// An unsigned build only: read the app's person key from this descriptor at start.
        #[arg(long, hide = true)]
        person_key_fd: Option<i32>,
    },
    #[command(flatten)]
    Host(cmux_share_host::ShareHostCmd),
}

/// The share-host words of `raw_args` (`share-host …`, or the `share` screen verbs), or None.
pub(crate) fn words(raw_args: &[String]) -> Option<Vec<String>> {
    if raw_args.first().is_some_and(|w| w == "share-host") {
        return Some(raw_args.to_vec());
    }
    crate::cli::share_screen_words(raw_args)
}

/// Runs `words` (from [`words`]; the first is `share-host`). The exit code.
pub(crate) fn run(words: Vec<String>) -> i32 {
    let args = match Args::try_parse_from(words) {
        Ok(args) => args,
        Err(error) => {
            let _ = error.print();
            return if error.use_stderr() { 2 } else { 0 };
        }
    };
    let Some(home) = crate::node_home::path() else {
        eprintln!("cmux share-host: no cmux app home here (set ACPMUX_HOME to the node home)");
        return 1;
    };
    let runtime = match tokio::runtime::Builder::new_multi_thread().enable_all().build() {
        Ok(runtime) => runtime,
        Err(error) => {
            eprintln!("cmux share-host: {error}");
            return 1;
        }
    };
    let result = runtime.block_on(async move {
        match args.cmd {
            Cmd::Serve { person_key_fd } => cmux_share_host::serve(home, person_key_fd).await,
            Cmd::Host(cmd) => cmux_share_host::run(cmd, args.json, &home).await,
        }
    });
    match result {
        Ok(()) => 0,
        Err(error) => {
            eprintln!("cmux share-host: {error:#}");
            1
        }
    }
}
