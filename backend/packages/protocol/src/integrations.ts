import { Schema } from "effect"
import { def, mutationErrors, type CloudOpDef } from "./op-def.ts"
import { DisplayName, InstallId, TeamId, UserId } from "./schemas.ts"
import { isPattern } from "./json-checks.ts"

/**
 * Integration connections (spec integrations.md). The ConnectionDO of the
 * owner team holds connection records; provider tokens live encrypted beside
 * it and never leave the gateway: agents call provider ops and the owner uses
 * the token server-side.
 */

export const ConnectionId = Schema.String.check(isPattern(/^conn_[a-z0-9]{20}$/)).annotate({
  identifier: "ConnectionId",
  description: "One integration connection (a provider account linked to a team)."
})

export const IntegrationProvider = Schema.Literals(["github", "linear", "slack", "google_calendar", "gmail"]).annotate({ identifier: "IntegrationProvider" })
export type IntegrationProvider = typeof IntegrationProvider.Type

export const ConnectionStatus = Schema.Literals(["pending", "active", "needs_reauth", "error", "revoked", "expired"]).annotate({ identifier: "ConnectionStatus" })

/**
 * A connection the user started but never approved at the provider becomes
 * `expired` this long after it was created (30 minutes, twice the 15-minute
 * OAuth state lifetime). The owner's alarm expires it once; a provider callback
 * that arrives later is refused. A new Connect click starts a fresh one.
 */
export const PENDING_CONNECTION_TTL_MS = 30 * 60_000

/** Expired connections leave the owner's state this long after they expired (the projection keeps the row). */
export const EXPIRED_CONNECTION_RETENTION_MS = 24 * 3600_000

/** What a connection may act on: GitHub's recorded repositories, and who linked them (see Connection). */
export const ConnectionResources = Schema.Struct({
  repos: Schema.NullOr(Schema.Array(Schema.String)),
  linked_by_github_id: Schema.optionalKey(Schema.Int)
})

export const Connection = Schema.Struct({
  id: ConnectionId,
  owner: TeamId,
  created_by: UserId,
  provider: IntegrationProvider,
  /** Non-secret provider account: key (for example github:installation:42), display name, URL. */
  account: Schema.NullOr(Schema.Struct({ key: Schema.String, name: Schema.String, url: Schema.optionalKey(Schema.String) })),
  scopes_requested: Schema.Array(Schema.String),
  scopes_granted: Schema.Array(Schema.String),
  status: ConnectionStatus,
  status_detail: Schema.optionalKey(Schema.String),
  sharing: Schema.Literals(["private", "team"]),
  /**
   * Provider resources this connection may act on. GitHub: the repositories the
   * linking user could access in the installation (`null` = the whole
   * installation, when the team policy says so). `linked_by_github_id`: the
   * linking user's GitHub user id, recorded with a list; a repository that same
   * user adds to the installation joins the list (absent on older connections).
   */
  resources: Schema.optionalKey(ConnectionResources),
  created_at: Schema.Int,
  updated_at: Schema.Int
}).annotate({ identifier: "Connection" })

/** `owner/repo`, or `owner/*` for every repository of an account. */
export const RepoPattern = Schema.String.check(isPattern(/^[A-Za-z0-9_.-]{1,100}\/([A-Za-z0-9_.-]{1,100}|\*)$/)).annotate({ identifier: "RepoPattern" })

/**
 * The team's integration policy (enterprise-ready from day one). A team admin
 * sets it, or a managed source (SSO-provisioned team policy, MDM profile)
 * applies it and locks it. The enterprise lead wires the managed sources
 * through the internal op `integration.policy.apply_managed`.
 */
