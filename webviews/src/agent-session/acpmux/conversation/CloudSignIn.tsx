// A Cloud chat's sign-in on its own machine (Leo 2026-11-01, on the one-click sign-in: "yes those
// are important"; 2026-11-02: one "Sign in to Claude" button): inline in the failed turn's card,
// never a modal. One click on Sign in to Claude (or Codex) starts that agent's login on the machine
// (cloudAgentLogin.ts) and opens its page: the host lets the start that took the click open the
// page it names, once. Open sign-in page stays as a quiet way back to it. Claude's automatic page
// opens in a Chromium tab whose localhost is the chat's machine (Leo 2026-11-02: one click plus the
// provider's approve page, with nothing else): its approve redirects to Claude's own listener there,
// so Claude signs in with no code (cmux only carries the bytes; it never reads the code or keeps a
// token). Where the host cannot open that tab (WebKit, a machine without remote localhost), and on
// "Paste a code instead", Claude's other page gives a code to paste back. Codex's page asks for the
// code the card shows, copied on the start. Use an API key, a link
// beside it, saves one on the machine instead. Grok signs in like Codex (a page and a code) and takes
// no saved key, so it has no Use an API key; Gemini takes a key only, so Use an API key is its one
// button. Use cmux's gateway, a third link shown only when the machine's team has the gateway (acpmux
// names it in the failure), runs Claude or Codex on the team's own account instead (Leo 2026-11-10:
// "the stuff does of course go through our gateway"). Once signed in, the failed prompt goes again
// on the person's click.
// Claude's paste and Codex's device code draw with the shared DeviceSignInCard (logins done right;
// Leo, 2026-11-22: "this is simply logins, done righr."), the same card Settings > Accounts and
// onboarding show, with Open sign-in page beside it. A chat elsewhere also offers GitHub's sign-in on
// that machine (`signIn.github`, cloudGitHubSignIn.ts) as a quiet link that turns into that card.
// The code and the key live only in this component's state while it is up: never in a row, a
// log or anything kept.
import { useEffect, useRef, useState, useMemo } from "react";
import { DeviceSignInCard } from "../../../pages/shared/signIn/DeviceSignInCard";
import { useSignInStrings } from "../../../pages/shared/signIn/strings";
import { useAccountSignIn, type AccountSignInTransport } from "../../../pages/shared/signIn/useAccountSignIn";
import type { AccountFamily } from "../../../pages/shared/signIn/accountSignIn";
import { useT, type StringKey } from "../i18n";
import { copyText, copyTextResult } from "./clipboard";
import {
  LoginStepError,
  signsInByPage,
  takesApiKey,
  usesGateway,
  type CloudSignIn as SignIn,
  type LoginFailure,
  type LoginStart,
  KEY_PAGE,
} from "../cloudAgentLogin";

type Stage =
  | { at: "idle" }
  | { at: "starting" }
  | { at: "approve"; login: LoginStart }
  | { at: "code"; login: LoginStart; busy?: boolean }
  | { at: "device"; login: LoginStart }
  | { at: "key"; busy?: boolean }
  | { at: "gateway" }
  | { at: "signedIn" }
  | { at: "sending" }
  | { at: "sent" }
  | { at: "failed"; failure: LoginFailure; login?: LoginStart; key?: true; gateway?: true };

/// What the card's lead says: the agent's own name, as the person knows it. Gemini has no sign-in
/// page here (a key only).
const SIGN_IN_LABEL = {
  claude: "turn.signIn.claude",
  codex: "turn.signIn.codex",
  gemini: "turn.signIn.openPage",
  antigravity: "turn.signIn.openPage",
  grok: "turn.signIn.grok",
  cursor: "turn.signIn.cursor",
} as const satisfies Partial<Record<SignIn["agent"], StringKey>>;

const FAILURE_COPY: Record<LoginFailure, StringKey> = {
  // retry-prompt-ok: sign-in and code-entry failures; trying again means the person signs in or types a code again.
  bad_code: "turn.signIn.error.badCode",
  expired: "turn.signIn.error.expired",
  shared_machine: "turn.signIn.error.sharedMachine",
  cli_missing: "turn.signIn.error.cliMissing",
  busy: "turn.signIn.error.busy",
  remote_refused: "turn.signIn.error.remoteRefused",
  unknown_session: "turn.signIn.error.unknownSession",
  unsupported: "turn.signIn.error.failed",
  no_gateway: "turn.signIn.error.noGateway",
  device_auth_off: "turn.signIn.error.deviceAuthOff",
  denied: "turn.signIn.error.denied",
  failed: "turn.signIn.error.failed",
};

