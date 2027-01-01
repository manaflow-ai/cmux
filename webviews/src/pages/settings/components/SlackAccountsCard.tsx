// Slack is an invariant product name; all connection copy uses the Settings catalog.
import { useEffect, useMemo, useRef, useState, useSyncExternalStore } from "react";
import { subscribePageVisibilityWake } from "../../../ui/pageVisibilityWake";
import { isPageHidden } from "../../../ui/visibleInterval";
import { useSearch } from "@tanstack/react-router";
import { shallowEqual, useSettingsRouter, useSettingsSelector, useStore } from "../context";
import { stringifySettingsSearch, type SettingsSearch } from "../router";
import { Button } from "../../../ui/Button";
import { Input } from "../../../ui/Input";
import { BOT_NAME_MAX, SlackConnectionController, type SlackState } from "../slackConnection";
import { t } from "../strings";
import { SlackAwakeController } from "../slackAwake";
import { SlackAwakeCard } from "./SlackAwakeCard";

function SlackMark() {
  return (
    <span className="accounts-service-icon" aria-hidden="true">
      <svg viewBox="0 0 24 24" width="20" height="20" fill="none">
        <path
          d="M6.1 15.1a2 2 0 1 1-2-2h2v2Zm1 0a2 2 0 0 1 4 0v5a2 2 0 1 1-4 0v-5Z"
          fill="#E01E5A" /* colour-allow: official Slack brand mark */
        />
        <path
          d="M9.1 6.1a2 2 0 1 1 2-2v2h-2Zm0 1a2 2 0 0 1 0 4h-5a2 2 0 1 1 0-4h5Z"
          fill="hsl(193.9 86.1% 57.6%)" /* colour-allow: official Slack brand mark */
        />
        <path
          d="M18.1 9.1a2 2 0 1 1 2 2h-2v-2Zm-1 0a2 2 0 0 1-4 0v-5a2 2 0 1 1 4 0v5Z"
          fill="#2EB67D" /* colour-allow: official Slack brand mark */
        />
        <path
          d="M15.1 18.1a2 2 0 1 1-2 2v-2h2Zm0-1a2 2 0 0 1 0-4h5a2 2 0 1 1 0 4h-5Z"
          fill="#ECB22E" /* colour-allow: official Slack brand mark */
        />
      </svg>
    </span>
  );
}

let cachedUtcDay = -1;
let cachedUtcIso = "";

function utcTodayIso(): string {
  const day = Math.floor(Date.now() / 86_400_000);
  if (day !== cachedUtcDay) {
    cachedUtcDay = day;
    cachedUtcIso = new Date(day * 86_400_000).toISOString().slice(0, 10);
  }
  return cachedUtcIso;
}

function teamNames(teams: SlackState["teams"]): string {
  if (teams.length === 0) return "";
  if (teams.length === 1) return teams[0]!.name;
  let out = teams[0]!.name;
  for (let i = 1; i < teams.length; i += 1) out += ` · ${teams[i]!.name}`;
  return out;
}

export function SlackAccountsCard() {
  // Remount for account/team changes so late replies cannot cross identities.
  const { scope, cmuxSignedOut } = useSettingsSelector((state) => {
    const d = state.accounts?.cmux.detail;
    const k = state.accounts?.cmux.statusKind;
    const options = state.accounts?.teams?.options;
    let team: string | undefined;
    if (options) {
      for (let i = 0; i < options.length; i += 1) {
        if (options[i]!.active) {
          team = options[i]!.id;
          break;
        }
      }
    }
    return {
      scope: `${d == null ? "-" : `${d.length}:${d}`},${k ?? "-"},${team === undefined ? "-" : `${team.length}:${team}`}`,
      cmuxSignedOut: state.accounts ? state.accounts.cmux.statusKind !== "success" : false,
    };
  }, shallowEqual);
  return <SlackAccountConnection key={scope} cmuxSignedOut={cmuxSignedOut} />;
}

