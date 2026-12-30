import { loginTerminal } from "../loginTerminal";
import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { useEscapeCloses } from "../../../ui/escapeDismiss";
import { startVisibleInterval } from "../../../ui/visibleInterval";
import { AgentMark } from "../../shared/AgentMark";
import { WaitSpinner } from "../conversation/WaitSpinner";
import { confirmedLogin, discoverAfterInstall, type HarnessHealth } from "../harnessHealthNoticeModel";
import { type StringKey, useT } from "../i18n";
import { Icon } from "../icons/Icon";
import { openModelSettings } from "../links";
import type { AcpmuxSnapshot } from "../model";
import type { PickerCatalog } from "../modelCatalogData";
import { harnessRows, type HarnessRow, type HarnessStatus, setupHarnesses } from "./harnessRows";
import { HostCommandFailed, runHostCommand } from "./hostCommand";
import { installFailure, installProgress } from "./installRetry";
import "./harnesses.css";

type Native = (method: string, params?: Record<string, unknown>) => Promise<unknown>;

const STATUS: Record<HarnessStatus, StringKey> = {
  ready: "harnesses.ready",
  signIn: "harnesses.signedOut",
  unavailable: "harnesses.unavailable",
  notInstalled: "harnesses.notInstalled",
  checking: "harnesses.checking",
};

/// What a row is doing in place: a command running (an install or an update, `line` its last
/// output line), a command that failed (`reason` its last line), a command that finished (the row
/// says so if acpmux still cannot run the harness), or a sign-in in a terminal tab the page waits for.
type Progress =
  /// `line`: the command's last output line, or `plain` words for it (the network wait, the second run).
  | { kind: "installing"; line?: string; plain?: boolean }
  /// `retrySignIn`: a rejected sign-in terminal, retried with its saved `login`; `retryLaunch`: a
  /// rejected Start Chat, retried with the row's action; `retryInstall`: a failed install or update
  /// command, which Retry runs again (first-run finding 6), its row text `shown` (plain words) and
  /// `reason` the command's own last line, one hover away.
  | {
      kind: "failed";
      reason: string;
      shown?: string;
      retrySignIn?: boolean;
      login?: string;
      retryLaunch?: boolean;
      retryInstall?: string;
    }
  | { kind: "done" }
  | { kind: "waiting" }
  | { kind: "launching" };

/// How long the page waits for a sign-in started from it.
const SIGN_IN_WAIT_MS = 3 * 60 * 1000;

/// Integrate a harness (cx-uj5g8), in place in the pane: the agent CLIs cmux knows and their state
/// on this Mac, each with one action. Start Chat starts a chat on it in this tab; Sign In runs its
/// login in a terminal tab and the row waits for it; Install… runs its install command in place
/// (its setup page when it has none) and then has acpmux look for it again; a harness acpmux cannot
/// run offers one fix (cx-apoko). Custom harness… starts the chat that wires your own CLI in with
/// `cmux harness guide`, in this tab and folder. Coming back from a terminal tab checks the
/// harnesses again.
async function rescanHarnessHealth(
  id: string,
  installedNow: boolean,
  callNative: Native,
  alive: () => boolean,
  remember: (harness: string, reply: unknown) => HarnessHealth,
  refreshCatalog?: () => Promise<void>,
): Promise<void> {
  try {
    const read = async () => {
      const reply = await callNative("harness.health", { id, refresh: true, rescan: true }).catch(() => undefined);
      const found = (reply as { health?: HarnessHealth } | undefined)?.health;
      return found?.id === id ? found : undefined;
    };
    const result = installedNow ? await discoverAfterInstall(read, alive) : await read();
    if (!alive()) return;
    remember(id, { health: result });
    await refreshCatalog?.();
  } catch {
    // The row shows what the catalog says.
  }
}

