import { useEffect, useId, useMemo, useRef, useState, useLayoutEffect } from "react";
import { DeviceSignInCard } from "../../pages/shared/signIn/DeviceSignInCard";
import { useAccountSignIn, type AccountSignInTransport } from "../../pages/shared/signIn/useAccountSignIn";
import { ChoiceGroup } from "../../ui/ChoiceGroup";
import { Dialog } from "../../ui/Dialog";
import { DialogButton } from "../../ui/DialogButton";
import { AgentMark } from "../shared/AgentMark";
import { CLAUDE_SETUP_TOKEN_COMMAND, normalizeClaudeToken } from "../shared/claudeSetupToken";
import type { LoginOpened, NewChatAccount } from "./chatAccounts";
import { checkToken } from "./claudeConnect";
import { CopyButton } from "./conversation/CopyButton";
import { useT, type StringKey } from "./i18n";
import "./addAccount.css";
import { accountIdFor } from "./addAccountDialogModel";
import { agentDisplayName } from "./agents";
import { signsInInPlace, type InPlaceFamily } from "./localAccountSignIn";

type Kind = "direct-subscription" | "direct-api-key";
/** new: a fresh login folder of its own; cli: the CLI's own login on this Mac; login: the CLI's own
 * sign-in run in a terminal (a CLI with one login: Antigravity, Gemini CLI, Copilot, OpenCode, ...);
 * token: a Claude setup token (`claude setup-token`, Claude only); key: an API key. */
type Way = "new" | "cli" | "login" | "token" | "key";

function WayIcon({ way, size = 15 }: { way: Way; size?: number }) {
  switch (way) {
    case "new":
    case "login":
      return (
        <svg width={size} height={size} viewBox="0 0 16 16" fill="none" aria-hidden="true">
          <circle cx="8" cy="8" r="6" stroke="currentColor" strokeWidth="1.4" />
          <ellipse cx="8" cy="8" rx="2.8" ry="6" stroke="currentColor" strokeWidth="1.3" />
          <path d="M2.4 8h11.2" stroke="currentColor" strokeWidth="1.3" />
        </svg>
      );
    case "cli":
      return (
        <svg width={size} height={size} viewBox="0 0 16 16" fill="none" aria-hidden="true">
          <rect x="2.5" y="3" width="11" height="7.5" rx="1.6" stroke="currentColor" strokeWidth="1.4" />
          <path d="M1.5 12.5h13" stroke="currentColor" strokeWidth="1.4" strokeLinecap="round" />
        </svg>
      );
    case "token":
      return (
        <svg width={size} height={size} viewBox="0 0 16 16" fill="none" aria-hidden="true">
          <rect x="3.2" y="7" width="9.6" height="6.8" rx="1.8" stroke="currentColor" strokeWidth="1.4" />
          <path d="M5.4 7V5.2a2.6 2.6 0 0 1 5.2 0V7" stroke="currentColor" strokeWidth="1.4" strokeLinecap="round" />
          <circle cx="8" cy="10.3" r="0.9" fill="currentColor" />
        </svg>
      );
    case "key":
      return (
        <svg width={size} height={size} viewBox="0 0 16 16" fill="none" aria-hidden="true">
          <circle cx="5.4" cy="8.5" r="2.7" stroke="currentColor" strokeWidth="1.4" />
          <path
            d="M7.9 8.5h6M11.6 8.5v2.1M13.6 8.5v1.6"
            stroke="currentColor"
            strokeWidth="1.4"
            strokeLinecap="round"
            strokeLinejoin="round"
          />
        </svg>
      );
  }
}

function inlineTabLabel(way: Way): string {
  switch (way) {
    case "new":
      return "Browser";
    case "cli":
      return "CLI login";
    case "token":
      return "Setup token";
    case "key":
      return "API key";
    case "login":
      return "Sign in";
  }
}

function inlineCtaLabel(way: Way, signInText: string): string {
  switch (way) {
    case "new":
      return "Sign in with browser";
    case "cli":
      return "Use CLI login";
    case "token":
      return "Save token";
    case "key":
      return "Save key";
    case "login":
      return signInText;
  }
}