function SlackAccountConnection({ cmuxSignedOut }: { cmuxSignedOut: boolean }) {
  const store = useStore();
  const router = useSettingsRouter();
  const search = useSearch({ strict: false }) as SettingsSearch;
  const consumed = useRef<string | undefined>(undefined);
  const controller = useMemo(() => new SlackConnectionController(store.slackCalls), [store]);
  const state = useSyncExternalStore(controller.subscribe, controller.getSnapshot, controller.getSnapshot);
  useEffect(() => {
    if (cmuxSignedOut) return;
    void controller.refresh();
    const focused = () => {
      if (!isPageHidden(document)) void controller.refresh();
    };
    window.addEventListener("focus", focused);
    const stopVisibility = subscribePageVisibilityWake(focused);
    return () => {
      controller.dispose();
      window.removeEventListener("focus", focused);
      stopVisibility();
    };
  }, [cmuxSignedOut, controller, store]);
  useEffect(() => {
    if (cmuxSignedOut || !search.slack || !search.open || consumed.current === search.open) return;
    consumed.current = search.open;
    const { slack, open: _open, ...remaining } = search;
    router.history.replace(`/settings/accounts${stringifySettingsSearch(remaining)}`);
    if (slack === "connect") void controller.connect();
    else void controller.refresh(true);
  }, [cmuxSignedOut, controller, router, search]);
  return (
    <>
      <SlackConnectionRow
        state={state}
        cmuxSignedOut={cmuxSignedOut}
        createOwnBot={(name, token) => void controller.createOwnBot(name, token)}
        openTokenPage={() => void controller.openTokenPage()}
        connect={() => void controller.connect()}
        disconnect={() => void controller.disconnect()}
        refresh={() => void controller.refresh()}
      />
      {!cmuxSignedOut && state.teams.length > 0 && <SlackAwakeSection />}
    </>
  );
}

/** RFD 0123: the default Chief's Slack allowance, once a Slack team is connected. */
function SlackAwakeSection() {
  const store = useStore();
  const controller = useMemo(() => new SlackAwakeController(store.slackCalls), [store]);
  const state = useSyncExternalStore(controller.subscribe, controller.getSnapshot, controller.getSnapshot);
  useEffect(() => {
    void controller.refresh();
    const focused = () => {
      if (!isPageHidden(document)) void controller.refresh();
    };
    window.addEventListener("focus", focused);
    const stopVisibility = subscribePageVisibilityWake(focused);
    return () => {
      controller.dispose();
      window.removeEventListener("focus", focused);
      stopVisibility();
    };
  }, [controller]);
  if (!state.awake) {
    if (state.phase === "loading" && !state.error) return null;
    return (
      <section className="group" data-card="slack-awake">
        <h3 className="group-title">{t("settingsPage.slack.awake.title")}</h3>
        <div className="rows">
          <div className="row">
            <output className={state.error === "noChief" ? "row-help" : "row-error"}>
              {t(`settingsPage.slack.awake.${state.error ?? "failed"}`)}
            </output>
          </div>
        </div>
      </section>
    );
  }
  return (
    <>
      <SlackAwakeCard
        awake={state.awake}
        names={state.awake.names}
        today={utcTodayIso()}
        busy={state.phase === "saving"}
        setAllowance={(seconds) => void controller.setAllowance(seconds)}
      />
      {state.error === "saveFailed" && (
        <div className="row-error" role="alert" data-slack-awake="save-failed">
          {t("settingsPage.slack.awake.saveFailed")}
        </div>
      )}
    </>
  );
}

export type SlackConnectionActions = {
  connect(): void;
  disconnect(): void;
  refresh(): void;
  createOwnBot(name: string, configToken: string): void;
  openTokenPage(): void;
};

