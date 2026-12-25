//! Cloud environment settings through the existing Cloud transport, with an install token the app
//! minted: its own, or the one `cmux env` asked it for (`auth.token`).
//! Only these named routes are exposed; the web page cannot supply a URL or headers.

use cmux_cloud_routes::{self as routes, Route};
use serde_json::{Value, json};

use super::{CloudConversations, CloudError, HttpReply};

#[path = "environments_v2.rs"]
mod v2;

pub(super) fn invalid() -> CloudError {
    CloudError::BadRequest("Invalid cloud environment request. Check the fields.".into())
}

/// The fields a create or an update may carry, the platform's own (cmux-platform
/// `CreateCloudEnvironment` and `UpdateCloudEnvironment`). `repo`, `ref`, `maintenance_script`,
/// `files` and `image` are newer than some deployments; an older one refuses them itself.
const SHARED_FIELDS: &[&str] = &[
    "name",
    "setup_script",
    "env_vars",
    "network",
    "repo",
    "ref",
    "maintenance_script",
    "files",
    "image",
];
/// `expected_revision`: the update applies only to the environment as it was read
/// (cmux-platform#1144; a mismatch is 409 `cloud_environment.revision_conflict`).
const UPDATE_ONLY: &[&str] = &["set_secrets", "remove_secrets", "expected_revision"];
const CREATE_ONLY: &[&str] = &["scope", "secrets"];

/// `OWNER/NAME` as GitHub spells them: nothing a query or a path could read as more than that.
fn repository(value: Option<&Value>) -> Result<&str, CloudError> {
    let part = |p: &str| {
        (1..=100).contains(&p.len())
            && p != "."
            && p != ".."
            && p.bytes().all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b))
    };
    value
        .and_then(Value::as_str)
        .filter(|repo| repo.split_once('/').is_some_and(|(owner, name)| part(owner) && part(name)))
        .ok_or_else(invalid)
}

pub(super) fn identifier(value: Option<&Value>) -> Result<&str, CloudError> {
    value
        .and_then(Value::as_str)
        .filter(|id| {
            (1..=128).contains(&id.len())
                && id.bytes().all(|b| b.is_ascii_alphanumeric() || b"_-".contains(&b))
        })
        .ok_or_else(invalid)
}

/// A refused reply as the error the sheet sees. Effect HttpApi returns a flat
/// `{_tag, code, message}` object (or one under `error`). A code the sheet maps
/// (cmux-platform's `cloud_environment.*` refusals and, since cmux-platform#1046, the vault's
/// `vault.*` save failures) is forwarded alone, shape and length checked, even for a 503. Any
/// other 4xx code becomes `http_<status>`. The message is always ours, never the upstream's: a
/// validation service can quote a submitted write-only value.
pub(super) fn refused(reply: &HttpReply) -> Result<(), CloudError> {
    if (200..=299).contains(&reply.status) {
        return Ok(());
    }
    let error = reply.body.get("error").unwrap_or(&reply.body);
    if let Some(code) = error.get("code").and_then(Value::as_str).filter(|code| {
        (code.starts_with("cloud_environment.") || code.starts_with("vault."))
            && code.len() <= 128
            && code.bytes().all(|byte| byte.is_ascii_alphanumeric() || b"._".contains(&byte))
    }) {
        return Err(CloudError::Rejected {
            code: code.into(),
            message: "cmux Cloud could not save or load the cloud environment.".into(),
            retryable: reply.status >= 500 || reply.status == 429,
        });
    }
    super::contract::classify(reply).map_err(|error| match error {
        CloudError::Rejected { retryable, .. } => CloudError::Rejected {
            code: format!("http_{}", reply.status),
            message: "Could not save or load the cloud environment. Check the fields.".into(),
            retryable,
        },
        other => other,
    })
}

