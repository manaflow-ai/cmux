// A hook's run in the Verbose transcript (conversation/hookRun.ts): one folded line like a tool
// row, "PreToolUse hook on Bash · added to context", that opens to what the hook added to the
// model's context, its reason or message, its plain output and its stderr, as Claude Code's
// verbose view (ctrl+o) shows them. Leo, 2026-12-03: "why dont we have verbose mode for claude
// code/the transcript".
import { intl } from "../../../ui/intl";
import { type StringKey, usePaneLanguage, useT } from "../i18n";
import type { AcpmuxRow } from "../model";
import { HOOK_TEXT_PARTS, type HookRun, type HookText, hookRunPreview, hookRunTone } from "./hookRun";
import { AlertCircle, TerminalSquare } from "./icons";
import { TranscriptActivityRow } from "./TranscriptActivityRow";
import { useTranscriptDisclosure } from "./transcriptDisclosureModel";
import { useAnchoredCollapse } from "./useAnchoredCollapse";
import "./HookRunNote.css";

const DECISIONS: Record<string, StringKey> = {
  block: "hookRun.decision.block",
  deny: "hookRun.decision.deny",
  ask: "hookRun.decision.ask",
  stop: "hookRun.decision.stop",
};

export function HookRunNote({ row, run }: { row: AcpmuxRow; run: HookRun }) {
  const t = useT();
  const language = usePaneLanguage();
  const [open, setOpen] = useTranscriptDisclosure(`hook:${row.id}`);
  const fold = useAnchoredCollapse({ open, onOpenChange: setOpen });
  const tone = hookRunTone(run);
  const title = run.matcher
    ? t("hookRun.titleMatcher", { event: run.event, matcher: run.matcher })
    : t("hookRun.title", { event: run.event });
  const decision = run.decision ? DECISIONS[run.decision] : undefined;
  const meta =
    tone === "failed"
      ? run.exitCode !== undefined
        ? t("hookRun.exited", { code: run.exitCode })
        : t("hookRun.failed")
      : tone === "decided"
        ? decision
          ? t(decision)
          : run.decision
        : tone === "context"
          ? t("hookRun.addedContext")
          : undefined;
  const preview = hookRunPreview(run);
  const kilobytes = (bytes: number) =>
    intl.NumberFormat(language, { style: "unit", unit: "kilobyte", maximumFractionDigits: 1 }).format(bytes / 1000);
  const part = (key: (typeof HOOK_TEXT_PARTS)[number][0], titleKey: StringKey, text: HookText) => (
    <section key={key} className="cv-hook-run__part" data-part={key}>
      <h4 className="cv-hook-run__title">{t(titleKey)}</h4>
      <pre className="cv-tool-output selectable cv-hook-run__text">{text.text}</pre>
      {text.fullBytes !== undefined && (
        <p className="cv-hook-run__cut">{t("hookRun.cut", { size: kilobytes(text.fullBytes) })}</p>
      )}
    </section>
  );
  return (
    <div className="cv-tools cv-hook-run" data-tone={tone}>
      <TranscriptActivityRow
        icon={tone === "failed" ? <AlertCircle /> : <TerminalSquare />}
        before={<span className="cv-hook-run__label">{title}</span>}
        meta={meta && <span className="cv-hook-run__meta">{meta}</span>}
        className="cv-hook-run__line"
        ariaLabel={meta ? `${title}, ${meta}` : title}
        expanded={open}
        headerRef={fold.headerRef}
        attributes={{ "aria-expanded": String(open), "data-find-skip": "" }}
        onClick={fold.toggle}
      >
        {preview && !open && <span className="cv-hook-run__preview">{preview}</span>}
      </TranscriptActivityRow>
      {fold.present && (
        <div {...fold.bodyProps}>
          <div className="cv-hook-run__body">
            {HOOK_TEXT_PARTS.map(([key, titleKey]) => {
              const text = run[key];
              return text ? part(key, titleKey, text) : null;
            })}
          </div>
        </div>
      )}
    </div>
  );
}
