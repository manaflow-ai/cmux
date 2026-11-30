import React, { useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import { KeyHint } from "../../ui/KeyHint";
import { Menu, MenuButton, MenuItem, MenuPopup } from "../../ui/Menu";
import { ChevronDown } from "./conversation/icons";
import { Markdown } from "./conversation/Markdown";
import { toolIcon } from "./conversation/toolRowModel";
import { useT } from "./i18n";
import type { AcpmuxPermission } from "./model";
import { postNative } from "./native";
import { NativeError } from "./nativeError";
import { knownRefusalText } from "./transportErrors";
import "./permissions/externalAccess.css";
import { takePermissionFocus } from "./permissions/focusRequest";
import { compareHarnesses, harnessName, type PlanBuildElsewhere } from "./permissions/planBuild";
import { ProposedEdits } from "./permissions/ProposedEdits";
import { HoldRing } from "./permissions/HoldButton";
import { holdButtonProps, holdTitle, useHoldToApprove, type HoldControl } from "./permissions/useHoldToApprove";
import { holdApplies, holdSettings } from "./permissions/holdToApprove";
import type { HoldScope } from "./permissions/holdToApprove.experiment";
import {
  alwaysAllowScope,
  commandPreview,
  optionButtonLabel,
  permissionAnswers,
  permissionCommand,
  permissionDetail,
  permissionKeyAction,
  permissionOptionKind,
  permissionScopeText,
  permissionTitle,
  type PermissionKeyAction,
} from "./permissions/prompt";
import { SHORTCUT_ACTIONS, useShortcut } from "./shortcuts";
import { focusRoute } from "../../ui/focusRoute";
import { cx } from "../../ui/cx";
import { Surface } from "../../ui/surface/Surface";

type PermissionOption = AcpmuxPermission["options"][number];

/** The one card frame for legacy ACP asks and grouped tool permissions. */
type PermissionCardFrameProps = {
  title?: string;
  ariaLabel?: string;
  leading?: React.ReactNode;
  children: React.ReactNode;
  className?: string;
  /// Taken from code (`permissionFocus`), so its keys answer.
  focusable?: boolean;
};

export const PermissionCardFrame = React.forwardRef<HTMLFieldSetElement, PermissionCardFrameProps>(
  function PermissionCardFrame({ title, ariaLabel, leading, children, className, focusable }, ref) {
    const titleId = React.useId();
    // The ask role's shell (ui/surface) supplies material, corner, hairline, type and padding like every transcript card. The `acpmux-permission-card` class only hooks styles.css and tests.
    return (
      <Surface
        as="fieldset"
        // oxlint-disable-next-line jsx-a11y/aria-role -- the Surface role, not an ARIA role
        role="ask"
        ref={ref}
        className={cx("acpmux-permission-card", className)}
        aria-labelledby={title ? titleId : undefined}
        aria-label={!title ? ariaLabel : undefined}
        tabIndex={focusable ? -1 : undefined}
      >
        {title && (
          <Surface.Header icon={leading} titleId={titleId} className="acpmux-permission-card-heading">
            {title}
          </Surface.Header>
        )}
        {children}
      </Surface>
    );
  },
);

/// Answers remembered per card: far more than a card shows before the snapshot moves on.
const KEPT_ANSWERS = 32;

/// A key the card answers (Esc, ⌘↩), drawn as a keycap: `keys` as shown, `aria` as `aria-keyshortcuts`, `letter` (y, a, n) drawn first.
export type CardKey = { letter?: string; keys: string[]; aria: string };

/** Shared action button so grouped and legacy cards present the same localized label and key hint.
 * Only the short label and the key: what an answer covers is the card's one scope line, never the
 * button's (Leo 2026-10-25: "the allow button ... it shouldn't be encompassing so much"). With
 * `cardKey` the button shows that key as a keycap, as Claude desktop's "Deny Esc" and "Allow ⌘↩",
 * and still answers `shortcut`, which it lists after the card key. */
export function PermissionActionButton({
  label,
  shortcut,
  cardKey,
  kind,
  hold,
  holdDescription,
  ...props
}: React.ButtonHTMLAttributes<HTMLButtonElement> & {
  label: string;
  shortcut?: string;
  cardKey?: CardKey;
  /// On the ask card's actions row: the primary or a quiet secondary (ui/Button solid, subtle). Without it (Home inbox buttons) the caller's class styling stays.
  kind?: "primary" | "secondary";
  /// Hold to approve (permissions/HoldButton.tsx): answers after a held press with a leading ring; a click answers nothing.
  hold?: HoldControl;
  /// The hold's "Hold to allow" tooltip and accessible description.
  holdDescription?: string;
}) {
  const { className, ...buttonProps } = props;
  const content = (
    <>
      {hold && <HoldRing hold={hold} />}
      <span className="acpmux-permission-action-label">{label}</span>
      {cardKey ? (
        <Surface.Keys className="acpmux-permission-keys">
          {cardKey.letter && <KeyHint keys={cardKey.letter.toUpperCase()} aria-hidden="true" />}
          {cardKey.letter && (cardKey.keys.length > 0 || shortcut) && (
            <span className="acpmux-permission-keys-or" aria-hidden="true">
              /
            </span>
          )}
          {cardKey.keys.length > 0 ? (
            <KeyHint keys={cardKey.keys.join("")} aria-hidden="true" />
          ) : (
            shortcut && <KeyHint keys={shortcut} aria-hidden="true" />
          )}
        </Surface.Keys>
      ) : (
        shortcut && <KeyHint keys={shortcut} aria-hidden="true" />
      )}
    </>
  );
  const common = {
    ...(hold ? holdButtonProps(hold, holdDescription ?? "") : {}),
    title: hold ? holdTitle(buttonProps.title, holdDescription ?? "") : buttonProps.title,
    "aria-label": label,
    "aria-keyshortcuts": [cardKey?.aria, shortcut].filter(Boolean).join(" ") || undefined,
  };
  if (kind)
    return (
      <Surface.Action {...buttonProps} {...common} kind={kind} className={className}>
        {content}
      </Surface.Action>
    );
  return (
    // Home inbox buttons keep their own row styling until that surface migrates.
    <button {...buttonProps} {...common} className={className} type="button">
      {content}
    </button>
  );
}

// One keycap per key after the answer's letter (permissions/prompt.ts PERMISSION_LETTERS): "Y / ⌘ ↩", "A / ⌥⌘2", "N / Esc".
const DENY_KEY: CardKey = { letter: "n", keys: ["Esc"], aria: "n Escape" };
const ALLOW_KEY: CardKey = { letter: "y", keys: ["⌘", "↩"], aria: "y Meta+Enter" };
const ALWAYS_KEY: CardKey = { letter: "a", keys: [], aria: "a" };

/// Where Approve plan builds: here (the ask's allow) or another build.
export type PlanTarget = "here" | PlanBuildElsewhere;

/// Approve plan with its build menu as one split button: the primary approves here (⌘↩); the chevron offers Build here, Build in a new worktree (sub-session on its own branch), and Build on two agents and compare (each in its own worktree).
export function PlanBuildSplit({
  harness,
  cardKey,
  onHere,
  onBuild,
  holdFocus,
  onPick,
  children,
}: {
  harness?: string;
  cardKey?: CardKey;
  /// Under hold to approve no item answers: each picks where the held Approve plan builds (`onPick`), then the menu closes onto Approve plan (HoldButton.tsx).
  holdFocus?: React.RefObject<HTMLButtonElement | null>;
  onPick?(target: PlanTarget): void;
  onHere(): void;
  onBuild(target: PlanBuildElsewhere): void;
  /// The Approve plan button.
  children: React.ReactNode;
}) {
  const t = useT();
  const [first, second] = compareHarnesses(harness);
  return (
    <span className="acpmux-plan-build-split">
      {children}
      <Menu>
        <MenuButton
          variant="solid"
          size="md"
          className="acpmux-permission-primary acpmux-plan-build-chevron"
          label={t("permission.plan.buildMenu")}
          title={t("permission.plan.buildMenu")}
          data-menu="plan-build"
        >
          <ChevronDown size={14} />
        </MenuButton>
        <MenuPopup
          label={t("permission.plan.buildMenu")}
          align="end"
          className="acpmux-quick-menu acpmux-plan-build-menu"
          finalFocus={holdFocus}
        >
          <MenuItem
            data-value="here"
            shortcut={cardKey ? cardKey.keys.join("") : undefined}
            onSelect={holdFocus ? () => onPick?.("here") : onHere}
          >
            {t("permission.plan.buildHere")}
          </MenuItem>
          <MenuItem data-value="worktree" onSelect={() => (holdFocus ? onPick?.("worktree") : onBuild("worktree"))}>
            {t("permission.plan.buildWorktree")}
          </MenuItem>
          <MenuItem data-value="compare" onSelect={() => (holdFocus ? onPick?.("compare") : onBuild("compare"))}>
            <span className="acpmux-plan-build-item">
              <span>{t("permission.plan.buildCompare")}</span>
              <span className="acpmux-plan-build-detail">
                {t("permission.plan.buildCompareDetail", { first: harnessName(first), second: harnessName(second) })}
              </span>
            </span>
          </MenuItem>
        </MenuPopup>
      </Menu>
    </span>
  );
}

/// A permission ask as Claude desktop's "Allow Claude to use …?" card (Leo, 2026-11-05: "The
/// whole, like, allow whatever to use, allow for this session, or deny. And then it shows the
/// hotkeys."). Head: what the call does, tool glyph, muted reason. Details: command clamped to its first line ("Show full command" opens it) and one muted, ellipsized scope line (whole on hover). Answers: Deny (Esc keycap) and other agent options at the leading edge; Always allow and Allow once (⌘ ↩) at the trailing edge, each shown only if offered (permissions/prompt.ts). Deny opens a field for instructions, sent via `onDenyWithFeedback`. Keys y, a, n, 1, 2, 3, Return, ⌘↩ and Esc answer while this card is the prompt and nothing else has the keyboard.
/// In `fullAccessMode`, a remaining ask is one the mode does not answer (acpmux hub/permissions.rs `full_access_allow`), and a line says Allow once passes it this time only (Leo, 2026-11-04: "a temporary one-time sort of ask for, like if for whatever
/// reason there's the bypass permissions, it doesn't bypass every single thing").
/// A plan approval (ExitPlanMode, Grok and Cursor plan modes) renders the plan as Markdown with Approve plan and Keep planning (Leo, 2026-11-05: "i like these plans too... i want us to be able to render it
/// in ours").
export function PermissionCard({
  permission,
  onAnswer,
  onDenyWithFeedback,
  harness,
  focusComposer,
  shortcuts = true,
  waiting = 0,
  alwaysAtSource = false,
  fullAccessMode,
  onDraft,
  onBuildPlan,
  onApproveEditedPlan,
  onForkFirst,
  hold: holdOverride,
}: {
  permission: AcpmuxPermission;
  /// Sends the answer. A rejected promise means acpmux refused it (answered elsewhere, withdrawn, policy change): the card says so and its keys answer again.
  onAnswer(optionId: string): unknown;
  /// Denies with `optionId`, then gives the agent `text` (empty: deny only). False if acpmux refused: the field stays with its text.
  onDenyWithFeedback?(optionId: string, text: string): Promise<boolean>;
  harness?: string;
  focusComposer?: () => void;
  /// False while another ask takes the shortcuts (permissionKeys.ts `cardTakesShortcuts`): the card neither answers nor shows its keys.
  shortcuts?: boolean;
  /// More asks waiting behind this one, answered after it.
  waiting?: number;
  /// A peer's chat: the peer allows only once or denies from this Mac (acpmux mac_approvers.rs), so Always allow stays, disabled with the reason.
  alwaysAtSource?: boolean;
  /// The chat's mode label in its highest mode (Bypass permissions, Full access).
  fullAccessMode?: string;
  /// Told when the deny field opens (true) and closes, sent or not (false; also on unmount), so the pane keeps this card up while typing (permissionKeys.ts `heldOnCard`).
  onDraft?(open: boolean): void;
  /// A plan's other builds (`_acpmux/plan/build`): new worktree, or two harnesses to compare. Makes Approve plan a split button; acpmux answers the ask, and a rejection is a refusal shown as for `onAnswer`.
  onBuildPlan?(target: PlanBuildElsewhere, plan?: string): Promise<unknown>;
  /// Approves the plan as edited on the card (Leo's gap doc item 6: "an edit step
  /// before Approve"). Enables Edit plan; Approve after an edit sends it here, and builds elsewhere start from it.
  onApproveEditedPlan?(plan: string): Promise<unknown>;
  /// "Fork first" on a risky Cloud step (`permission.forkOffer`, acpmux fork_risky.rs): forks the machine as a checkpoint, then allows `optionId`. A rejection is a refusal the card shows (fork failed, step still waits).
  onForkFirst?(optionId: string): unknown;
  /// Hold to approve's scope and time, replacing the experiments' (holdToApprove.experiment.ts); `reduced` draws the stepped ring. The pane passes none; gallery and tests do.
  hold?: { scope: HoldScope; durationMs: number; reduced?: boolean };
}) {
  const t = useT();
  const command = permissionCommand(permission);
  /// "Fork first" only where the pane can do it, and while the ask waits.
  const forkOffer = onForkFirst && permission.pending ? permission.forkOffer : undefined;
  const preview = useMemo(() => commandPreview(command), [command]);
  const external = permission.externalAccess;
  const [settingsError, setSettingsError] = useState<{ id: string; message: string }>();
  const title = external ? t("permission.external.title", { target: external.target }) : permissionTitle(permission, t);
  const detail = external ? t("permission.external.detail") : permissionDetail(permission);
  const {
    allowOnce,
    allowAlways,
    deny: denyOption,
    others,
  } = useMemo(() => permissionAnswers(permission.options), [permission.options]);
  const alwaysScope = allowAlways && alwaysAllowScope(permission, allowAlways);
  const scopeText = external ? undefined : permissionScopeText(permission, t);
  /// The one scope line: the covered target, then the Always allow rule.
  const scopeLine = [scopeText, alwaysScope].filter(Boolean).join(" · ") || undefined;
  const targetId = React.useId();
  const ruleId = React.useId();
  const otherId = React.useId();
  const allowAlwaysLabel =
    allowAlways &&
    (permissionOptionKind(allowAlways) === "allow_chat" ? t("permission.allowChat") : t("permission.alwaysAllow"));
  const otherLabels = useMemo(() => {
    const taken = new Set<string>([t("permission.allowOnce"), t("permission.deny")]);
    if (allowAlwaysLabel) taken.add(allowAlwaysLabel);
    return others.map((option) => {
      const label = optionButtonLabel(option, t, taken);
      taken.add(label);
      return label;
    });
  }, [others, t, allowAlwaysLabel]);
  const feedback = Boolean(!external && onDenyWithFeedback && permission.pending && denyOption);
  const plan = permission.plan;
  const claude = harness === "claude" || harness?.startsWith("claude-");
  const feedbackPlaceholder = plan
    ? t("permission.plan.feedbackPlaceholder")
    : claude
      ? t("permission.claude.feedbackPlaceholder")
      : t("permission.feedbackPlaceholder");
  /// The ask whose full command is open: a new ask opens collapsed.
  const [expanded, setExpanded] = useState<string>();
  const showFull = expanded === permission.permissionId;
  const fullId = React.useId();
  // The command box swaps full and preview in one frame: the stack's room changes once and rows glide on the dock's clock (no height animated, cmuxterm-hq docs/design/transcript-motion-model.md rule 7).
  // A one-line command longer than the two-line preview is cut off, so it is measured to offer "Show full command" whenever the preview hides any.
  const previewRef = useRef<HTMLElement>(null);
  const [clamped, setClamped] = useState(false);
  useLayoutEffect(() => {
    const element = previewRef.current;
    if (!element) return;
    const measure = () => setClamped(element.scrollHeight > element.clientHeight + 1);
    measure();
    if (typeof ResizeObserver === "undefined") return;
    const observer = new ResizeObserver(measure);
    observer.observe(element);
    return () => observer.disconnect();
  }, [preview.line, showFull]);
  /// The open field's text for its ask; `sending` while its deny goes.
  const [draft, setDraft] = useState<{ permissionId: string; text: string; sending?: boolean }>();
  const writing = draft?.permissionId === permission.permissionId ? draft : undefined;
  const field = useRef<HTMLTextAreaElement>(null);
  // Reopening (Deny, its key, the shortcut) keeps the typed text.
  const openFeedback = () => {
    if (!writing) setDraft({ permissionId: permission.permissionId, text: "" });
  };
  const fieldOpen = writing !== undefined;
  const draftListener = useRef(onDraft);
  draftListener.current = onDraft;
  useEffect(() => {
    if (!fieldOpen) return;
    draftListener.current?.(true);
    return () => draftListener.current?.(false);
  }, [fieldOpen]);
  // Opened by the person's click or key, so the field takes the keyboard.
  useEffect(() => {
    if (fieldOpen) field.current?.focus();
  }, [fieldOpen]);
  const group = useRef<HTMLFieldSetElement>(null);
  /// Set when the field closes unsent: the keyboard returns to Deny.
  const backToOpener = useRef(false);
  useEffect(() => {
    if (fieldOpen || !backToOpener.current) return;
    backToOpener.current = false;
    group.current?.querySelector<HTMLElement>("[data-feedback-opener]")?.focus();
  }, [fieldOpen]);
  const closeFeedback = () => {
    if (writing?.sending) return;
    backToOpener.current = true;
    setDraft(undefined);
  };
  // Each ask's answer (out or taken) is keyed by its sending attempt, so it is answered once despite held-key repeats, a key and click both landing before the snapshot clears, or the card re-showing the ask. An acpmux refusal (`onAnswer` rejects) frees it: never heard. Taken answers persist, since the card can re-show the ask before the snapshot drops it; only the newest are kept so a long chat stays small, and an answer still out is kept until it settles.
  const answers = useRef(new Map<string, { attempt: number; out: boolean }>());
  const attempts = useRef(0);
  /// The ask shown now, read when an answer settles: only its own outcome changes the card.
  const shown = useRef(permission.permissionId);
  shown.current = permission.permissionId;
  /// The plan being edited, for the ask it was opened on (Edit plan).
  const [planEdit, setPlanEdit] = useState<{ permissionId: string; text: string }>();
  const editingPlan = Boolean(plan && onApproveEditedPlan && planEdit?.permissionId === permission.permissionId);
  /// The edit Approve sends: only if changed and non-empty; else the agent's plan goes.
  const editedText = (() => {
    if (!editingPlan || !planEdit) return undefined;
    const text = planEdit.text.trim();
    return text && text !== plan ? text : undefined;
  })();
  /// The ask whose last answer acpmux refused; shown until the next answer.
  const [refused, setRefused] = useState<string>();
  /// A refused plan build's plain-words line, shown instead of the answer's refusal.
  const [refusedWhy, setRefusedWhy] = useState<string>();
  type Sent = { permissionId: string; attempt: number };
  /// Starts one answer for the shown ask; undefined while one is out or taken.
  const begin = (): Sent | undefined => {
    const permissionId = permission.permissionId;
    if (answers.current.has(permissionId)) return undefined;
    const attempt = ++attempts.current;
    answers.current.set(permissionId, { attempt, out: true });
    setRefused(undefined);
    setRefusedWhy(undefined);
    return { permissionId, attempt };
  };
  /// Whether `sent` is still its ask's answer (no newer attempt replaced it).
  const owns = (sent: Sent) => answers.current.get(sent.permissionId)?.attempt === sent.attempt;
  /// acpmux took the answer: kept among the last KEPT_ANSWERS; the shown ask is never forgotten.
  const taken = (sent: Sent) => {
    if (!owns(sent)) return;
    // Moved to the end: map order is the order answers were taken.
    answers.current.delete(sent.permissionId);
    answers.current.set(sent.permissionId, { attempt: sent.attempt, out: false });
    let settled = 0;
    for (const answer of answers.current.values()) if (!answer.out) settled += 1;
    for (const [id, answer] of answers.current) {
      if (settled <= KEPT_ANSWERS) break;
      if (answer.out || id === shown.current) continue;
      answers.current.delete(id);
      settled -= 1;
    }
  };
  /// The answer was refused: keys and buttons answer again, and the card says so.
  const refuse = (sent: Sent, why?: string) => {
    if (!owns(sent)) return;
    answers.current.delete(sent.permissionId);
    if (shown.current !== sent.permissionId) return;
    setRefused(sent.permissionId);
    setRefusedWhy(why);
  };
  // After an answer the keyboard returns to the composer, so a stray key never answers the next ask.
  const answer = (option: PermissionOption, forkFirst = false) => {
    const sent = begin();
    if (!sent) return;
    let reply: unknown;
    try {
      // Approve plan after an edit sends the edited plan.
      reply =
        forkFirst && onForkFirst
          ? onForkFirst(option.id)
          : option === allowOnce && editedText !== undefined && onApproveEditedPlan
            ? onApproveEditedPlan(editedText)
            : onAnswer(option.id);
    } catch (error) {
      reply = Promise.reject(error);
    }
    focusComposer?.();
    // A refusal is never silent and never leaves a waiting ask unanswerable.
    Promise.resolve(reply).then(
      () => taken(sent),
      () => refuse(sent),
    );
  };
  const answerByKey = answer;
  // Hold to approve (permissions/HoldButton.tsx, off unless its experiment is on): an in-scope allow answers after a held press or key, never a click; Deny and others never hold. Settings are read once per card.
  const [experimentHold] = useState(holdSettings);
  const holdConfig = holdOverride ?? experimentHold;
  const holds = permission.pending && holdApplies(holdConfig.scope, [{ kind: permission.kind, command }]);
  const holdDescription = t("permission.holdToAllow");
  // Under hold, the plan build menu answers nothing: it picks where the held Approve plan builds, for this ask only (new asks start at here).
  const [picked, setPicked] = useState<{ permissionId: string; target: PlanTarget }>();
  const planTarget: PlanTarget =
    plan && onBuildPlan && picked?.permissionId === permission.permissionId ? picked.target : "here";
  // Each hold binds to the ask, answer and plan target it was pressed on, so a press never approves a replacement ask or builds elsewhere (HoldButton.tsx `identity`).
  const holdOnce = useHoldToApprove({
    enabled: holds && !!allowOnce && !writing,
    identity: `${permission.permissionId}\u0000${allowOnce?.id ?? ""}\u0000${planTarget}`,
    durationMs: holdConfig.durationMs,
    reducedOverride: holdOverride?.reduced,
    onComplete: () => {
      if (planTarget !== "here") build(planTarget);
      else if (allowOnce) answer(allowOnce);
    },
  });
  const holdAlways = useHoldToApprove({
    enabled: holds && !!allowAlways && !alwaysAtSource && !writing,
    identity: `${permission.permissionId}\u0000${allowAlways?.id ?? ""}`,
    durationMs: holdConfig.durationMs,
    reducedOverride: holdOverride?.reduced,
    onComplete: () => allowAlways && answer(allowAlways),
  });
  /// Builds the plan elsewhere: one answer for the ask, which acpmux gives itself.
  const build = (target: PlanBuildElsewhere) => {
    if (!onBuildPlan) return;
    const sent = begin();
    if (!sent) return;
    let reply: unknown;
    try {
      reply = onBuildPlan(target, editedText);
    } catch (error) {
      reply = Promise.reject(error);
    }
    focusComposer?.();
    // A build refused before starting (limits, missing harness, worktree error) says why: no build card exists to.
    Promise.resolve(reply).then(
      () => taken(sent),
      (failure: unknown) => {
        // Plain words, with the pane's reason if it has one; acpmux's text goes to the log.
        const known = knownRefusalText(failure);
        if (!known) console.warn("agent pane: the plan was not built", failure);
        // retry-prompt-ok: building the plan again is an answer to the agent (a paid model turn).
        refuse(sent, known ? t("permission.plan.buildRefused", { error: known }) : t("permission.plan.buildFailed"));
      },
    );
  };
  /// Deny: opens the instructions field when the pane can send it, else denies.
  const deny = (byKey = false) => {
    // An answer already out or taken (e.g. a deny with feedback sending) is not repeated.
    if (!denyOption || answers.current.has(permission.permissionId)) return;
    if (feedback) openFeedback();
    else if (byKey) answerByKey(denyOption);
    else answer(denyOption);
  };
  /// Key and shortcut actions, read at key time; `event` is the key, absent for an app shortcut's page event.
  const act = useRef<(action: PermissionKeyAction, event?: KeyboardEvent) => boolean>(() => false);
  useLayoutEffect(() => {
    act.current = (action, event) => {
      if (action === "closeFeedback") {
        if (!writing || writing.sending) return false;
        closeFeedback();
        return true;
      }
      if (answers.current.has(permission.permissionId)) return false;
      if (action === "deny") {
        if (!denyOption) return false;
        deny(true);
        return true;
      }
      const option = action === "allow_once" ? allowOnce : alwaysAtSource ? undefined : allowAlways;
      if (!option) return false;
      const hold = action === "allow_once" ? holdOnce : holdAlways;
      if (hold) {
        // A held key fills the ring until released; an app shortcut can't be held, so it focuses the button, where held Return or Space answers.
        if (event) hold.holdKey(event);
        else focusRoute(hold.ref.current, "person", "an app allow shortcut under hold to approve");
        return true;
      }
      answerByKey(option);
      return true;
    };
  });
  const allowOnceShortcut = useShortcut(SHORTCUT_ACTIONS.permissionAllowOnce);
  const allowChatShortcut = useShortcut(SHORTCUT_ACTIONS.permissionAllowChat);
  const denyShortcut = useShortcut(SHORTCUT_ACTIONS.permissionDeny);
  const active = permission.pending && shortcuts;
  // Keys go to the page: with nothing focused the card is still the prompt. Capture, so digits beat the composer's typing-anywhere listener (composerFocus.ts); permissionKeyAction leaves keys a field, menu or button owns.
  useEffect(() => {
    if (!active) return;
    const onKey = (event: KeyboardEvent) => {
      const action = permissionKeyAction(event, group.current, fieldOpen);
      if (!action || !act.current(action, event)) return;
      event.preventDefault();
      event.stopPropagation();
    };
    document.addEventListener("keydown", onKey, true);
    return () => document.removeEventListener("keydown", onKey, true);
  }, [active, fieldOpen]);
  // Clicking the ask's notification opens the chat with the card focused (`permissionFocus`), so 1, 2, 3, Return or Esc answers.
  useEffect(() => {
    if (!active) return;
    const focus = () => {
      takePermissionFocus();
      focusRoute(group.current, "system", "a permission request");
    };
    // Asked just before mount: the chat opened first.
    if (takePermissionFocus()) focusRoute(group.current, "system", "a permission request");
    window.addEventListener("cmux-acpmux-permissionFocus", focus);
    return () => window.removeEventListener("cmux-acpmux-permissionFocus", focus);
  }, [active]);
  // The app's permission shortcuts (⌥⌘1, ⌥⌘2, ⌥⌘3) arrive as page events.
  useEffect(() => {
    if (!active) return;
    const events = [
      ["cmux-acpmux-permissionAllowOnce", "allow_once"],
      ["cmux-acpmux-permissionAllowChat", "allow_always"],
      ["cmux-acpmux-permissionDeny", "deny"],
    ] as const;
    const handlers = events.map(([event, action]) => {
      const handler = () => void act.current(action);
      window.addEventListener(event, handler);
      return [event, handler] as const;
    });
    return () => handlers.forEach(([event, handler]) => window.removeEventListener(event, handler));
  }, [active]);
  const sendFeedback = async (text: string) => {
    if (!denyOption || !onDenyWithFeedback || writing?.sending) return;
    const sent = begin();
    if (!sent) return;
    const { permissionId } = sent;
    setDraft({ permissionId, text, sending: true });
    let denied = false;
    try {
      denied = await onDenyWithFeedback(denyOption.id, text.trim());
    } catch {
      // A throw is a refusal too: nothing says acpmux took the deny.
    }
    // While it sends, the draft is this attempt's: nothing else can open or send it.
    const mine = owns(sent);
    const onCard = shown.current === permissionId;
    if (denied) {
      taken(sent);
      if (mine) setDraft((draft) => (draft?.permissionId === permissionId ? undefined : draft));
      // The keyboard returns to the composer, as for a plain deny.
      if (mine && onCard) focusComposer?.();
      return;
    }
    // Refused (answered elsewhere, or connection dropped): the field stays with its text.
    if (!mine) return;
    refuse(sent);
    setDraft((draft) => (draft?.permissionId === permissionId ? { permissionId, text } : draft));
    if (onCard) field.current?.focus();
  };

  const commandBlock = command && (
    <div className="acpmux-permission-command" data-expanded={showFull || undefined}>
      {showFull ? (
        <Surface.Inset as="pre" mono scroll id={fullId} className="acpmux-permission-command-full">
          <code>{command}</code>
        </Surface.Inset>
      ) : (
        <Surface.Inset mono className="acpmux-permission-command-preview">
          <code ref={previewRef}>{preview.line}</code>
        </Surface.Inset>
      )}
      {(preview.more || clamped || showFull) && (
        <button
          type="button"
          className="acpmux-permission-command-toggle"
          aria-expanded={showFull}
          aria-controls={showFull ? fullId : undefined}
          onClick={() => setExpanded(showFull ? undefined : permission.permissionId)}
        >
          {showFull ? t("permission.hideFullCommand") : t("permission.showFullCommand")}
        </button>
      )}
    </div>
  );
  const scopeBlock = !writing && scopeLine && (
    <p className="acpmux-permission-scope" data-scope-kind={permission.scope?.kind}>
      {scopeText && <span id={targetId}>{scopeText}</span>}
      {scopeText && alwaysScope && " · "}
      {alwaysScope && <span id={ruleId}>{alwaysScope}</span>}
    </p>
  );

  return (
    <PermissionCardFrame ref={group} className="acpmux-permission-ask" ariaLabel={title} focusable>
      <Surface.Header
        icon={toolIcon(permission.kind ?? (command ? "execute" : undefined))}
        className="acpmux-permission-request-head"
        titleClassName="acpmux-permission-request-label"
        titleProps={{ "data-external-access": external ? "" : undefined }}
      >
        {title}
      </Surface.Header>
      {/* Rendered only with content: an empty slot would still add the role's gap. */}
      {(waiting > 0 ||
        detail ||
        forkOffer ||
        (fullAccessMode && permission.pending) ||
        plan ||
        editedText !== undefined) && (
        <Surface.Body className="acpmux-permission-request" data-harness={harness || undefined}>
          {waiting > 0 && <p className="acpmux-permission-waiting">{t("permission.moreWaiting", { n: waiting })}</p>}
          {detail && <p className="acpmux-permission-request-description">{detail}</p>}
          {forkOffer && (
            <p className="acpmux-permission-fork-offer">
              {t("permission.forkFirstDetail", { reason: forkOffer.reason })}
            </p>
          )}
          {fullAccessMode && permission.pending && (
            <p className="acpmux-permission-one-time">
              {t(allowOnce ? "permission.fullAccessStillAsks" : "permission.fullAccessStillAsksNoOnce", {
                mode: fullAccessMode,
              })}
            </p>
          )}
          {plan &&
            (editingPlan && planEdit ? (
              // The plan as editable text; Approve plan sends it.
              <textarea
                className="acpmux-permission-plan acpmux-permission-plan-editor"
                aria-label={t("permission.plan.editLabel")}
                value={planEdit.text}
                rows={Math.min(16, Math.max(4, planEdit.text.split("\n").length + 1))}
                spellCheck
                // oxlint-disable-next-line jsx-a11y/no-autofocus -- opens on the user's own click on Edit plan.
                autoFocus
                onChange={(event) => setPlanEdit({ permissionId: permission.permissionId, text: event.target.value })}
                onKeyDown={(event) => {
                  // Typing stays in the field; Escape closes without sending.
                  event.stopPropagation();
                  if (event.key === "Escape") {
                    event.preventDefault();
                    setPlanEdit(undefined);
                  }
                }}
              />
            ) : (
              // Fences as plain code, scrolled inside the card when long.
              <Surface.Inset
                scroll
                className="acpmux-permission-plan selectable"
                role="document"
                aria-label={t("permission.plan.label")}
              >
                <Markdown plainCode>{plan}</Markdown>
              </Surface.Inset>
            ))}
          {editedText !== undefined && <p className="acpmux-permission-plan-edited">{t("permission.plan.edited")}</p>}
        </Surface.Body>
      )}
      {(commandBlock || scopeBlock) && (
        <div className="acpmux-permission-details">
          {commandBlock}
          {scopeBlock}
        </div>
      )}
      <ProposedEdits permissionId={permission.permissionId} diffs={permission.diffs} />
      {!writing && refused === permission.permissionId && (
        <p className="acpmux-permission-refused" role="alert">
          {refusedWhy ?? t("permission.error.refused")}
        </p>
      )}
      {!writing && (
        <Surface.Actions className="acpmux-permission-buttons">
          {others.map((option, index) => {
            const label = otherLabels[index]!;
            const full = [option.name.trim(), option.description?.trim()].filter(Boolean).join(" · ");
            const more = full && full !== label ? full : undefined;
            const fullId = `${otherId}-${index}`;
            return (
              <React.Fragment key={option.id}>
                <PermissionActionButton
                  label={label}
                  title={more}
                  aria-describedby={more ? fullId : undefined}
                  kind="secondary"
                  className="acpmux-permission-other"
                  onClick={() => answer(option)}
                />
                {more && (
                  <span id={fullId} className="acpmux-permission-sr-only">
                    {more}
                  </span>
                )}
              </React.Fragment>
            );
          })}
          {plan && onApproveEditedPlan && permission.pending && (
            <PermissionActionButton
              label={editingPlan ? t("permission.plan.discardEdit") : t("permission.plan.edit")}
              className="acpmux-permission-other acpmux-permission-plan-edit"
              data-plan-editing={editingPlan ? "" : undefined}
              onClick={() =>
                setPlanEdit(editingPlan ? undefined : { permissionId: permission.permissionId, text: plan })
              }
            />
          )}
          {denyOption && (
            <PermissionActionButton
              label={
                plan ? t("permission.plan.keepPlanning") : t(external ? "permission.external.skip" : "permission.deny")
              }
              shortcut={shortcuts ? denyShortcut : undefined}
              cardKey={shortcuts ? DENY_KEY : undefined}
              aria-describedby={scopeText ? targetId : undefined}
              kind="secondary"
              className="acpmux-permission-deny"
              data-feedback-opener=""
              onClick={() => deny()}
            />
          )}
          {external && (
            <PermissionActionButton
              kind="secondary"
              label={t("permission.external.openSettings")}
              onClick={() => {
                const id = permission.permissionId;
                setSettingsError(undefined);
                void postNative("externalAccess.openSettings", { kind: external.kind }).catch((error: unknown) => {
                  const remote = error instanceof NativeError && error.code === "remote.unsupported";
                  if (!remote) console.warn("agent pane: Open Settings failed", error);
                  if (shown.current === id)
                    setSettingsError({
                      id,
                      message: remote ? t("permission.external.remote") : t("permission.external.settingsFailed"),
                    });
                });
              }}
            />
          )}
          {(allowAlways || allowOnce) && (
            // Keeps allows together on the trailing edge so a narrow card wraps them as a pair.
            <Surface.Trailing className="acpmux-permission-allows">
              {forkOffer && allowOnce && (
                <PermissionActionButton
                  label={t("permission.forkFirst")}
                  title={forkOffer.machine}
                  kind="secondary"
                  className="acpmux-permission-fork-first"
                  onClick={() => answer(allowOnce, true)}
                />
              )}
              {allowAlways && allowAlwaysLabel && (
                <PermissionActionButton
                  label={allowAlwaysLabel}
                  shortcut={shortcuts && !alwaysAtSource ? allowChatShortcut : undefined}
                  cardKey={shortcuts && !alwaysAtSource ? ALWAYS_KEY : undefined}
                  title={alwaysAtSource ? t("permission.alwaysAtSource") : alwaysScope}
                  aria-describedby={
                    [scopeText && targetId, alwaysScope && ruleId].filter(Boolean).join(" ") || undefined
                  }
                  kind="secondary"
                  disabled={alwaysAtSource}
                  onClick={() => answer(allowAlways)}
                  hold={holdAlways}
                  holdDescription={holdDescription}
                />
              )}
              {allowOnce &&
                (() => {
                  const approve = (
                    <PermissionActionButton
                      label={
                        planTarget === "worktree"
                          ? t("permission.plan.buildWorktree")
                          : planTarget === "compare"
                            ? t("permission.plan.buildCompare")
                            : plan
                              ? t("permission.plan.approve")
                              : t("permission.allowOnce")
                      }
                      data-plan-target={holdOnce && plan ? planTarget : undefined}
                      aria-describedby={scopeText ? targetId : undefined}
                      shortcut={shortcuts ? allowOnceShortcut : undefined}
                      cardKey={shortcuts ? ALLOW_KEY : undefined}
                      kind="primary"
                      className="acpmux-permission-primary"
                      onClick={() => answer(allowOnce)}
                      hold={holdOnce}
                      holdDescription={holdDescription}
                    />
                  );
                  return plan && onBuildPlan ? (
                    <PlanBuildSplit
                      harness={harness}
                      cardKey={shortcuts ? ALLOW_KEY : undefined}
                      holdFocus={holdOnce?.ref}
                      onPick={(target) => setPicked({ permissionId: permission.permissionId, target })}
                      onHere={() => answer(allowOnce)}
                      onBuild={build}
                    >
                      {approve}
                    </PlanBuildSplit>
                  ) : (
                    approve
                  );
                })()}
            </Surface.Trailing>
          )}
        </Surface.Actions>
      )}
      {settingsError?.id === permission.permissionId && (
        <p className="acpmux-permission-refused" role="alert">
          {settingsError.message}
        </p>
      )}
      {writing && (
        <form
          className="acpmux-permission-feedback"
          onSubmit={(event) => {
            event.preventDefault();
            void sendFeedback(writing.text);
          }}
        >
          <textarea
            ref={field}
            rows={2}
            aria-label={feedbackPlaceholder}
            placeholder={feedbackPlaceholder}
            value={writing.text}
            readOnly={writing.sending}
            onChange={(event) => setDraft({ permissionId: permission.permissionId, text: event.target.value })}
            // ui-allow: Return sends, Shift-Return adds a newline, as in the composer.
            onKeyDown={(event) => {
              // Leave IME Return alone: WebKit can end composition before keydown, which then reports keyCode 229.
              if (event.key !== "Enter" || event.shiftKey) return;
              if (event.nativeEvent.isComposing || event.keyCode === 229) return;
              event.preventDefault();
              void sendFeedback(writing.text);
            }}
          />
          <div className="acpmux-permission-feedback-actions">
            <Surface.Action aria-keyshortcuts="Escape" disabled={writing.sending} onClick={closeFeedback}>
              {t("permission.feedbackCancel")}
              <Surface.Keys>
                <KeyHint keys={DENY_KEY.keys.join("")} aria-hidden="true" />
              </Surface.Keys>
            </Surface.Action>
            <Surface.Action
              kind="primary"
              type="submit"
              className="acpmux-permission-feedback-send"
              aria-keyshortcuts="Enter"
              disabled={writing.sending}
            >
              {t("permission.feedbackSend")}
              <Surface.Keys>
                <KeyHint keys="↩" aria-hidden="true" />
              </Surface.Keys>
            </Surface.Action>
          </div>
        </form>
      )}
    </PermissionCardFrame>
  );
}
