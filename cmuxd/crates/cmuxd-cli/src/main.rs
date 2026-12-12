use cmuxd_cli::args::parse_args;
use cmuxd_cli::run_invocation;

#[tokio::main(flavor = "current_thread")]
async fn main() {
    let raw: Vec<String> = std::env::args().skip(1).collect();
    let inv = match parse_args(&raw) {
        Ok(inv) => inv,
        Err(msg) => {
            eprintln!("cmuxd-cli: {msg}");
            std::process::exit(2);
        }
    };

    match run_invocation(inv).await {
        Ok(out) => print!("{out}"),
        Err(msg) => {
            eprintln!("cmuxd-cli: {msg}");
            std::process::exit(1);
        }
    }
}
