import { useEffect, useId, useMemo, useRef, useState, type ReactNode } from "react";
import { pathName } from "../chips/paths";
import { mcpTitleName } from "../conversation/mcpCalls";
import { toolIcon } from "../conversation/toolRowModel";
import { permissionDiffs } from "../permissionMessage";
import { shellCommand } from "../toolActivity";
import { useT, type StringKey } from "../i18n";
import { SHORTCUT_ACTIONS, useShortcut, withShortcut } from "../shortcuts";
import { errorMessage } from "../transportErrors";
import type { PermissionClientState, PermissionDecision, PermissionGroupItem } from "./protocol";
import { groupsHoldStack } from "./askRows";
import { permissionKeyAction } from "./prompt";
import { permissionReading, usePermissionUpkeep } from "./upkeep";
import { ProposedEdits } from "./ProposedEdits";
import { AskCode, AskExpand, AskList, AskTitle, AskWell, type AskWellKind } from "./AskCard";
import { useAskExpand, useProposedFiles } from "./askState";
import { ALLOW_KEY, ALWAYS_KEY, DENY_KEY } from "./cardKeys";
import { PermissionActionButton, PermissionCardFrame } from "../PermissionCard";
import { focusRoute } from "../../../ui/focusRoute";
import { Surface } from "../../../ui/surface/Surface";
import { useHoldToApprove, type HoldControl } from "./useHoldToApprove";
import { holdApplies, holdSettings } from "./holdToApprove";
import type { HoldScope } from "./holdToApprove.experiment";

/// Each answer's label and card key, as the single card's (Unified C2): Deny with Esc, Allow for this chat with
/// no keycap, Allow with ⌘↩.
const ANSWERS: Record<PermissionDecision, { label: StringKey; key: typeof DENY_KEY }> = {
  allow_once: { label: "permission.allow", key: ALLOW_KEY },
  allow_chat: { label: "permission.allowChat", key: ALWAYS_KEY },
  deny: { label: "permission.deny", key: DENY_KEY },
};

/// ACP tool kinds to the verb before what the call names.
const verbs: Partial<Record<string, StringKey>> = {
  execute: "permission.verb.run",
  edit: "permission.verb.edit",
  read: "permission.verb.read",
  delete: "permission.verb.delete",
  move: "permission.verb.move",
  fetch: "permission.verb.fetch",
  search: "permission.verb.search",
};

type Props = {
  state: PermissionClientState;
  onRespond(groupId: string, revision: number, decision: PermissionDecision): void;
  onRetry(): void;
  onRevoke(): void;
  onRefresh(): void;
  /// Hold to approve's scope and hold time, in place of the experiments' (holdToApprove.experiment.ts).
  /// The pane passes none; the gallery and tests do.
  hold?: { scope: HoldScope; durationMs: number; reduced?: boolean };
  /// Whether a failed read has lasted past the deadline, from the pane's `usePermissionUpkeep`,
  /// which also runs the app's Check and retry, Revoke and Refresh while the panel draws nothing.
  /// Absent (the gallery, tests), the panel runs that work itself.
  still?: boolean;
};

const record = (value: unknown) =>
  value && typeof value === "object" && !Array.isArray(value) ? (value as Record<string, unknown>) : undefined;
const text = (value: unknown) => (typeof value === "string" && value.trim() ? value : undefined);

