// The device sign-in card: one provider's sign-in in place, pure props (accountSignIn.ts has the
// wire; the caller runs every step). Leo, 2026-11-22: "it's similar to the chatgpt device with the
// code login thing ... WE ABSOLUELY MUST ERR ON THE SIDE OF BEING NOT ANNOYING". So: the code shows
// large and is already on the clipboard, the page is already open beside the window, the card waits
// and turns into the account by itself, and each state has one action (Cancel stays as a quiet way
// out while it waits). Three placements share it: `inline` (inside the account row), `sheet` (a
// dialog over Settings, with steps) and `strip` (one line over the account list).
// The code reaches only the visible text: no data attribute, label or log carries it. A pasted code
// lives in this component's state until it is sent and is cleared then.
import { useEffect, useId, useRef, useState, type ReactNode } from "react";
import { copyTextResult } from "../../../agent-session/acpmux/conversation/clipboard";
import { Button } from "../../../ui/Button";
import { Dialog } from "../../../ui/Dialog";
import { StatusGlyph } from "../../../ui/StatusGlyph";
import { AgentMark } from "../../../agent-session/shared/AgentMark";
import { GitHubMark } from "../../../agent-session/acpmux/GitHubIcons";
import { Spinner } from "../../../agent-session/acpmux/conversation/icons";
import type { Strings } from "../i18n";
import { FAMILY_BRAND, FAMILY_CLI, type SignInFamily, type SignInView } from "./accountSignIn";
import { useSignInStrings } from "./strings";
import { experimentArm } from "../../../experiments/experiment";
import { chatgptSignedInLook } from "./chatgptSignedIn.experiment";
import "./signIn.css";

export type SignInLook = "inline" | "sheet" | "strip";

/** The one action a state offers (and Cancel while it waits). */
export type SignInAction = "cancel" | "copy" | "continue" | "done" | "newCode" | "tryAgain" | "install";

export type DeviceSignInCardProps = {
  family: SignInFamily;
  view: SignInView;
  look?: SignInLook;
  /** Copies the code again (it was copied on the start). */
  onCopy?(): void;
  onCancel?(): void;
  /** New code (expired) or Try again (failed): a fresh sign-in. */
  onRetry?(): void;
  /** Closes a finished or refused sign-in. */
  onDone?(): void;
  onInstall?(): void;
  /** Claude's page showed a code to paste back: sends it once. */
  onSubmitCode?(code: string): void;
  /** Opens the waiting sign-in's page again (the host's open, the default browser). With it the card
   * offers Open sign-in page and Copy link while it waits; without it neither (a host with its own). */
  onOpenPage?(url: string): void;
  /** Without `onOpenPage`: Open sign-in page as a real link the page's host opens in the default
   * browser (Settings opens every clicked link that way). */
  pageLink?: boolean;
  /** The ChatGPT signed-in arm to draw (gallery, tests); otherwise `chatgptSignedInLook`'s running arm. */
  chatgptArm?: "plan" | "account" | "row";
};

/** The action a state shows first (tests and the gallery read it). */
export function primaryAction(view: SignInView): SignInAction {
  switch (view.state) {
    case "starting":
      return "cancel";
    case "waiting":
      return view.way.kind === "code" ? "copy" : view.way.kind === "paste" ? "continue" : "cancel";
    case "signedIn":
      return "done";
    case "expired":
      return "newCode";
    case "notInstalled":
      return "install";
    case "failed":
      return view.reason === "shared_machine" ? "done" : "tryAgain";
  }
}

export function ProviderMark({ family, size = 16 }: { family: SignInFamily; size?: number }) {
  return (
    <span className="signin-mark" aria-hidden="true">
      {family === "github" ? <GitHubMark size={size} /> : <AgentMark agent={family} size={size} />}
    </span>
  );
}

const TITLE_KEY: Record<SignInFamily, string> = {
  github: "signIn.title.github",
  codex: "signIn.title.codex",
  claude: "signIn.title.claude",
  gemini: "signIn.title.google",
  antigravity: "signIn.title.google",
};