export const TeamIntegrationPolicy = Schema.Struct({
  /** Providers members may connect; null = every provider this deployment supports. */
  allowed_providers: Schema.NullOr(Schema.Array(IntegrationProvider)),
  github: Schema.Struct({
    /** linking_user_repos (default): ops and events only for repositories the linking user can access. installation: the whole installation. */
    scope: Schema.Literals(["linking_user_repos", "installation"]),
    /** Only an organization admin (or the account owner, for a user installation) may link. */
    require_org_admin: Schema.Boolean,
    /** When set, ops and events are further limited to these repositories. */
    repo_allowlist: Schema.NullOr(Schema.Array(RepoPattern).check(Schema.isMaxLength(500))),
    /** POST /v1/integrations/github/token may mint `workflows: write` (absent = false). */
    allow_workflows: Schema.optionalKey(Schema.Boolean),
    /** Whether personal Mac GitHub login proxying is allowed for this team (absent = true). */
    allow_personal_login_proxy: Schema.optionalKey(Schema.Boolean)
  }),
  /** team_policy: TeamDO's TeamPolicy (the single writer, spec/enterprise.md 4) pushed here for enforcement. */
  source: Schema.Literals(["default", "admin", "sso", "mdm", "team_policy"]),
  /** Managed (sso, mdm, team_policy) policies are locked: change them where they are owned. */
  locked: Schema.Boolean,
  updated_at: Schema.NullOr(Schema.Int),
  updated_by: Schema.NullOr(Schema.String)
}).annotate({ identifier: "TeamIntegrationPolicy" })
export type TeamIntegrationPolicy = typeof TeamIntegrationPolicy.Type

export const DEFAULT_INTEGRATION_POLICY: TeamIntegrationPolicy = {
  allowed_providers: null,
  github: { scope: "linking_user_repos", require_org_admin: false, repo_allowlist: null },
  source: "default",
  locked: false,
  updated_at: null,
  updated_by: null
}

const PolicyFields = Schema.Struct({
  allowed_providers: Schema.optionalKey(Schema.NullOr(Schema.Array(IntegrationProvider))),
  github: Schema.optionalKey(
    Schema.Struct({
      scope: Schema.optionalKey(Schema.Literals(["linking_user_repos", "installation"])),
      require_org_admin: Schema.optionalKey(Schema.Boolean),
      repo_allowlist: Schema.optionalKey(Schema.NullOr(Schema.Array(RepoPattern).check(Schema.isMaxLength(500)))),
      allow_workflows: Schema.optionalKey(Schema.Boolean),
      allow_personal_login_proxy: Schema.optionalKey(Schema.Boolean)
    })
  )
})

export const IntegrationPolicyGet = def({
  name: "integration.policy.get",
  owner: "cloud:ConnectionDO",
  class: "read",
  risk: "read",
  target: "connection",
  principals: ["session", "install"],
  params: Schema.Struct({}),
  result: TeamIntegrationPolicy,
  errors: ["auth.unauthenticated", "auth.forbidden"],
  docs: "Read the team's integration policy (allowed providers, GitHub repository scope).",
  cli: { path: "integration policy", visible: true },
  mcp: { expose: "opt_in", group: "integration" }
})

/** G8: the approval view reads the exact request an agent, automation or app asked to run. */
export const IntegrationApprovalGet = def({
  name: "integration.approval.get",
  owner: "cloud:ConnectionDO",
  class: "read",
  risk: "read",
  target: "connection",
  principals: ["session"],
  params: Schema.Struct({ request: Schema.String.check(isPattern(/^apr_[a-f0-9]{32}$/)) }),
  result: Schema.Struct({
    request: Schema.String,
    op: Schema.String,
    connection: Schema.String,
    target: Schema.String,
    summary: Schema.String,
    params: Schema.Unknown,
    digest: Schema.String,
    state: Schema.Literals(["pending", "done", "denied", "expired"]),
    created_at: Schema.Number,
    expires_at: Schema.Number
  }),
  errors: ["auth.unauthenticated", "auth.forbidden", "selector.not_found"],
  docs: "Read a provider op that waits for your approval (G8): the op, target, summary, full parameters and the digest the feed request shows. Parameters are deleted when the request ends. Only your own session reads it.",
  cli: { path: "integration approval", visible: true },
  mcp: { expose: "never", group: "integration" }
})

/**
 * G8, one call (cmux-next Cloud create): the person's own session approves a Cloud request it confirmed, by the request
 * instead of a feed item id. The Worker checks what the Mac checked in three calls (integration.approval.get: the op,
 * pending, exactly these params; feed.list: the open approve item of `team`'s Cloud owner for that request and digest),
 * answers that item allow once (feed.answer), and waits, bounded, for the approved run so the answer carries its reply
 * (the create's machine). Behind CLOUD_APPROVE_ONE_CALL (staging); off, `approval.one_call_off` and the caller uses feed.answer.
 */