/// What one request asks, as its row names it: what the call does in the agent's words when it
/// says (acpmux's `summary`, a shell call's description), else a verb and the command, path,
/// address or pattern the call carries (in the code face), else the agent's title for it.
function askOf(item: PermissionGroupItem, fallback: string) {
  const request = record(item.request);
  const subject = record(request?.subject);
  const subjectTool = subject?.type === "tool_call" ? record(subject.toolCall) : undefined;
  const subjectCommand = subject?.type === "command" ? subject : undefined;
  const requestTitle = text(request?.title) ?? text(request?.description);
  const tool = record(request?.toolCall) ?? subjectTool;
  const input = record(tool?.rawInput) ?? subjectCommand;
  const kind = text(tool?.kind) ?? (subjectCommand ? "execute" : undefined);
  const paths = (Array.isArray(tool?.locations) ? tool.locations : [])
    .map((location) => text(record(location)?.path))
    .filter((path): path is string => path !== undefined);
  // acpmux's copy drops the line it put before a subagent's command to name the caller.
  const command = kind === "execute" ? (text(item.command) ?? text(shellCommand(input))) : undefined;
  const summary = text(item.summary);
  const path = paths[0] ?? text(input?.file_path) ?? text(input?.path);
  const named =
    kind === "execute"
      ? command
      : kind === "edit" || kind === "read" || kind === "delete" || kind === "move"
        ? path && pathName(path)
        : kind === "fetch"
          ? text(input?.url)
          : kind === "search"
            ? (text(input?.pattern) ?? text(input?.query))
            : undefined;
  return {
    tool,
    kind,
    // The title already says what the call does ("Edit upload.sh"): no verb before it.
    verb: summary === undefined && named !== undefined ? verbs[kind ?? ""] : undefined,
    subject:
      summary ??
      named ??
      (typeof tool?.title === "string" ? mcpTitleName(tool.title) : undefined) ??
      text(subjectCommand?.title) ??
      requestTitle ??
      text(tool?.title) ??
      fallback,
    code: summary === undefined && named !== undefined,
    summary,
    command,
    cwd: text(input?.cwd),
    scope:
      text(input?.app) ??
      text(input?.application) ??
      text(input?.appName) ??
      paths[0] ??
      text(input?.file_path) ??
      text(input?.path) ??
      text(input?.url) ??
      text(input?.cwd),
    paths,
    input: tool?.rawInput,
  };
}

/// One answer of a waiting group, the single card's button (PermissionActionButton). Under hold to approve
/// (HoldButton.tsx) an allow answers after a held press, never a click; it registers its hold so the
/// panel's keys (Return, ⌘↩) can run it.
function AnswerButton({
  holdKey,
  identity,
  decision,
  keyed,
  shortcut,
  title,
  disabled,
  holds,
  durationMs,
  reduced,
  onRespond,
  register,
}: {
  holdKey: string;
  /// What a hold answers: the group, its revision and the decision. A hold answers only the identity
  /// it started on, so a new revision or group needs a new press.
  identity: string;
  decision: PermissionDecision;
  /// The group the keys answer: its buttons draw the card keys and list the app shortcut.
  keyed: boolean;
  shortcut?: string;
  title?: string;
  disabled: boolean;
  holds: boolean;
  durationMs: number;
  reduced?: boolean;
  onRespond(): void;
  register(key: string, hold: HoldControl | undefined): void;
}) {
  const t = useT();
  const hold = useHoldToApprove({
    enabled: holds,
    identity,
    durationMs,
    disabled,
    reducedOverride: reduced,
    onComplete: onRespond,
  });
  useEffect(() => {
    register(holdKey, hold);
    return () => register(holdKey, undefined);
  });
  const answer = ANSWERS[decision];
  return (
    <PermissionActionButton
      label={t(answer.label)}
      kind={decision === "allow_once" ? "primary" : "secondary"}
      className={`acpmux-ask-action acpmux-ask-action-${decision}`}
      data-decision={decision}
      cardKey={keyed ? answer.key : undefined}
      shortcut={keyed ? shortcut : undefined}
      title={title}
      disabled={disabled}
      onClick={onRespond}
      hold={hold}
      holdDescription={t("permission.holdToAllow")}
    />
  );
}

/// An edit's proposed change in a batch's well, under its row's list, with its own file header.
function ItemEdits({ item, tool }: { item: PermissionGroupItem; tool: unknown }) {
  const diffs = useMemo(() => permissionDiffs(tool as Parameters<typeof permissionDiffs>[0]), [tool]);
  const files = useProposedFiles(item.permissionId, diffs);
  return files.length ? <ProposedEdits files={files} headless={false} /> : null;
}