/** The Slack card: calm signed-out state with no red error, single Connect action when signed in. */
export function SlackConnectionRow({
  state,
  cmuxSignedOut = false,
  initialOwnBot = false,
  connect,
  disconnect,
  refresh,
  createOwnBot,
  openTokenPage,
}: { state: SlackState; cmuxSignedOut?: boolean; initialOwnBot?: boolean } & SlackConnectionActions) {
  const [ownBot, setOwnBot] = useState(initialOwnBot);
  const [name, setName] = useState("");
  // The token lives in this field only until it is sent; it is cleared the moment the platform takes it.
  const [token, setToken] = useState("");
  const needsSignIn = cmuxSignedOut || state.error === "signIn";
  const busy =
    !needsSignIn && (state.phase === "loading" || state.phase === "connecting" || state.phase === "disconnecting");
  const connected = !needsSignIn && state.teams.length > 0;
  const waiting = !needsSignIn && state.phase === "awaiting";
  const actionError = state.error && state.error !== "signIn" ? state.error : null;
  const form = ownBot && !connected && !needsSignIn;
  const detail = needsSignIn
    ? "Sign in to cmux first to connect to Slack"
    : waiting
      ? t("settingsPage.slack.awaiting")
      : state.phase === "connecting"
        ? t("settingsPage.slack.connecting")
        : state.phase === "loading"
          ? t("settingsPage.slack.loading")
          : connected
            ? teamNames(state.teams)
            : t("settingsPage.slack.detail");
  const [prevWaiting, setPrevWaiting] = useState(waiting);
  if (prevWaiting !== waiting) {
    setPrevWaiting(waiting);
    if (waiting) setToken("");
  }
  return (
    <section className="group" data-card="slack-connection" aria-busy={busy}>
      <h3 className="group-title">Slack</h3>
      <div className="rows">
        <div className="row accounts-row">
          <div className="row-main">
            <SlackMark />
            <div className="row-label">
              <div className="accounts-title-line">
                <span className="row-title">Slack workspace</span>
                {connected && (
                  <span className="accounts-status" data-status="success">
                    Connected
                  </span>
                )}
              </div>
              <output className="row-help">{detail}</output>
              {state.confirmed && <output className="row-help">{t("settingsPage.slack.connected")}</output>}
              {actionError && (
                <div className="row-error" role="alert">
                  {t(`settingsPage.slack.${actionError}`)}
                </div>
              )}
            </div>
            {!needsSignIn && (
              <div className="row-control accounts-buttons">
                <Button
                  className={
                    connected
                      ? "button accounts-ghost-danger"
                      : waiting || (actionError && !form)
                        ? "button"
                        : "button accounts-connect-btn"
                  }
                  variant={waiting || (actionError && !form) ? "subtle" : "ghost"}
                  danger={connected}
                  data-slack-action="primary"
                  disabled={busy}
                  onClick={waiting || (actionError && !form) ? refresh : connected ? disconnect : connect}
                >
                  {waiting || (actionError && !form)
                    ? t("settingsPage.slack.refresh")
                    : connected
                      ? t("settingsPage.slack.disconnect")
                      : t("settingsPage.slack.connect")}
                  {!connected && !waiting && !(actionError && !form) && (
                    <svg
                      className="accounts-ext-arrow"
                      viewBox="0 0 12 12"
                      width="12"
                      height="12"
                      fill="none"
                      aria-hidden="true"
                    >
                      <path
                        d="M3.5 8.5 8.5 3.5M4.5 3.5h4v4"
                        stroke="currentColor"
                        strokeWidth="1.4"
                        strokeLinecap="round"
                        strokeLinejoin="round"
                      />
                    </svg>
                  )}
                </Button>
              </div>
            )}
          </div>
          {!needsSignIn && !connected && !waiting && !actionError && (
            <div className="accounts-sub-action">
              <Button
                bare
                className="accounts-inline-link"
                data-slack-action="own-bot"
                aria-expanded={ownBot}
                disabled={busy}
                onClick={() => setOwnBot((open) => !open)}
              >
                {t("settingsPage.slack.ownBot.toggle")}
              </Button>
            </div>
          )}
        </div>
        {form && !waiting && (
          <form
            className="row accounts-form"
            data-slack-form="own-bot"
            onSubmit={(event) => {
              event.preventDefault();
              if (!busy) createOwnBot(name, token);
            }}
          >
            <label className="row-label">
              <span className="row-title">{t("settingsPage.slack.ownBot.name")}</span>
              <Input
                className="field"
                type="text"
                autoComplete="off"
                spellCheck={false}
                maxLength={BOT_NAME_MAX}
                placeholder={"cmux"}
                value={name}
                onChange={(event) => setName(event.target.value)}
              />
            </label>
            <label className="row-label">
              <span className="row-title">{t("settingsPage.slack.ownBot.token")}</span>
              <Input
                className="field"
                type="password"
                autoComplete="off"
                autoCapitalize="off"
                spellCheck={false}
                placeholder="xoxe.xoxp-…"
                value={token}
                onChange={(event) => setToken(event.target.value)}
              />
              <span className="row-help">
                {t("settingsPage.slack.ownBot.tokenHelp")}{" "}
                <Button className="link-button" variant="ghost" size="sm" type="button" onClick={openTokenPage}>
                  api.slack.com/apps
                </Button>
              </span>
            </label>
            <div className="accounts-buttons">
              <Button
                className="button accounts-primary-btn"
                variant="solid"
                type="submit"
                data-slack-action="create"
                disabled={busy || !token}
              >
                {t("settingsPage.slack.ownBot.submit")}
              </Button>
              <Button className="button" variant="subtle" type="button" onClick={() => setOwnBot(false)}>
                {t("settingsPage.cancel")}
              </Button>
            </div>
          </form>
        )}
      </div>
    </section>
  );
}