export const IntegrationApprovalApprove = def({
  name: "integration.approval.approve",
  owner: "cloud:FeedDO",
  class: "mutation",
  risk: "mutate-own",
  target: "feed_item",
  principals: ["session"],
  params: Schema.Struct({
    request: Schema.String.check(isPattern(/^apr_[a-f0-9]{32}$/)),
    op: Schema.String,
    params: Schema.Unknown,
    team: TeamId
  }),
  result: Schema.Struct({
    request: Schema.String,
    /** `here`: this call answered it; `elsewhere`: the team's item was already closed (the phone, the dashboard). */
    answered: Schema.Literals(["here", "elsewhere"]),
    /** The approval's state after the bounded wait (`pending`, `running`, `done`, `denied`, `expired`), when read. */
    state: Schema.optionalKey(Schema.String),
    /** The approved run's own answer once it is done: `{ok, value}` or `{ok: false, error}`. */
    reply: Schema.optionalKey(Schema.Unknown)
  }),
  errors: [...mutationErrors, "selector.not_found", "approval.mismatch", "approval.one_call_off", "feed.closed"],
  docs: "Approve, allow once, a Cloud request your own session confirmed, by its request id: refused unless it holds exactly that op and params, pending, posted by that team's Cloud. Answers the approved run's reply when it ends within the wait.",
  cli: { path: "integration approve", visible: false },
  mcp: { expose: "never", group: "integration" }
})

export const IntegrationPolicySet = def({
  name: "integration.policy.set",
  owner: "cloud:ConnectionDO",
  class: "mutation",
  risk: "mutate-shared",
  target: "connection",
  principals: ["session"],
  params: PolicyFields,
  result: TeamIntegrationPolicy,
  errors: [...mutationErrors, "policy.locked"],
  docs: "Change the team's integration policy (team admins; refused while an SSO or MDM policy locks it).",
  cli: { path: "integration policy set", visible: true },
  mcp: { expose: "never", group: "integration" }
})
export type Connection = typeof Connection.Type

const Scopes = Schema.Array(Schema.String.check(Schema.isMinLength(1), Schema.isMaxLength(80))).check(Schema.isMaxLength(30))

/** The longest return link a connect carries through its signed state. */
export const CONNECT_RETURN_TO_MAX = 512
const RETURN_HEX = "[0-9a-f]{32}"
const RETURN_SESSION = "[A-Za-z0-9._-]{1,200}"
const RETURN_HINT = "(?:host|name|message)=[A-Za-z0-9._:%-]{1,128}"
/**
 * Where a connect started from a chat sends the person back after GitHub: a cmux object link to that chat, the
 * grammar of `plans/cmux-next/links.json` (`<scheme>://workspace|pane|tab/<prefix><32 hex>[?machine=]`,
 * `session/<id>[?machine=][#turn-<id>]`, `agent/<harness>/<session>[?host=&name=&message=]`). Schemes: `cmux`,
 * `cmux-nightly`, `cmux-rc`, `cmux-next` (cmux NEXT, installed beside cmux NIGHTLY), and `cmux-dev[-<tag>]`
 * (development builds; dropped on production). Nothing else:
 * no web origin, no other scheme, no other query key.
 *
 * One more form, `<scheme>://integration/complete` (#46018): the app that started the connect finishes it. The
 * provider's redirect page hands the provider's `code`, `installation_id` and this `state` to that link, and the app
 * sends `integration.complete` with its own sign-in, so the person needs no web session. The API still finishes only
 * a state signed for that same user and team.
 */
export const CONNECT_RETURN_TO = new RegExp(
  `^(?:cmux|cmux-nightly|cmux-rc|cmux-next|cmux-dev(?:-[a-z0-9-]{1,40})?)://(?:` +
    `(?:workspace/ws_|pane/pane_|tab/tab_)${RETURN_HEX}(?:\\?machine=machine_${RETURN_HEX})?` +
    `|session/${RETURN_SESSION}(?:\\?machine=machine_${RETURN_HEX})?(?:#turn-${RETURN_SESSION})?` +
    `|agent/[a-z0-9-]{1,64}/[A-Za-z0-9._:-]{1,256}(?:\\?${RETURN_HINT}(?:&${RETURN_HINT}){0,2})?` +
    `|integration/complete` +
    `)$`
)
/** Is `s` a return link a connect may carry (the dashboard checks it again before it redirects)? */
export const isConnectReturnTo = (s: unknown): s is string => typeof s === "string" && s.length <= CONNECT_RETURN_TO_MAX && CONNECT_RETURN_TO.test(s)
/** A development build's link (`cmux-dev`, `cmux-dev-<tag>`): never followed on production. */
export const isDevReturnTo = (s: string): boolean => s.startsWith("cmux-dev")
/**
 * Is `s` the app's own completion link (`<scheme>://integration/complete`)? It carries no chat and is never a page
 * to show: it only hands the redirect back to the app that holds the person's session, a development build's too.
 */
