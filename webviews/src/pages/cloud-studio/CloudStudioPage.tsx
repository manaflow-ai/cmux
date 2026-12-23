// The Cloud workspace's chat. It is the local chat's screen: the local New Tab's frame, then the agent
// pane's transcript, composer and menus, over the Mac's Cloud state (StudioChatReact.swift), never a look of its own.
import { type MouseEvent, useCallback, useEffect, useMemo, useRef, useState } from "react";
import { useT } from "../../agent-session/acpmux/i18n";
import { Notice, type NoticeAction } from "../../ui/Notice";
import { hostEdit } from "../home-channels/composerEdit";
import type { PageClient } from "../shared/pageClient";
import { CloudComposer, type CloudComposerProps } from "./CloudComposer";
import { sendState } from "./CloudControls";
import { CloudNewChat } from "./CloudNewChat";
import { CloudTranscript } from "./CloudTranscript";
import { EMPTY, mergeState, OP, shownRows, type StudioState } from "./state";

export function CloudStudioPage({ client }: { client: PageClient | null }) {
  const [state, setState] = useState<StudioState>(EMPTY);
  const [draft, setDraft] = useState("");
  const epoch = useRef(-1);

  useEffect(() => {
    if (!client) return undefined;
    let ended = false;
    let unsubscribe: (() => void) | undefined;
    void client
      .subscribe<StudioState>(`${OP}state`, (next) => {
        if (ended || !next.session) return;
        setState((held) => mergeState(held, next));
        // The page owns what is typed; the Mac's draft replaces it only when the Mac changed it.
        if (next.draftEpoch !== epoch.current) {
          epoch.current = next.draftEpoch;
          setDraft(next.draft);
        }
      })
      .then((stop) => {
        if (ended) stop();
        else unsubscribe = stop;
      })
      .catch(() => undefined);
    return () => {
      ended = true;
      unsubscribe?.();
    };
  }, [client]);

  const call = useCallback(
    (op: string, params: Record<string, unknown> = {}) => {
      void client?.call(`${OP}${op}`, params).catch(() => undefined);
    },
    [client],
  );
  return <CloudStudioScreen state={state} draft={draft} onDraft={setDraft} onCall={call} client={client} />;
}

export type CloudStudioScreenProps = {
  state: StudioState;
  draft: string;
  onDraft(text: string): void;
  onCall(op: string, params?: Record<string, unknown>): void;
  client?: PageClient | null;
};

/** The screen over one state: the page's, or a gallery fixture's. */
export function CloudStudioScreen({ state, draft, onDraft, onCall, client = null }: CloudStudioScreenProps) {
  const { rows: log, pending, question } = state;
  const [sends, setSends] = useState(0);
  const rows = useMemo(() => shownRows({ rows: log, ...(pending ? { pending } : {}) }), [log, pending]);
  // Until the Mac says which chat this is, nothing is drawn: never a new chat that then fills.
  if (!state.session) return <section className="acpmux-shell" aria-busy="true" />;
  const fresh = rows.length === 0 && !state.sent;

  const send = (text: string) => {
    const { canSend, answering } = sendState(state, text);
    if (!canSend) return;
    if (answering && question) {
      onCall("answer", { id: question.id, text });
      onCall("draft", { text: "" });
    } else onCall("submit", { text });
    onDraft("");
    setSends((count) => count + 1);
  };
  const composer: CloudComposerProps = {
    state,
    draft,
    onDraft: (text) => {
      onDraft(text);
      onCall("draft", { text });
    },
    onSend: send,
    onCall,
    onEdit: client ? hostEdit(client) : undefined,
  };
  const notices = <CloudNotices state={state} onCall={onCall} />;
  if (fresh)
    return (
      <section className="acpmux-shell" aria-label={state.workspace || undefined}>
        <CloudNewChat {...composer} notices={notices} />
      </section>
    );
  // A link in a reply opens as the Mac decides: a workspace port in Cloud, any other in the browser.
  const openLink = (event: MouseEvent) => {
    const link = (event.target as Element).closest?.<HTMLAnchorElement>("a[href]");
    if (!link || !/^https?:$/.test(link.protocol)) return;
    event.preventDefault();
    event.stopPropagation();
    onCall("openUrl", { url: link.href });
  };

  return (
    <section className="acpmux-shell" aria-label={state.workspace || undefined}>
      <div className="acpmux-main" data-dock="flow">
        <div className="acpmux-stage" data-foot="" onClickCapture={openLink}>
          <CloudTranscript
            sessionId={state.session}
            agent={state.agent}
            rows={rows}
            working={state.busy}
            more={state.more}
            sends={sends}
            onHistory={() => onCall("history")}
          />
        </div>
        <div className="acpmux-dock" data-foot="">
          {notices}
          <CloudComposer {...composer} />
        </div>
      </div>
    </section>
  );
}

/** What stands between the person and the agent: the link, an undelivered message, a question. */
function CloudNotices({ state, onCall }: Pick<CloudStudioScreenProps, "state" | "onCall">) {
  const t = useT();
  const { question, link } = state;
  const actions: NoticeAction[] = [];
  if (link === "signin")
    actions.push({
      id: "signin",
      label: t("guest.invite.signInButton"),
      primary: true,
      onSelect: () => onCall("reconnect"),
    });
  else if (link === "offline" || link === "missing")
    actions.push({
      id: "reconnect",
      label: t("sessionInfo.connectors.reconnectAction"),
      primary: true,
      onSelect: () => onCall("reconnect"),
    });
  else if (state.retryable)
    actions.push({
      id: "retry",
      label: t("retry.action"),
      primary: true,
      onSelect: () => onCall("retry"),
    });
  const down = link !== "online" && link !== "starting";
  return (
    <div className="cloud-studio-notices">
      {(state.notice || (down && actions.length > 0)) && (
        <Notice
          kind="warning"
          placement="inline"
          message={state.notice || t("machineLink.offline")}
          {...(actions.length ? { actions } : {})}
        />
      )}
      {question && (
        <Notice
          kind="ask"
          placement="inline"
          title={question.label || undefined}
          message={question.text}
          actions={question.choices.map((choice) => ({
            id: choice,
            label: choice,
            onSelect: () => onCall("answer", { id: question.id, text: choice }),
          }))}
        />
      )}
    </div>
  );
}
