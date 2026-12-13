import type { OwnerFrame, Principal, RejectFrame, ResultFrame, SettledFrame } from "@cmux/ownership"
import {
  Authorization,
  BadRequest,
  challengeMessagePrefix,
  CloudApi,
  cloudOpByName,
  CurrentPrincipal,
  Forbidden,
  PolicyRefused,
  googleProviderOpNames,
  googleReadOpNames,
  isConnectReturnTo,
  isDevReturnTo,
  OwnerUnreachable,
  providerOpNames,
  providerReadOpNames,
  Unauthenticated,
  type Connection,
  type CurrentPrincipalShape,
  isIntegrationCompleteReturnTo,
} from "@cmux/protocol";
import { Effect, Layer, Redacted } from "effect"
import { HttpRouter, HttpServer, HttpServerRequest } from "effect/http"
import { HttpApiBuilder } from "effect/http-api"
import { mintAccessToken, publicJwks, authenticateOrUnreachable } from "./auth.ts";
import type { Env } from "./env.ts"
import { requestEnv } from "./request-env.ts"
import { withGitHubNext } from "./integrations/github-next.ts"
import { isDevSpace } from "./build-space.ts"
import type { DomainReply } from "./team-domain-external.ts"
import type { ExternalReply } from "./connection-do.ts"
import { automationHookPath, automationHookSecret } from "./ingress/automation-hook.ts"
import { codeRefOf } from "./code-check.ts"
import { chiefJobGate, isChiefJobCreate } from "./chief-job-gate.ts"
import type { CodeStorageError } from "./code-storage.ts"
import { isProvider, providers, scopesToRequest, ProviderError } from "./integrations/providers.ts";
import { integrationCallbackUrl, signState, verifyState, type ConnectState } from "./integrations/state.ts"
import { configureAfterLink, githubConnectUrl, type GithubConnectTarget } from "./integrations/github-connect.ts"
import type { ReadResult, SubmitResult } from "./owner-do.ts"
import type { RedeemResult } from "./user-do.ts"
import { vmEdgeMintCheck } from "./vm-edge-mint.ts"
import { pairApprove, pairPreview } from "./pair-routes.ts"
import { pairInvite } from "./pair-invite-routes.ts"
import { avatarGetRoute, avatarSetRoute, conversationMutate, conversationRead } from "./home-routes.ts"
import { linkVerifiedAddress } from "./home-requests.ts"
import { homeSearch, type SearchParams } from "./home-search.ts"
import { gateUnreachable, signInRules, ssoGate, versionRefusal, withAnySsoSession } from "./policy-gate.ts"
import { floorRefusal, noteClient } from "./client-census.ts"
import { platformCloud } from "./platform-cloud.ts"
import { forwardIntegrationPolicy, type PolicyFields } from "./integration-policy-forward.ts"
import { answerPrincipal, approvalRoute } from "./integrations/approval-route.ts"
import { approveInOneCall, liveApproveDeps, type ApproveOutcome, type ApproveParams } from "./integrations/approve-one-call.ts"
import { isMachineInstallKind, machineRefused } from "./machine-installs.ts"
import { listUserTeams, personalPrincipal, principalForOwner, selectTeam, TEAM_HEADER } from "./team-select.ts"

/**
 * How long /v1/auth/token may take before it answers a retryable owner.unreachable naming the step: inside the
 * app's 25 s limit (NEXT Nightly on production, 2026-11-14: a team-scoped mint ran past it). Tests shorten `ms`.
 */
export const TOKEN_MINT_DEADLINE_MS = 20_000
export const tokenMintDeadline = { ms: TOKEN_MINT_DEADLINE_MS }

/** DO RPC stubs erase union result types; the DO methods define them. */
const rpc = <T>(p: unknown) => p as Promise<T>
type ChallengeResult = { ok: true; nonce: string; expires_at: number } | { ok: false; message: string }

/** Machine installs (machine-installs.ts): a VM token reaches only its own machine's ops. */
const vmRefused = (p: Principal, op: string) => machineRefused(p.install_kind, op)

const toPrincipal = (p: CurrentPrincipalShape): Principal => ({
  kind: p.kind,
  identity: p.identity,
  user: p.user,
  team: p.team,
  ...(p.install ? { install: p.install } : {}),
  ...(p.grant ? { grant: p.grant } : {}),
  ...(p.agent ? { agent: p.agent } : {}),
  stack_user_id: p.stack_user_id,
  ...(p.email !== undefined ? { email: p.email } : {}),
  ...(p.email_verified !== undefined ? { email_verified: p.email_verified } : {}),
  ...(p.display_name ? { display_name: p.display_name } : {}),
  ...(p.sso_team ? { sso_team: p.sso_team } : {}),
  ...(p.install_kind ? { install_kind: p.install_kind } : {}),
  // The request's build space (build-space.ts), never a field the client sends: shared owners keep per-build rows apart by it.
  ...(isDevSpace(requestEnv().BUILD_SPACE) ? { build_space: requestEnv().BUILD_SPACE } : {})
})

const userStub = (user: string) => requestEnv().USER_DO.get(requestEnv().USER_DO.idFromName(user))

/** Shape every owner DO exposes over RPC (OwnerDO). */
interface OwnerStub {
  submit(entity: string, principal: Principal, frame: { t: "op"; op: string; params: unknown; idempotency_key: string; origin?: string; expected_revision?: string }): Promise<unknown>
  readOp(entity: string, principal: Principal, op: string, params: unknown): Promise<unknown>
}

/** Owner routing: UserDO by the user; TeamDO and the team owners by the principal's team (membership checked in team-select.ts). */
const ownerRoute = (owner: string, p: Principal): { stub: OwnerStub; entity: string; stream: string } => {
  switch (owner) {
    case "cloud:UserDO":
      return { stub: userStub(p.user!), entity: p.user!, stream: `user:${p.user}` }
    case "cloud:TeamDO":
      return { stub: requestEnv().TEAM_DO.get(requestEnv().TEAM_DO.idFromName(p.team!)), entity: p.team!, stream: `team:${p.team}` }
    case "cloud:SchedulerDO":
      return { stub: requestEnv().SCHEDULER_DO.get(requestEnv().SCHEDULER_DO.idFromName(p.team!)), entity: p.team!, stream: `scheduler:${p.team}` }
    case "cloud:FeedDO":
      return { stub: requestEnv().FEED_DO.get(requestEnv().FEED_DO.idFromName(p.user!)), entity: p.user!, stream: `feed:${p.user}` }
    case "cloud:UsageMeterDO":
      return { stub: requestEnv().USAGE_METER_DO.get(requestEnv().USAGE_METER_DO.idFromName(p.team!)), entity: p.team!, stream: `usage:${p.team}` }
    case "cloud:TeamVmDO":
      return { stub: requestEnv().TEAM_VM_DO.get(requestEnv().TEAM_VM_DO.idFromName(p.team!)), entity: p.team!, stream: `team_vm:${p.team}` }
    // Only integration.approval.get reaches CloudDO here: a Cloud approval's catalog owner is ConnectionDO, so the
    // forwarder keeps it local, and approvalRoute picks the team's CloudDO that posted it. Every cloud.* op answers
    // cloudNotHere before any route.
    case "cloud:CloudDO":
      return { stub: platformCloud(requestEnv().CLOUD_DO, p.team!) as unknown as OwnerStub, entity: p.team!, stream: `cloud:${p.team}` }
    case "cloud:ConnectionDO":
      return { stub: requestEnv().CONNECTION_DO.get(requestEnv().CONNECTION_DO.idFromName(p.team!)), entity: p.team!, stream: `connections:${p.team}` }
    default:
      throw new Error(`no route for owner ${owner}`)
  }
}