async function runHarnessInstall(
  row: HarnessRow,
  command: string,
  ctx: {
    callNative: Native;
    inFolder: { cwd?: string };
    alive: () => boolean;
    t: ReturnType<typeof useT>;
    mark: (harness: string, next: Progress | undefined) => void;
    onLine: (line: string) => void;
    rescan: (row: HarnessRow, installedNow?: boolean) => Promise<void>;
  },
): Promise<void> {
  try {
    // Straight from the click: the host runs a command only on the user's gesture. The page
    // closing stops the command with it (another open offers Install again).
    const ended = await runHostCommand(ctx.callNative, command, {
      ...ctx.inFolder,
      alive: ctx.alive,
      onLine: ctx.onLine,
    });
    if (ended === "stopped" || !ctx.alive()) return;
    await ctx.rescan(row, row.status === "notInstalled");
    ctx.mark(row.harness, { kind: "done" });
  } catch (error) {
    // The installer's last line becomes plain words (a dropped network, a terminal-only hint
    // such as "--force"); the line itself stays in the tooltip. retry-prompt-ok: Retry runs the install again.
    const line = error instanceof HostCommandFailed ? error.line : undefined;
    const reason =
      error instanceof HostCommandFailed
        ? (error.line ?? ctx.t("harnesses.commandFailed"))
        : error instanceof Error
          ? error.message
          : String(error);
    ctx.mark(row.harness, {
      kind: "failed",
      reason,
      shown:
        error instanceof HostCommandFailed
          ? installFailure(line, ctx.t)
          : ctx.t("harnesses.commandFailedBecause", { reason }),
      retryInstall: command,
    });
  }
}

function firstLine(text: string): string {
  const nl = text.indexOf("\n");
  return nl < 0 ? text : text.slice(0, nl);
}

