import { loginTerminal } from "./loginTerminal";
import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { agentDisplayName } from "./agents";
import { translate, type Translate } from "./i18n";
import { providerName } from "./modelVariants";
import { afterNextPaint } from "./afterNextPaint";
/** The session/selected-route auth verdict from acpmux. Unknown is never a refusal. */
export type SessionAuthState =
  | "ready"
  | "signedOut"
  | "expired"
  | "routeAuthNeeded"
  | "routeUnreachable"
  | "peerUnreachable"
  | "unknown";
export type SessionAuthSource = "peerLink" | "routeProbe" | "turn" | "authCheck" | "none";
/** Whose credential refused the chat: the agent's own login, a provider's API key, or the cmux account. */
export type SessionAuthCredential = "login" | "apiKey" | "cmux";
export type SessionAuth = {
  state: SessionAuthState;
  source: SessionAuthSource;
  evidenceAt: number | null;
  detail?: string;
  harness?: string;
  host?: string | null;
  routeId?: string | null;
  fromSessionId?: string | null;
  credential?: SessionAuthCredential;
  /** The provider id that issued a refused API key ("opencode-go"). */
  provider?: string;
  login?: { kind: "terminal" | "route"; command?: string; host?: string | null; routeId?: string | null };
};
export const UNKNOWN_AUTH: SessionAuth = { state: "unknown", source: "none", evidenceAt: null };

export function sameSessionAuth(a: SessionAuth, b: SessionAuth): boolean {
  if (a === b) return true;
  const ea = typeof a.evidenceAt === "number" && Number.isFinite(a.evidenceAt) ? a.evidenceAt : null;
  const eb = typeof b.evidenceAt === "number" && Number.isFinite(b.evidenceAt) ? b.evidenceAt : null;
  if (
    a.state !== b.state ||
    a.source !== b.source ||
    ea !== eb ||
    a.detail !== b.detail ||
    a.harness !== b.harness ||
    a.host !== b.host ||
    a.routeId !== b.routeId ||
    a.fromSessionId !== b.fromSessionId ||
    a.credential !== b.credential ||
    a.provider !== b.provider
  )
    return false;
  const la = a.login;
  const lb = b.login;
  if (la === lb) return true;
  if (!la || !lb) return false;
  return la.kind === lb.kind && la.command === lb.command && la.host === lb.host && la.routeId === lb.routeId;
}
const states = new Set<SessionAuthState>([
  "ready",
  "signedOut",
  "expired",
  "routeAuthNeeded",
  "routeUnreachable",
  "peerUnreachable",
  "unknown",
]);
const sources = new Set<SessionAuthSource>(["peerLink", "routeProbe", "turn", "authCheck", "none"]);
export function readSessionAuth(reply: unknown): SessionAuth {
  if (!reply || typeof reply !== "object") return UNKNOWN_AUTH;
  const row = reply as Record<string, unknown>;
  if (!states.has(row.state as SessionAuthState) || !sources.has(row.source as SessionAuthSource)) return UNKNOWN_AUTH;
  if (
    (row.state === "signedOut" || row.state === "expired" || row.state === "routeAuthNeeded") &&
    row.source === "none"
  )
    return UNKNOWN_AUTH;
  const login = row.login && typeof row.login === "object" ? (row.login as Record<string, unknown>) : undefined;
  // A malformed remote host must never be dropped and interpreted as this computer.
  if (
    (row.host !== undefined && row.host !== null && typeof row.host !== "string") ||
    (login?.host !== undefined && login.host !== null && typeof login.host !== "string")
  )
    return UNKNOWN_AUTH;

  const auth: SessionAuth = {
    state: row.state as SessionAuthState,
    source: row.source as SessionAuthSource,
    evidenceAt: typeof row.evidenceAt === "number" && Number.isFinite(row.evidenceAt) ? row.evidenceAt : null,
  };
  if (typeof row.detail === "string") auth.detail = row.detail;
  if (typeof row.harness === "string") auth.harness = row.harness;
  if (typeof row.host === "string" || row.host === null) auth.host = row.host as string | null;
  if (typeof row.routeId === "string" || row.routeId === null) auth.routeId = row.routeId as string | null;
  if (typeof row.fromSessionId === "string" || row.fromSessionId === null) {
    auth.fromSessionId = row.fromSessionId as string | null;
  }
  if (row.credential === "login" || row.credential === "apiKey" || row.credential === "cmux") {
    auth.credential = row.credential;
  }
  if (typeof row.provider === "string" && row.provider) auth.provider = row.provider;
  if (login && (login.kind === "terminal" || login.kind === "route")) {
    const loginEntry: NonNullable<SessionAuth["login"]> = { kind: login.kind };
    if (typeof login.command === "string") loginEntry.command = login.command;
    if (typeof login.host === "string" || login.host === null) loginEntry.host = login.host as string | null;
    if (typeof login.routeId === "string" || login.routeId === null)
      loginEntry.routeId = login.routeId as string | null;
    auth.login = loginEntry;
  }
  return auth;
}
export function isAuthPreflightPending(
  routeChanging: string | undefined,
  routeAuthPending: boolean,
  sessionId: string | undefined,
  authPending: boolean,
): boolean {
  return authPending || (routeAuthPending && routeChanging !== undefined && routeChanging === sessionId);
}

