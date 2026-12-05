//! `acpmux warm-home` (`Command::WarmHome`): make the reserved home-chat folder and warm its
//! default agent and personal spares (`hub/pool/reserved.rs`).

use anyhow::Result;
use clap::Args;
use serde_json::{Value, json};

use crate::cli::output::print_json;
use crate::client::Client;
use crate::rpc::method;

#[derive(Args, Debug, Clone, PartialEq, Eq)]
pub struct WarmHomeArgs {
    /// Answer once the agent is ready, not when it starts.
    #[arg(long)]
    pub wait: bool,
    /// A harness and model the person set up, `HARNESS[:MODEL]`, warmed beside the default
    /// (personal spares; repeat for each, at most 4).
    #[arg(long = "shape", value_name = "HARNESS[:MODEL]")]
    pub shapes: Vec<String>,
    /// Warm Claude on the team model route (`claudeTeamRoute: true`), matching a team start.
    #[arg(long, conflicts_with = "claude_machine_login")]
    pub claude_team_route: bool,
    /// Warm Claude on this machine's own login (`claudeMachineLogin: true`).
    #[arg(long, conflicts_with = "claude_team_route")]
    pub claude_machine_login: bool,
}

pub(crate) fn request_params(args: &WarmHomeArgs) -> Value {
    // `HARNESS[:MODEL]`: the model is everything after the first colon.
    let shapes: Vec<Value> = args
        .shapes
        .iter()
        .map(|s| match s.split_once(':') {
            Some((h, m)) => json!({"harness": h, "model": m}),
            None => json!({"harness": s}),
        })
        .collect();
    let mut params = json!({"reserveHome": true, "wait": args.wait, "shapes": shapes});
    if let Some(map) = params.as_object_mut() {
        if args.claude_team_route {
            map.insert("claudeTeamRoute".to_owned(), json!(true));
        }
        if args.claude_machine_login {
            map.insert("claudeMachineLogin".to_owned(), json!(true));
        }
    }
    params
}

pub(crate) async fn run(client: &Client, args: WarmHomeArgs, json_out: bool) -> Result<()> {
    let v = client.request(method::MUX_PREWARM, request_params(&args)).await?;
    if json_out {
        print_json(&v);
    } else {
        let state = v.get("state").and_then(Value::as_str).unwrap_or("not accepted");
        println!("home chat warm: {state}");
    }
    Ok(())
}

#[cfg(all(test, acpmux_tests_cli))]
mod tests {
    use super::*;
    use crate::cli::command::{Cli, Command};
    use clap::Parser as _;

    fn parse(args: &[&str]) -> std::result::Result<WarmHomeArgs, clap::Error> {
        let cli = Cli::try_parse_from(args)?;
        match cli.command {
            Some(Command::WarmHome(args)) => Ok(args),
            _ => panic!("expected WarmHome"),
        }
    }

    #[test]
    fn warm_home_flags_build_expected_prewarm_params() {
        let plain = parse(&["acpmux", "warm-home", "--wait", "--shape", "codex:gpt-5.5"]).unwrap();
        let expected_plain = json!({
            "reserveHome": true,
            "wait": true,
            "shapes": [{"harness": "codex", "model": "gpt-5.5"}],
        });
        assert_eq!(request_params(&plain), expected_plain);

        let team = parse(&["acpmux", "warm-home", "--wait", "--claude-team-route"]).unwrap();
        assert_eq!(
            request_params(&team),
            json!({"reserveHome": true, "wait": true, "shapes": [], "claudeTeamRoute": true})
        );

        let own = parse(&["acpmux", "warm-home", "--claude-machine-login"]).unwrap();
        assert_eq!(
            request_params(&own),
            json!({"reserveHome": true, "wait": false, "shapes": [], "claudeMachineLogin": true})
        );

        let conflict =
            parse(&["acpmux", "warm-home", "--claude-team-route", "--claude-machine-login"]);
        assert!(conflict.is_err());
    }
}