export const isIntegrationCompleteReturnTo = (s: string): boolean => isConnectReturnTo(s) && s.endsWith("://integration/complete")

export const IntegrationConnect = def({
  name: "integration.connect",
  owner: "cloud:ConnectionDO",
  class: "mutation",
  risk: "mutate-shared",
  target: "connection",
  principals: ["session"],
  params: Schema.Struct({
    provider: IntegrationProvider,
    scopes: Schema.optionalKey(Scopes),
    sharing: Schema.optionalKey(Schema.Literals(["private", "team"])),
    /** GitHub: the repository the person needs (OWNER/REPO). A connection that already covers it is reused. */
    repo: Schema.optionalKey(Schema.String.check(isPattern(/^(?!\.{1,2}\/)[A-Za-z0-9_.-]{1,100}\/(?!\.{1,2}$)[A-Za-z0-9_.-]{1,100}$/))),
    /** A cmux deep link to the chat that asked; the callback page opens it after linking (`CONNECT_RETURN_TO`). */
    return_to: Schema.optionalKey(Schema.String.check(Schema.isMaxLength(CONNECT_RETURN_TO_MAX), isPattern(CONNECT_RETURN_TO)))
  }),
  /**
   * `connected: true` (no `authorize_url`): a connection this person may use already covers `repo`; nothing to open.
   * Otherwise `authorize_url` is the one page to open: GitHub's authorize page when the App is installed on the
   * repository's owner (the completion answers `configure_url` if the person's link leaves `repo` out), else the
   * install page, preselecting the owner when known.
   */
  result: Schema.Struct({ connection: Connection, authorize_url: Schema.optionalKey(Schema.String), connected: Schema.optionalKey(Schema.Literal(true)) }),
  errors: [...mutationErrors, "integration.not_configured", "integration.limit", "policy.denied"],
  docs: "Start connecting a provider account: returns a pending connection and the provider URL a human opens to approve it, or connected when a connection already covers the GitHub repository asked for.",
  cli: { path: "integration connect", visible: true },
  mcp: { expose: "never", group: "integration" }
})

export const IntegrationComplete = def({
  name: "integration.complete",
  owner: "cloud:ConnectionDO",
  class: "mutation",
  risk: "mutate-shared",
  target: "connection",
  principals: ["session"],
  params: Schema.Struct({
    state: Schema.String.check(Schema.isMinLength(1), Schema.isMaxLength(4000)),
    code: Schema.optionalKey(Schema.String.check(Schema.isMinLength(1), Schema.isMaxLength(2000))),
    installation_id: Schema.optionalKey(Schema.String.check(isPattern(/^[0-9]{1,20}$/))),
    setup_action: Schema.optionalKey(Schema.String.check(Schema.isMaxLength(40))),
    /**
     * GitHub, staging and development only: a GitHub Actions OIDC token from an allowed workflow run, in place of
     * `code` (cmux-api integrations/github-actions-connect.ts). Production refuses it.
     */
    actions_oidc: Schema.optionalKey(Schema.String.check(Schema.isMinLength(1), Schema.isMaxLength(8000)))
  }),
  /**
   * From the verified state, never the redirect's query: `return_to`, the connect's return link; `configure_url`,
   * the installation's GitHub settings page when the person's link left the asked repository out (open it first).
   */
  result: Schema.Struct({ ...Connection.fields, return_to: Schema.optionalKey(Schema.String), configure_url: Schema.optionalKey(Schema.String) }),
  errors: [...mutationErrors, "integration.not_configured", "integration.state_invalid", "mutation.indeterminate"],
  docs: "Finish a connection from the provider's redirect (the signed-in user must be the one who started it).",
  cli: { path: "", visible: false },
  mcp: { expose: "never", group: "integration" }
})

