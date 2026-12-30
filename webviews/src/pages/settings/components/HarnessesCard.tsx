// Agents > Harnesses (cx-mg91): the coding agents this app's acpmux can start, from the host's
// `cmux.settings.harnesses.state` (it reads acpmux's `_acpmux/harnesses`), live through
// cmux.settings.harnesses.changed. Sign In and Check open a terminal tab of the focused pane
// running `acpmux harness login <id>` (`--status` for Check), so the agent's own sign-in runs
// where the person sees it; Browse ACP Registry runs `acpmux harness registry` the same way.
// Health (cx-ny85, `_acpmux/harness/health`): the installed and newest versions, a sign-out the
// daemon has evidence for, and Update / Update all, which start owner-bound terminal jobs.
// An update that needs sudo shows its exact command instead of a button.
// Accounts (`_acpmux/accounts`, when the daemon has it): a provider row says "Authenticated · <plan>"
// for the CLI's own login and lists every account routing may use under it (ProviderAccounts).
// Logins done right (Leo, 2026-11-22: "we want that for anywhere and everywhere we have codex stuff,
// and extremely convieniently tightly integrated claude stuff ... this is simply logins, done
// righr."): on a host that signs in in place (useSettingsSignIn), a Codex or Claude row's Sign In
// and its accounts' Sign In and Add account show the sign-in card under the row (the code, the
// provider's page beside the window) instead of a terminal tab; an older daemon still gets the tab.
import { useReleaseFlag } from "../../../experiments/releaseFlags";
import { isParticle } from "../../../experiments/particleGate";
import { useCallback, useEffect, useId } from "react";
import { Button } from "../../../ui/Button";
import { Switch } from "../../../ui/Switch";
import { subscribePageVisibilityWake } from "../../../ui/pageVisibilityWake";
import { isPageHidden } from "../../../ui/visibleInterval";
import { agentDisplayName } from "../../../agent-session/acpmux/agents";
import { installName, oneRowPerInstall } from "../../../agent-session/acpmux/harnessInstalls";
import { AgentMark } from "../../../agent-session/shared/AgentMark";
import { useRowState, useSettingsSelector, useStore } from "../context";
import {
  accountRows,
  accountsFor,
  agoText,
  newestCheck,
  offersUpdate,
  planName,
  primaryAccount,
  updatable,
  updateUnsettled,
} from "../harnesses";
import type { HarnessRow, HarnessesState, ProviderAccount } from "../ops";
import { locale, t } from "../strings";
import { ProviderAccounts } from "./ProviderAccounts";
import { DeviceSignInCard } from "../../shared/signIn/DeviceSignInCard";
import { useSettingsSignIn } from "./useSettingsSignIn";

/** The account families the in-place card signs a harness row in to. */
const CARD_FAMILIES = new Set(["codex", "claude"]);

const SOURCES = new Set(["managed", "user-file", "cmux-json", "registry", "path", "config"]);
const EMPTY_HARNESSES: HarnessRow[] = [];
const EMPTY_JOBS: NonNullable<HarnessesState["jobs"]> = [];

function sourceText(row: HarnessRow): string {
  return t(`settingsWindow.harnesses.source.${SOURCES.has(row.source) ? row.source : "config"}`);
}

function jobText(job: NonNullable<HarnessesState["jobs"]>[number]): string {
  if (job.state === "created") return t("settingsWindow.harnesses.jobCreated");
  if (job.state === "pending") return t("settingsWindow.harnesses.jobPending");
  if (job.state === "exited" && job.exit_code !== undefined)
    return t("settingsWindow.harnesses.jobExit", job.exit_code);
  if (job.state === "exited" && job.signal !== undefined) return t("settingsWindow.harnesses.jobSignal", job.signal);
  // A lost creation reply (`unknown`) and an end without a process result (`outcome: "unknown"`).
  return t("settingsWindow.harnesses.jobUnknown");
}

/** Whether a row has an update card: outdated, both versions known, and a way to update it. */
const hasUpdate = (row: HarnessRow): boolean => !!row.outdated && !!row.version && !!row.latest && !!row.update;