/** The stream a read answers from (Home conversations are keyed by params, inbox reads by the user). */
const readStream = (owner: string, op: string, p: Principal, params: unknown) =>
  op.startsWith("appkv.") ? `appkv:${p.user}` : op.startsWith("inbox.") ? `inbox:${p.user}` : op === "home.requests.list" ? `requests:${p.user}` : owner === "cloud:ConversationDO" ? `conv:${String((params as { conversation?: unknown } | null)?.conversation ?? "")}` : owner === "cloud:UserDO" ? `user:${p.user}` : ownerRoute(owner, p).stream

/**
 * NEXT Cloud's ops (owner cloud:CloudDO) are cmux-platform's: platformForward (platform-forward.ts) sends every one of
 * them on /v1/ops and /v1/read to the platform's own POST /v1/ops and /v1/read before this handler runs. One that
 * reaches here (no PLATFORM_SURFACES or no PLATFORM binding, the local env) answers a retryable owner.unreachable.
 */
const cloudNotHere = (owner: string) =>
  owner === "cloud:CloudDO" ? new OwnerUnreachable({ code: "owner.unreachable", message: "NEXT Cloud is served by cmux-platform", retryable: true }) : undefined

/**
 * What a call's exception was, as a short token the prod log reader prints (never the free-text message): a
 * Durable Object reset or overload, a lost connection, a missing binding, a deadline, a TypeError, or `error`.
 */
export const unreachableKind = (e: unknown): string => {
  const text = String(e)
  const flags = (typeof e === "object" && e !== null ? e : {}) as { overloaded?: unknown; retryable?: unknown }
  if (text.includes("no CLOUD_DO binding")) return "unbound"
  if (flags.overloaded === true) return "do_overloaded"
  if (/reset because its code was updated|Durable Object reset/i.test(text)) return "do_reset"
  if (/overloaded|too many requests queued/i.test(text)) return "do_overloaded"
  if (/network connection lost|connection (?:was )?(?:closed|reset)/i.test(text)) return "network_lost"
  if (/exceeded/i.test(text)) return "limit_exceeded"
  if (/timed? ?out|deadline/i.test(text)) return "timeout"
  if (e instanceof TypeError) return "type_error"
  return flags.retryable === true ? "do_retryable" : "error"
}

/**
 * The retryable owner.unreachable a call's exception becomes, logged with the call site (`step`) and the exception's
 * kind: cmux-api answered it with no log line at all, so a person's "Approve this machine in your cmux feed, then try
 * again. (owner.unreachable)" (2026-11-29) could not be traced to the call that threw.
 */
const unreachableAt = (step: string) => (e: unknown) => {
  console.error(JSON.stringify({ msg: "owner unreachable", step, type: unreachableKind(e) }))
  return new OwnerUnreachable({ code: "owner.unreachable", message: String(e), retryable: true })
}
const unreachable = unreachableAt("owner_call")

/** Principal for a given owner: TeamDO calls carry the grant classes UserDO resolved. */
const principalFor = (owner: string, p: Principal) =>
  owner === "cloud:UserDO"
    ? Effect.succeed(p)
    : Effect.tryPromise({ try: () => principalForOwner(requestEnv(), owner, p), catch: unreachableAt("principal_for") }).pipe(
        Effect.flatMap((q) => (q && !("refused" in q) ? Effect.succeed(q) : Effect.fail(new Forbidden({ code: "auth.forbidden", message: q?.refused ?? "install revoked or grant invalid" }))))
      )

const submitTo = (owner: string, principalIn: Principal, frame: { op: string; params: unknown; idempotency_key: string; origin?: string; expected_revision?: string }) =>
  Effect.flatMap(principalFor(owner, principalIn), (principal) => Effect.tryPromise({
    try: (): Promise<SubmitResult> => {
      const route = ownerRoute(owner, principal)
      return rpc<SubmitResult>(route.stub.submit(route.entity, principal, { t: "op" as const, ...frame }))
    },
    catch: unreachableAt("owner_submit")
  }))

const callbackUrl = () => integrationCallbackUrl(requestEnv())

/** integration.complete and provider ops: verified state (complete), then the ConnectionDO's external path. */
const externalOp = (principalIn: Principal, frameIn: { op: string; params: unknown; idempotency_key: string }) =>
  Effect.gen(function* () {
    let frame = frameIn
    let returnTo: string | undefined
    let verified: ConnectState | undefined
    const principal = yield* principalFor("cloud:ConnectionDO", principalIn)
    let extra: { redirect_uri?: string; state?: { conn: string; provider: string } } = {}
    if (frame.op === "integration.complete") {
      const token = (frame.params as { state?: unknown } | null)?.state
      const st = typeof token === "string" ? yield* Effect.promise(() => verifyState(requestEnv(), token)) : undefined
      // The state must name this user and team: a link from someone else cannot finish their connection under this session.
      if (!st || st.user !== principal.user || st.team !== principal.team) {
        return { ok: false, op: frame.op, error: { code: "integration.state_invalid", message: "the connection link expired or belongs to someone else", retryable: false }, transaction: "", idempotency_key: frame.idempotency_key, replayed: false, stream: `connections:${principal.team}`, sequence: 0 }
      }
      extra = { redirect_uri: callbackUrl(), state: { conn: st.conn, provider: st.provider } }
      // The OAuth authorize path (an installation that already covers the repo) brings back a code and no installation_id:
      // the installation comes from the signed state, and a redirect naming another one is refused.
      if (st.installation !== undefined) {
        const given = (frame.params as { installation_id?: unknown }).installation_id
        if (given !== undefined && given !== String(st.installation)) {
          return { ok: false, op: frame.op, error: { code: "integration.state_invalid", message: "the redirect names another GitHub installation than this connection attempt", retryable: false }, transaction: "", idempotency_key: frame.idempotency_key, replayed: false, stream: `connections:${principal.team}`, sequence: 0 }
        }
        frame = { ...frame, params: { ...(frame.params as Record<string, unknown>), installation_id: String(st.installation) } }
      }
      // The app's completion link is how this completion arrived (the app itself): nothing to return to.
      returnTo = st.return_to && !isIntegrationCompleteReturnTo(st.return_to) && !(requestEnv().ENVIRONMENT === "production" && isDevReturnTo(st.return_to)) ? st.return_to : undefined
      verified = st
    }
    const stub = requestEnv().CONNECTION_DO.get(requestEnv().CONNECTION_DO.idFromName(principal.team!))
    const reply = yield* Effect.tryPromise({ try: () => rpc<ExternalReply>(stub.external(principal.team!, principal, { ...frame, ...extra })), catch: unreachable })
    if (!reply.ok || !reply.value || typeof reply.value !== "object") return reply
    // On success only, from the verified state: the chat to return to, and the configure page when the person's
    // own link (their token, at completion) left the asked repository out of the installation.
    const linked = reply.value as Connection
    const configureUrl = configureAfterLink(linked.resources?.repos, verified?.repo, verified?.configure_url)
    return returnTo || configureUrl ? { ...reply, value: { ...linked, ...(returnTo ? { return_to: returnTo } : {}), ...(configureUrl ? { configure_url: configureUrl } : {}) } } : reply
  })

