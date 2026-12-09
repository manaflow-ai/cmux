// cmux NEXT action catalog data. Edit by hand: this is the source of truth.
//! The `AccountActionCatalog` actions.

use super::args;
use crate::model::*;
use crate::text::t;

const GROUP: &str = "AccountActionCatalog";

#[rustfmt::skip]
pub static ACTIONS: &[Action] = &[
    Action {
        id: "accounts.githubConnect",
        group: GROUP,
        title: t("AccountsActions", "action.accounts.githubConnect", "Connect GitHub"),
        keywords: &["github", "repositories", "integration"],
        category: "cloud",
        symbol: "link",
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), mcp_exemption: Some("credentials"), ..SurfacePlan::DEFAULT },
        cli_name: "accounts github-connect",
        waits_for_result: true,
        ..Action::DEFAULT
    },
    Action {
        id: "accounts.show",
        group: GROUP,
        title: t("AccountsActions", "action.accounts.show", "Accounts…"),
        keywords: &["codex", "chatgpt", "claude", "anthropic", "openai", "api key", "login"],
        category: "cloud",
        symbol: "person.crop.circle",
        surfaces: PALETTE | MENU,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        cli_name: "accounts show",
        ..Action::DEFAULT
    },
    Action {
        id: "accounts.createTeam",
        group: GROUP,
        title: t("AccountsActions", "action.accounts.createTeam", "Create Team…"),
        description: Some("Makes a new team the signed-in person owns and makes it the active team, as Settings > Accounts > Create Team does. With --name it creates the team at once and returns team (its id) and name; without, it opens Settings > Accounts at the new team's name field. Refused signed out."),
        keywords: &["team", "new", "add", "organization", "org", "members", "shared", "cloud"],
        category: "cloud",
        symbol: "person.3",
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        requires: &["signedIn"],
        arguments: &[args::NAME.optional()],
        cli_name: "accounts create-team",
        waits_for_result: true,
        ..Action::DEFAULT
    },
    Action {
        id: "accounts.refresh",
        group: GROUP,
        title: t("AccountsActions", "action.accounts.refresh", "Refresh Accounts"),
        keywords: &["detect", "sign-in"],
        category: "cloud",
        symbol: "arrow.clockwise",
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        cli_name: "accounts refresh",
        ..Action::DEFAULT
    },
    Action {
        id: "accounts.reauthenticate",
        group: GROUP,
        title: t("AccountsActions", "action.accounts.reauthenticate", "Re-authenticate Provider…"),
        keywords: &["login", "codex login", "claude login", "sign in"],
        category: "cloud",
        symbol: "person.badge.key",
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), mcp_exemption: Some("credentials"), ..SurfacePlan::DEFAULT },
        arguments: &[args::PROVIDER],
        cli_name: "accounts reauth",
        waits_for_result: true,
        ..Action::DEFAULT
    },
];
