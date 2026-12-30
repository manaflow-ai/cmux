// Session Info's Changes, drawn by the App (ChangesSection.tsx): every pull request the chat opened
// or changed, open ones first (changesOrder), five then Show more. A row is its title (its owner
// beside it), then `repo #N`, its lines and comments; its failing checks or its checks' state at
// the end; its state the glyph and tone alone. A click opens it beside the chat; its menu also opens
// its diff (View diff).
import type { StringKey, Translate } from "../../i18n";
import type { SummaryPullRequest } from "../../summary/sessionSummary";
import {
  CHANGES_SHOWN,
  changesOrder,
  glyphState,
  KINDS,
  type SessionInfoPullRequestStatus,
} from "../changesSectionModel";
import { PULL_REQUEST_ICONS, type PullRequestGlyphState } from "../pullRequestGlyphModel";
import {
  NATIVE_PACK_ICON,
  type NativeInfoActions,
  type NativeInfoRow,
  type NativeInfoSection,
  type NativeInfoTone,
} from "./model";
import { nativeExternalUrl, safeExternalUrl } from "./links";
import { openPullRequestDiff, pullRequestDiffUrl } from "../pullRequestDiff";

const TONES: Record<PullRequestGlyphState, NativeInfoTone> = {
  open: "done",
  draft: "muted",
  conflicting: "failed",
  merged: "accent",
  closed: "muted",
};
const SYMBOL_COLORS: Record<PullRequestGlyphState, string> = {
  open: "green",
  merged: "purple",
  draft: "yellow",
  closed: "red",
  conflicting: "red",
};
/// The state glyph's label (ChangesSection's screen-reader label): the row's tooltip here.
const STATE_LABELS: Record<PullRequestGlyphState, StringKey> = {
  open: "sessionInfo.changes.open",
  draft: "sessionInfo.changes.draft",
  merged: "header.prBadge.merged",
  closed: "header.prBadge.closed",
  conflicting: "header.prConflicts",
};
const CHECK_LABELS: Record<string, StringKey> = {
  passing: "rail.checksPassing",
  pending: "rail.checksPending",
};

export type ChangesInput = {
  /// The pull requests Changes lists (SessionInfo's `visibleChanges`), in any order.
  pullRequests: readonly SummaryPullRequest[];
  statuses: Readonly<Record<string, SessionInfoPullRequestStatus>>;
  /// Opens a pull request in the browser beside the chat.
  onOpenBeside?: (url: string) => void;
  onCopyText?: (text: string) => void;
  onDismiss?: (url: string) => void;
  /// The section is unfolded (`sections.changes`).
  open: boolean;
  /// Every row shows, past the first five (ChangesSection's own `all`, held by the caller).
  expanded?: boolean;
  onExpandedChange?: (expanded: boolean) => void;
};