export const IntegrationRevoke = def({
  name: "integration.revoke",
  owner: "cloud:ConnectionDO",
  class: "mutation",
  risk: "destructive",
  target: "connection",
  principals: ["session"],
  params: Schema.Struct({ connection: ConnectionId }),
  result: Connection,
  errors: [...mutationErrors, "selector.not_found"],
  docs: "Disconnect: deletes the stored provider credential at once and marks the connection revoked.",
  cli: { path: "integration revoke", visible: true },
  mcp: { expose: "never", group: "integration" }
})

export const IntegrationList = def({
  name: "integration.list",
  owner: "cloud:ConnectionDO",
  class: "read",
  risk: "read",
  target: "connection",
  principals: ["session", "install"],
  params: Schema.Struct({}),
  result: Schema.Struct({ connections: Schema.Array(Connection), providers: Schema.Array(Schema.Struct({ provider: IntegrationProvider, configured: Schema.Boolean })), revision: Schema.String }),
  errors: ["auth.unauthenticated", "auth.forbidden"],
  docs: "List the team's connections the caller may use (no secrets) and which providers this deployment can connect.",
  cli: { path: "integration list", visible: true },
  mcp: { expose: "default", group: "integration" }
})

const providerOp = <P extends Schema.Top>(name: string, risk: CloudOpDef["risk"], params: P, docs: string) =>
  def({
    name,
    owner: "cloud:ConnectionDO",
    class: "mutation",
    risk,
    target: "connection",
    principals: ["session", "install"],
    params,
    result: Schema.Unknown,
    errors: [...mutationErrors, "selector.not_found", "integration.unavailable", "provider.error", "mutation.indeterminate", "policy.denied"],
    docs,
    cli: { path: name.replace(/\./g, " "), visible: true },
    mcp: { expose: "default", group: name.split(".")[0]! }
  })

const Text = (max: number) => Schema.String.check(Schema.isMinLength(1), Schema.isMaxLength(max))

export const GitHubIssueComment = providerOp(
  "github.issue.comment",
  "send-external",
  Schema.Struct({ connection: ConnectionId, repo: Schema.String.check(isPattern(/^(?!\.{1,2}\/)[A-Za-z0-9_.-]{1,100}\/(?!\.{1,2}$)[A-Za-z0-9_.-]{1,100}$/)), issue: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 1e9 })), body: Text(65_000) }),
  "Comment on a GitHub issue or pull request as the cmux GitHub App installation."
)

export const LinearIssueCreate = providerOp(
  "linear.issue.create",
  "mutate-shared",
  Schema.Struct({ connection: ConnectionId, team_id: Text(100), title: Text(500), description: Schema.optionalKey(Schema.String.check(Schema.isMaxLength(100_000))) }),
  "Create a Linear issue in a Linear team as the cmux app."
)

export const SlackPostAsBot = providerOp(
  "slack.post_as_bot",
  "send-external",
  Schema.Struct({ connection: ConnectionId, channel: Schema.String.check(isPattern(/^[A-Z0-9]{2,30}$/)), text: Text(40_000) }),
  "Post a message to a Slack channel as the cmux bot."
)

export const LinearTeamsList = def({
  name: "linear.teams.list",
  owner: "cloud:ConnectionDO",
  class: "read",
  risk: "read",
  target: "connection",
  principals: ["session", "install"],
  params: Schema.Struct({ connection: ConnectionId }),
  result: Schema.Struct({ teams: Schema.Array(Schema.Struct({ id: Schema.String, key: Schema.String, name: Schema.String })) }),
  errors: ["auth.unauthenticated", "auth.forbidden", "selector.not_found", "integration.unavailable", "provider.error"],
  docs: "List the Linear teams this connection can reach (ids for linear.issue.create).",
  cli: { path: "linear teams", visible: true },
  mcp: { expose: "default", group: "linear" }
})

/** Provider reads: no idempotency key, no effect; answered by the gateway with the stored token. */
export const providerReadOpNames: ReadonlySet<string> = new Set([LinearTeamsList.name])

export const integrationOps = [
  IntegrationConnect,
  IntegrationComplete,
  IntegrationRevoke,
  IntegrationList,
  IntegrationPolicyGet,
  IntegrationApprovalGet,
  IntegrationApprovalApprove,
  IntegrationPolicySet,
  GitHubIssueComment,
  LinearIssueCreate,
  LinearTeamsList,
  SlackPostAsBot
] as const
export const providerOpNames: ReadonlySet<string> = new Set([GitHubIssueComment.name, LinearIssueCreate.name, SlackPostAsBot.name])