/**
 * integration.complete's refusal with the next step (github-next.ts): GitHub's completions only (a GitHub state, or one
 * that would not verify, whose step is to start again). An install request (`setup_action=request`) is pending approval.
 */
const withGitHubNextForComplete = <R extends { ok: boolean; error?: { code: string; message: string; details?: unknown } }>(reply: R, params: unknown): R => {
  const p = (params ?? {}) as { state?: unknown; setup_action?: unknown; installation_id?: unknown }
  const provider = typeof p.state === "string" ? stateProviderHint(p.state) : undefined
  if (provider !== undefined && provider !== "github") return reply
  return withGitHubNext(reply, p.setup_action === "request" && p.installation_id === undefined)
}

/** The `provider` claim of an unverified state JWT, only to pick the words of a refusal (the state is verified before any use). */
const stateProviderHint = (state: string): string | undefined => {
  try {
    const claims = JSON.parse(atob((state.split(".")[1] ?? "").replace(/-/g, "+").replace(/_/g, "/"))) as { provider?: unknown }
    return typeof claims.provider === "string" ? claims.provider : undefined
  } catch {
    return undefined
  }
}

/** integration.connect's optional repo and return link (the op's schema already checked their shape). */
const connectAsk = (params: unknown): { repo?: string; return_to?: string } => {
  const p = (params ?? {}) as { repo?: unknown; return_to?: unknown }
  return {
    ...(typeof p.repo === "string" ? { repo: p.repo } : {}),
    // cmux-dev links are for development builds: dropped on production, except the app's own completion link, which
    // shows nothing and only hands the redirect to the app holding the person's session (the state still binds it).
    ...(isConnectReturnTo(p.return_to) && !(requestEnv().ENVIRONMENT === "production" && isDevReturnTo(p.return_to) && !isIntegrationCompleteReturnTo(p.return_to)) ? { return_to: p.return_to } : {})
  }
}

/** Folds the requester frames (result|reject, request-settled) into one HTTP response. */
const toResponse = (op: string, frames: ReadonlyArray<OwnerFrame>) => {
  const reply = frames.find((f): f is ResultFrame | RejectFrame => f.t === "result" || f.t === "reject")!
  // A request refused before it reached an owner (Worker-side validation) has no settled frame.
  const settled = frames.find((f): f is SettledFrame => f.t === "request-settled")
  return {
    ok: reply.t === "result",
    op,
    ...(reply.t === "result" ? { value: reply.value, revision: reply.revision } : {}),
    ...(reply.t === "reject"
      ? { error: { code: reply.code, message: reply.message, retryable: reply.retryable, ...(reply.details === undefined ? {} : { details: reply.details }) } }
      : {}),
    transaction: reply.tx,
    idempotency_key: reply.idempotency_key,
    replayed: reply.replayed,
    stream: settled?.stream ?? "",
    sequence: settled?.sequence ?? 0
  }
}

const SystemLive = HttpApiBuilder.group(CloudApi, "system", (handlers) =>
  handlers
    .handle("health", () => Effect.succeed({ ok: true, environment: requestEnv().ENVIRONMENT, version: requestEnv().API_VERSION }))
    .handle("jwks", () => Effect.sync(() => publicJwks(requestEnv()) as { keys: Array<unknown> }))
)

const AuthLive = HttpApiBuilder.group(CloudApi, "auth", (handlers) =>
  handlers
    .handle("challenge", ({ payload }) =>
      Effect.gen(function* () {
        const r = yield* Effect.tryPromise({ try: () => rpc<ChallengeResult>(userStub(payload.user).challenge(payload.user, payload.install, payload.team)), catch: () => new Forbidden({ code: "auth.forbidden", message: "challenge failed" }) })
        if (!r.ok) return yield* new Forbidden({ code: "auth.forbidden", message: r.message })
        return { install: payload.install, nonce: r.nonce, expires_at: r.expires_at, message_prefix: challengeMessagePrefix(requestEnv().ENVIRONMENT, payload.install, payload.team) }
      })
    )
    .handle("token", ({ payload }) =>
      Effect.gen(function* () {
        const request = yield* HttpServerRequest.HttpServerRequest
        // The step running now, named in the deadline's answer.
        let step = "verifying the install and its team membership"
        const checked = yield* Effect.gen(function* () {
          const r = yield* Effect.tryPromise({
            try: () => rpc<RedeemResult>(userStub(payload.user).redeem(payload.user, payload.install, payload.nonce, payload.signature, payload.agent)),
            catch: () => new Forbidden({ code: "auth.forbidden", message: "token mint failed" })
          })
          if (!r.ok && r.code === "owner.unreachable") return yield* new OwnerUnreachable({ code: "owner.unreachable", message: r.message, retryable: true })
          if (!r.ok) return yield* new Forbidden({ code: "auth.forbidden", message: r.message })
          // Team policy (P17-4): SSO (own team and the email domain's team), updates.minimumVersion against x-cmux-client-version.
          step = "reading the team's sign-in rules"
          const rules = yield* Effect.tryPromise({ try: () => signInRules(requestEnv(), r.team, r.user), catch: gateUnreachable })
          const minted = { identity: r.install, kind: "install" as const, user: r.user, team: r.team, ...(r.sso_team ? { sso_team: r.sso_team } : {}), ...(r.email_domain ? { email_domain: r.email_domain } : {}) }
          step = "checking the SSO policy"
          const gate = yield* Effect.tryPromise({ try: () => ssoGate(requestEnv(), minted), catch: gateUnreachable })
          return { r, rules, gate }
        }).pipe(
          Effect.timeoutOrElse({
            duration: tokenMintDeadline.ms,
            orElse: () => {
              console.error(JSON.stringify({ msg: "token mint past its deadline", step, ms: tokenMintDeadline.ms }))
              return Effect.fail(new OwnerUnreachable({ code: "owner.unreachable", message: `token mint did not finish in time (${step}); retry`, retryable: true }))
            }
          })
        )
        const { r, rules, gate } = checked
        const clientVersion = request.headers["x-cmux-client-version"] ?? null
        const refusedMint = gate.refusal ?? versionRefusal(clientVersion, rules) ?? floorRefusal(requestEnv(), clientVersion)
        noteClient(requestEnv(), "mint", null, clientVersion, refusedMint?.code === "client.too_old")
        if (refusedMint) return yield* new PolicyRefused(refusedMint)
        const { token, expires_at } = yield* Effect.promise(() => mintAccessToken(requestEnv(), r))
        // T17: a machine that signs in through its platform edge never mints with its own (copyable) install key.
        const edge = yield* Effect.promise(() => vmEdgeMintCheck(requestEnv(), requestEnv().CLOUD_API_ORIGIN ?? "https://platform", r, token))
        if (edge.refused) return yield* new Forbidden({ code: "auth.forbidden", message: edge.message })
        return { access_token: token, token_type: "Bearer" as const, expires_at, user: r.user, team: r.team, install: r.install, grant: r.grant }
      })
    )
)

