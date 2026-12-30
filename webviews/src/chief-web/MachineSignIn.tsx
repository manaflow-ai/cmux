import { useCallback, useEffect, useLayoutEffect, useRef, useState } from "react";
import { isPageHidden, onPageVisibilityChange } from "../ui/visibleInterval";
import { signsInByPage, type LoginAgent, type LoginStart } from "../agent-session/acpmux/cloudAgentLogin";
import { Spinner } from "../agent-session/acpmux/conversation/icons";
import { useT } from "../agent-session/acpmux/i18n";
import { useAutoRetry } from "../agent-session/acpmux/autoRetry";
import { MachineLoginError, type MachineLoginApi, type MachineLoginStatus } from "./machineLogin";
import { ExpiredSession } from "./wire";

type State = {
  phase: "checking" | "ready" | "starting" | "finishing" | "hidden";
  harness?: LoginAgent;
  login?: LoginStart;
  error?: "failed" | "expired" | "badCode" | "busy";
  recover?: boolean;
};
/** This card resumes its existing run at the server; it never submits a chat message. */
export function MachineSignIn({ run, api, onExpired }: { run: string; api: MachineLoginApi; onExpired(): void }) {
  const t = useT();
  const [state, setState] = useState<State>({ phase: "checking" });
  const [code, setCode] = useState("");
  const active = useRef<AbortController | undefined>(undefined);
  const inFlight = useRef<"checking" | "start" | "finish" | "cancel" | undefined>(undefined);
  const alive = useRef(true);
  const expired = useRef(onExpired);
  useLayoutEffect(() => {
    expired.current = onExpired;
  });
  const begin = () => {
    active.current?.abort();
    const controller = new AbortController();
    active.current = controller;
    return controller;
  };
  const current = useCallback(
    (controller: AbortController) => alive.current && !controller.signal.aborted && active.current === controller,
    [],
  );
  const failure = useCallback(
    (error: unknown, controller: AbortController, recover = false) => {
      if (!current(controller)) return;
      inFlight.current = undefined;
      setCode("");
      if (error instanceof ExpiredSession) {
        setState({ phase: "hidden" });
        expired.current();
      } else if (error instanceof MachineLoginError && error.status === 404) setState({ phase: "hidden" });
      else if (
        error instanceof MachineLoginError &&
        (error.status === 410 || error.code === "chief.machine.login_changed")
      )
        setState((old) => ({ ...old, phase: "ready", login: undefined, error: "expired", recover: false }));
      else
        setState((old) => ({
          ...old,
          phase: "ready",
          recover,
          error: error instanceof MachineLoginError && error.status === 409 ? "busy" : "failed",
        }));
    },
    [current],
  );
  const status = useCallback(
    (value: MachineLoginStatus, controller: AbortController) => {
      if (!current(controller)) return;
      inFlight.current = undefined;
      if ("resumed" in value) setState({ phase: "hidden" });
      else setState({ phase: "ready", harness: value.harness, login: value.login ?? undefined });
    },
    [current],
  );
  const refresh = () => {
    if (inFlight.current) return;
    const controller = begin();
    inFlight.current = "checking";
    setState((old) => ({ ...old, phase: "checking", error: undefined }));
    void api.status(run, controller.signal).then(
      (value) => status(value, controller),
      (error) => failure(error, controller),
    );
  };
  const [trackedRun, setTrackedRun] = useState(() => ({ api, run, status, failure }));
  if (
    trackedRun.api !== api ||
    trackedRun.run !== run ||
    trackedRun.status !== status ||
    trackedRun.failure !== failure
  ) {
    setTrackedRun({ api, run, status, failure });
    if (code !== "") setCode("");
    if (state.phase !== "checking" || state.login !== undefined || state.error !== undefined) {
      setState({ phase: "checking" });
    }
  }
  useEffect(() => {
    alive.current = true;
    const controller = new AbortController();
    active.current = controller;
    inFlight.current = "checking";
    void api.status(run, controller.signal).then(
      (value) => status(value, controller),
      (error) => failure(error, controller),
    );
    return () => {
      alive.current = false;
      inFlight.current = undefined;
      active.current?.abort();
    };
  }, [api, run, status, failure]);
  const expiry = state.login?.expiresAtMs;
  useEffect(() => {
    if (expiry === undefined || state.phase === "finishing") return;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let done = false;
    let stopVisibility: (() => void) | undefined;
    const clearPending = () => {
      if (timer !== undefined) {
        clearTimeout(timer);
        timer = undefined;
      }
    };
    const expireNow = () => {
      if (done) return;
      done = true;
      clearPending();
      stopVisibility?.();
      stopVisibility = undefined;
      active.current?.abort();
      inFlight.current = undefined;
      setCode("");
      setState((old) => ({
        ...old,
        phase: "ready",
        login: undefined,
        error: "expired",
        recover: false,
      }));
    };
    const schedule = (now: number) => {
      if (done) return;
      clearPending();
      if (typeof document !== "undefined" && isPageHidden(document)) return;
      const remaining = expiry - now;
      if (remaining <= 0) {
        expireNow();
        return;
      }
      // timeout: expire login challenge at its deadline while page is visible
      timer = setTimeout(
        () => {
          timer = undefined;
          const left = expiry - Date.now();
          if (left > 0) {
            schedule(Date.now());
            return;
          }
          expireNow();
        },
        Math.min(2_147_483_647, remaining),
      );
    };
    const initialNow = Date.now();
    if (typeof document !== "undefined") {
      stopVisibility = onPageVisibilityChange((hidden) => {
        if (done) return;
        if (hidden) clearPending();
        else schedule(Date.now());
      }, document);
    }
    schedule(initialNow);
    return () => {
      done = true;
      clearPending();
      stopVisibility?.();
      stopVisibility = undefined;
    };
  }, [expiry, state.phase]);
  const start = () => {
    if (inFlight.current) return;
    const controller = begin();
    inFlight.current = "start";
    setCode("");
    setState((old) => ({ ...old, phase: "starting", error: undefined, recover: false }));
    void api.start(run, controller.signal).then(
      (login) => {
        if (!current(controller)) return;
        inFlight.current = undefined;
        setState((old) => ({ ...old, phase: "ready", login }));
        // Browsers may block a popup after the request; the same validated link stays visible.
        window.open(login.url, "_blank", "noopener,noreferrer");
      },
      (error) => failure(error, controller),
    );
  };
  const finish = () => {
    if (!state.login || inFlight.current) return;
    const controller = begin();
    inFlight.current = "finish";
    const submitted = state.recover ? undefined : code.trim() || undefined;
    setCode("");
    setState((old) => ({ ...old, phase: "finishing", error: undefined }));
    void api.finish(run, state.login.loginId, submitted, controller.signal).then(
      (value) => {
        if (!current(controller)) return;
        inFlight.current = undefined;
        if (value.signedIn) setState({ phase: "hidden" });
        else setState((old) => ({ ...old, phase: "ready", error: "badCode", recover: false }));
      },
      (error) => failure(error, controller, true),
    );
  };
  const cancel = () => {
    if (!state.login || (inFlight.current && inFlight.current !== "finish")) return;
    const loginId = state.login.loginId;
    const controller = begin();
    inFlight.current = "cancel";
    setCode("");
    setState((old) => ({ ...old, phase: "starting", error: undefined }));
    void api.cancel(run, loginId, controller.signal).then(
      () => {
        if (!current(controller)) return;
        inFlight.current = undefined;
        setState((old) => ({ phase: "ready", harness: old.harness }));
      },
      (error) => failure(error, controller),
    );
  };
  // Until the run's status has been read there is no harness, so nothing for the person to choose: a
  // failed read is read again on its own, and only one that lasts the deadline says a quiet line (no
  // Retry). A failed start or finish keeps its sign-in button: that is the person's call.
  const unread = !state.harness && !state.login;
  const { stillTrying } = useAutoRetry(unread && state.phase === "ready" && state.error ? state : undefined, refresh, {
    busy: unread && state.phase === "checking",
  });
  if (state.phase === "hidden") return null;
  const busy = state.phase !== "ready";
  // This card runs only a page sign-in: a key-only agent's (Gemini, OpenCode) is the chat card's.
  const pageAgent = state.harness && signsInByPage(state.harness) ? state.harness : undefined;
  const title =
    state.harness === "codex"
      ? t("turn.signIn.codex")
      : state.harness === "claude"
        ? t("turn.signIn.claude")
        : state.harness === "grok"
          ? t("turn.signIn.grok")
          : state.harness === "cursor"
            ? t("turn.signIn.cursor")
            : t("needsYou.chief");
  return (
    <section className="chief-machine-login" aria-label={title} data-testid="chief-machine-login" aria-busy={busy}>
      <div className="chief-machine-login__heading">
        <strong>{title}</strong>
        {busy && <Spinner size={16} />}
      </div>
      {state.error && !unread && <p role="alert">{t(`turn.signIn.error.${state.error}`)}</p>}
      {unread && stillTrying && <p>{t("chiefWeb.signIn.stillChecking")}</p>}
      {state.login && (
        <>
          <a href={state.login.url} target="_blank" rel="noopener noreferrer" referrerPolicy="no-referrer">
            {t("turn.signIn.openPage")}
          </a>
          <p>{state.login.needsCode ? t("turn.signIn.pasteCode") : t("turn.signIn.enterCode")}</p>
          {state.login.userCode && (
            <div className="chief-machine-login__device">
              <code>{state.login.userCode}</code>
              <button
                type="button"
                onClick={() => {
                  void navigator.clipboard?.writeText(state.login!.userCode!).catch(() => undefined);
                }}
              >
                {t("turn.signIn.copyCode")}
              </button>
            </div>
          )}
          {state.login.needsCode && !state.recover && (
            <label>
              {t("turn.signIn.codeLabel")}
              <input
                type="text"
                aria-label={t("turn.signIn.codeLabel")}
                autoComplete="off"
                autoCapitalize="none"
                spellCheck={false}
                value={code}
                onChange={(event) => setCode(event.target.value)}
                disabled={busy}
                placeholder={t("turn.signIn.codeLabel")}
              />
            </label>
          )}
          <div className="chief-machine-login__actions">
            <button
              type="button"
              className="chief-web__action"
              onClick={finish}
              disabled={busy || (!!state.login.needsCode && !state.recover && !code.trim())}
            >
              {t("turn.continue")}
            </button>
            <button type="button" onClick={cancel} disabled={state.phase === "starting" || state.phase === "checking"}>
              {t("turn.signIn.cancel")}
            </button>
          </div>
        </>
      )}
      {/* retry-prompt-ok: starts a sign-in (opens the provider's page), or checks again once the person
          has set the agent's key: theirs to do. Before the run's status is read there is no button. */}
      {!state.login && state.harness && (
        <button type="button" className="chief-web__action" disabled={busy} onClick={pageAgent ? start : refresh}>
          {pageAgent ? title : t("turn.retry")}
        </button>
      )}
    </section>
  );
}
