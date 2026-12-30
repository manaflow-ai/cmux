//! A GitHub card's actions and where a Feed item opens (`FeedGitHubActions`): the app opens the
//! link, seeds the agent draft or types the command into a new terminal tab.

use crate::json::{arr_at, str_at, write_i64};
use crate::text::write_single_quoted;
use serde::Serialize;
use serde_json::Value;

/// What a card action does.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "effect", rename_all = "snake_case")]
pub enum Plan {
    /// Nothing: the action is not the card's, or a field it needs is missing.
    None,
    OpenUrl {
        url: String,
    },
    /// Open an agent tab in the focused pane with this draft.
    Draft {
        draft: String,
    },
    /// Open a terminal tab in the focused pane and type this command (a newline follows).
    Type {
        command: String,
    },
}

/// The plan of `action` on `item`; `root` is where PR checkouts live, `text` a comment's body.
pub fn plan(action: &str, item: &Value, text: Option<&str>, root: &str) -> Plan {
    let offered = arr_at(item, "github_actions")
        .is_some_and(|actions| actions.iter().any(|entry| entry.as_str() == Some(action)));
    if !offered {
        return Plan::None;
    }
    let Some(detail) = item.get("github").filter(|detail| detail.is_object()) else {
        return Plan::None;
    };
    let Some(url) = str_at(detail, "url").filter(|url| !url.is_empty()) else { return Plan::None };
    match action {
        "open" => Plan::OpenUrl { url: url.to_owned() },
        "start_agent" => {
            let title =
                str_at(detail, "title").or_else(|| str_at(item, "title")).unwrap_or_default();
            let prefix = "Review this GitHub pull request:\n";
            let mid = "\n\nTitle: ";
            let mut draft = String::with_capacity(
                prefix
                    .len()
                    .saturating_add(url.len())
                    .saturating_add(mid.len())
                    .saturating_add(title.len()),
            );
            draft.push_str(prefix);
            draft.push_str(url);
            draft.push_str(mid);
            draft.push_str(title);
            Plan::Draft { draft }
        }
        "checkout" => {
            let number = detail.get("number").and_then(Value::as_i64);
            let (Some(number), Some(branch), Some(repository)) =
                (number, str_at(detail, "branch"), str_at(detail, "repo"))
            else {
                return Plan::None;
            };
            let mut path = String::with_capacity(
                root.len().saturating_add(repository.len()).saturating_add(26),
            );
            path.push_str(root);
            path.push('/');
            for part in repository.split('/') {
                if path.len() > root.len().saturating_add(1) {
                    path.push('-');
                }
                path.push_str(part);
            }
            path.push_str("-pr-");
            write_i64(number, &mut path);

            let mut quoted_path = String::with_capacity(path.len().saturating_add(2));
            write_single_quoted(&path, &mut quoted_path);
            let mut quoted_branch = String::with_capacity(branch.len().saturating_add(2));
            write_single_quoted(branch, &mut quoted_branch);

            let cap = 112usize
                .saturating_add(root.len())
                .saturating_add(repository.len())
                .saturating_add(quoted_path.len().saturating_mul(4))
                .saturating_add(quoted_branch.len().saturating_mul(2));
            let mut command = String::with_capacity(cap);
            command.push_str("mkdir -p ");
            write_single_quoted(root, &mut command);
            command.push_str(" && if [ ! -d ");
            command.push_str(&quoted_path);
            command.push_str(" ]; then gh repo clone ");
            write_single_quoted(repository, &mut command);
            command.push(' ');
            command.push_str(&quoted_path);
            command.push_str("; fi; git -C ");
            command.push_str(&quoted_path);
            command.push_str(" fetch origin pull/");
            write_i64(number, &mut command);
            command.push_str("/head:");
            command.push_str(&quoted_branch);
            command.push_str("; git -C ");
            command.push_str(&quoted_path);
            command.push_str(" checkout ");
            command.push_str(&quoted_branch);
            Plan::Type { command }
        }
        "approve" => {
            let mut command = String::with_capacity(26usize.saturating_add(url.len()));
            command.push_str("gh pr review ");
            write_single_quoted(url, &mut command);
            command.push_str(" --approve");
            Plan::Type { command }
        }
        "comment" => match text.filter(|text| !text.trim().is_empty()) {
            Some(text) => {
                let mut command = String::with_capacity(
                    26usize.saturating_add(url.len()).saturating_add(text.len()),
                );
                command.push_str("gh pr comment ");
                write_single_quoted(url, &mut command);
                command.push_str(" --body ");
                write_single_quoted(text, &mut command);
                Plan::Type { command }
            }
            None => Plan::None,
        },
        _ => Plan::None,
    }
}

/// Where an item opens.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "open", rename_all = "snake_case")]
pub enum OpenTarget {
    Url {
        url: String,
    },
    /// Reveal the tab the store finds by these.
    Tab {
        reported: Option<String>,
        terminal: Option<String>,
        agent_session: Option<String>,
    },
}

/// Where `item` opens: its link (`context.url`, else `github.url`; when that one is empty,
/// `prompt.url`), else its tab.
pub fn open_target(item: &Value) -> OpenTarget {
    let context = item.get("context").filter(|context| context.is_object());
    let prompt = item.get("prompt").filter(|prompt| prompt.is_object());
    let at = |key: &str| context.and_then(|context| str_at(context, key));
    let url = at("url")
        .or_else(|| item.get("github").and_then(|github| str_at(github, "url")))
        .filter(|url| !url.is_empty())
        .or_else(|| prompt.and_then(|prompt| str_at(prompt, "url")).filter(|url| !url.is_empty()));
    if let Some(url) = url {
        return OpenTarget::Url { url: url.to_owned() };
    }
    OpenTarget::Tab {
        reported: prompt
            .and_then(|prompt| str_at(prompt, "browser_tab"))
            .or_else(|| at("browser_tab"))
            .or_else(|| at("tab"))
            .map(str::to_owned),
        terminal: at("terminal").map(str::to_owned),
        agent_session: at("acp_session").map(str::to_owned),
    }
}