impl CloudConversations {
    pub fn environment(
        &self,
        action: &str,
        parameters: &Value,
        origin: &str,
        access_token: &str,
    ) -> Result<Value, CloudError> {
        let params = parameters.as_object().ok_or_else(invalid)?;
        if let Some(target) = v2::active_target(access_token) {
            return v2::dispatch(self, action, params, &target);
        }
        // The verified native app supplies the existing platform resolver's origin and a
        // freshly minted cmux install token. Neither is a page parameter or a Home lease.
        let base = url::Url::parse(origin).map_err(|_| invalid())?;
        if !super::platform::accepts_environment_origin(&base)
            || access_token.is_empty()
            || access_token.len() > 8192
        {
            return Err(invalid());
        }
        let send = |route: Route, body: &Value| {
            self.backend()
                .platform(
                    route.method,
                    &format!("{}{}", origin.trim_end_matches('/'), route.path),
                    access_token,
                    body,
                )
                .map_err(|_| {
                    CloudError::Unavailable("The cloud environment could not be reached.".into())
                })
        };
        let reply = match action {
            "list" if params.is_empty() => send(routes::cloud_environments_list(), &Value::Null)?,
            "get" if params.len() == 1 => {
                let id = identifier(params.get("id"))?;
                send(routes::cloud_environments_get(id), &Value::Null)?
            }
            "update" if params.len() == 2 => {
                let id = identifier(params.get("id"))?;
                let patch = params.get("patch").and_then(Value::as_object).ok_or_else(invalid)?;
                if patch.keys().any(|key| {
                    !SHARED_FIELDS.contains(&key.as_str()) && !UPDATE_ONLY.contains(&key.as_str())
                }) {
                    return Err(invalid());
                }
                // Validation details belong to the platform; preserve null and empty values.
                send(routes::cloud_environments_update(id), &json!(patch))?
            }
            // New environment… (the composer's Environment chip): one new environment, with the
            // platform's create fields only; the platform validates them.
            "create" if params.len() == 1 => {
                let environment =
                    params.get("environment").and_then(Value::as_object).ok_or_else(invalid)?;
                if environment
                    .get("name")
                    .and_then(Value::as_str)
                    .is_none_or(|name| name.trim().is_empty())
                    || environment.keys().any(|key| {
                        !SHARED_FIELDS.contains(&key.as_str())
                            && !CREATE_ONLY.contains(&key.as_str())
                    })
                {
                    return Err(invalid());
                }
                send(routes::cloud_environments_create(), &json!(environment))?
            }
            // A project's default environment (`cmux env default`, cmux-platform#1144): read it for
            // one repository (a list of `{scope, repo, environment, updated_at, updated_by}`), or
            // set it.
            "default-get" if params.len() == 1 => {
                let repo = repository(params.get("repo"))?;
                let mut route = routes::cloud_environments_list_project_defaults();
                route.path.push_str(&format!("?repo={repo}"));
                send(route, &Value::Null)?
            }
            "default-set" if params.len() == 2 => {
                let repo = repository(params.get("repo"))?;
                let id = identifier(params.get("environment"))?;
                let default = json!({"repo": repo, "environment": id});
                send(routes::cloud_environments_put_project_default(), &default)?
            }
            "derive" => {
                if params.keys().any(|key| !["repo", "ref", "environment"].contains(&key.as_str()))
                    || params.get("repo").and_then(Value::as_str).is_none_or(|s| s.is_empty())
                {
                    return Err(invalid());
                }
                // Not in the platform's spec, so not in its table.
                let path = "/v1/environments/derive".into();
                send(Route { method: "POST", path }, parameters)?
            }
            _ => return Err(invalid()),
        };
        refused(&reply)?;
        let mut body = reply.body;
        if let Some(environments) = body.as_array_mut() {
            environments.iter_mut().for_each(redact);
        } else {
            redact(&mut body);
        }
        Ok(body)
    }
}

/// Never forward secret values, even if an upstream reply accidentally includes one. A secret
/// keeps only its name, `updated_at` and its delivery targets: `hosts` (strings) and `header`'s
/// `name` and `format` (strings). Any other field, nested ones included, and any secret that is not
/// an object, is dropped.
fn redact(environment: &mut Value) {
    let Some(secrets) = environment.get_mut("secrets").and_then(Value::as_array_mut) else {
        return;
    };
    secrets.retain(Value::is_object);
    for fields in secrets.iter_mut().filter_map(Value::as_object_mut) {
        fields.retain(|key, _| matches!(key.as_str(), "name" | "updated_at" | "hosts" | "header"));
        if let Some(hosts) = fields.get_mut("hosts") {
            match hosts.as_array_mut() {
                Some(list) => list.retain(Value::is_string),
                None => *hosts = Value::Null,
            }
        }
        // A header is forwarded only whole: its `name` and `format`, both strings, and nothing else.
        if let Some(header) = fields.get_mut("header") {
            *header = match (
                header.get("name").and_then(Value::as_str),
                header.get("format").and_then(Value::as_str),
            ) {
                (Some(name), Some(format)) => json!({ "name": name, "format": format }),
                _ => Value::Null,
            };
        }
        fields.retain(|_, value| !value.is_null());
    }
}

#[cfg(test)]
#[path = "environments_tests.rs"]
mod tests;