/** The state's one line under (or beside) the code. */
function statusLine(strings: Strings, family: SignInFamily, view: SignInView): string {
  switch (view.state) {
    case "starting":
      return strings.t("signIn.starting");
    case "waiting":
      if (view.way.kind === "code") return strings.t(view.copied ? "signIn.code.lead" : "signIn.code.leadNotCopied");
      return strings.t(view.way.kind === "approve" ? "signIn.approve.lead" : "signIn.paste.lead");
    case "signedIn":
      if (view.account && view.plan) return strings.format("signIn.signedInPlan", view.account, view.plan);
      return view.account ? strings.format("signIn.signedIn", view.account) : strings.t("signIn.signedInPlain");
    case "expired":
      return strings.t("signIn.expired");
    case "notInstalled":
      return strings.format("signIn.notInstalled", FAMILY_CLI[family]);
    case "failed":
      return strings.t(
        view.reason === "cancelled"
          ? "signIn.failed.cancelled"
          : view.reason === "shared_machine"
            ? "signIn.failed.sharedMachine"
            : view.reason === "already_added"
              ? "signIn.failed.alreadyAdded"
              : "signIn.failed.other",
      );
  }
}

function ActionButtons({
  view,
  strings,
  props,
  canSubmit,
  submit,
}: {
  view: SignInView;
  strings: Strings;
  props: DeviceSignInCardProps;
  canSubmit: boolean;
  submit(): void;
}) {
  const primary = primaryAction(view);
  const button = (action: SignInAction, label: string, onClick: (() => void) | undefined, solid: boolean) => (
    <Button
      key={action}
      size="sm"
      variant={solid ? "solid" : "subtle"}
      className="signin-action"
      data-sign-in-action={action}
      disabled={!onClick || (view.state === "waiting" && view.busy === true)}
      onClick={onClick}
    >
      {label}
    </Button>
  );
  const out: ReactNode[] = [];
  switch (primary) {
    case "copy":
      out.push(
        // Always "Copy": the line above says it is already copied, and a primary button reading
        // "Copied" looks like a state, not an action.
        button("copy", strings.t("signIn.copy"), props.onCopy, true),
      );
      break;
    case "continue":
      out.push(button("continue", strings.t("signIn.paste.continue"), canSubmit ? submit : undefined, true));
      break;
    case "done":
      out.push(button("done", strings.t("signIn.done"), props.onDone, true));
      break;
    case "newCode":
      out.push(button("newCode", strings.t("signIn.newCode"), props.onRetry, true));
      break;
    case "tryAgain":
      out.push(button("tryAgain", strings.t("signIn.tryAgain"), props.onRetry, true));
      break;
    case "install":
      // No installer here: the card closes instead of offering a button that does nothing.
      out.push(
        props.onInstall
          ? button("install", strings.t("signIn.install"), props.onInstall, true)
          : button("done", strings.t("signIn.done"), props.onDone, true),
      );
      break;
    case "cancel":
      break;
  }
  // While it waits, Cancel is the way out (the only button while there is nothing else to do).
  if (view.state === "starting" || view.state === "waiting")
    out.push(button("cancel", strings.t("signIn.cancel"), props.onCancel, false));
  return <span className="signin-actions">{out}</span>;
}

/** Whole minutes left until `expiresAtMs`, read again as each minute passes; null when unknown. */
function useMinutesLeft(expiresAtMs: number | undefined): number | null {
  const [now, setNow] = useState(() => Date.now());
  useEffect(() => {
    if (expiresAtMs === undefined || !Number.isFinite(expiresAtMs)) return;
    let timer: ReturnType<typeof setTimeout> | undefined;
    // Wake when the shown minute changes, not on a fixed beat.
    const tick = () => {
      const at = Date.now();
      setNow(at);
      const left = expiresAtMs - at;
      if (left > 0) timer = setTimeout(tick, (left % 60_000 || 60_000) + 50);
    };
    tick();
    return () => clearTimeout(timer);
  }, [expiresAtMs]);
  if (expiresAtMs === undefined || !Number.isFinite(expiresAtMs)) return null;
  return Math.ceil(Math.max(0, expiresAtMs - now) / 60_000);
}

