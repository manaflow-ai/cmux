//! Repo scope from the GitHub App (RFD draft `portable-agents-mcp-compute`, step 3): a grant's
//! `repos` are the repositories the person's App installation can reach, narrowed to what they
//! asked for, never wider. This reads an installation's repository list (GitHub's
//! `GET /installation/repositories` body) and does no network itself, so the caller fetches it
//! with the installation token it already holds and no token enters the contract.

use serde_json::Value;

/// Why a scope could not be made.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ScopeError {
    /// The body is not an installation repository list.
    NotAnInstallationList,
    /// A requested repo the installation cannot reach (GitHub names are case-insensitive).
    NotInstalled(String),
    /// Nothing asked for: a grant with no scope would mean "all", so it is refused.
    Empty,
}

/// The `owner/name` list for a grant: each requested repo, spelled as the installation spells
/// it, in request order, without duplicates. `requested` of `None` is every installed repo.
/// Archived and disabled repos are never in scope.
pub fn repos_for_grant(
    installation: &Value,
    requested: Option<&[String]>,
) -> Result<Vec<String>, ScopeError> {
    let list = installation
        .get("repositories")
        .and_then(Value::as_array)
        .ok_or(ScopeError::NotAnInstallationList)?;
    let usable: Vec<String> = list
        .iter()
        .filter(|r| r["archived"] != Value::Bool(true) && r["disabled"] != Value::Bool(true))
        .filter_map(|r| r["full_name"].as_str())
        .filter(|n| n.split('/').count() == 2)
        .map(str::to_owned)
        .collect();
    let mut out: Vec<String> = Vec::new();
    match requested {
        None => out = usable,
        Some(asked) => {
            for want in asked {
                let found = usable
                    .iter()
                    .find(|n| n.eq_ignore_ascii_case(want))
                    .ok_or_else(|| ScopeError::NotInstalled(want.clone()))?;
                if !out.contains(found) {
                    out.push(found.clone());
                }
            }
        }
    }
    if out.is_empty() { Err(ScopeError::Empty) } else { Ok(out) }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn body() -> Value {
        json!({"total_count": 3, "repositories": [
            {"full_name": "Acme/App"},
            {"full_name": "acme/old", "archived": true},
            {"full_name": "acme/lib"},
        ]})
    }

    #[test]
    fn narrows_to_the_request_spelled_as_installed() {
        let asked = vec!["acme/app".to_owned(), "ACME/APP".to_owned()];
        assert_eq!(repos_for_grant(&body(), Some(&asked)).unwrap(), ["Acme/App"]);
    }

    #[test]
    fn never_wider_than_the_installation() {
        let asked = vec!["acme/app".to_owned(), "evil/other".to_owned()];
        assert_eq!(
            repos_for_grant(&body(), Some(&asked)),
            Err(ScopeError::NotInstalled("evil/other".to_owned()))
        );
        let archived = vec!["acme/old".to_owned()];
        assert!(matches!(
            repos_for_grant(&body(), Some(&archived)),
            Err(ScopeError::NotInstalled(_))
        ));
    }

    #[test]
    fn no_request_is_every_usable_repo_and_empty_is_refused() {
        assert_eq!(repos_for_grant(&body(), None).unwrap(), ["Acme/App", "acme/lib"]);
        assert_eq!(repos_for_grant(&body(), Some(&[])), Err(ScopeError::Empty));
        assert_eq!(repos_for_grant(&json!({"repositories": []}), None), Err(ScopeError::Empty));
        assert_eq!(repos_for_grant(&json!({}), None), Err(ScopeError::NotAnInstallationList));
    }
}
