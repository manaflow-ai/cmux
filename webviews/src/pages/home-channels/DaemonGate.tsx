// The Channels page connected straight to its cmux instance over the daemon WebSocket. In a plain
// browser (`?daemon=ws://host:port`, or the page the daemon serves itself at /pages/home-channels/)
// the person either pastes the instance's credential or pairs this browser with a code they approve
// in cmux; the credential stays in this tab's sessionStorage, never in the URL. A same-origin endpoint
// whose server answers `GET /auth/session` with `{"authorized": true}` (a relay that identified the
// person, for example by a private-network identity, and attaches the credential upstream itself)
// connects with no credential and no form. In the app the host
// hands the endpoint and the daemon's own credential (`cmux.host.credential.load`, a host verb), and
// `owner` when this build's Chief conversations live on the Chief home's owner: the page opens a
// second socket there for the local conversations (a credential bound to this page, single use, so
// every reconnect loads again).
// Then the page runs on the daemon's real conversations. A dropped connection reconnects with capped backoff and the same
// credential; each connection gets a fresh store (spec transports.md "Reconnect").
import { Fragment, useEffect, useRef, useState, type ReactNode } from "react";
import { isPageHidden } from "../../ui/visibleInterval";
import { DaemonSocket, type DaemonAuth } from "../shared/daemonSocket";
import type { Strings } from "../shared/i18n";
import { OWNER_SENTENCE, userMessage } from "../shared/userMessage";
import { useAutoRetry } from "../../agent-session/acpmux/autoRetry";
import "./DaemonGate.css";

const storageKey = (url: string) => `cmux.daemon.credential:${url}`;

/** The host's refusal when this daemon's page listener cannot serve the page (a configured
 *  credential, an origin it does not admit): final until cmux-tui restarts. */
export const PAGE_LISTENER_REFUSED = "cmux.daemon.page_listener";
/** The daemon (or the host's daemon) is too old for this page: the host's or `connect.tooOld`. */
const TOO_OLD = "cmux.daemon.too_old";
/** The host's daemon is starting or restarting: retried, with the host's own sentence. */
const HOST_UNAVAILABLE = "cmux.protocol.unavailable";

/** The endpoint is this page's own origin (same host and port, ws for http, wss for https). */
function sameOrigin(url: string): boolean {
  try {
    const endpoint = new URL(url);
    const scheme = location.protocol === "https:" ? "wss:" : location.protocol === "http:" ? "ws:" : "";
    return endpoint.protocol === scheme && endpoint.host === location.host;
  } catch {
    return false;
  }
}

/** Whether this page's origin already authorized the person (`GET /auth/session`). Any other answer,
 *  a 404 from a daemon that serves the page itself included, means no: the form is shown. */
async function originAuthorized(): Promise<boolean> {
  try {
    const response = await fetch("/auth/session", { cache: "no-store", credentials: "same-origin" });
    if (!response.ok) return false;
    const body = (await response.json()) as { authorized?: unknown };
    return body.authorized === true;
  } catch {
    return false;
  }
}

/** The endpoint and credential the host hands the page (`cmux.host.credential.load`). */
export interface HostCredential {
  url: string;
  token: string;
  /** The page bundle URL a browser opens (`http://127.0.0.1:<port>/pages/`). */
  pages?: string;
  /** The local conversation owner when it is not this daemon (this build's Chief home's owner). */
  owner?: { url: string; token: string };
}

/** Where the page's daemon comes from: a URL the person authenticates, or the hosting app. */
export type DaemonSource = { kind: "url"; url: string } | { kind: "host"; load(): Promise<HostCredential> };

type ReadyPhase = {
  kind: "ready";
  daemon: DaemonSocket;
  owner?: DaemonSocket;
  generation: number;
  pages?: string;
  endpoint: string;
};

type Phase =
  | { kind: "form"; error?: string }
  | { kind: "connecting"; note?: string; previous?: ReadyPhase }
  | { kind: "pairing"; code: string }
  /** The host says this daemon cannot serve the page and cmux cannot fix it by itself: no connect
   *  loop, and the page says why. `restart` when restarting cmux-tui is the fix (a button: a restart is
   *  the person's call); otherwise the page asks again on its own (`useAutoRetry`), so it opens once the
   *  person has done what the sentence says, with no Connect to click. */
  | { kind: "blocked"; error: string; restart?: boolean }
  | ReadyPhase;

