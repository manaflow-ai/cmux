import { type FormEvent, useEffect, useId, useMemo, useRef, useState } from "react";
import { DeviceSignInCard } from "../../pages/shared/signIn/DeviceSignInCard";
import { useAccountSignIn, type AccountSignInTransport } from "../../pages/shared/signIn/useAccountSignIn";
import { ChoiceGroup } from "../../ui/ChoiceGroup";
import { Dialog } from "../../ui/Dialog";
import { DialogButton } from "../../ui/DialogButton";
import { AgentMark } from "../shared/AgentMark";
import { CLAUDE_SETUP_TOKEN_COMMAND, normalizeClaudeToken } from "../shared/claudeSetupToken";
import type { LoginOpened, NewChatAccount } from "./chatAccounts";
import { checkToken } from "./claudeConnect";
import type { CloudSignIn as MachineSignIn } from "./cloudAgentLogin";
import { CloudSignIn } from "./conversation/CloudSignIn";
import { CopyButton } from "./conversation/CopyButton";
import { useT, type StringKey } from "./i18n";
import "./addAccount.css";
import { accountIdFor, SETTINGS_PROVIDER, SETTINGS_SIGN_IN } from "./addAccountDialogModel";
import { openModelSettings } from "./links";
import { signsInInPlace } from "./localAccountSignIn";

type Kind = "direct-subscription" | "direct-api-key";
/** The ways in, as Settings > Models offers them (modelStacks.ts `methodsForStack`):
 * new: a new account signed in in the browser; code: the same with a one-time code (Codex, for when
 * the browser flow cannot finish; orgs can turn device codes off, so the browser stays first);
 * cli: the account the CLI already has on this Mac; login: a CLI with one login of its own, signed in
 * here (Antigravity's Google page, the agent's own card) or, with nothing in place, in a terminal;
 * token: a Claude setup token (`claude setup-token`, Claude only); key: an API key;
 * settings: a provider whose sign-in lives in Settings > Models (SuperGrok's, Copilot's and Kimi's
 * device codes, OpenRouter's page) when this Mac cannot sign it in here. */
type Way = "new" | "code" | "cli" | "login" | "token" | "key" | "settings";