/// One waiting group as the single card draws an ask (Unified C2): its glyph and what it asks in the
/// header, what it runs, edits or lists in the well, its notes, then Deny at the leading edge and Always
/// allow and Allow at the trailing edge. One request names its command, file or address; several are
/// "Run N actions" with a row each in the well. The folder line is gone: a path is the title's hover.
function GroupAsk({
  group,
  expandSignal,
  notes,
  deny,
  allows,
}: {
  group: PermissionClientState["groups"][number];
  expandSignal: number;
  notes: ReactNode;
  deny?: ReactNode;
  allows?: ReactNode;
}) {
  const t = useT();
  const well = useAskExpand(`${group.groupId}:${group.revision}`);
  const [overflow, setOverflow] = useState(false);
  const wellId = useId();
  const { expand } = well;
  const lastSignal = useRef(expandSignal);
  // The app's Expand shortcut (permissionExpand) opens an overflowing well on a new signal only.
  useEffect(() => {
    if (expandSignal === lastSignal.current) return;
    lastSignal.current = expandSignal;
    if (overflow) expand();
  }, [expandSignal, expand, overflow]);
  // whole-list-ok: a group's requests are this card's own entry; it draws every one of them
  const asks = group.items.map((item) => ({ item, ask: askOf(item, t("permission.toolRequest")) }));
  const single = asks.length === 1 ? asks[0] : undefined;
  const singleTool = single?.ask.tool;
  const diffs = useMemo(() => (singleTool ? permissionDiffs(singleTool) : undefined), [singleTool]);
  const files = useProposedFiles(single?.item.permissionId ?? group.groupId, diffs);
  const file = files.length === 1 ? files[0] : undefined;
  const label = (ask: ReturnType<typeof askOf>) => (ask.verb ? `${t(ask.verb)} ${ask.subject}` : ask.subject);
  let title: ReactNode;
  let wellKind: AskWellKind | undefined;
  let wellBody: ReactNode;
  if (single) {
    const { ask } = single;
    if (ask.command) {
      title = <AskTitle text={ask.summary ?? t("permission.runCommand")} full={ask.cwd} />;
      wellKind = "code";
      wellBody = <AskCode>{ask.command}</AskCode>;
    } else if (files.length) {
      const headless = Boolean(file && ask.summary === undefined);
      title =
        headless && file ? (
          <AskTitle
            text={t("permission.verb.edit")}
            code={pathName(file.path)}
            full={file.path}
            added={file.additions}
            removed={file.deletions}
          />
        ) : (
          <AskTitle
            text={ask.summary ?? label(ask)}
            full={ask.scope}
            added={file?.additions}
            removed={file?.deletions}
          />
        );
      wellKind = "diff";
      wellBody = <ProposedEdits files={files} headless={headless} />;
    } else {
      title = ask.code ? (
        <AskTitle text={ask.verb ? t(ask.verb) : undefined} code={ask.subject} full={ask.scope} />
      ) : (
        <AskTitle text={ask.subject} full={ask.scope} />
      );
    }
  } else if (asks.length === 0) {
    title = <AskTitle text={t("permission.title")} />;
  } else {
    title = <AskTitle text={t("permission.actions", { n: asks.length })} />;
    // whole-list-ok: a group's requests are this card's own entry; a diff in any of them sizes its well
    const edits = asks.some(({ ask }) => (permissionDiffs(ask.tool)?.length ?? 0) > 0);
    wellKind = edits ? "diff" : "list";
    wellBody = (
      <>
        <AskList
          rows={asks.map(({ item, ask }) => ({
            key: item.permissionId,
            icon: toolIcon(ask.kind),
            code: Boolean(ask.command) && ask.summary === undefined,
            title: ask.command ? undefined : ask.scope,
            text: (
              <>
                {ask.command && ask.summary === undefined ? ask.command : label(ask)}
                {item.state !== "pending" && (
                  <span className="acpmux-ask-state">
                    {" "}
                    {t(item.state === "cancelled" ? "permission.itemCancelled" : "permission.itemResolved")}
                  </span>
                )}
              </>
            ),
          }))}
        />
        {asks.map(({ item, ask }) => (
          <ItemEdits key={item.permissionId} item={item} tool={ask.tool} />
        ))}
      </>
    );
  }
  const icon = toolIcon(asks[0]?.ask.kind ?? (single?.ask.command ? "execute" : undefined));
  return (
    <PermissionCardFrame className="acpmux-permission-ask acpmux-ask-group" ariaLabel={t("permission.title")}>
      <Surface.Header
        icon={icon}
        className="acpmux-permission-request-head"
        titleClassName="acpmux-permission-request-label acpmux-ask-title"
        trailing={
          wellKind && (
            <AskExpand expanded={well.expanded} overflow={overflow} controls={wellId} onToggle={well.toggle} />
          )
        }
      >
        {title}
      </Surface.Header>
      {wellKind && (
        <AskWell kind={wellKind} expanded={well.expanded} onOverflow={setOverflow} id={wellId}>
          {wellBody}
        </AskWell>
      )}
      {notes}
      {(deny || allows) && (
        <Surface.Actions className="acpmux-permission-buttons">
          {deny}
          {allows && <Surface.Trailing className="acpmux-permission-allows">{allows}</Surface.Trailing>}
        </Surface.Actions>
      )}
    </PermissionCardFrame>
  );
}