async function runRouteAuthSwitch({
  apply,
  onEpoch,
  sessionId,
  routeId,
  request,
  serial,
  setRouteChanging,
  setRouteAuthPending,
  setRouteAuthStarted,
}: {
  apply: (sessionId: string, routeId: string | null) => Promise<string | void>;
  onEpoch: () => void;
  sessionId: string;
  routeId: string | null;
  request: number;
  serial: { current: number };
  setRouteChanging: (next: string | undefined) => void;
  setRouteAuthPending: (next: boolean) => void;
  setRouteAuthStarted: (next: boolean) => void;
}) {
  try {
    const nextSessionId = await apply(sessionId, routeId);
    if (request !== serial.current) return;
    if (typeof nextSessionId === "string" && nextSessionId && nextSessionId !== sessionId) {
      setRouteChanging(nextSessionId);
    }
    onEpoch();
    setRouteAuthStarted(true);
  } catch (error) {
    if (request === serial.current) {
      setRouteAuthPending(false);
      setRouteChanging(undefined);
    }
    throw error;
  }
}

export function useRouteAuthSwitch(
  apply: (sessionId: string, routeId: string | null) => Promise<string | void>,
  onEpoch: () => void,
) {
  const [routeChanging, setRouteChanging] = useState<string>();
  const [routeAuthPending, setRouteAuthPending] = useState(false);
  const [routeAuthStarted, setRouteAuthStarted] = useState(false);
  const serial = useRef(0);
  const settleRoute = useCallback(
    (sessionId: string | undefined, pending: boolean) => {
      if (!(routeAuthPending && routeAuthStarted && routeChanging === sessionId && !pending)) return;
      setRouteAuthPending(false);
      setRouteAuthStarted(false);
      setRouteChanging(undefined);
    },
    [routeChanging, routeAuthPending, routeAuthStarted],
  );
  const switchRoute = useCallback(
    async (sessionId: string, routeId: string | null) => {
      const request = ++serial.current;
      setRouteChanging(sessionId);
      setRouteAuthPending(true);
      setRouteAuthStarted(false);
      await runRouteAuthSwitch({
        apply,
        onEpoch,
        sessionId,
        routeId,
        request,
        serial,
        setRouteChanging,
        setRouteAuthPending,
        setRouteAuthStarted,
      });
    },
    [apply, onEpoch],
  );
  return { routeChanging, routeAuthPending, routeAuthStarted, settleRoute, switchRoute };
}

export function authBlocksSend(auth: SessionAuth | undefined): boolean {
  return auth?.state === "signedOut" || auth?.state === "expired" || auth?.state === "routeAuthNeeded";
}
/// Who refused the chat, so the words name that party and the button offers the one fix that works
/// (user, Nov 19: "hard to tell if cmux is signed out or the model provider is signed out"): the
/// person's cmux account, a provider's API key (signing in again never renews one), a route by its
/// name, else the agent's own login.
export type AuthParty =
  | { kind: "cmux" }
  | { kind: "apiKey"; provider: string }
  | { kind: "route"; route?: string }
  | { kind: "login"; agent?: string };