const internal = (name: string, params: Schema.Top, docs: string): CloudOpDef =>
  ({
    name,
    owner: "cloud:ConnectionDO",
    class: "mutation",
    risk: "mutate-own",
    target: "connection",
    principals: ["system"],
    params,
    result: Schema.Unknown,
    errors: [],
    docs,
    cli: { path: "", visible: false },
    mcp: { expose: "never", group: "internal" }
  }) as CloudOpDef

export const ConnectionActivateParams = Schema.Struct({
  connection: ConnectionId,
  account: Schema.Struct({ key: Schema.String, name: DisplayName, url: Schema.optionalKey(Schema.String) }),
  scopes_granted: Schema.Array(Schema.String),
  resources: Schema.optionalKey(ConnectionResources)
})

/**
 * An installation of the cmux GitHub App the person reaches on GitHub (their user-to-server token's
 * GET /user/installations) that no connection of theirs here links yet (cmux#66109): the ConnectionDO links it for
 * them, active and private, with what the Connect callback would record. `connection` is the id the ConnectionDO
 * sealed the credential under; `created_by` the person whose GitHub authorization proved access.
 */
export const ConnectionGithubDiscoveredParams = Schema.Struct({
  connection: ConnectionId,
  created_by: UserId,
  account: Schema.Struct({ key: Schema.String, name: DisplayName, url: Schema.optionalKey(Schema.String) }),
  scopes_granted: Schema.Array(Schema.String),
  resources: Schema.optionalKey(ConnectionResources)
})

export const PolicyApplyManagedParams = Schema.Struct({
  source: Schema.Literals(["sso", "mdm", "team_policy"]),
  policy: PolicyFields,
  /** Who or what applied it (for example an IdP connection id or an MDM profile id). */
  applied_by: Schema.String.check(Schema.isMinLength(1), Schema.isMaxLength(200))
})
/**
 * A GitHub App webhook changed what an installation grants (`installation.unsuspend`,
 * `installation.new_permissions_accepted`, `installation_repositories.removed` or `.added`): the permissions
 * now granted, repositories that left the installation (they leave the connection's recorded list), and
 * repositories the linking user added (they join it).
 * The connection's status stays as it is.
 */
export const ConnectionGithubSyncParams = Schema.Struct({
  connection: ConnectionId,
  scopes_granted: Schema.optionalKey(Schema.Array(Schema.String.check(Schema.isMaxLength(100)))),
  repos_removed: Schema.optionalKey(Schema.Array(Schema.String.check(Schema.isMaxLength(201)))),
  /** Repositories the linking user added to the installation (its `sender` is the recorded `linked_by_github_id`). */
  repos_added: Schema.optionalKey(Schema.Array(Schema.String.check(Schema.isMaxLength(201))))
})
export const ConnectionStatusParams = Schema.Struct({
  connection: ConnectionId,
  status: Schema.Literals(["active", "needs_reauth", "error"]),
  detail: Schema.optionalKey(Schema.String.check(Schema.isMaxLength(300)))
})

/**
 * POST /v1/integrations/github/token (gh-app-product contract, shared with the lane broker and
 * the cmux CLI): one repository and the permissions it needs; the API mints exactly that. The
 * route requires at least one permission (GitHub reads an empty map as all the installation has).
 */