function SelectedCheck() {
  return (
    <svg width="14" height="14" viewBox="0 0 14 14" fill="none" aria-hidden="true">
      <path
        d="M3 7.3 5.7 10 11 4.2"
        stroke="currentColor"
        strokeWidth="1.7"
        strokeLinecap="round"
        strokeLinejoin="round"
      />
    </svg>
  );
}

function BackIcon() {
  return (
    <svg width="12" height="12" viewBox="0 0 12 12" fill="none" aria-hidden="true">
      <path
        d="M7.5 2.5 4 6l3.5 3.5"
        stroke="currentColor"
        strokeWidth="1.5"
        strokeLinecap="round"
        strokeLinejoin="round"
      />
    </svg>
  );
}

function CloseIcon() {
  return (
    <svg width="12" height="12" viewBox="0 0 12 12" fill="none" aria-hidden="true">
      <path d="M2.5 2.5 9.5 9.5M9.5 2.5 2.5 9.5" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" />
    </svg>
  );
}

/** The kind acpmux gives a Claude setup token's account (routes.rs `RouteKind::ClaudeToken`): the host
 * checks the token, keeps it in the Keychain and hands acpmux only its reference (cmux#59852). */
export const CLAUDE_TOKEN_KIND = "claude-token";

const TOKEN_PLACEHOLDER = "sk-ant-oat01-…";
/** What a family's API key starts with, as the key field's placeholder. */
const KEY_PLACEHOLDERS: Record<string, string> = {
  claude: "sk-ant-api03-…",
  codex: "sk-proj-…",
  antigravity: "AIza…",
  gemini: "AIza…",
  grok: "xai-…",
};

/** The families whose CLI keeps its login in a folder a second account can have its own copy of. */
const BRANDS: Record<string, { brand: StringKey; cli: StringKey }> = {
  claude: { brand: "picker.addBrand.claude", cli: "picker.addCli.claude" },
  codex: { brand: "picker.addBrand.codex", cli: "picker.addCli.codex" },
};

export type AddAccountProps = {
  add(account: NewChatAccount): Promise<void>;
  family: string;
  /** The harness's own name ("Antigravity"), for a family cmux has no product name for. */
  harnessName?: string;
  /** The daemon's in-place sign-in (localAccountSignIn.ts): a new Claude or ChatGPT login signs in
   * here and is listed once it did (cmux#68911), not a route nobody signed in to. */
  signIn?: AccountSignInTransport;
  /** Runs the family's own login in a terminal, for a CLI with one login of its own. */
  logIn?(): Promise<LoginOpened>;
  kinds?: readonly Kind[];
  /** Set false on peer/Cloud V3 chats where only direct-subscription OAuth homes are permitted. */
  allowToken?: boolean;
  /** The ids of the routes there are, so a new one never asks to replace one. */
  existing?: readonly string[];
  /** The way the sheet opens on, when it is one of the family's (the gallery's states). */
  initialWay?: Way;
  onClose(): void;
  onAdded(routeId?: string): void;
};