/// An answer that names no harness (or no route) keeps the plain words it always had: a name
/// there would be a guess.
export function authParty(auth: SessionAuth, t: Translate = translate): AuthParty {
  const agent = auth.harness ? agentDisplayName(auth.harness) : undefined;
  if (auth.credential === "cmux") return { kind: "cmux" };
  if (auth.credential === "apiKey")
    return { kind: "apiKey", provider: auth.provider ? providerName(auth.provider) : (agent ?? t("picker.model")) };
  if (auth.state === "routeAuthNeeded") {
    const route = auth.login?.routeId ?? auth.routeId ?? undefined;
    return route ? { kind: "route", route } : { kind: "route" };
  }
  return agent ? { kind: "login", agent } : { kind: "login" };
}

/// The button (and the model chip's word) that fixes the refusal: "Replace key", "Sign in to cmux",
/// "Sign in to Claude Code". It says what it does, the same wherever it shows.
export function authLoginText(auth: SessionAuth | undefined, t: Translate = translate): string {
  if (!auth) return t("harness.logIn");
  const party = authParty(auth, t);
  switch (party.kind) {
    case "cmux":
      return t("auth.fix.signInCmux");
    case "apiKey":
      return t("auth.fix.replaceKey");
    case "route":
      return party.route ? t("auth.fix.signInTo", { name: party.route }) : t("turn.signInAgain");
    case "login":
      if (party.agent) return t("auth.fix.signInTo", { name: party.agent });
      return auth.state === "expired" || auth.source === "turn" ? t("turn.signInAgain") : t("harness.logIn");
  }
}

/// One plain sentence that names who refused the chat and what fixes it. Never the daemon's
/// `detail` (its diagnostic, with the agent's raw error), and never two messages joined.
export function authText(auth: SessionAuth | undefined, t: Translate = translate): string | undefined {
  if (!auth) return undefined;
  const harness = auth.harness ? agentDisplayName(auth.harness) : t("picker.model");
  if (auth.state === "routeUnreachable")
    return t("turn.failure.unreachableVia", { harness, via: auth.routeId ?? t("picker.account") });
  if (auth.state === "peerUnreachable")
    return t("turn.failure.unreachableVia", { harness, via: auth.host ?? t("environment.host") });
  if (!authBlocksSend(auth)) return undefined;
  const party = authParty(auth, t);
  const expired = auth.state === "expired";
  const label =
    party.kind === "cmux"
      ? t("auth.cmux.signedOut")
      : party.kind === "apiKey"
        ? t(expired ? "auth.key.expired" : "auth.key.refused", { provider: party.provider })
        : party.kind === "route"
          ? party.route
            ? t("auth.route.signedOut", { name: party.route })
            : t("turn.authExpired")
          : party.agent
            ? t(expired ? "auth.login.expired" : "auth.login.signedOut", { agent: party.agent })
            : expired
              ? t("turn.authExpired")
              : t("harness.signedOut", { agent: harness });
  // A chat on another machine signs in there: say where and what to run, as its own sentence.
  const host = auth.login?.host ?? auth.host;
  if (auth.login?.kind === "terminal" && host && auth.login.command && party.kind !== "cmux")
    return `${label} ${t("auth.runOnHost", { host, command: auth.login.command })}`;
  return label;
}

/// The model chip's word before the model. A chat whose machine is down gets none: the link is the
/// machine's, not the model's, and the quiet row's machine link says it in the sidebar's words
/// (MachineLinkStatus.tsx); "Unavailable" there read as the model being unavailable. The chip's
/// label (authText) still names the cause.
export function authChipText(auth: SessionAuth | undefined, t: Translate = translate): string | undefined {
  return authBlocksSend(auth)
    ? authLoginText(auth, t)
    : auth?.state === "routeUnreachable"
      ? t("picker.unavailable")
      : undefined;
}

export const canSessionLogin = (auth: SessionAuth | undefined): boolean =>
  (authBlocksSend(auth) && auth?.credential === "cmux") ||
  (authBlocksSend(auth) &&
    auth?.login?.kind === "terminal" &&
    Boolean(auth.login.command) &&
    (auth.login.host === undefined || auth.login.host === null) &&
    auth.host === null);