/** "Expires in 9 min" under a waiting sign-in, when the daemon said when it stops working. */
function Expiry({ view, strings }: { view: SignInView; strings: Strings }) {
  const minutes = useMinutesLeft(view.state === "waiting" ? view.expiresAtMs : undefined);
  if (view.state !== "waiting" || minutes === null || minutes <= 0) return null;
  return (
    <span className="signin-expiry">
      {minutes <= 1 ? strings.t("signIn.expiresSoon") : strings.format("signIn.expiresIn", String(minutes))}
    </span>
  );
}

/** While a sign-in waits: the page again and its link, quiet beside the one action (t3code's and
 * Orca's "copy sign-in link instead": another browser, profile or private window). */
function PageLinks({
  view,
  strings,
  onOpenPage,
  pageLink,
}: {
  view: SignInView;
  strings: Strings;
  onOpenPage?: (url: string) => void;
  pageLink?: boolean;
}) {
  const [copied, setCopied] = useState(false);
  const reset = useRef<ReturnType<typeof setTimeout> | null>(null);
  useEffect(
    () => () => {
      if (reset.current) clearTimeout(reset.current);
    },
    [],
  );
  // Only where the host opts in: the chat's card draws its own page row above this card.
  if (view.state !== "waiting" || (!onOpenPage && !pageLink)) return null;
  const url = view.url;
  return (
    <span className="signin-links">
      {onOpenPage ? (
        <Button
          size="sm"
          variant="ghost"
          className="signin-link"
          data-sign-in-link="openPage"
          onClick={() => onOpenPage(url)}
        >
          {strings.t("signIn.openPage")}
        </Button>
      ) : (
        <a
          href={url}
          target="_blank"
          rel="noreferrer"
          className="ui-button ui-btn signin-link"
          data-variant="ghost"
          data-size="sm"
          data-sign-in-link="openPage"
        >
          {strings.t("signIn.openPage")}
        </a>
      )}
      <Button
        size="sm"
        variant="ghost"
        className="signin-link"
        data-sign-in-link="copyLink"
        onClick={() => {
          void copyTextResult(url).then((done) => {
            if (!done) return;
            setCopied(true);
            if (reset.current) clearTimeout(reset.current);
            reset.current = setTimeout(() => setCopied(false), 1500);
          });
        }}
      >
        {copied ? strings.t("signIn.linkCopied") : strings.t("signIn.copyLink")}
      </Button>
    </span>
  );
}

function Code({ code, strings, size }: { code: string; strings: Strings; size: "large" | "small" }) {
  return (
    <code className="signin-code selectable" data-size={size} aria-label={strings.t("signIn.code.label")}>
      {code}
    </code>
  );
}

function PasteField({
  strings,
  code,
  setCode,
  onSubmit,
  busy,
}: {
  strings: Strings;
  code: string;
  setCode(code: string): void;
  onSubmit(): void;
  busy: boolean;
}) {
  return (
    <form
      className="signin-paste"
      onSubmit={(event) => {
        event.preventDefault();
        onSubmit();
      }}
    >
      <input
        className="field signin-paste-field"
        aria-label={strings.t("signIn.code.label")}
        placeholder={strings.t("signIn.code.label")}
        type="password"
        autoComplete="off"
        autoCorrect="off"
        autoCapitalize="off"
        spellCheck={false}
        maxLength={4096}
        value={code}
        disabled={busy}
        onChange={(event) => setCode(event.currentTarget.value)}
      />
    </form>
  );
}

function StateGlyph({ view }: { view: SignInView }) {
  if (view.state === "starting" || (view.state === "waiting" && view.way.kind !== "paste"))
    return <Spinner size={14} loading />;
  if (view.state === "signedIn") return <StatusGlyph name="done" size={14} />;
  if (view.state === "failed" || view.state === "expired" || view.state === "notInstalled")
    return <StatusGlyph name="error" size={14} />;
  return null;
}