function HarnessUpdateCard({ row, harnesses }: { row: HarnessRow; harnesses: HarnessesState | null }) {
  const store = useStore();
  // A profile that runs another agent's binary (acpmux's `cmux` runs `claude`) is named for it.
  const name = installName(row, (id) => row.name ?? agentDisplayName(id));
  const safeUpdate = offersUpdate(row);
  const titleId = useId();
  const unsettled = updateUnsettled(harnesses, row.id);
  if (!row.outdated || !row.version || !row.latest || !row.update) return null;
  return (
    <article className="harness-update-card" data-harness-update-card={row.id}>
      <div className="harness-update-card-copy">
        <strong id={titleId}>{t("settingsWindow.harnesses.updateCard.title", name)}</strong>
        <p className="row-help">{t("settingsWindow.harnesses.updateCard.detail", row.version, row.latest)}</p>
        {row.update.elevated && <p className="row-help">{t("settingsWindow.harnesses.updateElevated")}</p>}
        {!safeUpdate && !row.update.elevated && (
          <p className="row-help">{t("settingsWindow.harnesses.updateCard.manual", name)}</p>
        )}
        {!safeUpdate && (
          <code className="font-mono selectable" data-harness-update-command="">
            {row.update.command}
          </code>
        )}
      </div>
      {safeUpdate && (
        <Button
          type="button"
          className="button"
          data-harness-action="updateCard"
          aria-describedby={titleId}
          disabled={unsettled}
          onClick={() => void store.runHarnesses({ action: "update", id: row.id })}
        >
          {t("settingsWindow.harnesses.update")}
        </Button>
      )}
    </article>
  );
}

/** "Authenticated · ChatGPT Pro" for the CLI's own login, or "Not signed in". */
function authLine(family: string, account: ProviderAccount): string {
  if (!account.signedIn) return t("settingsWindow.harnesses.notAuthenticated");
  const plan = planName(family, account.plan);
  return plan ? t("settingsWindow.harnesses.authenticatedPlan", plan) : t("settingsWindow.harnesses.authenticated");
}