/// The fix the button runs, one path for every place it shows (the composer menu, the quick menu,
/// `/login`): the app's own cmux sign-in for the cmux account, else the agent's login command in a
/// terminal (for an API key, the agent's key entry, `opencode auth login`).
export async function sessionLogin(
  auth: SessionAuth,
  open: (params: Record<string, unknown>) => Promise<unknown>,
  cwd?: string,
  signInCmux?: () => Promise<unknown>,
): Promise<string | undefined> {
  if (auth.credential === "cmux" && authBlocksSend(auth)) {
    if (!signInCmux) return authText(auth);
    await signInCmux();
    return;
  }
  const command = auth.login?.command;
  if (!command || !canSessionLogin(auth)) return authText(auth);
  await open(loginTerminal(command, cwd));
}

/// What `/login` runs (Lawrence, via Leo: "in gui, having /resume would be nice, maybe /login as
/// well"): acpmux's own sign-in for a chat it found signed out (its command keeps the route's
/// account home); else, for a chat acpmux says is on this Mac (`host: null`, never a missing or
/// unknown host) with no route, the harness's declared login (`catalog[].auth.login`), so a
/// signed-in chat can sign in again or switch accounts. A route may name its own account home and
/// another host signs in there, so neither gets the default login.
export function slashLogin(
  auth: SessionAuth | undefined,
  declared: string | undefined,
): { kind: "session" } | { kind: "terminal"; command: string } | undefined {
  if (canSessionLogin(auth)) return { kind: "session" };
  const command = declared?.trim();
  if (!command || !auth || auth.host !== null || auth.routeId || auth.login?.kind === "route" || auth.login?.host)
    return undefined;
  return { kind: "terminal", command };
}

export type SessionAuthQuery =
  | { sessionId: string }
  | { target: { harness: string; host?: string; routeId?: string; cwd?: string } };

/// The sign-in the composer's Send waits on (cmux#65995). A started chat's own, unless its next
/// message runs on another harness: a held pick of another harness's model, which the send forks
/// the chat onto (forkHold.ts), or a switch that waits for the next prompt (harnessSwitch.ts). Then
/// that harness's, asked as a new chat's target on this Mac, and nothing for a chat off this Mac
/// (the fork starts on the chat's host, which answers for its own start). A chat whose last turn
/// failed signed out never holds the message that switches away from it: before, the source chat's
/// "signed out" refused the very send that forked to a signed-in harness, so the chat never forked.
/// A chat with no session yet asks about the harness its composer shows, on this Mac only.
export function composerAuthQuery({
  sessionId,
  harness,
  next,
  cwd,
  local,
}: {
  sessionId?: string;
  /// The harness the chat runs (or, with no session, the one its composer shows).
  harness?: string;
  /// The harness the next message runs on when it is not the chat's own.
  next?: string;
  cwd?: string;
  /// The composer's agent runs on this Mac (App.tsx `agentLocal`).
  local: boolean;
}): SessionAuthQuery | undefined {
  const folder = cwd?.startsWith("/") ? { cwd } : {};
  if (sessionId && next && next !== harness) return local ? { target: { harness: next, ...folder } } : undefined;
  if (sessionId) return { sessionId };
  return harness && local ? { target: { harness, ...folder } } : undefined;
}
export type ReadSessionAuth = (query: SessionAuthQuery, refresh?: boolean) => Promise<unknown>;

/// The last verdict each reader (a page's acpmux link) had for a harness on a machine and route,
/// whatever the folder. A New Tab spare checks its harness with no folder (it knows none); the Cmd-T
/// that adopts it names one, which is a new check that probes again (hundreds of ms). Until it
/// answers the page draws this verdict (`drawn`), so the adopted page's first frame already has its
/// sign-in line and nothing moves in later (Leo, 2026-11-08: "the animation makes the thing blank in
/// between"). Kept outside the hook, so an adoption that remounts the screen keeps it too.
const lastVerdicts = new WeakMap<ReadSessionAuth, Map<string, SessionAuth>>();

function encodeOptionalString(value: string | null | undefined): string {
  if (value === undefined) return "-";
  if (value === null) return "n";
  return `${value.length}:${value}`;
}

function encodeEpoch(epoch: string | number): string {
  return typeof epoch === "number" ? `n:${epoch}` : `s:${epoch.length}:${epoch}`;
}