/** Where ChatGPT plan usage is managed (OpenAI's Sign in with ChatGPT guidance links here). */
export const CHATGPT_USAGE_URL = "https://chatgpt.com/settings/usage";

/** The ChatGPT mark on its own tile: white on black in light, black on white in dark (OpenAI's brand rule). */
function ChatGPTTile({ size, badge }: { size: number; badge?: boolean }) {
  return (
    <span className="signin-chatgpt-tile" data-size={size} aria-hidden="true">
      <AgentMark agent="chatgpt" size={Math.round(size * 0.6)} tint />
      {badge ? (
        <span className="signin-chatgpt-badge">
          <StatusGlyph name="done" size={12} />
        </span>
      ) : null}
    </span>
  );
}

/** A ChatGPT account that just signed in, in one of `chatgptSignedInLook`'s arms. Every arm names the
 *  plan as ChatGPT's, links to its usage page and ends with one solid action (`done`). */
function ChatGPTSignedIn({
  account,
  look,
  arm,
  titleId,
  strings,
  onDone,
}: {
  account: string | null;
  look: "inline" | "sheet";
  arm: "plan" | "account" | "row";
  titleId: string;
  strings: Strings;
  onDone?(): void;
}) {
  const manage = (
    <a
      className="ui-button ui-btn signin-manage"
      data-variant="subtle"
      data-size="sm"
      href={CHATGPT_USAGE_URL}
      target="_blank"
      rel="noreferrer"
      data-sign-in-action="manage"
    >
      {strings.t("signIn.plan.manage")}
    </a>
  );
  const done = (label: string) => (
    <Button
      size="sm"
      variant="solid"
      className="signin-action"
      data-sign-in-action="done"
      disabled={!onDone}
      onClick={onDone}
    >
      {label}
    </Button>
  );
  const tile = look === "sheet" ? 32 : 28;
  if (arm === "row") {
    return (
      <div className="signin-chatgpt" data-arm="row">
        <ChatGPTTile size={tile} />
        <span className="signin-chatgpt-who">
          <span className="signin-title" id={titleId}>
            {strings.t("signIn.plan.signedInWith")}
          </span>
          {account ? <span className="signin-chatgpt-account selectable">{account}</span> : null}
        </span>
        <span className="signin-actions">
          {manage}
          {done(strings.t("signIn.done"))}
        </span>
      </div>
    );
  }
  if (arm === "account") {
    return (
      <div className="signin-chatgpt" data-arm="account">
        <header className="signin-head">
          <ChatGPTTile size={tile} badge />
          <span className="signin-chatgpt-who">
            <span className="signin-title selectable" id={titleId}>
              {account ?? strings.t("signIn.signedInPlain")}
            </span>
            <span className="signin-chatgpt-sub">{strings.t("signIn.plan.signedInWith")}</span>
          </span>
        </header>
        <p className="signin-chatgpt-body">{strings.t("signIn.plan.body")}</p>
        <span className="signin-actions">
          {manage}
          {done(strings.t("signIn.done"))}
        </span>
      </div>
    );
  }
  return (
    <div className="signin-chatgpt" data-arm="plan">
      <header className="signin-head">
        <ChatGPTTile size={tile} />
        <span className="signin-title" id={titleId}>
          {strings.t("signIn.plan.title")}
        </span>
      </header>
      <p className="signin-chatgpt-body">{strings.t("signIn.plan.body")}</p>
      <output className="signin-line" aria-live="polite">
        <StatusGlyph name="done" size={14} />
        <span className="selectable">
          {account ? strings.format("signIn.signedIn", account) : strings.t("signIn.signedInPlain")}
        </span>
      </output>
      <span className="signin-actions">
        {manage}
        {done(strings.t("signIn.plan.gotIt"))}
      </span>
    </div>
  );
}