export function HarnessesScreen({
  catalog,
  acpmux,
  cwd,
  callNative,
  onClose,
  onStart = onClose,
  onStartChat,
  checking = false,
  refreshCatalog,
  signInPollMs = 3000,
}: {
  catalog: PickerCatalog;
  acpmux: AcpmuxSnapshot["catalog"];
  /// acpmux has not answered with its harnesses yet (the first open after a launch).
  checking?: boolean;
  /// Reads the harness catalog again, after acpmux looked for harnesses again.
  refreshCatalog?(): Promise<void>;
  /// How often a sign-in started from the page is checked.
  signInPollMs?: number;
  /// The chat's folder: where a chat or a login from the page runs.
  cwd?: string;
  callNative: Native;
  onClose(): void;
  /// A chat starts in this tab: the page leaves (and a New Tab page becomes the chat).
  onStart?(): void;
  /// A New Tab setup request continues its pending draft instead of creating an empty chat.
  onStartChat?(harness: string): void;
}) {
  const t = useT();
  const [health, setHealth] = useState<Record<string, HarnessHealth | undefined>>({});
  const [checks, setChecks] = useState(0);
  const [progress, setProgress] = useState<Record<string, Progress | undefined>>({});
  const live = useRef(true);
  const launching = useRef(new Set<string>());
  useEffect(() => {
    live.current = true;
    return () => {
      live.current = false;
    };
  }, []);
  const mark = useCallback((harness: string, next: Progress | undefined) => {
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
  // A failed terminal launch can race with a health refresh that reports the harness ready.
  // Reconcile during render so the stale failure never paints a frame stuck on Sign In.
  let staleFailure = false;
  for (const [harness, state] of Object.entries(progress)) {
    if (state?.kind === "failed" && state.retrySignIn && health[harness]?.auth === "signedIn") {
      staleFailure = true;
      break;
    }
  }
  if (staleFailure) {
    const next = { ...progress };
    for (const [harness, state] of Object.entries(progress)) {
      if (state?.kind === "failed" && state.retrySignIn && health[harness]?.auth === "signedIn") {
        next[harness] = undefined;
      }
    }
    setProgress(next);
  }
  const installed = useMemo(() => {
    const harnesses = catalog.harnesses;
    let out = "";
    for (let i = 0; i < harnesses.length; i += 1) {
      const entry = harnesses[i]!;
      if (entry.installed && (entry.pickable || entry.unavailable)) {
        if (out) out += "\n";
        out += entry.acpmuxHarness ?? entry.id;
      }
    }
    return out;
  }, [catalog]);
  useEffect(() => {
    let live = true;
    for (const id of installed ? installed.split("\n") : [])
      void callNative("harness.health", { id, ...(checks > 0 ? { refresh: true } : {}) })
        .then((reply) => {
          const row = (reply as { health?: HarnessHealth | null } | null)?.health ?? {
            id,
            auth: "unknown" as const,
          };
          if (live) setHealth((current) => ({ ...current, [id]: row }));
        })
        .catch(() => {
          // A failed health read is not evidence of a usable harness. Keep the row actionable.
          if (live) setHealth((current) => ({ ...current, [id]: { id, auth: "unknown" } }));
        });
    return () => {
      live = false;
    };
  }, [callNative, installed, checks]);
  const rows = useMemo(() => harnessRows(catalog, acpmux, health, checking), [acpmux, catalog, checking, health]);
  const needsOf = useMemo(() => {
    const out: Record<string, string> = {};
    for (let i = 0; i < rows.length; i += 1) {
      const row = rows[i]!;
      if (row.needs) out[row.harness] = row.needs.harness;
    }
    return out;
  }, [rows]);
  let waiting = "";
  for (const harness in progress) {
    if (Object.hasOwn(progress, harness) && progress[harness]?.kind === "waiting") {
      if (waiting) waiting += "\n";
      waiting += harness;
    }
  }
  useEffect(() => {
    // A sign-in started here: checked until it lands (the row turns ready) or the wait ends.
    if (!waiting) return;
    const ids = waiting.split("\n");
    const checked = (id: string) => needsOf[id] ?? id;
    const ends = Date.now() + SIGN_IN_WAIT_MS;
    let live = true;
    let busy = false;
    const stop = startVisibleInterval(() => {
      if (busy) return;
      if (Date.now() > ends) {
        for (const id of ids) mark(id, undefined);
        return false;
      }
      busy = true;
      void Promise.all(
        ids.map((id) =>
          callNative("harness.health", { id: checked(id), refresh: true })
            .then((reply) => {
              const health = (reply as { health?: HarnessHealth } | null)?.health;
              if (!live || !confirmedLogin(health, checked(id))) return;
              remember(checked(id), reply);
              mark(id, undefined);
            })
            .catch(() => {
              // Keep the last signed-out evidence and retry within the same bounded wait.
            }),
        ),
      ).finally(() => {
        busy = false;
      });
    }, signInPollMs);
    return () => {
      live = false;
      stop();
    };
  }, [callNative, mark, needsOf, remember, waiting, signInPollMs]);
  useEscapeCloses(true, onClose);
  /// The harness a row's checks ask about: the one it needs, else its own.
  const target = useCallback((row: HarnessRow) => row.needs?.harness ?? row.harness, []);
  /// Rows whose install finished while acpmux still cannot run the harness: coming back to the page
  /// (from a terminal tab, Finder or System Settings) has acpmux look for them again.
  const stuckRows = useMemo(
    () =>
      rows.filter(
        (row) =>
          progress[row.harness]?.kind === "done" && (row.status === "notInstalled" || row.status === "unavailable"),
      ),
    [progress, rows],
  );
  const inFolder = cwd ? { cwd } : {};
  const openDocs = (row: HarnessRow) =>
    void callNative("tab.open", { kind: "browser", text: row.docsUrl, keep: true }).catch(() => undefined);
  /// acpmux looks for harnesses again (PATH and profiles, `rescan`), and the page reads its catalog.
  const rescan = useCallback(
    async (row: HarnessRow, installedNow = false) => {
      const id = target(row);
      await rescanHarnessHealth(id, installedNow, callNative, () => live.current, remember, refreshCatalog);
    },
    [callNative, refreshCatalog, remember, target],
  );
  /// Runs an install or update command in place: the row shows its last output line, and when it
  /// ends well acpmux looks for the harness again; otherwise the row says why.
  const runInPlace = (row: HarnessRow, command: string) => {
    mark(row.harness, { kind: "installing" });
    void runHarnessInstall(row, command, {
      callNative,
      inFolder,
      alive: () => live.current,
      t,
      mark,
      onLine: (line) => {
        const shown = installProgress(line, t);
        mark(row.harness, { kind: "installing", line: shown, plain: shown !== line });
      },
      rescan,
    });
  };
  const checkAgain = useCallback(
    (row: HarnessRow) => {
      mark(row.harness, { kind: "installing" });
      void rescan(row).then(() => mark(row.harness, { kind: "done" }));
    },
    [mark, rescan],
  );
  useEffect(() => {
    // After a Sign In ran in a terminal tab, coming back checks again.
    const recheck = () => {
      setChecks((count) => count + 1);
      for (const row of stuckRows) checkAgain(row);
    };
    window.addEventListener("focus", recheck);
    return () => window.removeEventListener("focus", recheck);
  }, [checkAgain, stuckRows]);
  /// The one fix a row acpmux cannot run offers: its update when acpmux has one that needs no
  /// admin rights (through the channel it was installed with), its setup page, or another look.
  const fixLabel = (row: HarnessRow): string => {
    const update = health[target(row)]?.update;
    if (update?.command && !update.elevated) return t("harnesses.update");
    if (row.docsUrl) return t("harnesses.setupGuide");
    return t("harnesses.checkAgain");
  };
  const runFix = (row: HarnessRow): void => {
    const update = health[target(row)]?.update;
    if (update?.command && !update.elevated) return runInPlace(row, update.command);
    if (row.docsUrl) return openDocs(row);
    checkAgain(row);
  };
  /// Opens a terminal or chat on the host: the row spins (its action disabled) until the host
  /// answers, a second click while it does is ignored, and a rejection stays on the row with its
  /// reason and a retry (`failure`) instead of waiting for a tab that never opened.
  const launch = (
    row: HarnessRow,
    method: string,
    params: Record<string, unknown>,
    started: () => void,
    failure: Partial<Extract<Progress, { kind: "failed" }>>,
  ) => {
    if (launching.current.has(row.harness)) return;
    launching.current.add(row.harness);
    mark(row.harness, { kind: "launching" });
    void callNative(method, params).then(
      () => {
        launching.current.delete(row.harness);
        if (live.current) started();
      },
      (error) => {
        launching.current.delete(row.harness);
        mark(row.harness, {
          ...failure,
          kind: "failed",
          reason: error instanceof Error ? error.message : String(error),
        });
      },
    );
  };
  const retrySignIn = (row: HarnessRow, login: string) =>
    // Keep the original login command. A health refresh can make the row ready before this button
    // is clicked; routing through act(row) then starts a chat instead of retrying the login.
    launch(row, "tab.open", loginTerminal(login, cwd), () => mark(row.harness, { kind: "waiting" }), {
      retrySignIn: true,
      login,
    });
  const act = (row: HarnessRow) => {
    if (row.status === "signIn" && row.login) {
      // `keep`: the page stays beside the new tab and checks again on return (a page with no chat
      // yet would otherwise be replaced by it).
      retrySignIn(row, row.login);
    } else if (row.status === "signIn") {
      // Signed-out evidence without a command must never fall through to Start Chat.
      runFix(row);
    } else if (row.status === "notInstalled" && row.harness === "vercel-ai-gateway") {
      openModelSettings();
    } else if (row.status === "notInstalled" && row.install) {
      runInPlace(row, row.install);
    } else if (row.status === "notInstalled" && row.docsUrl) {
      openDocs(row);
    } else if (row.status === "unavailable") {
      runFix(row);
    } else if (row.status === "ready") {
      if (onStartChat) return onStartChat(row.harness);
      launch(
        row,
        "chat.new",
        { harness: row.harness, ...inFolder },
        () => {
          mark(row.harness, undefined);
          onStart();
        },
        { retryLaunch: true },
      );
    }
  };
  const custom = () => {
    onStart();
    void (async () => {
      await callNative("chat.new", inFolder);
      await callNative("chat.send", { text: t("harnesses.customRequest") });
    })().catch(() => undefined);
  };
  const action = (row: HarnessRow): string | undefined =>
    row.status === "ready"
      ? t("harnesses.startChat")
      : row.status === "signIn" && row.login
        ? t("harnesses.signIn")
        : row.status === "signIn"
          ? fixLabel(row)
          : row.status === "notInstalled" && row.harness === "vercel-ai-gateway"
            ? t("permission.external.openSettings")
            : row.status === "notInstalled" && row.needs && (row.install || row.docsUrl)
              ? t("harnesses.installAgent", { name: row.needs.name })
              : row.status === "notInstalled" && (row.install || row.docsUrl)
                ? row.install
                  ? t("harnesses.install")
                  : t("harnesses.setupGuide")
                : row.status === "unavailable"
                  ? fixLabel(row)
                  : undefined;
  return (
    <section className="acpmux-harnesses" aria-label={t("harnesses.title")}>
      <header className="acpmux-harnesses-head">
        <div className="acpmux-harnesses-heading">
          <h2>{t("harnesses.title")}</h2>
          <p>{t("harnesses.subtitle")}</p>
        </div>
        <button type="button" className="acpmux-harnesses-close" aria-label={t("harnesses.close")} onClick={onClose}>
          <Icon name="action.close" size={14} />
        </button>
      </header>
      <ul className="acpmux-harnesses-list">
        {rows.map((row) => {
          const finished = progress[row.harness];
          // A command that finished while acpmux still cannot run the harness reads as failed.
          const stuck = finished?.kind === "done" && (row.status === "notInstalled" || row.status === "unavailable");
          // Say what is missing (cmux cannot find it here yet) and offer the one-click fix, Check Again
          // (first-run findings row 3: "Finished, but cmux can't run it yet" had no next step).
          // A harness acpmux found but cannot run (an update that finished on a CLI its vendor refuses,
          // Leo, 2026-11-30, on Gemini CLI: "some other bulshit i have no idea") says acpmux's own
          // reason, never that cmux cannot find a program it found.
          const doing: Progress | undefined = stuck
            ? {
                kind: "failed",
                reason:
                  row.status === "unavailable" && row.detail
                    ? firstLine(row.detail)
                    : t("harnesses.installedNotFound", { name: row.needs?.name ?? row.name }),
              }
            : finished?.kind === "done"
              ? undefined
              : finished;
          // retry-prompt-ok: a failed login launch retries the login; a failed install offers Retry, then its setup
          // page or another look; one that finished but still cannot run offers setup or a look.
          const otherFixKind = doing?.kind === "failed" ? (row.docsUrl ? "docs" : "check") : undefined;
          const otherFixLabel =
            otherFixKind === "docs"
              ? t("harnesses.setupGuide")
              : otherFixKind === "check"
                ? t("harnesses.checkAgain")
                : undefined;
          const failedFixKind =
            doing?.kind === "failed"
              ? doing.retrySignIn && doing.login
                ? "signIn"
                : doing.retryLaunch && action(row)
                  ? "act"
                  : doing.retryInstall
                    ? "retryInstall"
                    : stuck
                      ? "check"
                      : otherFixKind
              : undefined;
          const failedFixLabel =
            failedFixKind === "signIn"
              ? t("harnesses.signIn")
              : failedFixKind === "act"
                ? action(row)!
                : failedFixKind === "retryInstall"
                  ? t("harnesses.retry")
                  : failedFixKind === "check"
                    ? t("harnesses.checkAgain")
                    : failedFixKind === "docs"
                      ? t("harnesses.setupGuide")
                      : undefined;
          const hasSetup =
            (!doing || stuck) &&
            Boolean(row.login) &&
            setupHarnesses.has(row.harness) &&
            (row.status === "ready" || row.status === "unavailable") &&
            health[row.harness]?.auth !== "signedIn";
          const secondFixKind =
            doing?.kind === "failed" && doing.retryInstall ? otherFixKind : hasSetup ? "setup" : undefined;
          const secondFixLabel =
            secondFixKind === "setup" ? t("harnesses.signIn") : secondFixKind ? otherFixLabel : undefined;
          const label =
            doing?.kind === "installing" || doing?.kind === "waiting" ? undefined : (failedFixLabel ?? action(row));
          const spinning =
            doing?.kind === "installing" ||
            doing?.kind === "waiting" ||
            doing?.kind === "launching" ||
            row.status === "checking";
          // acpmux's reason can run to several lines: the row shows the first, the tooltip all.
          // Words for the person (a failure, the network wait, what a harness needs) wrap to read in
          // full; an installer's own output line and acpmux's detail stay one line, so a running
          // install never moves the rows below it.
          const oneLine =
            doing?.kind === "installing"
              ? doing.line !== undefined && !doing.plain
              : doing?.kind !== "failed" &&
                !(doing?.kind === "waiting" && row.status === "signIn") &&
                !(row.needs && (row.status === "notInstalled" || row.status === "signIn")) &&
                row.detail !== undefined;
          const status =
            doing?.kind === "installing"
              ? (doing.line ?? t("harnesses.installing"))
              : doing?.kind === "failed"
                ? stuck
                  ? doing.reason
                  : (doing.shown ?? t("harnesses.commandFailedBecause", { reason: doing.reason }))
                : doing?.kind === "waiting" && row.status === "signIn"
                  ? t("harnesses.waitingSignIn")
                  : row.needs && row.status === "notInstalled"
                    ? t("harnesses.needsAgent", { name: row.needs.name })
                    : row.needs && row.status === "signIn"
                      ? t("harnesses.signInFirst", { name: row.needs.name })
                      : row.detail !== undefined
                        ? firstLine(row.detail)
                        : t(STATUS[row.status]);
          return (
            <li
              key={row.harness}
              className="acpmux-harness-row"
              data-harness-row={row.harness}
              data-harness-status={
                doing && (doing.kind !== "waiting" || row.status === "signIn") ? doing.kind : row.status
              }
            >
              <AgentMark agent={row.mark} size={20} reserve />
              <span className="acpmux-harness-text">
                <span className="acpmux-harness-name">{row.name}</span>
                <span
                  className="acpmux-harness-detail"
                  data-harness-detail={oneLine ? "line" : "words"}
                  {...(doing?.kind === "failed" ? { title: doing.reason } : row.detail ? { title: row.detail } : {})}
                >
                  {status}
                </span>
              </span>
              {/* One group: when the words need the row's width, the actions move under them together. */}
              {(spinning || label || secondFixLabel) && (
                <span className="acpmux-harness-actions">
                  {/* Busy takes the action button's place at its size, so starting an install moves
                      nothing (Leo: "wimpy and layout shifted spinner"). */}
                  {spinning && (
                    <span className="acpmux-harness-busy" data-harness-busy role="status" aria-label={status}>
                      <WaitSpinner size={16} className="acpmux-harness-spinner" />
                    </span>
                  )}
                  {label && (
                    <button
                      type="button"
                      className={row.status === "ready" ? "acpmux-harness-action" : "acpmux-harness-action is-primary"}
                      disabled={doing?.kind === "launching"}
                      onClick={() => {
                        if (failedFixKind === "signIn" && doing?.kind === "failed" && doing.login)
                          retrySignIn(row, doing.login);
                        else if (failedFixKind === "retryInstall" && doing?.kind === "failed" && doing.retryInstall)
                          // retry-prompt-ok: runs the install or update command again, a command with side effects.
                          runInPlace(row, doing.retryInstall);
                        else if (failedFixKind === "check") checkAgain(row);
                        else if (failedFixKind === "docs") openDocs(row);
                        else act(row);
                      }}
                    >
                      {label}
                    </button>
                  )}
                  {secondFixLabel && (
                    <button
                      type="button"
                      className="acpmux-harness-action"
                      onClick={() => {
                        if (secondFixKind === "setup" && row.login) retrySignIn(row, row.login);
                        else if (secondFixKind === "docs") openDocs(row);
                        else if (secondFixKind === "check") checkAgain(row);
                      }}
                    >
                      {secondFixLabel}
                    </button>
                  )}
                </span>
              )}
            </li>
          );
        })}
      </ul>
      <button type="button" className="acpmux-harnesses-custom" data-harness-custom onClick={custom}>
        <span className="acpmux-harness-name">{t("harnesses.custom")}</span>
        <span className="acpmux-harness-detail">{t("harnesses.customDetail")}</span>
      </button>
    </section>
  );
}