/** Inline add-account form rendered directly inside the model picker popover (no modal, no focus steal). */
export function AddAccountPanel({
  add,
  family,
  kinds = ["direct-subscription", "direct-api-key"],
  allowToken = true,
  existing = [],
  initialWay,
  harnessName,
  backLabel = "Accounts",
  signIn,
  logIn,
  onClose,
  onAdded,
  variant = "inline",
  onPendingChange,
}: AddAccountProps & {
  variant?: "dialog" | "inline";
  backLabel?: string;
  onPendingChange?(pending: boolean): void;
}) {
  const inline = variant === "inline";
  const t = useT();
  const group = useId();
  const known = BRANDS[family];
  const multiAccount = !!known || family === "antigravity";
  // A CLI that keeps one login has no second folder to add: its "login on this Mac" was the login
  // the harness already runs on, so adding it changed nothing (cmux#68911). Its own sign-in instead.
  const ways: Way[] = [
    ...(kinds.includes("direct-subscription")
      ? multiAccount
        ? (["new", "cli"] as const)
        : logIn
          ? (["login"] as const)
          : (["cli"] as const)
      : []),
    // Claude's long-lived token from `claude setup-token`, the same one Settings > Cloud takes.
    ...(allowToken && kinds.includes("direct-subscription") && family === "claude" ? (["token"] as const) : []),
    ...(kinds.includes("direct-api-key") ? (["key"] as const) : []),
  ];
  const [way, setWay] = useState<Way>(initialWay && ways.includes(initialWay) ? initialWay : (ways[0] ?? "key"));
  const [name, setName] = useState("");
  const [secret, setSecret] = useState("");
  const [token, setToken] = useState("");
  const [pending, setPendingState] = useState(false);
  const sending = useRef(false);
  const [error, setError] = useState<string>();
  const copilot = family === "copilot" || family === "github-copilot-cli";
  const muse = family === "muse" || family === "muse-code";
  const brand = known
    ? t(known.brand)
    : family === "antigravity"
      ? (harnessName ?? agentDisplayName("antigravity"))
      : copilot
        ? agentDisplayName("copilot")
        : muse
          ? agentDisplayName("muse")
          : (harnessName ?? family);
  // The family's own name for a CLI cmux has no product name for ("gemini login"), never the
  // generic "CLI login", which the sentences around it would double ("the CLI login login").
  const cli = known ? t(known.cli) : brand;
  // A new Claude, ChatGPT, or Antigravity login signs in right here, in the daemon's own sign-in.
  const inPlace = !!signIn && signsInInPlace(family);
  const signInVia = useMemo<AccountSignInTransport>(
    () => signIn ?? { run: async () => ({ ok: true, value: {} }) },
    [signIn],
  );
  const session = useAccountSignIn(signInVia);
  const mounted = useRef(true);
  const submitGeneration = useRef(0);
  const onPendingChangeRef = useRef(onPendingChange);
  useLayoutEffect(() => {
    onPendingChangeRef.current = onPendingChange;
  }, [onPendingChange]);
  const busy = pending || !!session.running;
  // Keep the parent popover/dialog from auto-dismissing while an API add or in-place OAuth
  // session is active (switching to the default browser to approve OAuth blurs the window).
  useEffect(() => {
    onPendingChangeRef.current?.(busy);
  }, [busy]);
  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
      submitGeneration.current += 1;
      sending.current = false;
      onPendingChangeRef.current?.(false);
    };
  }, []);
  const signedIn = session.running?.view.state === "signedIn";
  // Older daemons returned the family for the native login. Only pass actual routes to the picker.
  const finishedAccount =
    session.running?.view.state === "signedIn"
      ? (session.running.view.account ?? session.running.account ?? undefined)
      : undefined;
  const signedInRouteId =
    family === "antigravity" && (finishedAccount === "antigravity" || finishedAccount === "antigravity-login")
      ? undefined
      : finishedAccount;
  const added = useRef(onAdded);
  useLayoutEffect(() => {
    added.current = onAdded;
  });
  // Signed in: the account is listed now; the menu opens on it again.
  useEffect(() => {
    if (signedIn) added.current(signedInRouteId);
  }, [signedIn, signedInRouteId]);
  // A second login is "ChatGPT 2", then 3, ...: the first number no route has taken.
  const nextName = () => {
    let n = 2;
    while (true) {
      const candidate = t("picker.addName.new", { brand, n });
      if (accountIdFor(candidate, family, existing) === accountIdFor(candidate, family, [])) return candidate;
      n += 1;
    }
  };
  const newDefaultName = nextName();
  const defaultName =
    way === "new"
      ? newDefaultName
      : way === "cli"
        ? t("picker.addName.cli", { cli })
        : way === "token"
          ? t("picker.addName.token")
          : t("picker.addName.key", { brand });
  const showLabelField = way === "key" || way === "token";
  const effectiveName = showLabelField ? name.trim() : "";
  const id = accountIdFor(effectiveName, defaultName, existing);
  const folder = `~/.cmux/accounts/${id}`;
  const choices: { way: Way; title: string; detail: string }[] = ways.map((value) =>
    value === "new"
      ? { way: value, title: t("picker.addWay.new", { brand }), detail: t("picker.addWay.newDetail") }
      : value === "cli"
        ? {
            way: value,
            title: t("picker.addWay.cli", { cli }),
            detail: t(multiAccount ? "picker.addWay.cliDetail" : "picker.addWay.cliDetailAny"),
          }
        : value === "login"
          ? {
              way: value,
              title: t("picker.addWay.login", { cli }),
              detail: t("picker.addWay.loginDetail", { cli }),
            }
          : value === "token"
            ? { way: value, title: t("picker.addWay.token"), detail: t("picker.addWay.tokenDetail") }
            : { way: value, title: t("picker.addWay.key"), detail: t("picker.addWay.keyDetail") },
  );
  const tokenCheck = checkToken(token);
  const ready = way === "key" ? !!secret.trim() : way === "token" ? tokenCheck === "valid" : true;
  const submit = () => {
    if (sending.current || !ready) return;
    if (way === "login" && logIn) {
      sending.current = true;
      const run = ++submitGeneration.current;
      setPendingState(true);
      setError(undefined);
      // In the submit's turn, so the terminal opens on this click's gesture.
      let request: Promise<LoginOpened>;
      try {
        request = logIn();
      } catch {
        sending.current = false;
        setPendingState(false);
        setError(t("picker.loginRefused", { cli }));
        return;
      }
      void request
        .then(
          (opened) => {
            if (!mounted.current || submitGeneration.current !== run) return;
            if (opened === "opened") onClose();
            else setError(t(opened === "none" ? "picker.loginNone" : "picker.loginRefused", { cli }));
          },
          () => {
            if (!mounted.current || submitGeneration.current !== run) return;
            setError(t("picker.loginRefused", { cli }));
          },
        )
        .finally(() => {
          if (submitGeneration.current !== run) return;
          sending.current = false;
          if (mounted.current) setPendingState(false);
        });
      return;
    }
    if (way === "new" && inPlace) {
      setError(undefined);
      // The daemon names the account and its folder from the typed name; an older daemon without
      // the in-place sign-in gets the route this sheet added before.
      // Codex signs in with ChatGPT in the browser (`codex login`): an org can turn off device codes.
      session.start(
        family as InPlaceFamily,
        null,
        defaultName,
        () => addRoute(),
        family === "codex" ? "browser" : undefined,
      );
      return;
    }
    addRoute();
  };
  const addRoute = () => {
    if (sending.current) return;
    const account: NewChatAccount = {
      id,
      kind: way === "key" ? "direct-api-key" : way === "token" ? CLAUDE_TOKEN_KIND : "direct-subscription",
      family,
      name: effectiveName || defaultName,
    };
    if (way === "new") account.accountHome = folder;
    // A second ChatGPT login shares the CLI's conversations, so routing can move a chat onto it.
    if (way === "new" && family === "codex") account.shadow = true;
    if (way === "key") account.secret = secret.trim();
    // Every whitespace character out: a terminal that wrapped or padded the token gives back the one it printed.
    if (way === "token") account.secret = normalizeClaudeToken(token);
    sending.current = true;
    const run = ++submitGeneration.current;
    setPendingState(true);
    setError(undefined);
    // Invoke in the submit's turn so the native one-use gesture still belongs to this request.
    let request: Promise<void>;
    try {
      request = add(account);
    } catch (failure: unknown) {
      sending.current = false;
      setPendingState(false);
      setError(
        // retry-prompt-ok: saving again submits the account credentials again: the person chooses
        t("environment.saveFailed", { reason: failure instanceof Error ? failure.message : t("picker.accountFailed") }),
      );
      return;
    }
    void request
      .then(
        () => {
          if (!mounted.current || submitGeneration.current !== run) return;
          onAdded(account.id);
        },
        (failure: unknown) => {
          if (!mounted.current || submitGeneration.current !== run) return;
          setError(
            // retry-prompt-ok: saving again submits the account credentials again: the person chooses
            t("environment.saveFailed", {
              reason: failure instanceof Error ? failure.message : t("picker.accountFailed"),
            }),
          );
        },
      )
      .finally(() => {
        if (submitGeneration.current !== run) return;
        sending.current = false;
        if (mounted.current) setPendingState(false);
      });
  };
  const title = multiAccount ? t("picker.addTitle", { brand }) : t("picker.addAccount");
  const inlineTitle = copilot
    ? `${t("composer.add")} ${brand}`
    : multiAccount || harnessName
      ? `Add ${brand} account`
      : t("picker.addAccount");
  const brandMark = family === "codex" ? "openai" : family;
  // The daemon's sign-in in progress (or finished, refused, expired): keep the card in place of
  // the form (including while `onAdded` settles after `signedIn`) so it never flashes back to the
  // initial form; Cancel brings the form back.
  const running = session.running ?? undefined;
  const handleBackOrClose = () => {
    if (running && !signedIn) {
      session.cancel();
      return;
    }
    onClose();
  };
  const header = inline ? (
    <header className="acpmux-add-account-subhead">
      <button
        type="button"
        className="acpmux-add-account-back"
        aria-label={t("composer.listBack")}
        disabled={pending}
        onClick={handleBackOrClose}
      >
        <BackIcon />
        <span>{backLabel}</span>
      </button>
      <span className="acpmux-add-account-subcenter">
        <span className="acpmux-add-account-submark" aria-hidden="true">
          <AgentMark agent={brandMark} size={14} />
        </span>
        <h2 className="acpmux-add-account-subtitle">{inlineTitle}</h2>
      </span>
      <span className="acpmux-add-account-subspacer" aria-hidden="true" />
    </header>
  ) : (
    <header className="acpmux-add-account-head">
      <span className="acpmux-add-account-brand" aria-hidden="true">
        <AgentMark agent={brandMark} size={20} />
      </span>
      <div className="acpmux-add-account-heading">
        <h2>{title}</h2>
        <p>{t("picker.addLead")}</p>
      </div>
      <button
        type="button"
        className="acpmux-add-account-close"
        aria-label={t("switch.cancelPrompt")}
        disabled={pending}
        onClick={handleBackOrClose}
      >
        <CloseIcon />
      </button>
    </header>
  );
  const activeChoice = choices.find((choice) => choice.way === way) ?? choices[0];
  const inlineInfoText = way === "new" ? "Opens sign-in in your browser." : activeChoice?.detail;
  const submitLabel = inline
    ? inlineCtaLabel(way, t("harnesses.signIn"))
    : t(way === "login" ? "harnesses.signIn" : "picker.addAccount");
  const content = running ? (
    // The card has its own form (a pasted code), so it is never inside the sheet's.
    <div className="acpmux-add-account-signin" data-testid="add-account-signin">
      {header}
      <div className="acpmux-add-account-signin-body">
        <DeviceSignInCard family={running.family} view={running.view} look="inline" {...session.card} />
      </div>
    </div>
  ) : (
    <form
      className="acpmux-add-account-form"
      onSubmit={(event) => {
        event.preventDefault();
        submit();
      }}
    >
      {header}
      {inline && choices.length > 1 && (
        <div className="acpmux-add-account-tabs-wrap">
          <ChoiceGroup
            label={t("picker.accountKind")}
            className="acpmux-add-account-tabs"
            busy={pending}
            onSubmit={submit}
            onCancel={() => {
              if (!pending) onClose();
            }}
          >
            {choices.map((choice) => {
              const selected = choice.way === way;
              return (
                <label
                  key={choice.way}
                  className="acpmux-add-account-tab"
                  data-selected={selected ? "" : undefined}
                  htmlFor={`${group}-${choice.way}`}
                  title={choice.title}
                >
                  <input
                    id={`${group}-${choice.way}`}
                    className="acpmux-add-account-sr"
                    aria-label={choice.title}
                    type="radio"
                    name={group}
                    value={choice.way}
                    checked={selected}
                    disabled={pending}
                    onChange={() => setWay(choice.way)}
                  />
                  <span className="acpmux-add-account-tab-label">{inlineTabLabel(choice.way)}</span>
                </label>
              );
            })}
          </ChoiceGroup>
        </div>
      )}
      <div className="acpmux-add-account-body">
        {!inline && choices.length > 1 && (
          <ChoiceGroup
            label={t("picker.accountKind")}
            className="acpmux-add-account-ways"
            busy={pending}
            onSubmit={submit}
            onCancel={() => {
              if (!pending) onClose();
            }}
          >
            {choices.map((choice) => {
              const selected = choice.way === way;
              return (
                <label
                  key={choice.way}
                  className="acpmux-add-account-way"
                  data-selected={selected ? "" : undefined}
                  htmlFor={`${group}-${choice.way}`}
                  aria-label={choice.title}
                >
                  <input
                    id={`${group}-${choice.way}`}
                    className="acpmux-add-account-sr"
                    aria-label={choice.title}
                    aria-describedby={`${group}-${choice.way}-detail`}
                    type="radio"
                    name={group}
                    value={choice.way}
                    checked={selected}
                    disabled={pending}
                    onChange={() => setWay(choice.way)}
                  />
                  <span className="acpmux-add-account-way-icon" aria-hidden="true">
                    <WayIcon way={choice.way} />
                  </span>
                  <span className="acpmux-add-account-way-copy">
                    <strong>{choice.title}</strong>
                    <small id={`${group}-${choice.way}-detail`}>{choice.detail}</small>
                  </span>
                  <span className="acpmux-add-account-way-check" aria-hidden="true">
                    <SelectedCheck />
                  </span>
                </label>
              );
            })}
          </ChoiceGroup>
        )}
        {!inline && choices.length === 1 && choices[0] && (
          <div className="acpmux-add-account-way" data-only="">
            <span className="acpmux-add-account-way-icon" aria-hidden="true">
              <WayIcon way={choices[0].way} />
            </span>
            <span className="acpmux-add-account-way-copy">
              <strong>{choices[0].title}</strong>
              <small>{choices[0].detail}</small>
            </span>
          </div>
        )}
        {showLabelField && (
          <div className="acpmux-add-account-fields">
            <label className="acpmux-add-account-field">
              <span className="acpmux-add-account-field-head">
                <span>{inline ? "Account label" : t("environment.name")}</span>
                {inline && <span className="acpmux-add-account-field-opt">Optional</span>}
              </span>
              <input
                name="name"
                aria-label={t("environment.name")}
                value={name}
                placeholder={defaultName}
                maxLength={128}
                disabled={pending}
                autoComplete="off"
                spellCheck={false}
                data-1p-ignore=""
                data-lpignore="true"
                onChange={(event) => setName(event.target.value)}
              />
            </label>
            {way === "key" && (
              <label className="acpmux-add-account-field">
                <span className="acpmux-add-account-field-head">
                  <span>{t("turn.signIn.keyLabel")}</span>
                  {inline && <span className="acpmux-add-account-field-opt">Keychain</span>}
                </span>
                {/* The key itself: the app puts it in the Keychain and acpmux gets only its reference. */}
                <input
                  name="secret"
                  type="password"
                  aria-label={t("turn.signIn.keyLabel")}
                  value={secret}
                  placeholder={KEY_PLACEHOLDERS[family] ?? "API key"}
                  required
                  maxLength={4096}
                  disabled={pending}
                  autoComplete="off"
                  spellCheck={false}
                  data-1p-ignore=""
                  data-lpignore="true"
                  onChange={(event) => setSecret(event.target.value)}
                />
              </label>
            )}
            {way === "token" && (
              <>
                <div className="acpmux-add-account-field">
                  <span className="acpmux-add-account-field-head">
                    <span>{t("picker.connectClaude.step1")}</span>
                  </span>
                  <span className="acpmux-connect-claude-command">
                    <code className="selectable">{CLAUDE_SETUP_TOKEN_COMMAND}</code>
                    <CopyButton
                      text={CLAUDE_SETUP_TOKEN_COMMAND}
                      label={t("picker.connectClaude.copy")}
                      className="ui-button ui-btn acpmux-connect-claude-copy"
                      size={14}
                    />
                  </span>
                </div>
                <label className="acpmux-add-account-field">
                  <span className="acpmux-add-account-field-head">
                    <span>{t("picker.connectClaude.step2")}</span>
                    {inline && <span className="acpmux-add-account-field-opt">Keychain</span>}
                  </span>
                  <input
                    name="token"
                    type="password"
                    aria-label={t("picker.connectClaude.step2")}
                    aria-invalid={tokenCheck === "invalid" || undefined}
                    aria-describedby={`${group}-token-help`}
                    value={token}
                    placeholder={TOKEN_PLACEHOLDER}
                    required
                    maxLength={4096}
                    disabled={pending}
                    autoComplete="off"
                    spellCheck={false}
                    onChange={(event) => {
                      setToken(normalizeClaudeToken(event.target.value));
                      setError(undefined);
                    }}
                  />
                  {tokenCheck === "invalid" ? (
                    <small id={`${group}-token-help`} role="alert" className="acpmux-add-account-error">
                      {t("picker.connectClaude.invalid")}
                    </small>
                  ) : (
                    <small id={`${group}-token-help`}>{t("picker.connectClaude.tokenHint")}</small>
                  )}
                </label>
              </>
            )}
          </div>
        )}
        {inline && (way === "new" || way === "cli" || way === "login") && inlineInfoText && (
          <p className="acpmux-add-account-info">{inlineInfoText}</p>
        )}
        {!inline && way === "new" && !inPlace && (
          <p className="acpmux-add-account-note">{t("picker.addNote.new", { brand })}</p>
        )}
        {error && (
          <p role="alert" className="acpmux-add-account-error">
            {error}
          </p>
        )}
      </div>
      <footer className="acpmux-add-account-footer">
        {inline ? (
          <>
            <button type="button" className="acpmux-add-account-cancel-ghost" disabled={pending} onClick={onClose}>
              {t("switch.cancelPrompt")}
            </button>
            <button
              type="submit"
              className="ui-button ui-btn"
              data-variant="solid"
              data-size="sm"
              data-disabled={pending || !ready ? "" : undefined}
              disabled={pending || !ready}
            >
              {submitLabel}
            </button>
          </>
        ) : (
          <>
            <DialogButton
              dialogKey="escape"
              className="ui-button ui-btn"
              data-variant="subtle"
              data-size="md"
              data-disabled={pending ? "" : undefined}
              disabled={pending}
              onClick={onClose}
            >
              {t("switch.cancelPrompt")}
            </DialogButton>
            <DialogButton
              dialogKey="return"
              type="submit"
              className="ui-button ui-btn"
              data-variant="solid"
              data-size="md"
              data-disabled={pending || !ready ? "" : undefined}
              disabled={pending || !ready}
            >
              {t(way === "login" ? "harnesses.signIn" : "picker.addAccount")}
            </DialogButton>
          </>
        )}
      </footer>
    </form>
  );
  if (inline) {
    return (
      <div className="acpmux-add-account-inline" data-testid="add-account-inline">
        {content}
      </div>
    );
  }
  return content;
}

/** Standalone dialog wrapper kept for gallery and tests; the model picker renders AddAccountPanel inline. */
export function AddAccountDialog(props: AddAccountProps) {
  const t = useT();
  const [pending, setPending] = useState(false);
  const known = BRANDS[props.family];
  const multiAccount = !!known || props.family === "antigravity";
  const brand = known
    ? t(known.brand)
    : props.family === "antigravity"
      ? (props.harnessName ?? agentDisplayName("antigravity"))
      : (props.harnessName ?? props.family);
  const title = multiAccount ? t("picker.addTitle", { brand }) : t("picker.addAccount");
  return (
    <Dialog
      open
      onOpenChange={(open) => {
        if (!open && !pending) props.onClose();
      }}
      label={title}
      className="ui-glass ui-glass-floats acpmux-add-account"
      backdropClassName="acpmux-add-account-backdrop"
    >
      <AddAccountPanel {...props} variant="dialog" onPendingChange={setPending} />
    </Dialog>
  );
}
