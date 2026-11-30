//! The onboarding gates' ops (`window_onboarding_gates_*`), out of window_rules_misc.rs for its line
//! budget: the session and ssh:// link gates, the default-handler claims, the opened-URL route, the
//! Make cmux Yours settings writes, the Import Cookies banner and a password Replace's totals.

use serde::Deserialize;
use serde_json::{Value, json};

use super::onboarding_gates;
use super::{read, value};
use crate::ERR_INVALID;

/// One `window_onboarding_gates_*` op.
pub(super) fn respond(operation: &[u8], request: &[u8]) -> Result<Vec<u8>, i32> {
    let answer = match operation {
        // The session question's text on one line, at most `limit` characters.
        b"window_onboarding_gates_clean" => {
            #[derive(Deserialize)]
            struct Facts {
                text: String,
                limit: usize,
            }
            let facts: Facts = read(request)?;
            json!({ "text": onboarding_gates::clean(&facts.text, facts.limit) })
        }
        // A session link's subject, cleaned, with its name and detail lines.
        b"window_onboarding_gates_session_subject" => {
            #[derive(Deserialize)]
            struct Facts {
                id: String,
                title: Option<String>,
                harness: Option<String>,
                host: String,
            }
            let facts: Facts = read(request)?;
            let subject = onboarding_gates::Subject::new(
                &facts.id,
                facts.title.as_deref(),
                facts.harness.as_deref(),
                &facts.host,
            );
            json!({ "name": subject.name(), "details": subject.details(), "subject": subject })
        }
        // The next thing a session link does.
        b"window_onboarding_gates_session_step" => {
            value(onboarding_gates::session_step(&read(request)?))?
        }
        // Whether the session question opens the tab.
        b"window_onboarding_gates_session_answer" => {
            json!({ "open": onboarding_gates::session_answer(&read(request)?) })
        }
        // The next thing an ssh:// link does.
        b"window_onboarding_gates_ssh_step" => value(onboarding_gates::ssh_step(&read(request)?))?,
        // The SSH question's answer.
        b"window_onboarding_gates_ssh_answer" => {
            value(onboarding_gates::ssh_answer(&read(request)?))?
        }
        // The acpmux peers' ssh:// URLs as trust keys.
        b"window_onboarding_gates_peer_hosts" => {
            #[derive(Deserialize)]
            struct Facts {
                urls: Vec<String>,
            }
            let facts: Facts = read(request)?;
            json!({ "hosts": onboarding_gates::peer_hosts(&facts.urls) })
        }
        // Every default-handler claim with its schemes and types; the app asks once.
        b"window_onboarding_gates_claims_table" => {
            let claims: Vec<Value> = onboarding_gates::CLAIMS
            .iter()
            .map(|claim| {
                json!({ "claim": claim, "schemes": claim.schemes(), "contentTypes": claim.content_types() })
            })
            .collect();
            json!({ "claims": claims, "terminal": onboarding_gates::TERMINAL_CLAIMS })
        }
        // Whether a claim is cmux's, and which terminal claims Make Default Terminal still makes.
        b"window_onboarding_gates_is_claimed" => {
            #[derive(Deserialize)]
            struct Facts {
                handlers: Vec<bool>,
            }
            let facts: Facts = read(request)?;
            json!({ "claimed": onboarding_gates::is_claimed(&facts.handlers) })
        }
        b"window_onboarding_gates_terminal_claims" => {
            #[derive(Deserialize)]
            struct Facts {
                claimed: Vec<onboarding_gates::Claim>,
            }
            let facts: Facts = read(request)?;
            json!({ "claims": onboarding_gates::terminal_claims_to_make(&facts.claimed) })
        }
        b"window_onboarding_gates_is_this_app" => {
            #[derive(Deserialize)]
            struct Facts {
                handler: onboarding_gates::AppIdentity,
                this: onboarding_gates::AppIdentity,
            }
            let facts: Facts = read(request)?;
            json!({ "thisApp": onboarding_gates::is_this_app(&facts.handler, &facts.this) })
        }
        // Where a URL macOS hands cmux goes.
        b"window_onboarding_gates_opened_url" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                auth_callback: bool,
                opened: Option<bool>,
            }
            let facts: Facts = read(request)?;
            json!({ "step": onboarding_gates::opened_url(facts.auth_callback, facts.opened) })
        }
        // The Make cmux Yours choices the settings make (none: the recommended ones).
        b"window_onboarding_gates_current_choices" => {
            #[derive(Deserialize)]
            struct Facts {
                settings: Option<onboarding_gates::ChoiceSettings>,
            }
            let facts: Facts = read(request)?;
            value(onboarding_gates::current_choices(facts.settings.as_ref()))?
        }
        // The settings writes a pick makes.
        b"window_onboarding_gates_choice_writes" => {
            #[derive(Deserialize)]
            struct Facts {
                new: onboarding_gates::Choices,
                old: onboarding_gates::Choices,
            }
            let facts: Facts = read(request)?;
            json!({ "writes": onboarding_gates::choice_writes(&facts.new, &facts.old) })
        }
        // The paths the walk reads and may write.
        b"window_onboarding_gates_walk_paths" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                shelf: bool,
                with_picks: bool,
            }
            let facts: Facts = read(request)?;
            json!({ "paths": onboarding_gates::walk_paths(facts.shelf, facts.with_picks) })
        }
        // Whether the walk's writes may go, and the work style they pick.
        b"window_onboarding_gates_walk_check" => {
            #[derive(Deserialize)]
            struct Facts {
                writes: Vec<onboarding_gates::Write>,
                shelf: bool,
            }
            let facts: Facts = read(request)?;
            value(onboarding_gates::walk_check(&facts.writes, facts.shelf))?
        }
        // The settings writer's queue after the step opened, a pick, or Skip.
        b"window_onboarding_gates_queue" => {
            #[derive(Deserialize)]
            #[serde(tag = "event", rename_all = "camelCase")]
            enum Event {
                Opened,
                Writes {
                    writes: Vec<onboarding_gates::Write>,
                },
                #[serde(rename_all = "camelCase")]
                Restore {
                    capture_asked: bool,
                    capture_failed: bool,
                },
            }
            #[derive(Deserialize)]
            struct Facts {
                queue: Vec<onboarding_gates::Work>,
                #[serde(flatten)]
                event: Event,
            }
            let mut facts: Facts = read(request)?;
            let restored = match facts.event {
                Event::Opened => {
                    onboarding_gates::queue_opened(&mut facts.queue);
                    None
                }
                Event::Writes { writes } => {
                    onboarding_gates::queue_writes(&mut facts.queue, writes);
                    None
                }
                Event::Restore { capture_asked, capture_failed } => {
                    Some(onboarding_gates::queue_restore(
                        &mut facts.queue,
                        capture_asked,
                        capture_failed,
                    ))
                }
            };
            json!({ "queue": facts.queue, "restored": restored })
        }
        // Whether a finished page shows the Import Cookies banner.
        b"window_onboarding_gates_offer" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                state: onboarding_gates::OfferState,
                page: onboarding_gates::OfferPage,
                now: f64,
                import_enabled: Option<bool>,
                banner_on: Option<bool>,
            }
            let facts: Facts = read(request)?;
            json!({
                "offers": onboarding_gates::is_offered(facts.import_enabled, facts.banner_on, facts.state.imported)
                    && facts.state.offers(&facts.page, facts.now),
            })
        }
        // Whether a tab is the person's own, and whether this launch offers the card.
        b"window_onboarding_gates_offer_launch" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                no_activate: Option<bool>,
                bundle_id: Option<String>,
                forced: bool,
            }
            let facts: Facts = read(request)?;
            json!({
                "offers": onboarding_gates::launch_offers(facts.no_activate, facts.bundle_id.as_deref(), facts.forced),
                "sideInstance": onboarding_gates::is_side_instance(facts.bundle_id.as_deref()),
            })
        }
        b"window_onboarding_gates_offer_personal" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                off_the_record: bool,
                agent_driven: bool,
                profile: String,
            }
            let facts: Facts = read(request)?;
            json!({
                "personal": onboarding_gates::is_personal(facts.off_the_record, facts.agent_driven, &facts.profile),
            })
        }
        // The banner's record after a show, Not Now, Show Again or an import.
        b"window_onboarding_gates_offer_record" => {
            #[derive(Deserialize)]
            #[serde(tag = "event", rename_all = "camelCase")]
            enum Event {
                Shown { profile: Option<String> },
                NotNow { now: f64 },
                AskAgain,
                Imported { cookies: i64 },
            }
            #[derive(Deserialize)]
            struct Facts {
                state: onboarding_gates::OfferState,
                #[serde(flatten)]
                event: Event,
            }
            let mut facts: Facts = read(request)?;
            match facts.event {
                Event::Shown { profile } => facts.state.record_shown(profile.as_deref()),
                Event::NotNow { now } => facts.state.record_not_now(now),
                Event::AskAgain => facts.state.ask_again(),
                Event::Imported { cookies } => facts.state.record_import(cookies),
            }
            value(facts.state)?
        }
        // What the card's answer does.
        b"window_onboarding_gates_offer_answer" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                choice: onboarding_gates::OfferChoice,
                import_enabled: Option<bool>,
            }
            let facts: Facts = read(request)?;
            json!({ "action": onboarding_gates::offer_answer(facts.choice, facts.import_enabled) })
        }
        // A password Replace's totals, and whether it failed.
        b"window_onboarding_gates_password_replace" => {
            #[derive(Deserialize)]
            struct Facts {
                batches: Vec<onboarding_gates::ReplaceBatch>,
            }
            let facts: Facts = read(request)?;
            value(onboarding_gates::replace_total(&facts.batches))?
        }
        _ => return Err(ERR_INVALID),
    };
    serde_json::to_vec(&answer).map_err(|_| ERR_INVALID)
}
