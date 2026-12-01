//! The account side of the Cloud API over the JSON channel, kept when the Cloud machine crates
//! went: a typed API failure read from the server's answer (`cloud_model_api_error`), its text
//! and stable code (`cloud_model_api_error_text`), the GitHub App status path of a team
//! (`cloud_model_github_path`) and Switch Active Team's pick (`cloud_handler_team`). The op
//! names and answers are the ones the app already sends and reads.

use cmux_cloud_config::{api_error, github_app};
use serde::{Deserialize, Serialize};
use serde_json::json;

use crate::ERR_INVALID;

const OPS: [&[u8]; 4] = [
    b"cloud_model_api_error",
    b"cloud_model_api_error_text",
    b"cloud_model_github_path",
    b"cloud_handler_team",
];

/// Whether `operation` is one of this module's.
pub(crate) fn handles(operation: &[u8]) -> bool {
    OPS.contains(&operation)
}

fn read<'a, T: Deserialize<'a>>(request: &'a [u8]) -> Result<T, i32> {
    serde_json::from_slice(request).map_err(|_| ERR_INVALID)
}

/// A team the account belongs to.
#[derive(Clone, Debug, Default, Deserialize)]
#[serde(default)]
struct Team {
    id: String,
    name: String,
}

/// A refusal for the app to put in words: a key into its localized strings, the values it
/// names, and whether it refuses a bad target.
#[derive(Debug, Serialize)]
struct Said {
    key: &'static str,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    args: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    kind: Option<&'static str>,
}

/// Switch Active Team's `asked` team (an id or a name): the team to select, or none when it is
/// the active one already.
fn team(teams: &[Team], active: Option<&str>, asked: Option<&str>) -> Result<Option<String>, Said> {
    if teams.is_empty() {
        return Err(Said { key: "noTeams", args: Vec::new(), kind: None });
    }
    let team = asked
        .and_then(|asked| teams.iter().find(|team| team.id == asked || team.name == asked))
        .ok_or_else(|| Said {
            key: "noSuchTeam",
            args: vec![asked.unwrap_or("").to_owned()],
            kind: Some("invalid_target"),
        })?;
    Ok((Some(team.id.as_str()) != active).then(|| team.id.clone()))
}

pub(crate) fn respond(operation: &[u8], request: &[u8]) -> Result<Vec<u8>, i32> {
    let answer = match operation {
        b"cloud_model_api_error" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                status: i64,
                body: String,
                #[serde(default)]
                header_code: Option<String>,
            }
            let request: Request = read(request)?;
            let error = api_error::from_response(
                request.status,
                request.body.as_bytes(),
                request.header_code.as_deref(),
            );
            json!({ "error": error })
        }
        b"cloud_model_api_error_text" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                error: api_error::ApiError,
                trace_format: String,
            }
            let request: Request = read(request)?;
            json!({
                "text": api_error::text(&request.error, &request.trace_format),
                "code": api_error::code(&request.error),
            })
        }
        b"cloud_model_github_path" => {
            #[derive(Deserialize)]
            struct Request {
                team: String,
            }
            let request: Request = read(request)?;
            json!({ "path": github_app::path(&request.team) })
        }
        b"cloud_handler_team" => {
            #[derive(Deserialize)]
            struct Request {
                #[serde(default)]
                teams: Vec<Team>,
                active: Option<String>,
                team: Option<String>,
            }
            let request: Request = read(request)?;
            match team(&request.teams, request.active.as_deref(), request.team.as_deref()) {
                Ok(select) => json!({ "select": select }),
                Err(refusal) => json!({ "refusal": refusal }),
            }
        }
        _ => return Err(ERR_INVALID),
    };
    serde_json::to_vec(&answer).map_err(|_| ERR_INVALID)
}