function failureOf(error: unknown): LoginFailure {
  return error instanceof LoginStepError ? error.failure : "failed";
}

/// The agents whose device code and pasted code draw with the shared card (its families).
function cardFamily(agent: SignIn["agent"]): AccountFamily | undefined {
  return agent === "claude" || agent === "codex" ? agent : undefined;
}

/// GitHub's sign-in on the chat's machine: a quiet Sign In to GitHub link, then the shared card
/// (device code, waiting, signed in, expired, refused). Going away cancels a sign-in in flight.
export function GitHubOnMachine({ transport }: { transport: AccountSignInTransport }) {
  const strings = useSignInStrings();
  // A machine (or host) without the sign-in answers with none: the link goes, the rest stays.
  const [gone, setGone] = useState(false);
  const via = useMemo<AccountSignInTransport>(() => ({ ...transport, fallback: () => setGone(true) }), [transport]);
  const github = useAccountSignIn(via);
  const { cancel } = github;
  useEffect(() => cancel, [cancel]);
  if (gone) return null;
  if (!github.running)
    return (
      <button type="button" className="cv-turn-error__offer-link" onClick={() => github.start("github", null)}>
        {strings.t("signIn.title.github")}
      </button>
    );
  // On its own line in the notice's actions, as the agent's own card is: never between two buttons.
  return (
    <div className="cv-turn-signin" data-testid="cloud-github-signin-card">
      <DeviceSignInCard family="github" view={github.running.view} look="inline" {...github.card} />
    </div>
  );
}