const OpsLive = HttpApiBuilder.group(CloudApi, "ops", (handlers) =>
  handlers
    .handle("mutate", ({ payload }) =>
      Effect.gen(function* () {
        const shape = yield* CurrentPrincipal
        // G8: a cross-team approval answer carries that team's SSO session (approval-route.ts answerPrincipal).
        const principal = yield* Effect.tryPromise({ try: () => answerPrincipal(requestEnv(), toPrincipal(shape), payload.op, payload.params), catch: unreachableAt("answer_principal") })
        if (vmRefused(principal, payload.op)) return yield* new Forbidden({ code: "auth.forbidden", message: "a machine install may call only its own machine's ops" })
        const def = cloudOpByName.get(payload.op)
        if (!def || def.class !== "mutation") return yield* new BadRequest({ code: "validation.invalid", message: `unknown mutation ${payload.op}` })
        const notLive = cloudNotHere(def.owner)
        if (notLive) return yield* notLive
        if (!payload.idempotency_key) return yield* new BadRequest({ code: "validation.invalid", message: "mutations require idempotency_key" })
        const frame = {
          op: payload.op,
          params: payload.params ?? {},
          idempotency_key: payload.idempotency_key,
          origin: payload.origin ?? "cli",
          ...(payload.expected_revision ? { expected_revision: payload.expected_revision } : {})
        }
        // G8 in one call (approve-one-call.ts): the checks, the feed answer and the approved run's reply; staging flag.
        if (payload.op === "integration.approval.approve") {
          const reply = (r: ApproveOutcome) => ({ ok: r.ok, op: payload.op, ...(r.ok ? { value: r.value } : { error: { code: r.code, message: r.message, retryable: r.retryable, ...(r.details === undefined ? {} : { details: r.details }) } }), transaction: "", idempotency_key: frame.idempotency_key, replayed: false, stream: `feed:${principal.user ?? ""}`, sequence: 0 })
          if (requestEnv().CLOUD_APPROVE_ONE_CALL !== "1") return reply({ ok: false, code: "approval.one_call_off", message: "answer through feed.answer on this deployment", retryable: false })
          const resolved = yield* principalFor("cloud:ConnectionDO", principal)
          const p = (payload.params ?? {}) as ApproveParams
          return reply(yield* Effect.tryPromise({ try: () => approveInOneCall(liveApproveDeps(requestEnv(), resolved), principal, p, frame.idempotency_key), catch: unreachableAt("approve_one_call") }))
        }
        if (payload.op === "participant.avatar.set") return yield* Effect.tryPromise({ try: () => avatarSetRoute(requestEnv(), principal, frame), catch: unreachable }) // Participant avatars (home-avatar-routes.ts).
        // Integration ops with external effects run in the ConnectionDO's own ledger (connection-do.ts).
        if (payload.op === "integration.complete") return withGitHubNextForComplete(yield* externalOp(principal, frame), payload.params)
        if (providerOpNames.has(payload.op) || googleProviderOpNames.has(payload.op)) return yield* externalOp(principal, frame)
        // DNS checks and the domain's DomainDO run in TeamDO, outside its reducer (team-domain-external.ts).
        if (payload.op === "server.network.confirm") {
          const p = yield* principalFor("cloud:TeamDO", principal)
          return yield* Effect.tryPromise({ try: () => rpc<DomainReply>(requestEnv().TEAM_DO.get(requestEnv().TEAM_DO.idFromName(p.team!)).serverNetworkConfirm(p.team!, p, frame)), catch: unreachable })
        }
        if (payload.op === "host.network.bind") {
          const p = yield* principalFor("cloud:TeamDO", principal)
          return yield* Effect.tryPromise({ try: () => rpc<DomainReply>(requestEnv().TEAM_DO.get(requestEnv().TEAM_DO.idFromName(p.team!)).hostNetworkBind(p.team!, p, frame)), catch: unreachable })
        }
        if (payload.op === "domain.verify" || payload.op === "domain.release") {
          const p = yield* principalFor("cloud:TeamDO", principal)
          return yield* Effect.tryPromise({ try: () => rpc<DomainReply>(requestEnv().TEAM_DO.get(requestEnv().TEAM_DO.idFromName(p.team!)).domainOp(p.team!, p, frame)), catch: unreachable })
        }
        // The client secret travels only in this request, never in an op's params, event or ledger.
        if (payload.op === "sso.connection.set_secret" || payload.op === "sso.connection.activate") {
          const p = yield* principalFor("cloud:TeamDO", principal)
          return yield* Effect.tryPromise({ try: () => rpc<DomainReply>(requestEnv().TEAM_DO.get(requestEnv().TEAM_DO.idFromName(p.team!)).ssoOp(p.team!, p, frame)), catch: unreachable })
        }
        // Per-automation secrets (automation-secrets.ts): the value travels only in this request, sealed in SchedulerDO.
        if (payload.op === "automation.secret.set" || payload.op === "automation.secret.remove") {
          const p = yield* principalFor("cloud:SchedulerDO", principal)
          return yield* Effect.tryPromise({ try: () => rpc<DomainReply>(requestEnv().SCHEDULER_DO.get(requestEnv().SCHEDULER_DO.idFromName(p.team!)).secretOp(p.team!, p, frame)), catch: unreachable })
        }
        // Team shared agent keys (team-agent-keys.ts): the key travels only in this request, sealed in TeamDO.
        if (payload.op === "team.agent_key.set" || payload.op === "team.agent_key.remove") {
          const p = yield* principalFor("cloud:TeamDO", principal)
          return yield* Effect.tryPromise({ try: () => rpc<DomainReply>(requestEnv().TEAM_DO.get(requestEnv().TEAM_DO.idFromName(p.team!)).agentKeyOp(p.team!, p, frame)), catch: unreachable })
        }
        // Team sandbox provider keys (team-provider-keys.ts): the key travels only in this request, sealed in TeamDO.
        if (payload.op === "team.provider_key.set" || payload.op === "team.provider_key.remove" || payload.op === "team.provider_key.test") {
          const p = yield* principalFor("cloud:TeamDO", principal)
          return yield* Effect.tryPromise({ try: () => rpc<DomainReply>(requestEnv().TEAM_DO.get(requestEnv().TEAM_DO.idFromName(p.team!)).providerKeyOp(p.team!, p, frame)), catch: unreachable })
        }
        // The members policy for model connections (team-models-policy.ts): a TeamDO side table, outside the reducer like the agent keys.
        if (payload.op === "team.models_policy.set") {
          const p = yield* principalFor("cloud:TeamDO", principal)
          return yield* Effect.tryPromise({ try: () => rpc<DomainReply>(requestEnv().TEAM_DO.get(requestEnv().TEAM_DO.idFromName(p.team!)).modelsPolicyOp(p.team!, p, frame)), catch: unreachable })
        }
        // TeamDO, outside its reducer: the SSH CA (team-ssh-ca.ts; keys never enter params), a tainted team VM's owner actions (cx-q4f3), member removal via Stack (cx-3bi.4).
        if (["team_vm.ssh_cert", "team_vm.ssh_cert.challenge", "team_vm.ssh_cert.revoke", "team_vm.ssh_ca.rotate", "team_vm.taint.accept", "team_vm.rebuild", "team_vm.retired.delete", "team_vm.retired.export", "team.members.remove"].includes(payload.op)) {
          const p = yield* principalFor("cloud:TeamDO", principal)
          const stub = requestEnv().TEAM_DO.get(requestEnv().TEAM_DO.idFromName(p.team!))
          return yield* Effect.tryPromise({ try: () => rpc<DomainReply>(payload.op.startsWith("team_vm.ssh_") ? stub.sshOp(p.team!, p, frame) : payload.op === "team.members.remove" ? stub.memberAdminOp(p.team!, p, frame) : stub.vmAdminOp(p.team!, p, frame)), catch: unreachable })
        }
        // install.register and server pairing bind the new install to the SSO team whose sign-in created this session (P17-4). The
        // Stack session id only finds that team; owners never receive it (their ledgers record the principal).
        let submitter = principal
        // Always asked fresh here (never the gate's cached answer): the new install keeps sso_team for good (cx-44j.51).
        if ((payload.op === "install.register" || payload.op === "server.pair.approve") && shape.stack_session) {
          const stackSession = shape.stack_session
          const { sso_team: _cached, ...bare } = principal
          const found = yield* Effect.tryPromise({ try: () => withAnySsoSession(requestEnv(), { ...bare, stack_session: stackSession }), catch: gateUnreachable })
          submitter = found.sso_team ? { ...bare, sso_team: found.sso_team } : bare
        }
        // Invite-code pairing: a person's invite for a new machine to type (pair-invite-routes.ts).
        if (payload.op === "server.pair.invite") return yield* Effect.tryPromise({ try: () => pairInvite(requestEnv(), principal, frame), catch: unreachable })
        // cmux server pairing: several owners in order (UserDO install, TeamDO host, PairingDO), each keyed by the code.
        if (payload.op === "server.pair.approve") {
          // Authorization already verified this exact request's Stack session. It is never an op param,
          // owner command or durable field; only the Native API receives it for the requested approval.
          const header = (yield* HttpServerRequest.HttpServerRequest).headers.authorization
          const session = typeof header === "string" ? /^Bearer\s+(\S+)$/i.exec(header)?.[1] : undefined
          return yield* Effect.tryPromise({
            try: () => pairApprove(requestEnv(), submitter, frame, (owner, p, f) => Effect.runPromise(submitTo(owner, p, f)), { session }),
            catch: unreachable
          })
        }
        if (payload.op === "integration.connect") {
          const cp = payload.params as { provider?: string; scopes?: unknown } | null
          const provider = cp?.provider
          const impl = isProvider(provider) ? providers[provider] : undefined
          if (impl && (!requestEnv().INTEGRATIONS_KEK || !requestEnv().DASHBOARD_ORIGIN || !impl.configured(requestEnv()))) {
            return { ok: false, op: payload.op, error: { code: "integration.not_configured", message: `${provider} is not configured on this deployment`, retryable: false }, transaction: "", idempotency_key: frame.idempotency_key, replayed: false, stream: `connections:${principal.team}`, sequence: 0 }
          }
          // A provider may refuse scopes this deployment must not ask for (restricted Gmail scopes before CASA).
          const refused = impl?.refuseScopes?.(requestEnv(), scopesToRequest(requestEnv(), impl, Array.isArray(cp?.scopes) ? (cp.scopes as Array<string>) : []))
          if (refused) {
            return { ok: false, op: payload.op, error: { code: "validation.invalid", message: refused, retryable: false }, transaction: "", idempotency_key: frame.idempotency_key, replayed: false, stream: `connections:${principal.team}`, sequence: 0 }
          }
        }
        // A person's Cloud Chief job (cmux automation --target cloud, the Automations page): the free plan's cap first.
        if (def.owner === "cloud:SchedulerDO" && isChiefJobCreate(payload.op, frame.params, principal)) {
          const p = yield* principalFor(def.owner, principal)
          const stub = requestEnv().SCHEDULER_DO.get(requestEnv().SCHEDULER_DO.idFromName(p.team!))
          // A retried create (decided key) replays from the ledger; it is not a new job.
          const refusal = yield* Effect.tryPromise({
            try: async () => ((await rpc<boolean>(stub.isReplay(p.team!, p, { t: "op", ...frame }))) ? undefined : chiefJobGate(requestEnv(), p, (cursor) => rpc<ReadResult>(stub.readOp(p.team!, p, "automation.list", { limit: 100, ...(cursor ? { cursor } : {}) })))),
            catch: unreachable
          })
          if (refusal) {
            return { ok: false, op: payload.op, error: { code: refusal.code, message: refusal.message, retryable: false, details: refusal.details }, transaction: "", idempotency_key: frame.idempotency_key, replayed: false, stream: `scheduler:${p.team}`, sequence: 0 }
          }
        }
        // Ops that pin automation code: the SchedulerDO checks the commit and its bundle in the team's repository first.
        if (def.owner === "cloud:SchedulerDO" && codeRefOf(payload.op, frame.params)) {
          const p = yield* principalFor(def.owner, principal)
          const stub = requestEnv().SCHEDULER_DO.get(requestEnv().SCHEDULER_DO.idFromName(p.team!))
          const r = yield* Effect.tryPromise({ try: () => rpc<SubmitResult | { refusal: CodeStorageError }>(stub.submitCode(p.team!, p, { t: "op", ...frame })), catch: unreachable })
          if ("refusal" in r) {
            return { ok: false, op: payload.op, error: { code: r.refusal.code, message: r.refusal.message, retryable: r.refusal.retryable }, transaction: "", idempotency_key: frame.idempotency_key, replayed: false, stream: `scheduler:${p.team}`, sequence: 0 }
          }
          return toResponse(payload.op, r.frames)
        }
        // The team journal: a durable append in TeamVmDO's side tables, outside the op ledger (the range is its own key).
        if (payload.op === "team_vm.journal.append") {
          const p = yield* principalFor(def.owner, principal)
          const stub = requestEnv().TEAM_VM_DO.get(requestEnv().TEAM_VM_DO.idFromName(p.team!))
          const r = yield* Effect.tryPromise({ try: () => rpc<SubmitResult>(stub.journalAppend(p.team!, p, { t: "op", ...frame })), catch: unreachable })
          return toResponse(payload.op, r.frames)
        }
        // The team VM: commit the lease, then the DO runs the provider calls and answers with their outcome.
        if (payload.op === "team_vm.ensure_awake") {
          const p = yield* principalFor(def.owner, principal)
          const stub = requestEnv().TEAM_VM_DO.get(requestEnv().TEAM_VM_DO.idFromName(p.team!))
          const r = yield* Effect.tryPromise({ try: () => rpc<SubmitResult>(stub.ensureAwake(p.team!, p, { t: "op", ...frame })), catch: unreachable })
          return toResponse(payload.op, r.frames)
        }
        // Home: conversations are keyed by the op's params, inbox ops run on UserDO's second stream (home-routes.ts).
        // F3 / P17-6: the old integration policy op is an alias of team.policy.update (TeamPolicy is the single writer).
        if (payload.op === "integration.policy.set") {
          const p = yield* principalFor("cloud:TeamDO", principal)
          const team = requestEnv().TEAM_DO.get(requestEnv().TEAM_DO.idFromName(p.team!))
          const connections = requestEnv().CONNECTION_DO.get(requestEnv().CONNECTION_DO.idFromName(p.team!))
          const res = yield* Effect.tryPromise({ try: () => forwardIntegrationPolicy(team, connections, p.team!, p, (payload.params ?? {}) as PolicyFields, frame.idempotency_key), catch: unreachable })
          return toResponse(payload.op, res.frames as unknown as ReadonlyArray<OwnerFrame>)
        }
        // agents.allowedClasses (P17-4): a chief is the "mux" class.
        if (payload.op === "chief.create" || payload.op === "channel.create") {
          const rules = yield* Effect.tryPromise({ try: () => signInRules(requestEnv(), principal.team!, principal.user!), catch: gateUnreachable })
          if (!rules.allowed_classes.includes("mux")) return yield* new PolicyRefused({ code: "policy.denied", message: "your team does not allow chiefs (agents.allowedClasses)" })
        }
        // A chief's MuxDO is keyed by its agent id; the principal carries install_kind (withGrantClasses).
        if (def.owner === "cloud:MuxDO") {
          const p = yield* principalFor(def.owner, principal)
          const agent = (payload.params as { agent?: unknown } | null)?.agent
          if (typeof agent !== "string") return yield* new BadRequest({ code: "validation.invalid", message: `${payload.op} needs an agent` })
          const stub = requestEnv().MUX_DO.get(requestEnv().MUX_DO.idFromName(agent))
          const mux = yield* Effect.tryPromise({ try: () => rpc<SubmitResult>(stub.submit(agent, p, { t: "op", ...frame })), catch: unreachable })
          return toResponse(payload.op, mux.frames)
        }
        // Synced app storage (storage:synced) runs on UserDO's `appkv:` stream (user-appkv.ts).
        if (payload.op.startsWith("appkv.")) {
          const p = yield* principalFor(def.owner, principal)
          const r = yield* Effect.tryPromise({ try: () => rpc<SubmitResult>(userStub(p.user!).submitAppKv(p.user!, p, { t: "op", ...frame })), catch: unreachable })
          return toResponse(payload.op, r.frames)
        }
        if (def.owner === "cloud:ConversationDO" || payload.op.startsWith("inbox.")) {
          const p = yield* principalFor(def.owner, principal)
          const home = yield* Effect.tryPromise({
            try: (): Promise<SubmitResult> =>
              def.owner === "cloud:ConversationDO"
                ? conversationMutate(requestEnv(), p, { t: "op", ...frame })
                : rpc<SubmitResult>(userStub(p.user!).submitInbox(p.user!, p, { t: "op", ...frame })),
            catch: unreachable
          })
          return toResponse(payload.op, home.frames)
        }
        const { frames } = yield* submitTo(def.owner, payload.op === "user.ensure" ? personalPrincipal(submitter) : submitter, frame)
        const response = toResponse(payload.op, frames)
        if (payload.op === "integration.connect" && !response.ok && (payload.params as { provider?: unknown } | null)?.provider === "github") return withGitHubNext(response)
        if (payload.op === "integration.connect" && response.ok) {
          const c = response.value as Connection
          const impl = providers[c.provider]
          const asked = connectAsk(payload.params)
          const connections = () => requestEnv().CONNECTION_DO.get(requestEnv().CONNECTION_DO.idFromName(c.owner))
          // An installation that has not accepted the App's updated permissions: Connect opens its page, where an
          // owner accepts them (GitHub's "Review request"), never the install or authorize page.
          const accept = c.provider === "github" && (c.status === "active" || !asked.repo)
            ? yield* Effect.promise(() => rpc<string | null>(connections().githubConnectAccept(c.owner, principal, asked.repo)).catch(() => null))
            : null
          if (accept) return { ...response, value: { connection: c, authorize_url: accept, permissions_pending: true as const } }
          // Reuse before asking: the owner answered an active connection that already covers the repository.
          if (asked.repo && c.status === "active") return { ...response, value: { connection: c, connected: true as const } }
          const target = asked.repo && c.provider === "github"
            ? yield* Effect.tryPromise({ try: () => rpc<GithubConnectTarget>(requestEnv().CONNECTION_DO.get(requestEnv().CONNECTION_DO.idFromName(c.owner)).githubConnectTarget(c.owner, principal, asked.repo!)), catch: unreachable })
            : undefined
          const state = yield* Effect.promise(() => signState(requestEnv(), { conn: c.id, team: c.owner, user: c.created_by, provider: c.provider, ...(asked.return_to ? { return_to: asked.return_to } : {}), ...(target?.kind === "installed" ? { installation: target.installation, repo: asked.repo!, configure_url: target.configure_url } : {}) }))
          const scopes = scopesToRequest(requestEnv(), impl, c.scopes_requested)
          // GitHub's install URL names the App's slug as GitHub answers it now (providers.ts githubAppSlug), so it is async.
          const authorizeUrl = yield* Effect.promise(() => Promise.resolve(target ? githubConnectUrl(requestEnv(), target, state, callbackUrl()) : impl.authorizeUrl(requestEnv(), state, scopes, callbackUrl(), c.id)).catch((e: unknown) => e instanceof ProviderError ? e : Promise.reject(e)))
          if (authorizeUrl instanceof ProviderError) return { ok: false, op: payload.op, error: { code: authorizeUrl.code, message: authorizeUrl.message, retryable: true }, transaction: "", idempotency_key: frame.idempotency_key, replayed: false, stream: `connections:${principal.team}`, sequence: 0 }
          return { ...response, value: { connection: c, authorize_url: authorizeUrl } }
        }
        // A revoked server also loses its install key: TeamDO pushes the revocation to the owner's UserDO now and retries until it lands.
        if ((payload.op === "server.revoke" || payload.op === "host.remove") && response.ok && typeof (response.value as { install?: unknown }).install === "string") {
          const v = response.value as { host: string; install: string }
          const team = principal.team!
          const flushed = yield* Effect.tryPromise({ try: () => rpc<{ revoked: Array<string> }>(requestEnv().TEAM_DO.get(requestEnv().TEAM_DO.idFromName(team)).flushServerRevocations(team)), catch: unreachable })
          // Its pairing code and invite are spent by TeamDO after the commit (flushPairingSpends); wait for it here too.
          yield* Effect.tryPromise({ try: () => rpc<void>(requestEnv().TEAM_DO.get(requestEnv().TEAM_DO.idFromName(team)).flushPairingSpends(team)), catch: unreachable })
          return { ...response, value: payload.op === "server.revoke" ? { host: v.host, install_revoked: flushed.revoked.includes(v.install) } : { host: v.host } }
        }
        // The personal team exists once the user exists (a team of one, identity spec section 2).
        if (payload.op === "user.ensure" && response.ok) {
          // Keyed by the user.ensure transaction: a retry of that request replays, a new ensure re-applies.
          const team = yield* submitTo("cloud:TeamDO", personalPrincipal(principal), {
            op: "team.ensure_personal",
            params: {},
            idempotency_key: `ensure-personal:${response.transaction}`,
            origin: "cli"
          })
          const teamReply = toResponse("team.ensure_personal", team.frames)
          if (!teamReply.ok) return yield* new OwnerUnreachable({ code: "owner.unreachable", message: `personal team: ${teamReply.error?.message}`, retryable: true })
          // The verified email now reaches this account (dm.open by email, message requests); best effort.
          yield* Effect.promise(() => linkVerifiedAddress(requestEnv(), principal))
        }
        return response
      })
    )
    .handle("read", ({ payload }) =>
      Effect.gen(function* () {
        const shape = yield* CurrentPrincipal, principal = toPrincipal(shape)
        if (vmRefused(principal, payload.op)) return yield* new Forbidden({ code: "auth.forbidden", message: "a machine install may call only its own machine's ops" })
        const def = cloudOpByName.get(payload.op)
        if (!def || def.class !== "read") return yield* new BadRequest({ code: "validation.invalid", message: `unknown read ${payload.op}` })
        const notLive = cloudNotHere(def.owner)
        if (notLive) return yield* notLive
        // Reads honor the op's principal kinds too (automation.webhook.get is session-only: its secret starts runs).
        if (!def.principals.includes(principal.kind === "session" ? "session" : "install")) return yield* new Forbidden({ code: "auth.forbidden", message: `${payload.op} is not allowed for ${principal.kind} principals` })
        if (payload.op === "server.pair.preview") {
          const r = yield* Effect.tryPromise({ try: () => pairPreview(requestEnv(), principal, payload.params), catch: unreachable })
          if (!r.ok && r.code === "auth.forbidden") return yield* new Forbidden({ code: "auth.forbidden", message: r.message })
          if (!r.ok) return yield* new BadRequest({ code: r.code === "selector.not_found" ? "selector.not_found" : "validation.invalid", message: r.message })
          return { op: payload.op, value: r.value, stream: "pairing", revision: "0" }
        }
        const resolved = yield* principalFor(def.owner, principal)
        const avatar = payload.op === "participant.avatar.get" ? yield* Effect.tryPromise({ try: () => avatarGetRoute(requestEnv(), resolved, payload.params), catch: unreachable }) : undefined
        if (avatar) return "invalid" in avatar ? yield* new BadRequest({ code: "validation.invalid", message: avatar.invalid }) : "hidden" in avatar ? yield* new BadRequest({ code: "selector.not_found", message: "no such participant picture" }) : { op: payload.op, value: avatar.value, stream: "avatars", revision: "0" }
        // G8: an approval is read from the team and owner (ConnectionDO, or CloudDO for Cloud) that posted it, for its members (approval-route.ts).
        const { reader, owner } = payload.op === "integration.approval.get" ? yield* Effect.tryPromise({ try: () => approvalRoute(requestEnv(), resolved, payload.params), catch: unreachableAt("approval_route") }) : { reader: resolved, owner: def.owner }
        // Home search reads the PlanetScale projection through the read-only Hyperdrive (home-search.ts).
        if (payload.op === "home.search") {
          const r = yield* Effect.tryPromise({ try: () => homeSearch(requestEnv(), reader, (payload.params ?? {}) as SearchParams), catch: unreachable })
          if (!r.ok && r.code === "auth.forbidden") return yield* new Forbidden({ code: "auth.forbidden", message: r.message })
          if (!r.ok && r.code === "search.unavailable") return yield* new OwnerUnreachable({ code: "owner.unreachable", message: r.message, retryable: true })
          if (!r.ok) return yield* new BadRequest({ code: "validation.invalid", message: r.message })
          return { op: payload.op, value: r.value, stream: `search:${reader.user}`, revision: "0" }
        }
        if (providerReadOpNames.has(payload.op) || googleReadOpNames.has(payload.op)) {
          const stub = requestEnv().CONNECTION_DO.get(requestEnv().CONNECTION_DO.idFromName(reader.team!))
          const pr = yield* Effect.tryPromise({
            try: () => rpc<{ ok: true; value: unknown } | { ok: false; code: string; message: string }>(stub.providerRead(reader.team!, reader, payload.op, payload.params)),
            catch: unreachable
          })
          if (!pr.ok) {
            if (pr.code === "auth.forbidden") return yield* new Forbidden({ code: "auth.forbidden", message: pr.message })
            return yield* new BadRequest({ code: pr.code === "selector.not_found" ? "selector.not_found" : "validation.invalid", message: `${pr.code}: ${pr.message}` })
          }
          return { op: payload.op, value: pr.value, stream: `connections:${reader.team}`, revision: "0" }
        }
        const r = yield* Effect.tryPromise({
          try: (): Promise<ReadResult> => {
            if (def.owner === "cloud:ConversationDO") return conversationRead(requestEnv(), reader, payload.op, payload.params) as Promise<ReadResult>
            if (payload.op.startsWith("appkv.")) return rpc<ReadResult>(userStub(reader.user!).readAppKv(reader.user!, reader, payload.op, (payload.params ?? {}) as Record<string, unknown>))
            if (payload.op.startsWith("inbox.")) return rpc<ReadResult>(userStub(reader.user!).readInbox(reader.user!, reader, payload.op, (payload.params ?? {}) as Record<string, unknown>))
            if (payload.op === "user.teams.list") return listUserTeams(requestEnv(), shape.stack_session ? { ...reader, stack_session: shape.stack_session } : reader) // user-teams.ts; the session id answers each team's SSO rule
            const route = ownerRoute(owner, reader)
            return rpc<ReadResult>(route.stub.readOp(route.entity, reader, payload.op, payload.params))
          },
          catch: unreachableAt("owner_read")
        })
        if (!r.ok) {
          if (r.code === "automation.moved") return yield* new BadRequest({ code: "selector.not_found", message: r.message })
          if (r.code === "selector.not_found" || r.code === "validation.invalid" || r.code === "cloud.machine.not_found" || r.code === "cloud.machine.not_bound" || r.code === "unknown_message") return yield* new BadRequest({ code: r.code, message: r.message })
          return yield* new Forbidden({ code: "auth.forbidden", message: r.message })
        }
        // A webhook trigger's secret is derived in the Worker, never stored in the DO.
        if (payload.op === "automation.webhook.get") {
          const v = r.value as { owner: string; automation: string; trigger: string }
          const secret = yield* Effect.promise(() => automationHookSecret(requestEnv(), v.owner, v.trigger))
          const value = {
            automation: v.automation,
            trigger: v.trigger,
            path: automationHookPath(v.owner, v.trigger),
            secret,
            scheme: "x-cmux-signature: v1=hex(HMAC-SHA256(secret, x-cmux-timestamp + '.' + body)); dedupe on timestamp and body; optional x-cmux-delivery label"
          }
          return { op: payload.op, value, stream: readStream(def.owner, payload.op, reader, payload.params), revision: r.revision }
        }
        return { op: payload.op, value: r.value, stream: readStream(def.owner, payload.op, reader, payload.params), revision: r.revision }
      })
    )
    .handle("debug", () =>
      Effect.gen(function* () {
        const principal = yield* CurrentPrincipal
        // Human sessions only: the dump holds the ledger and every install's details.
        if (principal.kind !== "session") return yield* new Forbidden({ code: "auth.forbidden", message: "debug needs a user session" })
        return yield* Effect.tryPromise({ try: () => userStub(principal.user).debug(principal.user), catch: () => new Forbidden({ code: "auth.forbidden", message: "debug failed" }) })
      })
    )
)