export const GITHUB_TOKEN_PERMISSIONS = ["contents", "pull_requests", "issues", "workflows", "checks", "actions", "statuses", "metadata"] as const
const Access = Schema.Literals(["read", "write"])
export const GitHubTokenPermissions = Schema.Struct(Object.fromEntries(GITHUB_TOKEN_PERMISSIONS.map((k) => [k, Schema.optionalKey(Access)])) as { readonly [K in (typeof GITHUB_TOKEN_PERMISSIONS)[number]]: Schema.optionalKey<typeof Access> })
/** `owner/name` (no `.` or `..` path segments). */
export const GitHubRepoName = Schema.String.check(isPattern(/^(?!\.{1,2}\/)[A-Za-z0-9_.-]{1,100}\/(?!\.{1,2}$)[A-Za-z0-9_.-]{1,100}$/))
const Label = Schema.String.check(isPattern(/^[A-Za-z0-9._-]{1,64}$/))
/** `team` is required unless the caller is a vm install (then its machine's team); `label` is logged unverified. */
export const GitHubTokenRequest = Schema.Struct({
  team: Schema.optionalKey(TeamId),
  repo: GitHubRepoName,
  permissions: GitHubTokenPermissions,
  /** When selected in the repository picker, require this exact authorized connection. */
  connection: Schema.optionalKey(ConnectionId),
  label: Schema.optionalKey(Label),
})
/** POST /v1/integrations/github/machine-token: the machine-only connector path may set a short TTL. */
export const GitHubMachineTokenRequest = Schema.Struct({
  team: Schema.optionalKey(TeamId),
  repo: GitHubRepoName,
  permissions: GitHubTokenPermissions,
  connection: Schema.optionalKey(ConnectionId),
  label: Schema.optionalKey(Label),
  ttlSec: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThanOrEqualTo(60), Schema.isLessThanOrEqualTo(3600))),
})
/** A machine joined with `acpmux machine join` (cmux-platform's join registry). */
export const JoinedMachineId = Schema.String.check(isPattern(/^machine_[A-Za-z0-9_-]{1,120}$/)).annotate({
  identifier: "JoinedMachineId",
  description: "A machine joined to a team with acpmux machine join."
})
/**
 * `install` defaults to the caller's own (a session: its session tokens); another install needs a team admin. `machine`
 * (a team admin only, never with `install`): every token issued to that joined machine.
 */
export const GitHubTokenRevokeRequest = Schema.Struct({ team: Schema.optionalKey(TeamId), install: Schema.optionalKey(InstallId), machine: Schema.optionalKey(JoinedMachineId) })

/** One mint as the team's audit records it (never the token); principal_kind is session or the install kind. */
export const GitHubTokenMintedParams = Schema.Struct({
  at: Schema.Int,
  team: TeamId,
  principal_kind: Schema.Literals(["session", "vm", "daemon", "cli", "mac"]),
  user: UserId,
  install: Schema.optionalKey(InstallId),
  machine: Schema.optionalKey(Schema.String.check(Schema.isMaxLength(64))),
  label: Schema.optionalKey(Label),
  repo: GitHubRepoName,
  permissions: Schema.Record(Schema.String, Schema.String),
  token_id: Schema.String.check(isPattern(/^[0-9a-f]{16}$/)),
  expires_at: Schema.Int
})

/** Ops only the ConnectionDO submits for itself (after an external effect). Not exported to the catalog. */
export const connectionInternalOps: ReadonlyArray<CloudOpDef> = [
  internal("integration.github.token_minted", GitHubTokenMintedParams, "Internal: a GitHub installation token was minted for a caller (POST /v1/integrations/github/token); its audit record goes to TeamDO."),
  internal("connection.activate", ConnectionActivateParams, "Internal: the provider approved; the credential is stored."),
  internal("connection.status", ConnectionStatusParams, "Internal: a refresh, call or provider event changed the connection's health."),
  internal("connection.github.discovered", ConnectionGithubDiscoveredParams, "Internal: an installation of the cmux GitHub App the person reaches on GitHub, linked for them (cmux#66109)."),
  internal("connection.github.sync", ConnectionGithubSyncParams, "Internal: a GitHub App webhook changed the installation's permissions or repositories; the status stays."),
  internal(
    "connection.expire",
    // `at` is the alarm's wake instant (the owner's own clock reading; only the owner submits this op).
    Schema.Struct({ connection: ConnectionId, at: Schema.Int }),
    "Internal: a pending connection outlived PENDING_CONNECTION_TTL_MS."
  ),
  internal("connection.forget", Schema.Struct({ connection: ConnectionId, at: Schema.Int }), "Internal: drop an expired connection from owner state after EXPIRED_CONNECTION_RETENTION_MS."),
  internal("integration.policy.apply_managed", PolicyApplyManagedParams, "Internal: an SSO-provisioned or MDM-managed policy replaces and locks the team policy."),
  internal("integration.policy.release_managed", Schema.Struct({ requested_by: Schema.String.check(Schema.isMaxLength(200)) }), "Internal: a team admin released the SSO or MDM lock (TeamDO team.integration.release_lock); the values stay, unlocked."),
  internal("integration.policy.lock_acked", Schema.Struct({ version: Schema.Number.check(Schema.isInt(), Schema.isGreaterThanOrEqualTo(1)) }), "Internal: TeamDO recorded this lock change.")
]
