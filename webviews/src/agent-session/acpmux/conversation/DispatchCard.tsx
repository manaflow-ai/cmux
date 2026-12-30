// A first-class ACP dispatch operation. Dispatch, steer, brief listing and report calls get a
// compact coordination row; they never fall through to ToolRow, where a shell command or file
// diff would make the coordinator's protocol activity look like ad hoc terminal work.
import { useId, useMemo } from "react";
import type { AcpmuxActivity } from "../model";
import { useFindReveal } from "./chatFind";
import { Envelope, ToolGroup } from "./icons";
import { CopyButton } from "./CopyButton";
import { useTranscriptDisclosure } from "./transcriptDisclosureModel";
import { useT } from "../i18n";
import { dispatchDestination, type DispatchCall } from "./dispatchCalls";
import { messagePreview } from "./agentMessageRowModel";
import "./DispatchCard.css";
import { lineLabel, briefAnchor } from "./dispatchCardModel";
import { DisclosureChevron } from "./DisclosureChevron";

function dispatchCopyText(call: DispatchCall, destination: string | undefined): string {
  // l10n-allow: clipboard format is machine-readable context, not rendered pane copy.
  let out = "";
  const push = (line: string) => {
    out = out ? `${out}\n${line}` : line;
  };
  if (call.title) push(`Title: ${call.title}`);
  if (call.text) push(`Brief: ${call.text}`);
  if (call.summary && call.summary !== call.text) push(`Report: ${call.summary}`);
  if (call.from) push(`From: ${call.from}`);
  if (destination) push(`To: ${destination}`);
  if (call.stopCondition) push(`Stop condition: ${call.stopCondition}`);
  return out;
}

export function DispatchCard({ item, call }: { item: AcpmuxActivity; call: DispatchCall }) {
  const t = useT();
  const detailsId = useId();
  const [open, setOpen] = useTranscriptDisclosure(`dispatch:${item.tool?.id ?? item.text}`);
  useFindReveal(
    useMemo(() => [item], [item]),
    () => setOpen(true),
  );
  const tool = item.tool;
  const running = call.status === "running" || tool?.status === "pending" || tool?.status === "in_progress";
  const destination = dispatchDestination(call);
  const preview = messagePreview(call.text ?? call.summary ?? "");
  const title = call.title ? `'${call.title}'` : preview ? `'${preview}'` : t("message.unknown");
  const line = lineLabel(t, call, title, destination);
  const briefId = call.reportBriefId ?? call.briefId;
  const anchor = briefId ? briefAnchor(briefId) : undefined;
  const copyText = open ? dispatchCopyText(call, destination) : "";
  return (
    <div
      className={`cv-dispatch cv-dispatch--${call.kind}`}
      id={call.kind === "dispatch" && anchor ? anchor : undefined}
      data-dispatch-kind={call.kind}
      data-brief-id={briefId}
      data-from={call.from}
      data-status={call.status}
    >
      <button
        type="button"
        className={`cv-tool cv-dispatch__line is-toggle${running ? " is-live" : " is-strong"}`}
        aria-expanded={open}
        aria-controls={open ? detailsId : undefined}
        aria-label={line}
        onClick={() => setOpen((value) => !value)}
      >
        <span className="cv-tool__icon">{call.kind === "report" ? <Envelope /> : <ToolGroup />}</span>
        <span className="cv-tool__text">{line}</span>
        <DisclosureChevron open={open} />
      </button>
      {call.kind === "report" && anchor && (
        <a
          className="cv-dispatch__link"
          href={`#${anchor}`}
          aria-label={t("message.label", {
            from: call.from ?? t("message.self"),
            to: call.title ?? call.briefId ?? t("message.unknown"),
          })}
        >
          {call.title ?? call.briefId ?? t("message.unknown")}
        </a>
      )}
      {open && (
        <div id={detailsId} className="cv-dispatch__body selectable">
          {call.kind === "report" && (anchor || call.title) && (
            <div className="cv-dispatch__brief-link">
              {anchor ? <a href={`#${anchor}`}>{call.title ?? call.briefId ?? t("message.unknown")}</a> : call.title}
            </div>
          )}
          {call.text && <div className="cv-dispatch__text">{call.text}</div>}
          {call.summary && call.summary !== call.text && <div className="cv-dispatch__text">{call.summary}</div>}
          {(call.from || destination || call.stopCondition || call.briefId) && (
            <div className="cv-dispatch__meta">
              {(call.from || destination) && (
                <span>
                  {t("message.label", {
                    from: call.from ?? t("message.self"),
                    to: destination ?? t("message.unknown"),
                  })}
                </span>
              )}
              {call.stopCondition && <span>{call.stopCondition}</span>}
              {call.briefId && <span>{call.briefId}</span>}
            </div>
          )}
          {copyText && <CopyButton text={copyText} label={t("turn.copy")} className="cv-iconbtn cv-iconbtn--compact" />}
        </div>
      )}
    </div>
  );
}
