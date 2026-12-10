// Post-onboarding one-time inline agent list below the New Tab composer.
// Reuses the real Harnesses health and in-place CLI install, renders as bare hairline rows with an X
// dismiss button, and adapts its heading based on whether 0 or 1+ agents are already ready on this Mac.
// Sign In opens the chat's own sign-in card (conversation/CloudSignIn.tsx) under the row, on a host
// that signs agents in with no chat named (`signInFor`): every way acpmux has for the agent, as the
// chat offers them (the provider's page with Open sign-in page and Copy link, the code to type or
// paste, an API key, OpenCode's key page). Antigravity and OpenCode, which name no login command,
// get Sign In there too. Without the card, Sign In runs the login command in a terminal tab.
import { useCallback, useEffect, useMemo, useRef, useState, Fragment } from "react";
import { Button } from "../../../ui/Button";
import { AgentMark } from "../../shared/AgentMark";
import { WaitSpinner } from "../conversation/WaitSpinner";
import { type HarnessHealth, needsLogin } from "../harnessHealthNoticeModel";
import { harnessRows, type HarnessRow } from "../harnesses/harnessRows";
import { HostCommandFailed, runHostCommand } from "../harnesses/hostCommand";
import { installFailure, installProgress } from "../harnesses/installRetry";
import type { CloudSignIn as AgentSignIn } from "../cloudAgentLogin";
import { CloudSignIn } from "../conversation/CloudSignIn";
import { useT } from "../i18n";
import { Icon } from "../icons/Icon";
import { openModelSettings } from "../links";
import type { AcpmuxSnapshot } from "../model";
import type { PickerCatalog } from "../modelCatalogData";
import { HIDDEN_HARNESSES, indexHealthRows, selectPostOnboardingRows } from "./postOnboardingAgentsModel";
import { useNt } from "./strings";
import "./postOnboardingAgents.css";

type Native = (method: string, params?: Record<string, unknown>) => Promise<unknown>;

type RowProgress =
  | { kind: "installing"; line?: string }
  | { kind: "waiting" }
  | { kind: "launching" }
  | { kind: "done" }
  | { kind: "failed"; reason: string; shown?: string; retryInstall?: string; retrySignIn?: boolean; login?: string };

const SIGN_IN_WAIT_MS = 3 * 60 * 1000;

async function rescanHarness(
  harness: string,
  callNative: Native,
  remember: (harness: string, reply: unknown) => HarnessHealth,
  refreshCatalog?: () => Promise<void>,
): Promise<void> {
  try {
    remember(harness, await callNative("harness.health", { id: harness, refresh: true, rescan: true }));
    if (refreshCatalog) await refreshCatalog();
  } catch {
    // Keep current catalog state on transient probe error.
  }
}