export function DeviceSignInCard(props: DeviceSignInCardProps) {
  const { family, view, look = "inline" } = props;
  const strings = useSignInStrings();
  const titleId = useId();
  const [code, setCode] = useState("");
  const [runningArm] = useState(() => experimentArm(chatgptSignedInLook));
  const chatgptArm = props.chatgptArm ?? runningArm;
  // Once signed in the card names the account's provider: "Sign In to ..." would read as undone.
  const title = view.state === "signedIn" ? FAMILY_BRAND[family] : strings.t(TITLE_KEY[family]);
  const line = statusLine(strings, family, view);
  const shown = view.state === "waiting" && view.way.kind === "code" ? view.way.code : null;
  const pasting = view.state === "waiting" && view.way.kind === "paste";
  const submit = () => {
    const pasted = code.trim();
    if (!pasted) return;
    setCode("");
    props.onSubmitCode?.(pasted);
  };
  const actions = (
    <ActionButtons view={view} strings={strings} props={props} canSubmit={code.trim() !== ""} submit={submit} />
  );
  const paste = pasting && (
    <PasteField
      strings={strings}
      code={code}
      setCode={setCode}
      onSubmit={submit}
      busy={view.state === "waiting" && view.busy === true}
    />
  );

  if (look === "strip") {
    return (
      <section className="signin" data-look="strip" data-state={view.state} aria-labelledby={titleId}>
        <ProviderMark family={family} size={14} />
        <span className="signin-strip-title" id={titleId}>
          {view.state === "starting" || view.state === "waiting"
            ? strings.format("signIn.strip", FAMILY_BRAND[family])
            : title}
        </span>
        <span className="signin-dot" aria-hidden="true">
          ·
        </span>
        {shown ? (
          <Code code={shown} strings={strings} size="small" />
        ) : (
          <output className="signin-line" aria-live="polite">
            {line}
          </output>
        )}
        {paste}
        {actions}
      </section>
    );
  }

  const chatgpt = family === "codex" && view.state === "signedIn";
  const body = chatgpt ? (
    <ChatGPTSignedIn
      account={view.account}
      look={look}
      arm={chatgptArm}
      titleId={titleId}
      strings={strings}
      onDone={props.onDone}
    />
  ) : (
    <>
      <header className="signin-head">
        {family === "codex" ? (
          // The same black ChatGPT tile the signed-in card ends on (OpenAI's brand rule), at the row's size inline.
          <ChatGPTTile size={look === "sheet" ? 32 : 20} />
        ) : (
          <ProviderMark family={family} size={look === "sheet" ? 28 : 16} />
        )}
        <span className="signin-title" id={titleId}>
          {title}
        </span>
      </header>
      {shown && <Code code={shown} strings={strings} size="large" />}
      {look === "sheet" && view.state === "waiting" && view.way.kind === "code" ? (
        <ol className="signin-steps">
          <li>{strings.t("signIn.step.open")}</li>
          <li>{strings.t("signIn.step.paste")}</li>
          <li>{strings.t("signIn.step.wait")}</li>
        </ol>
      ) : null}
      <output className="signin-line" aria-live="polite">
        <StateGlyph view={view} />
        <span>
          {look === "sheet" && view.state === "waiting" && view.way.kind === "code"
            ? strings.t("signIn.waiting")
            : line}
        </span>
      </output>
      <Expiry view={view} strings={strings} />
      {paste}
      {actions}
      <PageLinks
        view={view}
        strings={strings}
        {...(props.onOpenPage ? { onOpenPage: props.onOpenPage } : {})}
        {...(props.pageLink ? { pageLink: true } : {})}
      />
    </>
  );

  if (look === "sheet") {
    return (
      <Dialog
        open
        label={title}
        onOpenChange={(open) => {
          if (open) return;
          if (view.state === "starting" || view.state === "waiting") props.onCancel?.();
          else props.onDone?.();
        }}
        className="ui-glass ui-glass-floats signin-sheet"
      >
        <section className="signin" data-look="sheet" data-state={view.state} aria-labelledby={titleId}>
          {body}
        </section>
      </Dialog>
    );
  }

  return (
    <section className="signin" data-look="inline" data-state={view.state} aria-labelledby={titleId}>
      {body}
    </section>
  );
}