export function changesSection(
  input: ChangesInput,
  actions: NativeInfoActions,
  t: Translate,
): NativeInfoSection | undefined {
  const { pullRequests, statuses, onOpenBeside, onExpandedChange } = input;
  const openUrl = nativeExternalUrl(onOpenBeside);
  if (pullRequests.length === 0) return undefined;
  const expanded = input.expanded === true;
  const ordered = changesOrder(pullRequests, statuses);
  const folds = ordered.length > CHANGES_SHOWN;
  const shownCount = folds && !expanded ? CHANGES_SHOWN : ordered.length;
  const rows: NativeInfoRow[] = [];
  for (let i = 0; i < shownCount; i += 1) {
    const pr = ordered[i]!;
    const live = statuses[pr.url] ?? {};
    const state = glyphState(pr, live);
    const ended = state === "merged" || state === "closed";
    const slash = pr.repo.lastIndexOf("/");
    const repoName = slash >= 0 ? pr.repo.slice(slash + 1) : pr.repo;
    const checks = ended ? undefined : live.checks;
    const failing = ended ? 0 : (live.failing ?? (checks === "failing" ? -1 : 0));
    const onBase = Math.min(Math.max(0, live.failingOnBase ?? 0), Math.max(0, failing));
    const comments = live.comments ?? 0;
    const line = [`${repoName} #${pr.number}`];
    if (live.additions !== undefined && live.deletions !== undefined)
      line.push(`+${live.additions} -${live.deletions}`);
    if (comments > 0) line.push(t("sessionInfo.changes.comments", { count: comments }));
    let trailing: string | undefined;
    if (failing !== 0) {
      trailing = failing > 0 ? t("sessionInfo.changes.failing", { count: failing }) : t("rail.checksFailing");
      if (onBase > 0) trailing += ` ${t("sessionInfo.changes.failingOnBase", { count: onBase })}`;
    } else if (checks && CHECK_LABELS[checks]) trailing = t(CHECK_LABELS[checks]!);
    const reference = `${pr.repo}#${pr.number}`;
    const diffUrl = pullRequestDiffUrl(pr.url);
    const canOpen = Boolean(safeExternalUrl(pr.url));
    const menu: NonNullable<NativeInfoRow["menu"]>[number][] = [];
    if (diffUrl) {
      menu.push({
        label: t("sessionInfo.changes.viewDiff"),
        action: actions.add(`changes.viewDiff:${pr.url}`, () => openPullRequestDiff(diffUrl)),
      });
    }
    if (canOpen) {
      menu.push({
        label: t("sessionInfo.changes.openBeside"),
        action: actions.add(`changes.openMenu:${pr.url}`, () => openUrl(pr.url)),
      });
    }
    if (input.onCopyText) {
      const copyText = input.onCopyText;
      menu.push(
        {
          label: t("sessionInfo.changes.copyLink"),
          action: actions.add(`changes.copyLink:${pr.url}`, () => copyText(pr.url)),
        },
        {
          label: t("sessionInfo.changes.copyReference"),
          action: actions.add(`changes.copyReference:${pr.url}`, () => copyText(reference)),
        },
      );
    }
    if (input.onDismiss) {
      const dismiss = input.onDismiss;
      menu.push({
        label: t("prDock.dismiss", { number: pr.number }),
        action: actions.add(`changes.dismiss:${pr.url}`, () => dismiss(pr.url)),
      });
    }
    const breakdown = live.breakdown;
    let hoverDetail: string | undefined;
    if (breakdown) {
      const parts: string[] = [];
      for (let k = 0; k < KINDS.length; k += 1) {
        const kind = KINDS[k]!;
        const totals = breakdown[kind];
        if (totals) {
          parts.push(`${t(`sessionInfo.changes.${kind}` as StringKey)} +${totals.additions} -${totals.deletions}`);
        }
      }
      if (parts.length > 0) hoverDetail = parts.join(" · ");
    }
    const rowTitle = (live.title ?? pr.title) || `#${pr.number}`;
    const hover: { title: string; detail?: string } = { title: rowTitle };
    if (hoverDetail) hover.detail = hoverDetail;
    const row: NativeInfoRow = {
      id: pr.url,
      // The pack's glyph, as the page's row draws it (PullRequestGlyph), not an SF Symbol.
      symbol: `${NATIVE_PACK_ICON}${PULL_REQUEST_ICONS[state]}`,
      title: rowTitle,
      subtitle: line.join("  "),
      tone: failing !== 0 ? "failed" : TONES[state],
      symbolColor: SYMBOL_COLORS[state],
      help: `${t(STATE_LABELS[state])} · ${pr.url}`,
      hover,
    };
    if (live.owner) row.detail = live.owner;
    if (trailing) row.trailing = trailing;
    if (canOpen) row.action = actions.add(`changes.open:${pr.url}`, () => openUrl(pr.url));
    if (menu.length > 0) {
      row.menu = menu;
      row.menuLabel = t("sessionInfo.changes.more", { reference });
    }
    rows.push(row);
  }
  const section: NativeInfoSection = {
    id: "changes",
    group: "made",
    title: t("header.changes"),
    meta: String(pullRequests.length),
    open: input.open,
    foldable: true,
    reorderable: true,
    rows,
  };
  if (folds && onExpandedChange) {
    section.more = {
      label: t(expanded ? "sessionInfo.changes.showLess" : "sessionInfo.changes.showMore"),
      action: actions.add("changes.more", () => onExpandedChange(!expanded)),
    };
  }
  return section;
}