function Row({ row, family }: { row: HarnessRow; family: string | null }) {
  const store = useStore();
  const harnesses = useSettingsSelector((state) => state.harnesses);
  const accounts = family ? accountsFor(harnesses, family) : null;
  const primary = primaryAccount(accounts);
  const name = row.name ?? agentDisplayName(row.id);
  const terminal = row.kind === "terminal";
  // Every row has a Check and a Sign In: each names its harness for assistive tech.
  const titleId = useId();
  // A finished sign-in reads the row's health again, so "Signed out" goes with it.
  const signIn = useSettingsSignIn(() => void store.runHarnesses({ action: "refresh", recheck: true }));
  const cardFamily = signIn.inPlace && family && CARD_FAMILIES.has(family) ? (family as "codex" | "claude") : null;
  const signInRow = () => {
    const inTerminal = () => void store.runHarnesses({ action: "signIn", id: row.id });
    // The CLI's own login is the row's: the card signs that account in, where the CLI keeps it.
    if (cardFamily && primary) signIn.begin(cardFamily, primary.id, inTerminal);
    else inTerminal();
  };
  return (
    <div className="row accounts-row" data-harness={row.id}>
      <div className="row-main">
        <span className="accounts-mark" aria-hidden="true">
          <AgentMark agent={row.id} size={16} />
        </span>
        <div className="row-label">
          <div className="row-title" id={titleId}>
            {name}
          </div>
          <div className="row-help">
            {row.id === name.toLowerCase() ? sourceText(row) : `${row.id} · ${sourceText(row)}`}
          </div>
          {family && primary && (
            <div className="row-help" data-harness-account-auth={primary.signedIn ? "signedIn" : "signedOut"}>
              {authLine(family, primary)}
            </div>
          )}
          {row.version && (
            <div className="row-help" data-harness-version="">
              {row.outdated && row.latest
                ? t("settingsWindow.harnesses.versionOutdated", row.version, row.latest)
                : t("settingsWindow.harnesses.version", row.version)}
            </div>
          )}
          {row.outdated && row.update?.elevated && (
            <>
              <div className="row-help">{t("settingsWindow.harnesses.updateElevated")}</div>
              {/* The command is a value to copy, on its own line, not part of the description. */}
              <div className="row-help selectable">
                <code className="font-mono" data-harness-command="">
                  {row.update.command}
                </code>
              </div>
            </>
          )}
          {row.update && !row.update.elevated && (
            <label className="row-help harness-auto">
              <Switch
                size="sm"
                data-harness-auto=""
                aria-label={t("settingsWindow.harnesses.autoUpdate")}
                checked={row.autoUpdate ?? false}
                aria-describedby={titleId}
                onCheckedChange={(on) => void store.runHarnesses({ action: "autoUpdate", id: row.id, on })}
              />
              {t("settingsWindow.harnesses.autoUpdate")}
            </label>
          )}
          {row.lastAutoUpdate && !row.lastAutoUpdate.ok && (
            <div className="row-error" data-harness-auto-failed="">
              {t("settingsWindow.harnesses.autoUpdateFailed", row.lastAutoUpdate.detail)}
            </div>
          )}
          {(row.auth === "signedOut" || row.auth === "expired") && (
            <div className="row-error" data-harness-auth={row.auth}>
              {t("settingsWindow.harnesses.signedOut")}
            </div>
          )}
          {row.problem && <div className="row-error">{row.problem}</div>}
        </div>
        <div className="row-control">
          {offersUpdate(row) && (
            <Button
              type="button"
              className="button"
              data-harness-action="update"
              disabled={updateUnsettled(harnesses, row.id)}
              aria-describedby={titleId}
              onClick={() => void store.runHarnesses({ action: "update", id: row.id })}
            >
              {t("settingsWindow.harnesses.update")}
            </Button>
          )}
          {terminal ? (
            <span className="badge">{t("settingsWindow.harnesses.terminalOnly")}</span>
          ) : (
            <>
              <Button
                type="button"
                className="button"
                data-harness-action="check"
                aria-describedby={titleId}
                onClick={() => void store.runHarnesses({ action: "check", id: row.id })}
              >
                {t("settingsWindow.harnesses.check")}
              </Button>
              <Button
                type="button"
                className="button"
                data-harness-action="signIn"
                aria-describedby={titleId}
                onClick={signInRow}
              >
                {t("settingsWindow.harnesses.signIn")}
              </Button>
            </>
          )}
        </div>
      </div>
      {signIn.running && (
        <div className="harness-sign-in" data-harness-sign-in={signIn.running.family}>
          <DeviceSignInCard family={signIn.running.family} view={signIn.running.view} look="inline" {...signIn.card} />
        </div>
      )}
      {family && accounts && accounts.length > 0 && (
        <ProviderAccounts family={family} accounts={accounts} signIn={cardFamily ? signIn : undefined} />
      )}
    </div>
  );
}