/// The sign-in's part of the failed turn's card. `rowId` and `prompt` are the failed prompt's, which
/// goes again once the agent is signed in.
export function CloudSignIn({
  signIn,
  rowId,
  prompt,
  keyOnly = false,
  gateway = false,
  another = false,
  onSignedIn,
}: {
  signIn: SignIn;
  rowId: string | undefined;
  prompt: string | undefined;
  /// Only Use an API key: a team Cloud machine, where the agent's own sign-in is not offered.
  keyOnly?: boolean;
  /// The machine's team has cmux's gateway (cloudAgentLogin.ts `offersGateway`): Use cmux's gateway
  /// is offered beside the others.
  gateway?: boolean;
  /// The account is out of usage or turned off (cmux#55066): signing in is with another account, and
  /// its buttons are outlined, as Use another agent leads the card.
  another?: boolean;
  /// Called once each time the card signs the agent in (a page, a pasted code, a key or the gateway):
  /// the New Tab's agent rows read the agent's readiness again with it.
  onSignedIn?(): void;
}) {
  const t = useT();
  // A step's actions take their height in one frame (no height is animated, cmuxterm-hq
  // docs/design/transcript-motion-model.md rule 7): the transcript places the rows under it once.
  const [stage, setStage] = useState<Stage>({ at: "idle" });
  const [code, setCode] = useState("");
  const [key, setKey] = useState("");
  const [copied, setCopied] = useState(false);
  // The sign-in link was copied (Copy link): to open it in another browser, profile or private window
  // and sign in with a different account there (t3code's "Copy sign-in link", Orca's "Copy sign-in
  // link instead").
  const [linkCopied, setLinkCopied] = useState(false);
  // The login this card started and has not finished: cancelled when the card goes away.
  const open = useRef<string | undefined>(undefined);
  // A step that lands after the person moved on (Cancel, another try) is dropped.
  const generation = useRef(0);
  // The generation whose pasted code signed in: the approve's wait, ending after it, changes nothing.
  const pastedIn = useRef(-1);
  // The chat's actions are rebuilt as it changes; the card cancels through the newest, and only when
  // it goes away (a rebuilt `signIn` is the same login).
  const latest = useRef(signIn);
  const signedInCallback = useRef(onSignedIn);
  useEffect(() => {
    latest.current = signIn;
    signedInCallback.current = onSignedIn;
  }, [signIn, onSignedIn]);
  // Going away ends every step in flight: none opens, finishes or sends after it.
  useEffect(
    () => () => {
      generation.current++;
      if (open.current) latest.current.cancel(open.current);
      open.current = undefined;
    },
    [],
  );
  const resendable = rowId !== undefined && prompt !== undefined;
  /// "Signed in as a@b.com · Max." when acpmux named the account, else "Signed in."
  const signedInText = () => {
    const who = signIn.signedInAs?.();
    if (!who) return t("turn.signIn.done");
    return who.plan
      ? t("turn.signIn.signedInAsPlan", { email: who.email, plan: who.plan })
      : t("turn.signIn.signedInAs", { email: who.email });
  };
  /// Codex: its device code instead of the browser page, on this click (the open login stops first).
  const useCodeInstead = () => {
    if (open.current) signIn.cancel(open.current);
    open.current = undefined;
    start("device");
  };

  const signedIn = () => {
    open.current = undefined;
    setCode("");
    setKey("");
    setStage({ at: "signedIn" });
    signedInCallback.current?.();
  };

  /// Sends the failed prompt again under the ticket the click reserved (never without one).
  const sendAgain = (ticket: ReturnType<SignIn["reserve"]>) => {
    if (!resendable) return;
    const mine = generation.current;
    setStage({ at: "sending" });
    void ticket
      .then((held) => {
        if (!held || mine !== generation.current) throw new LoginStepError("failed");
        return signIn.resend(rowId, prompt, held, () => mine === generation.current);
      })
      .then(
        () => mine === generation.current && setStage({ at: "sent" }),
        () => mine === generation.current && setStage({ at: "signedIn" }),
      );
  };

  /// Finishes a login that ends by itself: Codex's approval, or Claude's approve on its automatic
  /// page. A code pasted meanwhile (Paste a code instead) reaches the same login and ends this too.
  const waitFor = (login: LoginStart, mine: number) => {
    void signIn.finish(login.loginId).then(
      (done) => {
        // A pasted code that already signed in (and maybe sent again) is the end: never back to Send again.
        if (mine !== generation.current || pastedIn.current === mine) return;
        if (done) signedIn();
        else setStage({ at: "failed", failure: "failed" });
      },
      (error) => {
        if (mine !== generation.current || pastedIn.current === mine) return;
        open.current = undefined;
        setStage({ at: "failed", failure: failureOf(error) });
      },
    );
  };

  /// The approve page did not work out (or the person prefers it): Claude's other page, on this click,
  /// and the code field. The wait for the approve goes on.
  const pasteInstead = (login: LoginStart) => {
    signIn.open(login.url);
    setStage({ at: "code", login });
  };

  const start = (way?: "device") => {
    const mine = ++generation.current;
    setStage({ at: "starting" });
    void signIn.start(way).then(
      (login) => {
        if (mine !== generation.current) {
          signIn.cancel(login.loginId);
          return;
        }
        open.current = login.loginId;
        setCopied(false);
        setLinkCopied(false);
        const auto = login.autoUrl;
        if (auto) {
          // The Sign in click opens Claude's automatic page on the machine; a host that cannot opens
          // the page that gives a code instead (the same click's page credit either way).
          void signIn.openOnMachine(auto).then((opened) => {
            if (mine !== generation.current) return;
            if (!opened) {
              signIn.open(login.url);
              // Codex's browser sign-in has no code to paste: its approve reaches this Mac's listener.
              if (signIn.browserFirst) {
                setStage({ at: "approve", login });
                waitFor(login, mine);
                return;
              }
              setStage({ at: "code", login });
              return;
            }
            setStage({ at: "approve", login });
            waitFor(login, mine);
          });
          return;
        }
        // The Sign in click opens the page too (the host lets its start open it, once).
        signIn.open(login.url);
        if (login.needsCode) {
          setStage({ at: "code", login });
          return;
        }
        setStage({ at: "device", login });
        // Codex's page asks for the code the card shows: it is on the clipboard already.
        if (login.userCode)
          void copyTextResult(login.userCode).then((done) => mine === generation.current && setCopied(done));
        waitFor(login, mine);
      },
      (error) => {
        if (mine === generation.current) setStage({ at: "failed", failure: failureOf(error) });
      },
    );
  };

  const submitCode = (login: LoginStart, typed: string = code) => {
    const pasted = typed.trim();
    if (!pasted) return;
    const mine = generation.current;
    // The Continue click is the resend's gesture: reserved now, spent once the agent is signed in.
    const ticket = resendable ? signIn.reserve() : undefined;
    setStage({ at: "code", login, busy: true });
    void signIn.finish(login.loginId, pasted).then(
      (done) => {
        if (mine !== generation.current) return;
        if (!done) {
          setStage({ at: "failed", failure: "failed", login });
          return;
        }
        pastedIn.current = mine;
        signedIn();
        if (ticket) sendAgain(ticket);
      },
      (error) => {
        if (mine !== generation.current) return;
        const failure = failureOf(error);
        // acpmux ends the login on any refused step, a wrong code too: Retry starts a new one.
        open.current = undefined;
        setCode("");
        setStage({ at: "failed", failure });
      },
    );
  };

  const saveKey = () => {
    const typed = key.trim();
    if (!typed) return;
    const mine = ++generation.current;
    // The key leaves the page's state as soon as it is sent.
    setKey("");
    setStage({ at: "key", busy: true });
    void signIn.apiKey(typed).then(
      (saved) => {
        if (mine !== generation.current) return;
        if (saved) signedIn();
        else setStage({ at: "failed", failure: "failed", key: true });
      },
      (error) => {
        if (mine === generation.current) setStage({ at: "failed", failure: failureOf(error), key: true });
      },
    );
  };

  const switchToGateway = () => {
    const mine = ++generation.current;
    setStage({ at: "gateway" });
    void signIn.gateway().then(
      (switched) => {
        if (mine !== generation.current) return;
        if (switched) signedIn();
        else setStage({ at: "failed", failure: "failed", gateway: true });
      },
      (error) => {
        if (mine === generation.current) setStage({ at: "failed", failure: failureOf(error), gateway: true });
      },
    );
  };

  const cancel = () => {
    generation.current++;
    if (open.current) signIn.cancel(open.current);
    open.current = undefined;
    setCode("");
    setKey("");
    setStage({ at: "idle" });
  };

  const retry = () => {
    // A key that was not saved asks for the key again, not for a sign-in.
    if (stage.at === "failed" && stage.key) {
      setStage({ at: "key" });
      return;
    }
    if (stage.at === "failed" && stage.gateway) {
      switchToGateway();
      return;
    }
    start();
  };

  // The page opened with the Sign in click; this opens it again (a closed tab, or a host that did
  // not open it), on its own click.
  // Copy link: the same page the card opens, for another browser, profile or private window (a
  // second account). Claude's automatic page answers on this machine's localhost, so it still signs
  // in from any browser here.
  const copyLinkButton = (url: string) => (
    <button
      type="button"
      className="cv-turn-error__offer-link"
      data-sign-in-action="copyLink"
      onClick={() =>
        void copyText(url).then(
          () => setLinkCopied(true),
          () => setLinkCopied(false),
        )
      }
    >
      {linkCopied ? t("turn.copied") : t("turn.signIn.copyLink")}
    </button>
  );
  const pageButton = (login: LoginStart) => (
    <>
      <button type="button" className="cv-turn-auth-action" onClick={() => signIn.open(login.url)}>
        {t("turn.signIn.openPage")}
      </button>
      {copyLinkButton(login.url)}
    </>
  );
  const machinePageButton = (login: LoginStart) => (
    <>
      <button
        type="button"
        className="cv-turn-auth-action"
        onClick={() => login.autoUrl && void signIn.openOnMachine(login.autoUrl)}
      >
        {t("turn.signIn.openPage")}
      </button>
      {copyLinkButton(login.autoUrl ?? login.url)}
    </>
  );
  const cancelButton = (
    <button type="button" className="cv-turn-auth-action" onClick={cancel}>
      {t("turn.signIn.cancel")}
    </button>
  );

  // Each agent's ways in: its own sign-in page (all but Gemini) and a saved key (all but Grok and
  // Cursor).
  const agent = signIn.agent;
  const pageLabel = agent === "opencode" ? undefined : SIGN_IN_LABEL[agent];
  // Where the agent's key is made (OpenCode's opencode.ai/auth), opened on this Mac.
  const keyPage = KEY_PAGE[agent];
  const offersPage = !keyOnly && signsInByPage(agent) && pageLabel !== undefined;
  const offersKey = takesApiKey(agent);
  const offersGateway = gateway && usesGateway(agent);
  const family = cardFamily(agent);
  // GitHub on the same machine: offered while the card waits for a choice and once it is signed in.
  const github = !keyOnly && signIn.github ? <GitHubOnMachine transport={signIn.github} /> : null;
  switch (stage.at) {
    case "idle":
    case "starting":
    case "gateway":
      if (!offersPage && !offersKey && !offersGateway) return github ?? null;
      return (
        <>
          {offersPage && pageLabel && (
            <button
              type="button"
              className={another ? "cv-turn-auth-action" : "cv-turn-auth-action cv-turn-error__primary"}
              disabled={stage.at !== "idle"}
              onClick={() => start()}
            >
              {another
                ? t("turn.failure.signInAnotherAccount")
                : t(signIn.browserFirst ? "turn.signIn.chatgpt" : pageLabel)}
            </button>
          )}
          {offersPage && signIn.browserFirst && (
            <button
              type="button"
              className="cv-turn-error__offer-link"
              disabled={stage.at !== "idle"}
              onClick={() => start("device")}
            >
              {t("turn.signIn.useCode")}
            </button>
          )}
          {offersKey && (
            <button
              type="button"
              // Beside Sign in it is a link, so the sign-in stays the one button; alone it is the button,
              // filled when it leads the card (Gemini), outlined on a team machine (Switch model leads).
              className={
                offersPage
                  ? "cv-turn-error__offer-link"
                  : keyOnly || another
                    ? "cv-turn-auth-action"
                    : "cv-turn-auth-action cv-turn-error__primary"
              }
              disabled={stage.at !== "idle"}
              onClick={() => setStage({ at: "key" })}
            >
              {t("turn.signIn.apiKey")}
            </button>
          )}
          {offersGateway && (
            <button
              type="button"
              // A link beside the others, as Use an API key is: the sign-in stays the one button.
              className={offersPage || offersKey ? "cv-turn-error__offer-link" : "cv-turn-auth-action"}
              disabled={stage.at !== "idle"}
              onClick={switchToGateway}
            >
              {t("turn.signIn.gateway")}
            </button>
          )}
          {github}
        </>
      );
    case "approve":
      return (
        <div className="cv-turn-signin">
          <span className="cv-turn-signin__row">
            {machinePageButton(stage.login)}
            {cancelButton}
          </span>
          <span className="cv-turn-signin__text">{t("turn.signIn.approve")}</span>
          {signIn.browserFirst ? (
            <button type="button" className="cv-turn-error__offer-link" onClick={useCodeInstead}>
              {t("turn.signIn.useCode")}
            </button>
          ) : (
            <button type="button" className="cv-turn-error__offer-link" onClick={() => pasteInstead(stage.login)}>
              {t("turn.signIn.pasteInstead")}
            </button>
          )}
        </div>
      );
    case "code":
      if (family)
        return (
          <div className="cv-turn-signin" data-testid="cloud-signin-card">
            <span className="cv-turn-signin__row">{pageButton(stage.login)}</span>
            <DeviceSignInCard
              family={family}
              look="inline"
              view={{ state: "waiting", way: { kind: "paste" }, copied: false, url: stage.login.url, busy: stage.busy }}
              onCancel={cancel}
              onSubmitCode={(pasted) => submitCode(stage.login, pasted)}
            />
          </div>
        );
      return (
        <form
          className="cv-turn-signin"
          onSubmit={(event) => {
            event.preventDefault();
            submitCode(stage.login);
          }}
        >
          <span className="cv-turn-signin__row">
            {pageButton(stage.login)}
            {cancelButton}
          </span>
          <span className="cv-turn-signin__text">{t("turn.signIn.pasteCode")}</span>
          <span className="cv-turn-signin__row">
            <input
              className="cv-turn-signin__input"
              aria-label={t("turn.signIn.codeLabel")}
              autoComplete="off"
              autoCorrect="off"
              autoCapitalize="off"
              spellCheck={false}
              value={code}
              disabled={stage.busy}
              onChange={(event) => setCode(event.currentTarget.value)}
            />
            <button
              type="submit"
              className="cv-turn-auth-action cv-turn-error__primary"
              disabled={stage.busy || !code.trim()}
            >
              {t("turn.continue")}
            </button>
          </span>
        </form>
      );
    case "device":
      // A sign-in with no code to type (Cursor's): its page is open and it finishes on the approve.
      if (!stage.login.userCode)
        return (
          <div className="cv-turn-signin">
            <span className="cv-turn-signin__row">
              {pageButton(stage.login)}
              {cancelButton}
            </span>
            <span className="cv-turn-signin__text">{t("turn.signIn.approve")}</span>
          </div>
        );
      if (family) {
        const userCode = stage.login.userCode;
        return (
          <div className="cv-turn-signin" data-testid="cloud-signin-code">
            <span className="cv-turn-signin__row">{pageButton(stage.login)}</span>
            <DeviceSignInCard
              family={family}
              look="inline"
              view={{ state: "waiting", way: { kind: "code", code: userCode }, copied, url: stage.login.url }}
              onCancel={cancel}
              onCopy={() =>
                void copyText(userCode).then(
                  () => setCopied(true),
                  () => setCopied(false),
                )
              }
            />
          </div>
        );
      }
      return (
        <div className="cv-turn-signin">
          <span className="cv-turn-signin__row">
            {pageButton(stage.login)}
            {cancelButton}
          </span>
          <span className="cv-turn-signin__row">
            <span className="cv-turn-signin__code" data-testid="cloud-signin-code">
              {stage.login.userCode}
            </span>
            {stage.login.userCode && (
              <button
                type="button"
                className="cv-turn-auth-action"
                onClick={() =>
                  void copyText(stage.login.userCode!).then(
                    () => setCopied(true),
                    () => setCopied(false),
                  )
                }
              >
                {copied ? t("turn.copied") : t("turn.signIn.copyCode")}
              </button>
            )}
          </span>
          <span className="cv-turn-signin__text">{t("turn.signIn.enterCode")}</span>
        </div>
      );
    case "key":
      return (
        <form
          className="cv-turn-signin"
          onSubmit={(event) => {
            event.preventDefault();
            saveKey();
          }}
        >
          <span className="cv-turn-signin__row">
            <input
              className="cv-turn-signin__input"
              type="password"
              aria-label={t("turn.signIn.keyLabel")}
              autoComplete="off"
              spellCheck={false}
              value={key}
              disabled={stage.busy}
              onChange={(event) => setKey(event.currentTarget.value)}
            />
            <button
              type="submit"
              className="cv-turn-auth-action cv-turn-error__primary"
              disabled={stage.busy || !key.trim()}
            >
              {t("turn.signIn.save")}
            </button>
            {cancelButton}
          </span>
          {keyPage && (
            <button type="button" className="cv-turn-error__offer-link" onClick={() => signIn.open(keyPage)}>
              {t("turn.signIn.getKey.opencode")}
            </button>
          )}
          <span className="cv-turn-signin__text">{t("turn.signIn.keyStored")}</span>
        </form>
      );
    case "signedIn":
    case "sending":
      return (
        <span className="cv-turn-signin cv-turn-signin__row">
          <span className="cv-turn-signin__text">{signedInText()}</span>
          {github}
          {resendable && (
            <button
              type="button"
              className="cv-turn-auth-action cv-turn-error__primary"
              disabled={stage.at === "sending"}
              onClick={() => sendAgain(signIn.reserve())}
            >
              {/* retry-prompt-ok: sends a new sign-in code to the person, a sign-in step they choose. */}
              {t("turn.signIn.sendAgain")}
            </button>
          )}
        </span>
      );
    case "sent":
      return <span className="cv-turn-signin cv-turn-signin__text">{signedInText()}</span>;
    case "failed":
      // An acpmux (or host) without the methods: the card stays as it was without the sign-in.
      if (stage.failure === "unsupported") return null;
      return (
        <span className="cv-turn-signin cv-turn-signin__row">
          <output className="cv-turn-signin__error">{t(FAILURE_COPY[stage.failure])}</output>
          {stage.failure !== "shared_machine" && stage.failure !== "remote_refused" && (
            <button type="button" className="cv-turn-auth-action cv-turn-error__primary" onClick={retry}>
              {/* retry-prompt-ok: starts a new sign-in, which asks the person for a code again. */}
              {t("turn.retry")}
            </button>
          )}
          {cancelButton}
        </span>
      );
  }
}