export function PermissionPanel({ state, onRespond, onRetry, onRevoke, onRefresh, hold, still: paneStill }: Props) {
  const t = useT();
  // Hold to approve (HoldButton.tsx, off unless its experiment is on), read once per panel.
  const [experimentHold] = useState(holdSettings);
  const holdConfig = hold ?? experimentHold;
  /// Each allow button's hold, by `<groupId>:<decision>`, for the panel's keys.
  const holds = useRef(new Map<string, HoldControl>());
  const registerHold = (key: string, control: HoldControl | undefined) => {
    if (control) holds.current.set(key, control);
    else holds.current.delete(key);
  };
  const shortcuts = {
    allow_once: useShortcut(SHORTCUT_ACTIONS.permissionAllowOnce),
    allow_chat: useShortcut(SHORTCUT_ACTIONS.permissionAllowChat),
    deny: useShortcut(SHORTCUT_ACTIONS.permissionDeny),
  } satisfies Record<PermissionDecision, string | undefined>;
  const retryShortcut = useShortcut(SHORTCUT_ACTIONS.permissionRetry);
  const refreshShortcut = useShortcut(SHORTCUT_ACTIONS.permissionRefresh);
  const [expandSignal, setExpandSignal] = useState(0);
  const pendingRef = useRef<typeof state.groups>([]);
  const stateRef = useRef(state);
  stateRef.current = state;
  pendingRef.current = state.groups.filter((group) => group.state === "pending" || group.state === "collecting");
  const callbacks = useRef({ onRespond, onRetry, onRevoke, onRefresh });
  callbacks.current = { onRespond, onRetry, onRevoke, onRefresh };
  const panel = useRef<HTMLElement>(null);
  useEffect(() => {
    const handlers = new Map<string, EventListener>([
      ["permissionAllowOnce", () => respondToPending("allow_once")],
      ["permissionAllowChat", () => respondToPending("allow_chat")],
      ["permissionDeny", () => respondToPending("deny")],
      ["permissionExpand", () => setExpandSignal((value) => value + 1)],
    ]);
    /// The pending group `decision` would answer now, if any.
    function pendingFor(decision: PermissionDecision) {
      const current = stateRef.current;
      if (!current.supported || current.busy || current.loading || current.ready === false || current.uncertain)
        return undefined;
      if (decision !== "deny" && current.allowRefused) return undefined;
      return pendingRef.current.find(
        (candidate) => candidate.state === "pending" && candidate.decisions.includes(decision),
      );
    }
    /// Whether a pending group took `decision`. `event` is the key that asked, absent for an app
    /// shortcut's page event: under hold to approve a held key runs the button's hold, and a page
    /// event, which cannot be held, puts the keyboard on the button.
    function respondToPending(decision: PermissionDecision, event?: KeyboardEvent): boolean {
      const group = pendingFor(decision);
      if (!group) return false;
      const hold = holds.current.get(`${group.groupId}:${decision}`);
      if (hold) {
        if (event) hold.holdKey(event);
        else focusRoute(hold.ref.current, "person", "an app allow shortcut under hold to approve");
        return true;
      }
      callbacks.current.onRespond(group.groupId, group.revision, decision);
      return true;
    }
    // The single card's keys (prompt.ts permissionKeyAction): 1, 2 and 3, Return, ⌘↩ and Esc, with
    // nothing focused, focus in the panel or in an empty composer. Capture, as the card's.
    const onKey = (event: KeyboardEvent) => {
      const action = permissionKeyAction(event, panel.current, false);
      if (!action || action === "closeFeedback") return;
      if (!respondToPending(action === "allow_always" ? "allow_chat" : action, event)) return;
      event.preventDefault();
      event.stopPropagation();
    };
    document.addEventListener("keydown", onKey, true);
    for (const [name, handler] of handlers) window.addEventListener(`cmux-acpmux-${name}`, handler);
    return () => {
      document.removeEventListener("keydown", onKey, true);
      for (const [name, handler] of handlers) window.removeEventListener(`cmux-acpmux-${name}`, handler);
    };
  }, []);
  // The chat's permission requests could not be read (`ready` false, nothing in doubt): they are read
  // again on its own (upkeep.ts, autoRetry.ts), never behind a Refresh button, since a read has no
  // cost (Leo, 2026-11-22: "vacuous decisions like that should be just done"). Nothing shows at first;
  // past the deadline, one quiet line. A failed answer (the read is fine) keeps its words and Refresh,
  // and an answer in doubt keeps Check and retry, which sends the person's decision again.
  const ownStill = usePermissionUpkeep(state, { onRetry, onRevoke, onRefresh }, paneStill === undefined);
  const still = paneStill ?? ownStill;
  const reading = permissionReading(state).reading;
  // An answered group leaves the panel at once: its answer reads in the transcript, on the call it
  // approved or as a one-line receipt where it was answered, never again over the composer.
  if (!groupsHoldStack(state, still)) return null;
  const pending = state.groups.filter((group) => group.state === "pending" || group.state === "collecting");
  const disabled = state.busy || state.loading || state.ready === false || !!state.uncertain;
  // The group the keys answer (respondToPending): the first one waiting, whose answers draw Esc and ⌘↩,
  // as the single card's (Unified C2).
  const keyed = pending.find((group) => group.state === "pending");
  // acpmux refuses this reader's group allows (a chat on another machine, whose daemon allows only
  // from its own app): no Allow or Always that cannot count, and the reason in plain words.
  const allowRefused = state.allowRefused
    ? errorMessage({ reason: state.allowRefused }) || t("transport.personRequired")
    : undefined;
  return (
    <section
      ref={panel}
      className="acpmux-permission acpmux-permission-panel"
      aria-label={t("permission.title")}
      aria-busy={state.busy}
    >
      {pending.map((group) => {
        const groupHolds = holdApplies(
          holdConfig.scope,
          group.items.map((item) => {
            const ask = askOf(item, "");
            return { kind: ask.kind, command: ask.command };
          }),
        );
        const offered = (decision: PermissionDecision) =>
          group.state === "pending" && group.decisions.includes(decision) && (!allowRefused || decision === "deny");
        const button = (decision: PermissionDecision, title?: string) =>
          offered(decision) ? (
            <AnswerButton
              key={decision}
              holdKey={`${group.groupId}:${decision}`}
              identity={`${group.groupId}\u0000${group.revision}\u0000${decision}`}
              decision={decision}
              keyed={group === keyed}
              shortcut={shortcuts[decision]}
              title={title}
              disabled={disabled}
              holds={groupHolds && decision !== "deny"}
              durationMs={holdConfig.durationMs}
              reduced={hold?.reduced}
              onRespond={() => onRespond(group.groupId, group.revision, decision)}
              register={registerHold}
            />
          ) : undefined;
        const always = button("allow_chat", t("permission.alwaysScope"));
        const allow = button("allow_once");
        // What Always grants is its hover title (Unified C2); a refused allow and a deny-only group still
        // say so in a line, as do the requests still arriving.
        const lines = [
          group.state === "collecting" && t("permission.collecting"),
          group.state === "pending" && allowRefused,
          group.state === "pending" &&
            !allowRefused &&
            !group.decisions.includes("allow_once") &&
            t("permission.denyOnly"),
        ].filter((line): line is string => Boolean(line));
        return (
          <GroupAsk
            key={group.groupId}
            group={group}
            expandSignal={expandSignal}
            deny={button("deny")}
            allows={
              always || allow ? (
                <>
                  {always}
                  {allow}
                </>
              ) : undefined
            }
            notes={
              lines.length > 0 && (
                <Surface.Body className="acpmux-ask-notes">
                  {lines.map((line) => (
                    <output key={line} className="acpmux-ask-note">
                      {line}
                    </output>
                  ))}
                </Surface.Body>
              )
            }
          />
        );
      })}
      {reading
        ? still && (
            <p className="acpmux-permission-coverage" data-still-trying="">
              {t("permission.stillReading")}
            </p>
          )
        : state.error && (
            <div className="acpmux-permission-error" role="alert">
              <span>{state.error}</span>
              {/* retry-prompt-ok: Check and retry sends the person's permission decision again (it may run a
                tool); Refresh follows a failed answer, which the person reviews before answering again. */}
              <button disabled={state.busy || state.loading} onClick={state.uncertain ? onRetry : onRefresh}>
                {withShortcut(
                  state.uncertain ? t("permission.checkRetry") : t("permission.refresh"),
                  state.uncertain ? retryShortcut : refreshShortcut,
                )}
              </button>
            </div>
          )}
    </section>
  );
}
