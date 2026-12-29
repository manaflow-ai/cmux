import "./harnessStatus.css";
import { useLiveSummary } from "./liveSummary";
import { useEffect, useRef, useState } from "react";
import { copyTextResult } from "./conversation/clipboard";
import { Icon } from "./icons/Icon";
import { intl } from "../../ui/intl";
import { type Translate, usePaneLanguage, useT } from "./i18n";
import type { AcpmuxSnapshot } from "./model";
import { useEscapeToDismiss } from "./paneSurface";
import { usageLimitsLabel } from "./usageLimits";
import { compactingUsage } from "./usageStats";
import {
  type Summary,
  text,
  info,
  authSourceLabel,
  claudeTranscriptId,
  type StatusField,
  statusCardCopyText,
} from "./harnessStatusCardModel";
function routeLabel(summary: Summary, t: Translate): string {
  const source = info(summary);
  const route = text(source.routeName) ?? text(source.route) ?? text(summary.route);
  if (route) return route;
  const base = text(source.baseUrl) ?? text(source.baseURL) ?? text(summary.baseUrl);
  if (!base) return t("status.notReported");
  try {
    return new URL(base).origin;
  } catch {
    return t("status.reportedEndpoint");
  }
}

function listLabel(value: unknown, t: Translate): string {
  if (!Array.isArray(value)) return t("status.notReported");
  const values = value.filter((item): item is string => typeof item === "string" && Boolean(item.trim()));
  return values.length ? values.join(", ") : t("status.notReported");
}

function version(summary: Summary, t: Translate): string {
  const source = info(summary);
  return text(source.version) ?? text(summary.sessionStart?.version) ?? t("status.notReported");
}

function usageLabel(summary: Summary, t: Translate): string {
  const usage = compactingUsage(summary.usage, summary.usageStats, summary.contextBreakdown);
  if (!usage || usage.size <= 0 || usage.used < 0) return t("status.notReported");
  const percent = Math.round(Math.min(1, Math.max(0, usage.used / usage.size)) * 100);
  const num = intl.NumberFormat();
  return t("status.usage", { percent, used: num.format(usage.used), size: num.format(usage.size) });
}

function display(value: unknown, t: Translate): string {
  return text(value) ?? t("status.notReported");
}