const BACKOFF_MIN_MS = 500;
const BACKOFF_MAX_MS = 10_000;
/** A shown page asks again at least this often, so it is back within 2 s of its daemon answering after
 *  a restart or handoff (the agent chat's recovery step, hostRetry.ts). Asking is one local connect. */
const SHOWN_BACKOFF_MAX_MS = 2_000;

/** What a failed connect does next. Only a refused credential is dropped (`forget`, URL pages); a
 *  daemon that is restarting or slow keeps it and is asked again: unreachable (no upgrade in time),
 *  unresponsive (open, but no answer to its first command in time) or disconnected (closed while
 *  it was asked). Anything else shows the form with its reason. */
export function afterConnectFailure(code: string | undefined, source: "url" | "host"): "forget" | "retry" | "form" {
  if (code === "auth_rejected" && source === "url") return "forget";
  if (source === "host") return "retry";
  return code === "auth_rejected" || code === "unreachable" || code === "unresponsive" || code === "disconnected"
    ? "retry"
    : "form";
}

export function DaemonGate(props: Parameters<typeof DaemonGateConnection>[0]) {
  const key = props.source.kind === "url" ? props.source.url : "host";
  return <DaemonGateConnection key={key} {...props} />;
}

function DaemonGateConnection({
  source,
  strings,
  restart,
  onFirstScreen,
  children,
}: {
  source: DaemonSource;
  strings: Strings;
  /** Restart cmux-tui (the app's own confirm), when the host can: the blocked state's action. */
  restart?: () => void;
  /** Called once a visible non-connecting gate state (form, pairing, blocked) is shown. */
  onFirstScreen?: () => void;
  children: (daemon: DaemonSocket, pages?: string, owner?: DaemonSocket) => ReactNode;
}) {
  const { t, format } = strings;
  // What a failure says: one plain sentence by code, never the daemon's own text. The host words
  // a restart in progress and a daemon too old for the page for the person (HomeChannelsPage.swift);
  // a socket that did not answer is retried, so it reads as connecting.
  const say = (error: unknown) =>
    userMessage(error, {
      auth_rejected: t("connect.authRejected"),
      unreachable: t("connect.connecting"),
      disconnected: t("connect.connecting"),
      unresponsive: t("connect.connecting"),
      timeout: t("connect.connecting"),
      [PAGE_LISTENER_REFUSED]: t("connect.listenerRefused"),
      [HOST_UNAVAILABLE]: OWNER_SENTENCE,
      [TOO_OLD]: OWNER_SENTENCE,
    });
  const url = source.kind === "url" ? source.url : "";
  const [phase, setPhase] = useState<Phase>(() =>
    source.kind === "host" || sessionStorage.getItem(storageKey(url)) || sameOrigin(url)
      ? { kind: "connecting" }
      : { kind: "form" },
  );
  const [credential, setCredential] = useState("");
  const live = useRef({
    mounted: true,
    attempt: 0,
    generation: 0,
    timer: 0 as ReturnType<typeof setTimeout> | 0,
    daemon: null as DaemonSocket | null,
    owner: null as DaemonSocket | null,
    endpointKey: undefined as string | undefined,
  });

  /** A socket that serves the conversations to a page: authenticated and new enough. `closed`
   *  says whether it closed before the page took it (a close listener added later never fires). */
  const open = (endpoint: string, auth: DaemonAuth) =>
    DaemonSocket.connect(endpoint, auth).then((daemon) => {
      let closed = false;
      daemon.onClose(() => (closed = true));
      // An older daemon refuses the conversations on a WebSocket: say so instead of failing later.
      // `connect` read its identity, the probe that it answers at all.
      if (!daemon.identity.capabilities?.includes("ws-conversations-v1")) {
        daemon.close();
        throw Object.assign(new Error(t("connect.tooOld")), { code: TOO_OLD });
      }
      return { daemon, closed: () => closed };
    });

  /** One connect: authenticate, check the capability, then keep the socket until it drops. */
  const connect = (
    endpoint: string,
    auth: DaemonAuth,
    remember?: string,
    pages?: string,
    ownerCredential?: HostCredential["owner"],
  ) => {
    // A host reconnect may hand us a different daemon or Chief owner. Do not keep presenting
    // the previous endpoint's cached Home while that replacement handshakes; same endpoints
    // retain the last frame until HomeStorePresentation receives fresh data.
    const ownerUrl = ownerCredential?.url;
    const endpointKey = `${endpoint.length}:${endpoint},${ownerUrl === undefined ? "-" : `${ownerUrl.length}:${ownerUrl}`}`;
    if (live.current.endpointKey && live.current.endpointKey !== endpointKey) setPhase({ kind: "connecting" });
    const opening = [
      open(endpoint, auth),
      ownerCredential ? open(ownerCredential.url, { token: ownerCredential.token }) : Promise.resolve(undefined),
    ] as const;
    Promise.allSettled(opening)
      .then(([main, second]) => {
        const opened = [main, second].flatMap((result) =>
          result.status === "fulfilled" && result.value ? [result.value] : [],
        );
        // Either socket failing (or closing already) fails the connect: the page never shows half of
        // its owners, and the socket that did open is closed, not leaked.
        const failed = main.status === "rejected" ? main : second.status === "rejected" ? second : null;
        if (failed || opened.some((socket) => socket.closed())) {
          for (const socket of opened) socket.daemon.close();
          throw failed ? failed.reason : Object.assign(new Error(t("connect.connecting")), { code: "unreachable" });
        }
        const daemon = (main as PromiseFulfilledResult<{ daemon: DaemonSocket }>).value.daemon;
        const owner = second.status === "fulfilled" ? second.value?.daemon : undefined;
        // Unmounted, or a newer connection already won: this one is not used.
        if (!live.current.mounted || live.current.daemon) {
          owner?.close();
          return daemon.close();
        }
        if (remember && sessionStorage.getItem(storageKey(endpoint)) !== remember)
          sessionStorage.setItem(storageKey(endpoint), remember);
        live.current.attempt = 0;
        live.current.daemon = daemon;
        live.current.owner = owner ?? null;
        live.current.endpointKey = endpointKey;
        const generation = ++live.current.generation;
        const lost = (reason: string) => {
          if (!live.current.mounted || live.current.generation !== generation || live.current.daemon !== daemon) return;
          // One lost socket drops both: the reconnect loads fresh credentials for each.
          live.current.daemon = null;
          live.current.owner = null;
          daemon.close();
          owner?.close();
          if (reason === "authentication failed" && source.kind === "url") {
            if (sessionStorage.getItem(storageKey(url)) !== null) sessionStorage.removeItem(storageKey(url));
            setPhase({ kind: "form", error: t("connect.authRejected") });
          } else retry();
        };
        daemon.onClose(lost);
        owner?.onClose(lost);
        setPhase({
          kind: "ready",
          daemon,
          owner,
          generation,
          pages,
          endpoint: endpointKey,
        });
      })
      .catch((error: Error & { code?: string }) => {
        if (!live.current.mounted) return;
        const next = afterConnectFailure(error.code, source.kind);
        if (next === "forget") {
          if (sessionStorage.getItem(storageKey(url)) !== null) sessionStorage.removeItem(storageKey(url));
          setPhase({ kind: "form", error: say(error) });
        } else if (next === "retry") retry(say(error));
        else setPhase({ kind: "form", error: say(error) });
      });
  };

  /** Connects with what this tab (or the host) already holds, else shows the form. */
  const resume = () => {
    if (source.kind === "host") {
      source
        .load()
        .then((value) => connect(value.url, { token: value.token }, undefined, value.pages, value.owner))
        // The host says why it has no endpoint. A final answer (an external daemon too old for the
        // listener) stops here with the reason; anything else (a restart in progress) retries.
        .catch((error: Error & { retryable?: boolean }) => {
          if (error.retryable !== false) return retry(say(error));
          const listener = (error as { code?: unknown }).code === PAGE_LISTENER_REFUSED;
          if (live.current.mounted) setPhase({ kind: "blocked", error: say(error), restart: listener && !!restart });
        });
      return;
    }
    const saved = sessionStorage.getItem(storageKey(url));
    if (saved) connect(url, { token: saved }, saved);
    else if (sameOrigin(url))
      void originAuthorized().then((authorized) => {
        if (!live.current.mounted) return;
        if (authorized) connect(url, { origin: true });
        else setPhase({ kind: "form" });
      });
    else setPhase({ kind: "form" });
  };

  /** Capped exponential backoff with jitter, one attempt in flight (spec transports.md "Reconnect"). */
  const retry = (note?: string) => {
    if (!live.current.mounted || live.current.daemon) return;
    setPhase((previous) => ({
      kind: "connecting",
      note,
      previous: previous.kind === "ready" ? previous : previous.kind === "connecting" ? previous.previous : undefined,
    }));
    const step = live.current.attempt++;
    const max = !isPageHidden(document) ? SHOWN_BACKOFF_MAX_MS : BACKOFF_MAX_MS;
    const delay = Math.min(max, BACKOFF_MIN_MS * 2 ** step) * (0.5 + Math.random() / 2);
    clearTimeout(live.current.timer);
    live.current.timer = setTimeout(resume, delay);
  };

  // The first connect: a credential this tab (or the host) already holds reconnects at once.
  useEffect(() => {
    // One object for the component's life (only its fields change), so the cleanup's copy is it.
    const state = live.current;
    state.mounted = true;
    resume();
    return () => {
      state.mounted = false;
      clearTimeout(state.timer);
      state.daemon?.close();
      state.owner?.close();
      state.daemon = null;
      state.owner = null;
      state.endpointKey = undefined;
    };
    // Runs once per endpoint.
    // oxlint-disable-next-line react-hooks/exhaustive-deps -- resume is rebuilt each render; the effect runs once per endpoint.
  }, [url, source.kind]);

  // A final refusal with no restart to offer (a daemon too old, a listener cmux cannot restart here):
  // its fix is outside this page, so asking again is the only thing left, and it is not the person's
  // decision (Leo, 2026-11-22: "vacuous decisions like that should be just done"). One local connect
  // per ask, on the shared backoff, only while the page is shown.
  useAutoRetry(phase.kind === "blocked" && !(phase.restart && restart) ? phase : undefined, resume);
  // Automatic reconnects stay silent; final credential/setup refusals below keep their action.
  // Reconnecting the same endpoints keeps presentation and drafts mounted. A different owner
  // or daemon endpoint gets a new subtree, so its cached content can never carry across.
  const ready = phase.kind === "ready" ? phase : phase.kind === "connecting" ? phase.previous : undefined;
  useEffect(() => {
    if (!ready && phase.kind !== "connecting") onFirstScreen?.();
  }, [ready, phase.kind, onFirstScreen]);
  if (ready) return <Fragment key={ready.endpoint}>{children(ready.daemon, ready.pages, ready.owner)}</Fragment>;
  if (phase.kind === "connecting") return <section className="hc-gate" aria-busy="true" />;
  return (
    <section className="hc-gate" aria-labelledby="hc-gate-title">
      <h1 id="hc-gate-title">{t("connect.title")}</h1>
      {url && <p className="hc-gate-endpoint">{url}</p>}
      {phase.kind === "pairing" && <p className="hc-gate-code">{format("connect.pairingCode", phase.code)}</p>}
      {phase.kind === "blocked" && (
        <>
          <p className="hc-gate-error">{phase.error}</p>
          {phase.restart && restart && (
            <div className="hc-gate-actions">
              {/* retry-prompt-ok: restarting cmux-tui ends its running work; the app asks first. The page
                  reconnects once cmux-tui is back. */}
              <button
                type="button"
                onClick={() => {
                  restart();
                  retry();
                }}
              >
                {t("connect.restart")}
              </button>
            </div>
          )}
        </>
      )}
      {phase.kind === "form" && (
        <form
          onSubmit={(event) => {
            event.preventDefault();
            const value = credential.trim();
            if (!value) return;
            setPhase({ kind: "connecting" });
            connect(url, { token: value }, value);
          }}
        >
          <label>
            {t("connect.credential")}
            <input
              type="password"
              aria-label={t("connect.credential")}
              autoComplete="off"
              value={credential}
              onChange={(event) => setCredential(event.target.value)}
            />
          </label>
          <div className="hc-gate-actions">
            <button type="submit">{t("connect.button")}</button>
            <button
              type="button"
              onClick={() => {
                setPhase({ kind: "connecting" });
                connect(url, {
                  pair: {
                    onChallenge: (code) => setPhase({ kind: "pairing", code }),
                    onCredential: (value) =>
                      sessionStorage.getItem(storageKey(url)) !== value &&
                      sessionStorage.setItem(storageKey(url), value),
                  },
                });
              }}
            >
              {t("connect.pair")}
            </button>
          </div>
          {phase.error && <p className="hc-gate-error">{phase.error}</p>}
        </form>
      )}
    </section>
  );
}