function WayIcon({ way, size = 15 }: { way: Way; size?: number }) {
  switch (way) {
    case "new":
    case "login":
    case "settings":
      return (
        <svg width={size} height={size} viewBox="0 0 16 16" fill="none" aria-hidden="true">
          <circle cx="8" cy="8" r="6" stroke="currentColor" strokeWidth="1.4" />
          <ellipse cx="8" cy="8" rx="2.8" ry="6" stroke="currentColor" strokeWidth="1.3" />
          <path d="M2.4 8h11.2" stroke="currentColor" strokeWidth="1.3" />
        </svg>
      );
    case "cli":
    case "code":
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

const TAB_LABEL: Record<Way, StringKey> = {
  new: "picker.addTab.browser",
  code: "picker.addTab.code",
  cli: "picker.addTab.thisMac",
  token: "picker.addTab.token",
  key: "picker.addTab.key",
  login: "picker.addTab.signIn",
  settings: "picker.addTab.signIn",
};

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
  /** The agent's own sign-in on this Mac (harnessSignIn.ts, `_acpmux/agent_login`): the card a chat
   * shows (its page, Copy link, a device or pasted code, an API key saved where the CLI reads it),
   * for a CLI with one login of its own. Taken over the terminal `logIn`. */
  machineSignIn?: MachineSignIn;
  /** Opens Settings > Models, where a key is pasted into the Keychain and SuperGrok, Copilot and
   * Kimi sign in with their device codes. */
  openSettings?(provider?: string): void;
  kinds?: Kind[];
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
  existing = [],
  initialWay,
  harnessName,
  backLabel = "Accounts",
  signIn,
  logIn,
  machineSignIn,
  openSettings = openModelSettings,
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
  // A CLI that keeps one login has no second folder to add: its "login on this Mac" was the login
  // the harness already runs on, so adding it changed nothing (cmux#68911). Its own sign-in instead.
  // A new Claude or ChatGPT login signs in right here, in the daemon's own sign-in.
  const inPlace = !!signIn && signsInInPlace(family);
  // Antigravity's own login signs in here too: Google's page in the default browser, its code pasted
  // in the card (acpmux `account_sign_in`, family antigravity), never a terminal tab.
  const googleInPlace = !!signIn && family === "antigravity";
  // Another CLI with one login: its own card here (the chat's), else Settings' sign-in, else a terminal.
  const machineCard = !known && !googleInPlace ? machineSignIn : undefined;
  const settingsSignIn = !known && !googleInPlace && !machineCard && SETTINGS_SIGN_IN.has(family);
  const subscription = kinds.includes("direct-subscription");
  const ways: Way[] = [
    ...(subscription
      ? known
        ? ([
            "new",
            // ChatGPT's one-time code, beside its browser sign-in (the daemon's `flow: "device"`).
            ...(family === "codex" && inPlace ? (["code"] as const) : []),
            "cli",
          ] as const)
        : googleInPlace || machineCard || logIn
          ? (["login"] as const)
          : settingsSignIn
            ? (["settings"] as const)
            : (["cli"] as const)
      : []),
    // Claude's long-lived token from `claude setup-token`, the same one Settings > Cloud takes.
    ...(subscription && family === "claude" ? (["token"] as const) : []),
    // The agent's own card offers its key itself (Use an API key); Antigravity's Google page does not.
    ...(kinds.includes("direct-api-key") && !(machineCard && !googleInPlace) ? (["key"] as const) : []),
  ];
  const [way, setWay] = useState<Way>(initialWay && ways.includes(initialWay) ? initialWay : (ways[0] ?? "key"));
  const [name, setName] = useState("");
  const [token, setToken] = useState("");
  const [apiKey, setApiKey] = useState("");
  const [pending, setPendingState] = useState(false);
  const sending = useRef(false);
  const [error, setError] = useState<string>();
  const brand = known ? t(known.brand) : (harnessName ?? family);
  // The family's own name for a CLI cmux has no product name for ("gemini login"), never the
  // generic "CLI login", which the sentences around it would double ("the CLI login login").
  const cli = known ? t(known.cli) : (harnessName ?? family);
  // An API key is pasted where it is kept in the Keychain: Settings > Models (the page cannot hand
  // acpmux a key itself, only a reference), or the agent's own card, which saves it where its CLI reads it.
  const keyCard = family === "antigravity" ? machineSignIn : undefined;
  const signInVia = useMemo<AccountSignInTransport>(
    () => signIn ?? { run: async () => ({ ok: true, value: {} }) },
    [signIn],
  );
  const session = useAccountSignIn(signInVia);
  const onPendingChangeRef = useRef(onPendingChange);
  onPendingChangeRef.current = onPendingChange;
  const busy = pending || !!session.running;
  // Keep the parent popover/dialog from auto-dismissing while an API add or in-place OAuth
  // session is active (switching to the default browser to approve OAuth blurs the window).
  useEffect(() => {
    onPendingChangeRef.current?.(busy);
  }, [busy]);
  useEffect(
    () => () => {
      onPendingChangeRef.current?.(false);
    },
    [],
  );
  const signedIn = session.running?.view.state === "signedIn";
  // Antigravity's login is agy's own store, no route of cmux's: the daemon names it by the family.
  const signedInRouteId =
    session.running?.view.state === "signedIn" && !googleInPlace
      ? (session.running.view.account ?? session.running.account ?? undefined)
      : undefined;
  const added = useRef(onAdded);
  added.current = onAdded;
  // Signed in: the account is listed now; the menu opens on it again.
  useEffect(() => {
    if (signedIn) added.current(signedInRouteId);
  }, [signedIn, signedInRouteId]);
  // A second login is "ChatGPT 2", then 3, ...: the first number no route has taken.
  const nextName = () => {
    for (let n = 2; ; n++) {
      const candidate = t("picker.addName.new", { brand, n });
      if (accountIdFor(candidate, family, existing) === accountIdFor(candidate, family, [])) return candidate;
    }
  };
  const newDefaultName = nextName();
  const defaultName =
    way === "new" || way === "code"
      ? newDefaultName
      : way === "cli"
        ? t("picker.addName.cli", { cli })
        : way === "token"
          ? t("picker.addName.token")
          : t("picker.addName.key", { brand });
  const id = accountIdFor(name.trim(), defaultName, existing);
  const folder = `~/.cmux/accounts/${id}`;
  const choice = (value: Way): { way: Way; title: string; detail: string } => {
    switch (value) {
      case "new":
        return { way: value, title: t("picker.addWay.new", { brand }), detail: t("picker.addWay.newDetail") };
      case "code":
        return { way: value, title: t("picker.addWay.code"), detail: t("picker.addInfo.code", { brand }) };
      case "cli":
        return {
          way: value,
          title: t("picker.addWay.cli"),
          detail: t(known ? "picker.addWay.cliDetail" : "picker.addWay.cliDetailAny", { cli }),
        };
      case "login":
        return {
          way: value,
          title: t("picker.addWay.login", { cli }),
          detail:
            googleInPlace || machineCard
              ? t("picker.addWay.loginDetailBrowser")
              : t("picker.addWay.loginDetail", { cli }),
        };
      case "settings":
        return {
          way: value,
          title: t("picker.addWay.login", { cli }),
          detail: t("picker.addInfo.signInSettings", { brand: cli }),
        };
      case "token":
        return { way: value, title: t("picker.addWay.token"), detail: t("picker.addWay.tokenDetail") };
      case "key":
        return {
          way: value,
          title: t("picker.addWay.key"),
          detail:
            keyCard || family === "claude" || family === "codex"
              ? t("picker.addWay.keyDetail")
              : t("picker.addInfo.keySettings"),
        };
    }
  };
  const choices = ways.map(choice);
  // Claude's and Codex's own key is pasted right here: the app keeps it in the Keychain and acpmux gets
  // only its reference (AgentPaneAddAccount.swift), as a setup token is.
  const pasteKey = way === "key" && !keyCard && (family === "claude" || family === "codex");
  // The way is drawn by the agent's own card (its buttons are the form's).
  const cardWay = (way === "login" && !!machineCard) || (way === "key" && !!keyCard);
  const tokenCheck = checkToken(token);
  const ready = way === "token" ? tokenCheck === "valid" : pasteKey ? apiKey.trim().length >= 8 : true;
  const submit = () => {
    if (sending.current || !ready || cardWay) return;
    if (pasteKey) {
      addRoute();
      return;
    }
    if (way === "settings" || way === "key") {
      openSettings(SETTINGS_PROVIDER[family]);
      onClose();
      return;
    }
    if (way === "login" && googleInPlace) {
      setError(undefined);
      // An older daemon with no in-place sign-in runs the terminal login it ran before.
      session.start("antigravity", null, undefined, () => {
        void logIn?.().then((opened) => {
          if (opened === "opened") onClose();
          else setError(t(opened === "none" ? "picker.loginNone" : "picker.loginRefused", { cli }));
        });
      });
      return;
    }
    if (way === "login" && logIn) {
      sending.current = true;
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
            if (opened === "opened") onClose();
            else setError(t(opened === "none" ? "picker.loginNone" : "picker.loginRefused", { cli }));
          },
          () => {
            setError(t("picker.loginRefused", { cli }));
          },
        )
        .finally(() => {
          sending.current = false;
          setPendingState(false);
        });
      return;
    }
    if ((way === "new" || way === "code") && inPlace) {
      setError(undefined);
      // The daemon names the account and its folder from the typed name; an older daemon without
      // the in-place sign-in gets the route this sheet added before.
      // Codex signs in with ChatGPT in the browser (`codex login`): an org can turn off device codes,
      // so its one-time code is the second way, asked for.
      session.start(
        family as "claude" | "codex",
        null,
        name.trim() || defaultName,
        () => addRoute(),
        family === "codex" ? (way === "code" ? "device" : "browser") : undefined,
      );
      return;
    }
    addRoute();
  };
  const addRoute = () => {
    const account: NewChatAccount = {
      id,
      kind: way === "token" ? CLAUDE_TOKEN_KIND : way === "key" ? "direct-api-key" : "direct-subscription",
      family,
      name: name.trim() || defaultName,
    };
    if (way === "new" || way === "code") account.accountHome = folder;
    // A second ChatGPT login shares the CLI's conversations, so routing can move a chat onto it.
    if ((way === "new" || way === "code") && family === "codex") account.shadow = true;
    // Every whitespace character out: a terminal that wrapped or padded the token gives back the one it printed.
    if (way === "token") account.secret = normalizeClaudeToken(token);
    // A key has no whitespace: a wrapped or padded copy gives back the one the provider showed.
    if (way === "key") account.secret = apiKey.replace(/\s+/g, "");
    sending.current = true;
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
          // The key now lives in the Keychain; the form keeps no copy of it.
          if (account.secret) setApiKey("");
          onAdded(account.id);
        },
        (failure: unknown) => {
          setError(
            // retry-prompt-ok: saving again submits the account credentials again: the person chooses
            t("environment.saveFailed", {
              reason: failure instanceof Error ? failure.message : t("picker.accountFailed"),
            }),
          );
        },
      )
      .finally(() => {
        sending.current = false;
        setPendingState(false);
      });
  };
  const title = known ? t("picker.addTitle", { brand }) : t("picker.addAccount");
  const inlineTitle = known || harnessName ? t("picker.addInline", { brand }) : t("picker.addAccount");
  const brandMark = family === "codex" ? "openai" : family;
  // The daemon's sign-in in progress (or refused, expired): the card in place of the form; its
  // Cancel brings the form back.
  const running = session.running && !signedIn ? session.running : undefined;
  const handleBackOrClose = () => {
    if (running) {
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
  const inlineInfoText = way === "new" ? t("picker.addInfo.browser") : activeChoice?.detail;
  const ctaLabel = (value: Way) => {
    switch (value) {
      case "new":
        return t("picker.addWay.new", { brand });
      case "code":
        return t("picker.addCta.code");
      case "cli":
        return t("picker.addCta.thisMac");
      case "token":
        return t("picker.addCta.token");
      case "key":
        return pasteKey ? t("turn.signIn.save") : t("picker.addCta.settings");
      case "settings":
        return t("picker.addCta.settings");
      case "login":
        return t("harnesses.signIn");
    }
  };
  const submitLabel = inline || way !== "cli" ? ctaLabel(way) : t("picker.addAccount");
  // The agent's own card: its sign-in, Copy link, code and key, with Back as the way out.
  const card =
    cardWay && (way === "key" ? keyCard : machineCard) ? (
      <div className="acpmux-add-account-card" data-testid="add-account-agent-card">
        <CloudSignIn
          signIn={(way === "key" ? keyCard : machineCard)!}
          rowId={undefined}
          prompt={undefined}
          keyOnly={way === "key"}
          onSignedIn={() => added.current()}
        />
      </div>
    ) : undefined;
  const Shell = cardWay ? "div" : "form";
  const content = running ? (
    // The card has its own form (a pasted code), so it is never inside the sheet's.
    <div className="acpmux-add-account-signin" data-testid="add-account-signin">
      {header}
      <div className="acpmux-add-account-signin-body">
        <DeviceSignInCard family={running.family} view={running.view} look="inline" {...session.card} />
      </div>
    </div>
  ) : (
    // The agent's own card has forms of its own (a code, a key), so the panel is no form around it.
    <Shell
      className="acpmux-add-account-form"
      onSubmit={(event: FormEvent) => {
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
                  <span className="acpmux-add-account-tab-label">{t(TAB_LABEL[choice.way])}</span>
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
        {card}
        {(way === "new" || way === "code" || way === "cli" || way === "token" || pasteKey) && (
          <div className="acpmux-add-account-fields">
            <label className="acpmux-add-account-field">
              <span className="acpmux-add-account-field-head">
                <span>{inline ? t("picker.addLabel") : t("environment.name")}</span>
                {inline && <span className="acpmux-add-account-field-opt">{t("picker.addOptional")}</span>}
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
            {pasteKey && (
              <label className="acpmux-add-account-field">
                <span className="acpmux-add-account-field-head">
                  <span>{t("turn.signIn.keyLabel")}</span>
                  {inline && <span className="acpmux-add-account-field-opt">{t("picker.addKeychain")}</span>}
                </span>
                <input
                  name="apiKey"
                  type="password"
                  aria-label={t("turn.signIn.keyLabel")}
                  value={apiKey}
                  placeholder={family === "claude" ? "sk-ant-api03-…" : "sk-proj-…"}
                  required
                  maxLength={4096}
                  disabled={pending}
                  autoComplete="off"
                  spellCheck={false}
                  data-1p-ignore=""
                  data-lpignore="true"
                  onChange={(event) => {
                    setApiKey(event.target.value);
                    setError(undefined);
                  }}
                />
                <small>{t("turn.signIn.keyStored")}</small>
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
                    {inline && <span className="acpmux-add-account-field-opt">{t("picker.addKeychain")}</span>}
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
        {inline && !cardWay && way !== "token" && inlineInfoText && (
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
            {!cardWay && (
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
            )}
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
            {!cardWay && (
              <DialogButton
                dialogKey="return"
                type="submit"
                className="ui-button ui-btn"
                data-variant="solid"
                data-size="md"
                data-disabled={pending || !ready ? "" : undefined}
                disabled={pending || !ready}
              >
                {submitLabel}
              </DialogButton>
            )}
          </>
        )}
      </footer>
    </Shell>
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
  const brand = known ? t(known.brand) : (props.harnessName ?? props.family);
  const title = known ? t("picker.addTitle", { brand }) : t("picker.addAccount");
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