/** The shared `/status` card. Values are normalized to labels and never render credential values. */
export function HarnessStatusCard({
  summary: drawnSummary,
  onDismiss,
}: {
  summary: AcpmuxSnapshot["summary"];
  onDismiss(): void;
}) {
  const summary = useLiveSummary(drawnSummary);
  const t = useT();
  const locale = usePaneLanguage();
  // This card can be open while the composer owns focus. Capture an otherwise-unclaimed Escape
  // here; open menus and popovers remain first in line (paneSurface.ts).
  useEscapeToDismiss(true, onDismiss, { capture: true });
  const [copiedField, setCopiedField] = useState<string>();
  const copiedTimer = useRef<number | undefined>(undefined);
  const [copiedAll, setCopiedAll] = useState(false);
  const allTimer = useRef<number | undefined>(undefined);
  const mounted = useRef(true);
  const fieldCopyRequest = useRef(0);
  const allCopyRequest = useRef(0);
  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
      fieldCopyRequest.current += 1;
      allCopyRequest.current += 1;
    };
  }, []);
  useEffect(() => () => window.clearTimeout(copiedTimer.current), []);
  useEffect(() => () => window.clearTimeout(allTimer.current), []);
  if (!summary) return null;
  const source = info(summary);
  const auth = authSourceLabel(summary, t);
  const settings = source.settingsSources ?? summary.settingsSources;
  const reportedLimits =
    usageLimitsLabel(source.usageLimits, t, locale) ?? usageLimitsLabel(summary.usageLimits, t, locale);
  // acpmux says when the sign-in has no plan limits at all (an API key, a cloud provider): the row
  // does not apply. Otherwise a chat with none yet says so plainly.
  const limitsApply = reportedLimits !== undefined || summary.usageLimitsApply !== false;
  const usageLimits = reportedLimits ?? t("status.noLimitYet");
  const claudeSessionId = claudeTranscriptId(summary);
  const fields: readonly StatusField[] = [
    [t("status.field.version"), version(summary, t)],
    [t("status.field.session"), display(summary.sessionId, t)],
    ...(claudeSessionId ? [[t("sessionInfo.environment.claudeSessionId"), claudeSessionId] as const] : []),
    [t("status.field.cwd"), display(summary.cwd, t)],
    [t("status.field.host"), display(summary.host ?? summary.peer ?? summary.machine, t)],
    [t("status.field.model"), display(summary.model, t)],
    [t("status.field.effort"), display(summary.effort, t)],
    [t("status.field.authSource"), auth],
    [t("status.field.routing"), routeLabel(summary, t)],
    [t("status.field.settings"), listLabel(settings, t)],
    [t("status.field.context"), usageLabel(summary, t)],
    ...(limitsApply ? [[t("status.field.usageLimits"), usageLimits] as const] : []),
  ];
  const copyField = async (label: string, value: string, target: HTMLElement) => {
    const selection = window.getSelection();
    if (
      selection &&
      !selection.isCollapsed &&
      selection.anchorNode &&
      target.contains(selection.anchorNode) &&
      selection.focusNode &&
      target.contains(selection.focusNode)
    ) {
      // A drag selection is the person's partial-copy gesture; don't replace it with the full
      // field just because the browser emits a click after the selection ends.
      return;
    }
    const requestId = ++fieldCopyRequest.current;
    const ok = await copyTextResult(value);
    if (!mounted.current || fieldCopyRequest.current !== requestId) return;
    window.clearTimeout(copiedTimer.current);
    copiedTimer.current = undefined;
    setCopiedField(ok ? label : undefined);
    if (ok) {
      copiedTimer.current = window.setTimeout(() => {
        if (mounted.current && fieldCopyRequest.current === requestId) setCopiedField(undefined);
      }, 1200);
    }
  };
  const copyAll = async () => {
    const requestId = ++allCopyRequest.current;
    const ok = await copyTextResult(statusCardCopyText(fields));
    if (!mounted.current || allCopyRequest.current !== requestId) return;
    window.clearTimeout(allTimer.current);
    allTimer.current = undefined;
    setCopiedAll(ok);
    if (ok) {
      allTimer.current = window.setTimeout(() => {
        if (mounted.current && allCopyRequest.current === requestId) setCopiedAll(false);
      }, 1200);
    }
  };
  return (
    <section className="acpmux-harness-status" aria-label={t("status.label")}>
      <div className="acpmux-harness-status__head">
        <div>
          <div className="acpmux-harness-status__eyebrow">{summary.harness ?? t("picker.harness")}</div>
          <h2>{t("status.title")}</h2>
        </div>
        <button
          type="button"
          className="acpmux-harness-status__copy-all"
          aria-label={copiedAll ? t("turn.copied") : t("status.copyAll")}
          onClick={() => void copyAll()}
        >
          <span aria-hidden={copiedAll}>{t("status.copyAll")}</span>
          <span aria-hidden={!copiedAll}>{t("turn.copied")}</span>
        </button>
        <button
          type="button"
          className="acpmux-harness-status__close"
          onClick={onDismiss}
          aria-label={t("status.close")}
        >
          <Icon name="action.close" size={12} />
        </button>
      </div>
      <dl className="acpmux-harness-status__grid">
        {fields.map(([label, value]) => (
          <div key={label} className="acpmux-harness-status__field">
            <dt>{label}</dt>
            <dd>
              <button
                type="button"
                className="acpmux-harness-status__value"
                data-copy-label={label}
                aria-label={`${t("turn.copy")} ${label}: ${value}`}
                onClick={(event) => void copyField(label, value, event.currentTarget)}
              >
                <span className="acpmux-harness-status__value-text">{value}</span>
                <span className="acpmux-harness-status__copy-feedback" aria-live="polite">
                  {copiedField === label ? t("turn.copied") : ""}
                </span>
              </button>
            </dd>
          </div>
        ))}
      </dl>
    </section>
  );
}