const AuthorizationLive = Layer.succeed(Authorization)(
  Authorization.of({
    bearer: (httpEffect, { credential }) =>
      Effect.gen(function* () {
        const token = yield* Effect.promise(() => authenticateOrUnreachable(requestEnv(), Redacted.value(credential)))
        // Stack's keys could not be read: the token was never judged, so a retryable 503, never "sign in again".
        if (token === "unreachable") return yield* new OwnerUnreachable({ code: "owner.unreachable", message: "the sign-in keys could not be read; retry", retryable: true })
        if (!token || !token.user || !token.team) return yield* new Unauthenticated({ code: "auth.unauthenticated", message: "missing or invalid bearer token" })
        const named = { ...token, user: token.user, team: token.team }, header = (yield* HttpServerRequest.HttpServerRequest).headers[TEAM_HEADER]
        const selected = yield* Effect.promise(() => selectTeam(requestEnv(), named, header))
        if (!selected.ok) return yield* selected.code !== "owner.unreachable" ? new Forbidden({ code: selected.code, message: selected.message }) : new OwnerUnreachable({ code: selected.code, message: selected.message, retryable: true })
        const authed = selected.principal
        // Team policy (P17-4): the principal's team and the team that owns the user's email domain refuse
        // sessions and installs not from their SSO.
        // A TeamDO or UserDO the gate asks can be briefly unreachable: retryable 503, never a 500 (cx-44j.51).
        const gate = yield* Effect.tryPromise({ try: () => ssoGate(requestEnv(), authed), catch: gateUnreachable })
        if (gate.refusal) return yield* new PolicyRefused(gate.refusal)
        const p = gate.principal
        const shape: CurrentPrincipalShape = {
          kind: p.kind === "session" ? "session" : "install",
          identity: p.identity,
          user: authed.user,
          team: authed.team,
          ...(p.install ? { install: p.install } : {}),
          ...(p.grant ? { grant: p.grant } : {}),
          ...(p.agent ? { agent: p.agent } : {}),
          stack_user_id: p.stack_user_id ?? "",
          ...(p.email !== undefined ? { email: p.email } : {}),
          ...(p.email_verified !== undefined ? { email_verified: p.email_verified } : {}),
          ...(p.display_name ? { display_name: p.display_name } : {}),
          ...(p.sso_team ? { sso_team: p.sso_team } : {}),
          ...(p.stack_session ? { stack_session: p.stack_session } : {}),
          ...(isMachineInstallKind(authed.install_kind) ? { install_kind: authed.install_kind } : {})
        }
        return yield* Effect.provideService(httpEffect, CurrentPrincipal, shape)
      })
  })
)

const ApiLive = HttpApiBuilder.layer(CloudApi, { openapiPath: "/v1/openapi.json" }).pipe(
  Layer.provide([SystemLive, AuthLive, OpsLive]),
  Layer.provide(AuthorizationLive)
)

export const { handler: apiHandler } = HttpRouter.toWebHandler(ApiLive.pipe(Layer.provide(HttpServer.layerServices)))