/// Deterministic injective key for a `SessionAuthQuery` without per-render `JSON.stringify`.
export function sessionAuthQueryKey(query: SessionAuthQuery | undefined): string | undefined {
  if (!query) return undefined;
  if ("sessionId" in query) return `s|${query.sessionId.length}:${query.sessionId}`;
  const { harness, host, routeId, cwd } = query.target;
  return `t|${harness.length}:${harness}|${encodeOptionalString(host)}|${encodeOptionalString(routeId)}|${encodeOptionalString(cwd)}`;
}

/// What a target check names but its folder (and the auth epoch); none for a chat's own check.
function verdictKey(query: SessionAuthQuery | undefined, epoch: string | number): string | undefined {
  if (!query || !("target" in query)) return undefined;
  const { harness, host, routeId } = query.target;
  const hostPart = host == null ? "-" : `${host.length}:${host}`;
  const routePart = routeId == null ? "-" : `${routeId.length}:${routeId}`;
  return `${harness.length}:${harness}|${hostPart}|${routePart}|${encodeEpoch(epoch)}`;
}

/// How many chats' last sign-in answers a pane keeps (useSessionAuth `answered`).
const ANSWERS_KEPT = 32;

/// `auth` is this query's verdict (its answer, or its own last one): unknown until it has one, and the
/// only one that may hold a send. `drawn` is what the page shows: the same, or while a check of another
/// folder runs, the last verdict for this harness, machine and route (`lastVerdicts`).

function createSessionAuthCache(initialRead: ReadSessionAuth | undefined) {
  let state: {
    read: ReadSessionAuth | undefined;
    byKey: Map<string, SessionAuth>;
    latestByQuery: Map<string, SessionAuth>;
  } = { read: initialRead, byKey: new Map(), latestByQuery: new Map() };
  const ensureRead = (read: ReadSessionAuth | undefined) => {
    if (state.read !== read) state = { read, byKey: new Map(), latestByQuery: new Map() };
    return state;
  };
  return {
    known(read: ReadSessionAuth | undefined, answerKey: string, _result: unknown): SessionAuth | undefined {
      return ensureRead(read).byKey.get(answerKey);
    },
    stale(
      read: ReadSessionAuth | undefined,
      key: string | undefined,
      _selection: unknown,
      _result: unknown,
      _version: string,
    ): SessionAuth | undefined {
      return key ? ensureRead(read).latestByQuery.get(key) : undefined;
    },
    markMismatch(read: ReadSessionAuth | undefined, key: string | undefined) {
      if (key) ensureRead(read).latestByQuery.set(key, UNKNOWN_AUTH);
    },
    record(
      read: ReadSessionAuth | undefined,
      answerKey: string,
      key: string | undefined,
      auth: SessionAuth,
    ): SessionAuth | undefined {
      const current = ensureRead(read);
      const kept = current.byKey;
      const before = kept.get(answerKey);
      kept.delete(answerKey);
      kept.set(answerKey, auth);
      if (kept.size > ANSWERS_KEPT) kept.delete(kept.keys().next().value as string);
      if (key) {
        const latest = current.latestByQuery;
        latest.delete(key);
        latest.set(key, auth);
        if (latest.size > ANSWERS_KEPT) latest.delete(latest.keys().next().value as string);
      }
      return before;
    },
  };
}

