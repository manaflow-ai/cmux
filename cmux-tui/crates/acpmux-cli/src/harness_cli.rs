//! CLI dispatch for `acpmux harness ...` (`acpmux::cli::harness`).

use std::collections::BTreeMap;
use std::time::Duration;

use anyhow::{Result, bail};
use serde_json::json;

use acpmux::byo_endpoint;
use acpmux::cli::harness::{
    AddRequest, DoctorOptions, GUIDE, LaunchEdits, StepStatus, add, add_endpoint_cmd,
    check_icon_arg, doctor, icon_cmd, list, parse_env_args, print_diagnostic, reload_daemon,
    set_icon_quiet, with_daemon_reloaded,
};
use acpmux::config::Config;
use acpmux::config::profiles::{self, ProfileSources};

use crate::command::{CodexRuntimeCmd, HarnessCmd, SecretCmd};

pub async fn run(cmd: HarnessCmd, json_out: bool) -> Result<()> {
    match cmd {
        HarnessCmd::Install { id } => {
            let installed = acpmux::harness_install::install(&id, |step, state, detail| {
                if json_out {
                    println!("{}", json!({"step": step, "state": state, "detail": detail}));
                } else {
                    println!("{step}: {state} {detail}");
                }
            })
            .await?;
            let value = with_daemon_reloaded(installed, reload_daemon().await);
            println!(
                "{}",
                if json_out { value.to_string() } else { serde_json::to_string_pretty(&value)? }
            );
            Ok(())
        }
        HarnessCmd::CodexRuntime { action } => {
            let value = match action {
                CodexRuntimeCmd::Install => {
                    let installed = acpmux::managed_codex::install().await?;
                    with_daemon_reloaded(installed, reload_daemon().await)
                }
                CodexRuntimeCmd::Status => acpmux::managed_codex::status(),
            };
            println!("{}", serde_json::to_string_pretty(&value)?);
            Ok(())
        }
        HarnessCmd::Route { id } => {
            println!("{}", acpmux::joined_model_plane::route_word(&id));
            Ok(())
        }
        HarnessCmd::List { folder: None } => list(json_out),
        HarnessCmd::List { folder: Some(dir) } => acpmux::cli::harness_folder::list(&dir, json_out),
        HarnessCmd::Enable { id, folder, yes } => {
            acpmux::cli::harness_folder::enable_cmd(&id, &folder, yes, json_out)
        }
        HarnessCmd::Disable { id, folder } => {
            acpmux::cli::harness_folder::disable_cmd(&id, &folder)
        }
        HarnessCmd::Run { tab: true, .. } => {
            bail!("--tab opens a cmux tab: run `cmux harness run ID --tab`")
        }
        HarnessCmd::Run { id, cwd, model, tab: false } => crate::harness_run::run_cmd(&id, cwd, model),
        HarnessCmd::Secret(SecretCmd::Set { id, key }) => {
            acpmux::cli::harness_secret::set_cmd(&id, &key).await
        }
        HarnessCmd::Login { id, method, list, status } => {
            acpmux::cli::harness_login::run_cmd(&id, method, list, status, json_out).await
        }
        HarnessCmd::Registry { refresh } => {
            acpmux::cli::harness_registry::list_cmd(refresh, json_out).await
        }
        HarnessCmd::Add { id: Some(id), registry: true, force, icon, args, env, home, .. } => {
            if !args.is_empty() || !env.is_empty() || home.is_some() {
                bail!("--arg, --env and --home go with --command or --example, not --registry");
            }
            check_icon_arg(icon.as_deref())?;
            acpmux::cli::harness_registry::add_cmd(&id, force, json_out).await?;
            if let Some(icon) = icon {
                let id = acpmux::registry::harness_id(&id).unwrap_or(id);
                set_icon_quiet(&id, &icon)?;
                reload_daemon().await;
            }
            Ok(())
        }
        HarnessCmd::Icon { id, value, clear } => icon_cmd(&id, value, clear, json_out).await,
        HarnessCmd::Add { registry: true, .. } => {
            bail!(
                "give the registry agent id: `cmux harness add <id> --registry` (see `cmux harness registry`)"
            )
        }
        HarnessCmd::Add {
            id,
            command,
            protocol,
            example,
            force,
            registry: false,
            base_url,
            model,
            keychain_item,
            key,
            name,
            icon,
            args,
            env,
            home,
        } if example.as_deref().is_some_and(|e| byo_endpoint::Kind::from_example(e).is_some())
            || base_url.is_some()
            || !model.is_empty()
            || keychain_item.is_some()
            || key
            || name.is_some() =>
        {
            if !args.is_empty() || !env.is_empty() || home.is_some() {
                bail!(
                    "--arg, --env and --home go with --command or an agent --example; an endpoint \
                     profile sets its own env"
                );
            }
            let p = acpmux::harness_admin::AddParams {
                id,
                display_name: name,
                command,
                protocol: (protocol != "acp").then_some(protocol),
                example,
                base_url,
                models: model,
                keychain_item,
                replace: force,
                ..Default::default()
            };
            check_icon_arg(icon.as_deref())?;
            add_endpoint_cmd(&p, key, icon.as_deref(), json_out).await
        }
        HarnessCmd::Add {
            id,
            command,
            protocol,
            example,
            force,
            registry: false,
            icon,
            args,
            env,
            home,
            ..
        } => {
            check_icon_arg(icon.as_deref())?;
            let sources = ProfileSources::current();
            let launch = LaunchEdits { args, env: parse_env_args(&env)?, home };
            let req = AddRequest { id, command, protocol, example, force, launch };
            let added = add(&req, &sources)?;
            if let Some(icon) = &icon {
                set_icon_quiet(&added.id, icon)?;
            }
            let reloaded = reload_daemon().await;
            if json_out {
                println!(
                    "{}",
                    json!({"id": added.id, "path": added.path, "diagnostics": added.diagnostics,
                        "daemonReloaded": reloaded})
                );
            } else {
                println!("wrote {}", added.path.display());
                for d in &added.diagnostics {
                    print_diagnostic(d);
                }
                println!("next: edit the file, then run `cmux harness doctor {}`", added.id);
            }
            Ok(())
        }
        HarnessCmd::Doctor { id, folder, no_prompt, timeout } => {
            let cfg = Config::load()?;
            let here = std::env::current_dir()?;
            let opts = DoctorOptions {
                folder: Some(folder.map(|f| here.join(f)).unwrap_or(here)),
                prompt: !no_prompt,
                timeout: Duration::from_secs(timeout.max(5)),
                lookup_env: Box::new(|var| std::env::var(var).ok()),
                lookup_keychain: Box::new(profiles::keychain_lookup),
                extra_env: BTreeMap::new(),
            };
            let report = doctor(&cfg, &id, &opts).await;
            if json_out {
                println!("{}", serde_json::to_string_pretty(&report)?);
            } else {
                print!("{}", report.text());
            }
            let failed = report.steps.iter().filter(|s| s.status == StepStatus::Fail).count();
            if failed > 0 {
                bail!("doctor: {failed} step(s) failed for {id}");
            }
            Ok(())
        }
        HarnessCmd::Guide => {
            print!("{GUIDE}");
            Ok(())
        }
        HarnessCmd::Remove { id, forget_key } => {
            let cfg = Config::load()?;
            let forget: &dyn Fn(&_) -> _ = &acpmux::cli::harness_secret::run_delete;
            let removed = acpmux::harness_admin::remove(
                &id,
                &cfg,
                &ProfileSources::current(),
                &acpmux::config::home(),
                forget_key.then_some(forget),
            )?;
            let reloaded = reload_daemon().await;
            if json_out {
                let answer = json!({
                    "id": removed.id,
                    "backup": removed.backup,
                    "daemonReloaded": reloaded,
                    "keyError": removed.key_error,
                });
                println!("{answer}");
            } else if removed.key_error.is_none() {
                println!("removed {id}; undo with `cmux harness restore {}`", removed.backup);
            }
            if let Some(warning) = removed.key_warning() {
                bail!("{warning}; undo with `cmux harness restore {}`", removed.backup);
            }
            Ok(())
        }
        HarnessCmd::Restore { backup } => {
            let restored = acpmux::harness_admin::restore(
                &backup,
                &ProfileSources::current(),
                &acpmux::config::home(),
            )?;
            let reloaded = reload_daemon().await;
            if json_out {
                println!(
                    "{}",
                    json!({"id": restored.id, "path": restored.path, "daemonReloaded": reloaded})
                );
            } else {
                println!("restored {} to {}", restored.id, restored.path.display());
            }
            Ok(())
        }
        HarnessCmd::Reload => {
            let daemon_reloaded = reload_daemon().await;
            if json_out {
                println!("{}", json!({"daemonReloaded": daemon_reloaded}));
            } else if daemon_reloaded {
                println!("the daemon read the harness profiles again");
            } else {
                println!("no daemon is running; it reads the profiles when it starts");
            }
            Ok(())
        }
    }
}