export function HarnessesCard() {
  const store = useStore();
  const harnesses = useSettingsSelector((state) => state.harnesses);
  // A harness that runs Particle's inference is left out while its release flag is off (experiments/particleGate.ts).
  const particleOn = useReleaseFlag("particleInferenceRelease");
  const rawHarnesses = harnesses?.harnesses ?? EMPTY_HARNESSES;
  const listed = particleOn ? rawHarnesses : rawHarnesses.filter((row) => !isParticle(row));
  const { value: previewFeatures } = useRowState("labs.previewFeatures");
  const showUpdateCard = previewFeatures === true;
  const outdated = updatable(
    harnesses && (listed === harnesses.harnesses ? harnesses : { ...harnesses, harnesses: listed }),
  );
  const families = accountRows(harnesses);
  const checked = newestCheck(harnesses);
  const ago = checked === null ? null : agoText(checked, Date.now(), locale());
  // Read again when the card mounts (a stable callback ref runs once per mount), like Accounts:
  // a harness installed since the last visit shows.
  const mounted = useCallback(
    (node: HTMLElement | null) => {
      if (!node) return;
      void store.runHarnesses({ action: "refresh" });
      // Whether the host signs in in place (`accounts.signInAccounts`): the rows' Sign In use the card.
      void store.refreshAccounts();
    },
    [store],
  );
  // An account's sign-in or sign-out runs in a terminal tab, like Accounts' logins: coming back to
  // Settings (its window, or its tab) reads the accounts again (the host ignores it when none ran).
  useEffect(() => {
    const focused = () => {
      if (!isPageHidden(document)) void store.runHarnesses({ action: "focus" });
    };
    window.addEventListener("focus", focused);
    const stopVisibility = subscribePageVisibilityWake(focused);
    return () => {
      window.removeEventListener("focus", focused);
      stopVisibility();
    };
  }, [store]);
  return (
    <section className="group" data-card="harnesses" ref={mounted}>
      <h3 className="group-title">{t("settingsWindow.harnesses.title")}</h3>
      <div className="accounts-header">
        {checked !== null && (
          <span className="row-help" data-harnesses-checked="">
            {ago ? t("settingsWindow.harnesses.checkedAgo", ago) : t("settingsWindow.harnesses.checkedJustNow")}
          </span>
        )}
        <Button
          type="button"
          className="button"
          data-harness-action="refresh"
          disabled={harnesses?.loading ?? false}
          onClick={() => void store.runHarnesses({ action: "refresh", recheck: true })}
        >
          {t("settingsWindow.harnesses.refresh")}
        </Button>
        <Button
          type="button"
          className="button"
          data-harness-action="registry"
          disabled={harnesses?.problem === "unavailable"}
          onClick={() => void store.runHarnesses({ action: "registry" })}
        >
          {t("settingsWindow.harnesses.registry")}
        </Button>
        {outdated.length > 0 && (
          <Button
            type="button"
            className="button"
            data-harness-action="updateAll"
            onClick={() => void store.runHarnesses({ action: "updateAll" })}
          >
            {t("settingsWindow.harnesses.updateAll")}
          </Button>
        )}
      </div>
      {showUpdateCard && harnesses && !harnesses.problem && (
        <div className="harness-update-cards" data-harness-update-cards="">
          {/* One card per installed binary: two profiles that run one are one update (msg 42278). */}
          {oneRowPerInstall(listed.filter(hasUpdate)).map((row) => (
            <HarnessUpdateCard key={row.id} row={row} harnesses={harnesses} />
          ))}
        </div>
      )}
      {(harnesses?.jobs ?? EMPTY_JOBS).map((job, index) => (
        <div key={`${job.machine}:${job.terminal ?? index}`} className="row-help" data-agent-update-job={job.state}>
          <output>
            {agentDisplayName(job.cli)}
            {" · "}
            {jobText(job)}
          </output>
          {job.can_resume && job.intent_key && job.state === "unknown" && !job.terminal && (
            <Button
              type="button"
              className="button"
              data-harness-action="resumeUpdate"
              onClick={() => void store.runHarnesses({ action: "resumeUpdate", intent: job.intent_key })}
            >
              {t("settingsWindow.harnesses.resumeUpdate")}
            </Button>
          )}
          {job.can_dismiss && job.intent_key && job.state === "unknown" && !job.terminal && (
            <Button
              type="button"
              className="button"
              data-harness-action="dismissUpdate"
              onClick={() => void store.runHarnesses({ action: "dismissUpdate", intent: job.intent_key })}
            >
              {t("settingsWindow.harnesses.dismissUpdate")}
            </Button>
          )}
        </div>
      ))}
      {harnesses?.problem && (
        <div className="row-error" data-harnesses-problem={harnesses.problem}>
          {t(`settingsWindow.harnesses.problem.${harnesses.problem}`)}
        </div>
      )}
      {harnesses && !harnesses.problem && listed.length === 0 && !harnesses.loading && (
        <div className="row-help" data-harnesses-empty="">
          {t("settingsWindow.harnesses.empty")}
        </div>
      )}
      {harnesses?.loading && !harnesses.problem && listed.length === 0 && (
        <div className="row-help" data-harnesses-checking="">
          {t("settingsPage.agents.checking")}
        </div>
      )}
      {harnesses && listed.length > 0 && (
        <div className="rows">
          {listed.map((row) => (
            <Row key={row.id} row={row} family={families.get(row.id) ?? null} />
          ))}
        </div>
      )}
    </section>
  );
}