export function useSessionAuth(
  query: SessionAuthQuery | undefined,
  read: ReadSessionAuth | undefined,
  epoch: string | number = 0,
  refreshEpoch = 0,
  observationEpoch = 0,
) {
  const key = sessionAuthQueryKey(query);
  const querySessionId = query && "sessionId" in query ? query.sessionId : undefined;
  const queryTarget = query && "target" in query ? query.target : undefined;
  const targetHarness = queryTarget?.harness;
  const targetHost = queryTarget?.host;
  const targetRouteId = queryTarget?.routeId;
  const targetCwd = queryTarget?.cwd;
  const selected = useMemo<SessionAuthQuery | undefined>(() => {
    if (querySessionId !== undefined) return { sessionId: querySessionId };
    if (targetHarness === undefined) return undefined;
    const target: { harness: string; host?: string; routeId?: string; cwd?: string } = { harness: targetHarness };
    if (targetHost !== undefined) target.host = targetHost;
    if (targetRouteId !== undefined) target.routeId = targetRouteId;
    if (targetCwd !== undefined) target.cwd = targetCwd;
    return { target };
  }, [querySessionId, targetHarness, targetHost, targetRouteId, targetCwd]);
  const [refresh, setRefresh] = useState(0);
  const selection = useMemo(() => ({ selected, read, epoch }), [selected, read, epoch]);
  const version = `${refresh}|${refreshEpoch}|${observationEpoch}`;
  const checked = useRef<{ selection: typeof selection | undefined; refresh: number; refreshEpoch: number }>({
    selection: undefined,
    refresh: 0,
    refreshEpoch,
  });
  const [result, setResult] = useState<{ selection: typeof selection; auth: SessionAuth }>();
  /// Each chat's last answer, so a chat shown again draws its sign-in state at once rather than
  /// "Checking…": its probe still runs, and an answer that says the same thing renders nothing (a
  /// chat switch rendered the whole pane once more for it before its first frame painted).
  /// `latestByQuery` keeps the last verdict for `key` across background/focus epoch bumps
  /// (stale-while-revalidate) so Cmd-Tab rechecks never wipe to `pending: true` and flicker the UI.
  const [answered] = useState(() => createSessionAuthCache(read));
  const answerKey = `${key === undefined ? "-" : `${key.length}:${key}`}|${encodeEpoch(epoch)}`;
  const known = answered.known(read, answerKey, result);
  useEffect(() => {
    if (!read || !selected) return;
    let live = true;
    const selectionChanged = checked.current.selection !== selection;
    const probe =
      selectionChanged || checked.current.refresh !== refresh || checked.current.refreshEpoch !== refreshEpoch;
    // A new selection reads its sign-in after the frame that draws it: a reply that came first (a
    // local daemon answers at once) would render the pane again before that frame paints. What was
    // checked is noted when the read goes out, so a run again before that frame (it cancels this
    // read) still reads after the frame, and still fresh.
    const ask = () => {
      checked.current = { selection, refresh, refreshEpoch };
      void read(selected, probe).then(
        (reply) => {
          if (!live) return;
          const auth = readSessionAuth(reply);
          const scopeMismatch =
            ("sessionId" in selected && auth.fromSessionId && auth.fromSessionId !== selected.sessionId) ||
            ("target" in selected &&
              ((auth.harness !== undefined && auth.harness !== selected.target.harness) ||
                (auth.host ?? undefined) !== selected.target.host ||
                (selected.target.routeId !== undefined && auth.routeId !== selected.target.routeId)));
          if (scopeMismatch) {
            answered.markMismatch(read, key);
            setResult((previous) => (previous?.selection === selection ? previous : { selection, auth: UNKNOWN_AUTH }));
            return;
          }
          const verdict = verdictKey(selected, epoch);
          if (verdict) {
            const verdicts = lastVerdicts.get(read) ?? new Map<string, SessionAuth>();
            lastVerdicts.set(read, verdicts);
            if (auth.state === "unknown") verdicts.delete(verdict);
            else verdicts.set(verdict, auth);
          }
          const before = answered.record(read, answerKey, key, auth);
          // The chat drawn from its last answer, and this one says the same: nothing changes on screen.
          setResult((previous) =>
            previous?.selection !== selection && before && sameSessionAuth(before, auth)
              ? previous
              : { selection, auth },
          );
        },
        () => {
          if (live)
            setResult((previous) => (previous?.selection === selection ? previous : { selection, auth: UNKNOWN_AUTH }));
        },
      );
    };
    const cancel = selectionChanged ? afterNextPaint(ask) : (ask(), undefined);
    return () => {
      live = false;
      cancel?.();
    };
    // oxlint-disable-next-line react-hooks/exhaustive-deps -- answerKey is key and epoch, which selection holds.
  }, [read, selected, selection, refresh, refreshEpoch, version]);
  const recheck = useCallback(() => setRefresh((n) => n + 1), []);
  const exact = result?.selection === selection ? result.auth : known;
  const stale = exact ?? answered.stale(read, key, selection, result, version);
  const current = exact ?? stale;
  const revalidating = Boolean(read && selected) && exact === undefined;
  const fallback = current ? undefined : verdictKey(selected, epoch);
  return {
    auth: current ?? UNKNOWN_AUTH,
    drawn: current ?? (read && fallback ? lastVerdicts.get(read)?.get(fallback) : undefined) ?? UNKNOWN_AUTH,
    pending: Boolean(read && selected) && current === undefined,
    revalidating,
    recheck,
  };
}