export function PostOnboardingAgents({
  catalog,
  acpmux,
  cwd,
  callNative,
  checking = false,
  initialHealthRows,
  refreshCatalog,
  onDismiss,
  signInFor,
  signInPollMs = 3000,
}: {
  catalog: PickerCatalog;
  acpmux: AcpmuxSnapshot["catalog"];
  cwd?: string;
  callNative: Native;
  checking?: boolean;
  initialHealthRows?: readonly unknown[];
  refreshCatalog?(): Promise<void>;
  onDismiss(): void;
  /// The in-place sign-in for `harness` on this Mac (cloudAgentLogin.ts `newTabAgentLogin`); undefined
  /// where there is none, and Sign In runs the terminal login.
  signInFor?(harness: string): AgentSignIn | undefined;
  signInPollMs?: number;
}) {
  const t = useT();
  const nt = useNt();
  const [health, setHealth] = useState<Record<string, HarnessHealth | undefined>>({});
  const [checks, setChecks] = useState(0);
  const [progress, setProgress] = useState<Record<string, RowProgress | undefined>>({});
  const live = useRef(true);
  const launching = useRef(new Set<string>());
  // The row whose sign-in card is open under it (one at a time).
  const [signingIn, setSigningIn] = useState<string>();

  useEffect(() => {
    live.current = true;
    return () => {
      live.current = false;
    };
  }, []);

  const mark = useCallback((harness: string, next: RowProgress | undefined) => {
    if (live.current) setProgress((current) => ({ ...current, [harness]: next }));
  }, []);

  const remember = useCallback((harness: string, reply: unknown) => {
    const row = (reply as { health?: HarnessHealth | null } | null)?.health ?? {
      id: harness,
      auth: "unknown" as const,
    };
    if (live.current) setHealth((current) => ({ ...current, [harness]: row }));
    return row;
  }, []);

  const seededHealth = useMemo(() => indexHealthRows(initialHealthRows), [initialHealthRows]);
  const effectiveHealth = useMemo(() => ({ ...seededHealth, ...health }), [seededHealth, health]);

  const installedIds = useMemo(
    () =>
      catalog.harnesses
        .filter((entry) => entry.installed && entry.pickable && !HIDDEN_HARNESSES.has(entry.acpmuxHarness ?? entry.id))
        .map((entry) => entry.acpmuxHarness ?? entry.id)
        .join("\n"),
    [catalog],
  );

  const idsToCheck = useMemo(
    () => (installedIds ? installedIds.split("\n") : []).filter((id) => checks > 0 || !seededHealth[id]).join("\n"),
    [checks, installedIds, seededHealth],
  );

  useEffect(() => {
    let active = true;
    for (const id of idsToCheck ? idsToCheck.split("\n") : []) {
      void callNative("harness.health", { id, ...(checks > 0 ? { refresh: true } : {}) })
        .then((reply) => {
          const row = (reply as { health?: HarnessHealth | null } | null)?.health ?? {
            id,
            auth: "unknown" as const,
          };
          if (active) setHealth((current) => ({ ...current, [id]: row }));
        })
        .catch(() => {
          if (active) setHealth((current) => ({ ...current, [id]: { id, auth: "unknown" } }));
        });
    }
    return () => {
      active = false;
    };
  }, [callNative, idsToCheck, checks]);

  // A failed model probe (`probeFailed`) does not stop an installed, signed-in CLI from running;
  // strip probe-only `unavailable` so a transient model probe hiccup never demotes Ready to Connect.
  const effectiveCatalog = useMemo<PickerCatalog>(() => {
    if (!catalog.harnesses.some((entry) => entry.probeFailed && entry.unavailable)) return catalog;
    return {
      ...catalog,
      harnesses: catalog.harnesses.map((entry) => {
        if (!entry.probeFailed || !entry.unavailable) return entry;
        const { unavailable: _ignored, ...rest } = entry;
        return rest;
      }),
    };
  }, [catalog]);

  const allRows = useMemo(
    () => harnessRows(effectiveCatalog, acpmux, effectiveHealth, checking),
    [acpmux, checking, effectiveCatalog, effectiveHealth],
  );
  const rows = useMemo(
    () => selectPostOnboardingRows(allRows, checking, effectiveHealth),
    [allRows, checking, effectiveHealth],
  );

  const waiting = Object.keys(progress)
    .filter((harness) => progress[harness]?.kind === "waiting")
    .join("\n");

  useEffect(() => {
    if (!waiting) return;
    const ids = waiting.split("\n");
    const ends = Date.now() + SIGN_IN_WAIT_MS;
    let busy = false;
    const timer = setInterval(() => {
      if (busy) return;
      if (Date.now() > ends) {
        for (const id of ids) mark(id, undefined);
        return;
      }
      busy = true;
      void Promise.all(
        ids.map((id) =>
          callNative("harness.health", { id, refresh: true })
            .then((reply) => {
              if (!needsLogin(remember(id, reply)?.auth)) mark(id, undefined);
            })
            .catch(() => {
              remember(id, { health: { id, auth: "unknown" } });
              mark(id, undefined);
            }),
        ),
      ).finally(() => {
        busy = false;
      });
    }, signInPollMs);
    return () => clearInterval(timer);
  }, [callNative, mark, remember, signInPollMs, waiting]);

  useEffect(() => {
    const onFocus = () => setChecks((count) => count + 1);
    window.addEventListener("focus", onFocus);
    return () => window.removeEventListener("focus", onFocus);
  }, []);

  const readyCount = rows.filter((row) => row.status === "ready").length;
  const heading = readyCount > 0 ? nt("postOnboarding.ready") : nt("postOnboarding.connect");
  const inFolder = cwd ? { cwd } : {};

  const rescan = useCallback(
    (row: HarnessRow) => rescanHarness(row.harness, callNative, remember, refreshCatalog),
    [callNative, refreshCatalog, remember],
  );

  const runInstall = (row: HarnessRow, command: string) => {
    mark(row.harness, { kind: "installing" });
    void (async () => {
      try {
        const ended = await runHostCommand(callNative, command, {
          ...inFolder,
          alive: () => live.current,
          onLine: (line) => {
            mark(row.harness, { kind: "installing", line: installProgress(line, t) });
          },
        });
        if (ended === "stopped" || !live.current) return;
        await rescan(row);
        mark(row.harness, { kind: "done" });
      } catch (error) {
        const line = error instanceof HostCommandFailed ? error.line : undefined;
        const reason =
          error instanceof HostCommandFailed
            ? (error.line ?? t("harnesses.commandFailed"))
            : error instanceof Error
              ? error.message
              : String(error);
        mark(row.harness, {
          kind: "failed",
          reason,
          shown:
            error instanceof HostCommandFailed
              ? installFailure(line, t)
              : t("harnesses.commandFailedBecause", { reason }),
          retryInstall: command,
        });
      }
    })();
  };

  const runSignIn = (row: HarnessRow, login: string) => {
    if (launching.current.has(row.harness)) return;
    launching.current.add(row.harness);
    mark(row.harness, { kind: "launching" });
    void callNative("tab.open", { kind: "terminal", text: login, ...inFolder, run: true, keep: true }).then(
      () => {
        launching.current.delete(row.harness);
        if (live.current) mark(row.harness, { kind: "waiting" });
      },
      (error) => {
        launching.current.delete(row.harness);
        mark(row.harness, {
          kind: "failed",
          reason: error instanceof Error ? error.message : String(error),
          retrySignIn: true,
          login,
        });
      },
    );
  };

  if (rows.length === 0) return null;

  return (
    <section className="nt-post-agents" aria-label={heading}>
      <div className="nt-post-agents-head">
        <h2 className="nt-post-agents-title">{heading}</h2>
        <Button
          bare
          type="button"
          className="nt-post-agents-close"
          aria-label={t("harnesses.close")}
          onClick={onDismiss}
        >
          <Icon name="action.close" size={13} />
        </Button>
      </div>

      <ul className="nt-post-agents-list">
        {/* visible-only-ok: at most 4 curated post-onboarding agent rows */}
        {rows.map((row) => {
          const raw = progress[row.harness];
          const doing: RowProgress | undefined = raw?.kind === "done" ? undefined : raw;
          const busy = doing?.kind === "installing" || doing?.kind === "waiting" || doing?.kind === "launching";
          const hint =
            doing?.kind === "installing"
              ? (doing.line ?? t("harnesses.installing"))
              : doing?.kind === "waiting"
                ? t("harnesses.waitingSignIn")
                : doing?.kind === "failed"
                  ? (doing.shown ?? doing.reason)
                  : row.status === "signIn"
                    ? t("harnesses.signedOut")
                    : row.status === "checking"
                      ? t("harnesses.checking")
                      : undefined;

          // The row's own sign-in card: Claude, Codex, Antigravity and OpenCode on a host that has it.
          const card = signInFor?.(row.harness);
          const open = card !== undefined && signingIn === row.harness && row.status !== "ready";
          return (
            <Fragment key={row.harness}>
              <li
                className="nt-post-agents-row"
                data-harness={row.harness}
                data-status={doing?.kind === "failed" ? "failed" : row.status}
              >
                <div className="nt-post-agents-left">
                  <AgentMark agent={row.mark} size={15} />
                  <span className="nt-post-agents-name">{row.name}</span>
                  {hint && <span className="nt-post-agents-hint">{hint}</span>}
                </div>

                <div className="nt-post-agents-right">
                  {busy ? (
                    <WaitSpinner className="nt-post-agents-spinner" />
                  ) : doing?.kind === "failed" ? (
                    // retry-prompt-ok: retries a failed harness install or sign-in only on explicit click
                    <Button
                      bare
                      type="button"
                      className="nt-post-agents-btn"
                      onClick={() => {
                        if (doing.retrySignIn && doing.login) runSignIn(row, doing.login);
                        else if (doing.retryInstall) runInstall(row, doing.retryInstall);
                        else void rescan(row);
                      }}
                    >
                      {t("harnesses.retry")}
                    </Button>
                  ) : row.status === "ready" ? (
                    <span className="nt-post-agents-ready">
                      <Icon name="status.check" size={13} />
                      <span>{t("harnesses.ready")}</span>
                    </span>
                  ) : card && (row.status === "signIn" || row.status === "unavailable") ? (
                    <Button
                      bare
                      type="button"
                      className="nt-post-agents-btn"
                      aria-expanded={open}
                      onClick={() => setSigningIn(open ? undefined : row.harness)}
                    >
                      {open ? t("turn.signIn.cancel") : t("harnesses.signIn")}
                    </Button>
                  ) : row.status === "signIn" && row.login ? (
                    <Button
                      bare
                      type="button"
                      className="nt-post-agents-btn"
                      onClick={() => runSignIn(row, row.login!)}
                    >
                      {t("harnesses.signIn")}
                    </Button>
                  ) : row.status === "notInstalled" && row.install ? (
                    <Button
                      bare
                      type="button"
                      className="nt-post-agents-btn"
                      onClick={() => runInstall(row, row.install!)}
                    >
                      {t("harnesses.install")}
                    </Button>
                  ) : (
                    <Button bare type="button" className="nt-post-agents-btn" onClick={() => openModelSettings()}>
                      {nt("postOnboarding.connectAction")}
                    </Button>
                  )}
                </div>
              </li>
              {open && card && (
                <li className="nt-post-agents-signin" data-harness={row.harness}>
                  <CloudSignIn
                    signIn={card}
                    rowId={undefined}
                    prompt={undefined}
                    onSignedIn={() => {
                      setSigningIn(undefined);
                      void rescan(row);
                    }}
                  />
                </li>
              )}
            </Fragment>
          );
        })}
      </ul>
    </section>
  );
}
