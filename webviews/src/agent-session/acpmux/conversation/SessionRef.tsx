// An agent session reference in a reply's inline code (sessionRefs.ts): an agent link draws as a
// link that opens the session's chat when it is the reader's own or shared with them (the daemon
// resolves it), and its web page otherwise; a `HOST/NAME` draws as plain code until the daemon
// says it is a session, then as the session link chip a sender's name is (AgentTag.tsx), opening
// the chat the same way (`chat.offer.open` with `sender`, App.tsx `openSenderChat`). Once either
// names one of the reader's chats it is that chat's reference: its hover card says the chat's state,
// what it does now, its place, pull request and last change (started/SessionHoverCard.tsx), and its
// right-click menu is the chat's (menuParts.ts `session`).
import { useContext, useEffect, type ReactNode } from "react";
import { useT } from "../i18n";
import { SubsessionContext } from "../subagents/subsessions";
import { useTranscriptReadOnly } from "./readOnly";
import { CodeBroken } from "./softBreaks";
import { resolveSessionRef, sessionRefsResolve, whenIdle, type AgentRef, type SessionRefTarget } from "./sessionRefs";
import { useCanSpeculateNameRef, useSessionRef, agentLinkProps } from "./sessionRefModel";
import { openSessionAttributes } from "./menuParts";
import { useSessionHover } from "../started/useSessionHover";

function useOpenTitle(target: SessionRefTarget | null | undefined, text: string): string | undefined {
  const t = useT();
  if (!target) return undefined;
  const name = target.name ?? text;
  return target.host ? t("subagents.openOnHost", { name, host: target.host }) : t("subagents.open", { name });
}

export function SessionRefCode({
  text,
  agentRef,
  fallback,
}: {
  text: string;
  agentRef: AgentRef;
  fallback: ReactNode;
}) {
  const subsessions = useContext(SubsessionContext);
  const readOnly = useTranscriptReadOnly();
  const open = subsessions?.openSender ?? subsessions?.open;
  // A reader who may not open chats here (a guest) or a page with no daemon resolves nothing.
  const live = !readOnly && open !== undefined && sessionRefsResolve();
  const query = live ? agentRef.query : undefined;
  const target = useSessionRef(query, agentRef.kind === "name");
  const title = useOpenTitle(target, text);

  // A name is resolved once the page is idle, once per name for the whole page (only when its host
  // matches a known machine/peer once the daemon has reported them).
  const canSpeculate = useCanSpeculateNameRef(agentRef.kind === "name" ? query : undefined);
  const pendingName = agentRef.kind === "name" && query !== undefined && target === undefined && canSpeculate;
  useEffect(
    () => (pendingName && query ? whenIdle(() => void resolveSessionRef(query)) : undefined),
    [pendingName, query],
  );

  const sender = subsessions?.openSender !== undefined;
  const { trigger, card } = useSessionHover(target?.sessionId ?? "", open);
  const hover = target ? trigger : {};
  // With its hover card (a page with session hover), the native tooltip would cover it.
  const carded = target !== null && target !== undefined && trigger.onPointerEnter !== undefined;

  if (agentRef.kind === "name") {
    if (!target || !open) return <>{fallback}</>;
    return (
      <>
        <button
          {...hover}
          type="button"
          className="acpmux-started-chip cv-session-ref"
          aria-label={title}
          data-session-ref=""
          // The click opens it as a sender (`openSender`) where the page has one; the menu asks the same way.
          {...openSessionAttributes(target.sessionId, sender)}
          onClick={() => open(target.sessionId)}
        >
          <code className="cv-code">
            <CodeBroken text={text} />
          </code>
        </button>
        {card}
      </>
    );
  }

  const link = agentLinkProps(query, target, open, sender);
  return (
    <>
      <a
        className="cv-link cv-session-ref"
        href={agentRef.href}
        rel="noreferrer"
        aria-label={carded ? title : undefined}
        {...hover}
        {...link}
        onPointerEnter={(event) => {
          link.onPointerEnter?.();
          hover.onPointerEnter?.(event);
        }}
        onFocus={(event) => {
          link.onFocus?.();
          hover.onFocus?.(event);
        }}
      >
        <code className="cv-code">
          <CodeBroken text={text} />
        </code>
      </a>
      {target && card}
    </>
  );
}
