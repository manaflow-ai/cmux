// Session Info's Context, drawn by the App (SessionInfo's `context`, ContextSection.tsx): the share
// of the window used beside the title with its meter, then the window's total and a row per part
// (Claude Code's /context breakdown when acpmux kept one, else used and free). A subagent's panel
// with no usage shows what it has spent (subagentProgress) as the title's value alone.
import type { PaneLanguage, Translate } from "../../i18n";
import type { Subagent } from "../../subagents/subagentFold";
import { subagentProgress } from "../../subagents/subagentProgress";
import { contextBreakdown, contextParts } from "../contextSectionModel";
import type { NativeInfoActions, NativeInfoRow, NativeInfoSection } from "./model";
import { intl } from "../../../../ui/intl";

export const CONTEXT_SYMBOL = "gauge.with.dots.needle.33percent";

const LIST_LABEL = {
  mcpTools: "sessionInfo.context.mcpTools",
  memoryFiles: "sessionInfo.context.memoryFiles",
  skills: "sessionInfo.context.skills",
} as const;

export type ContextInput = {
  /// `summary.usage`.
  usage?: { used: number; size: number };
  /// Claude Code's /context, as acpmux kept it (`summary.contextBreakdown`).
  breakdown?: unknown;
  /// The subagent this panel lists: its progress stands in when no usage is known.
  agent?: Subagent;
  language: PaneLanguage;
  /// The section is unfolded (`sections.context`).
  open: boolean;
  /// The breakdown's folds that are open (ContextBreakdownView's own state, held by the caller).
  openLists?: ReadonlySet<string>;
  /// Opens or closes one of the breakdown's folds; without it the folds show their counts only.
  onToggleList?: (id: "mcpTools" | "memoryFiles" | "skills") => void;
  onCompact?: () => void;
};

export function contextSection(
  input: ContextInput,
  actions: NativeInfoActions,
  t: Translate,
): NativeInfoSection | undefined {
  const { usage } = input;
  const title = t("rail.context");
  if (usage === undefined || usage.size <= 0) {
    const progress = input.agent ? subagentProgress(t, input.language, input.agent) : [];
    if (progress.length === 0) return undefined;
    return {
      id: "context",
      group: "about",
      title,
      symbol: CONTEXT_SYMBOL,
      meta: progress.join(" · "),
      open: true,
      foldable: false,
      rows: [],
    };
  }
  // As the composer's context ring reads it (ComposerPickers ContextRing).
  const fraction = Math.min(1, Math.max(0, usage.used / usage.size));
  const percent = Math.round(fraction * 100);
  const tokens = intl.NumberFormat(undefined, {
    notation: "compact",
    maximumFractionDigits: 1,
  });
  const share = intl.NumberFormat(undefined, {
    style: "percent",
    maximumFractionDigits: 1,
  });
  const totalRow: NativeInfoRow = {
    id: "total",
    title: t("context.percent", { percent }),
    trailing: `${tokens.format(usage.used)} / ${tokens.format(usage.size)}`,
  };
  if (input.onCompact) {
    totalRow.buttons = [
      {
        label: t("sessionInfo.context.compactSession"),
        action: actions.add("context.compact", input.onCompact),
      },
    ];
  }
  const rows: NativeInfoRow[] = [totalRow];
  const breakdown = contextBreakdown(input.breakdown);
  if (breakdown) {
    // The open section's "N% used" line sits over the segmented bar, as the web card draws it (#53132): the
    // used categories in their hues, then the buffer; free space is the track.
    let hasBuffer = false;
    let freeRow: (typeof breakdown.rows)[number] | undefined;
    const segments: { share: number; color: string }[] = [];
    for (let i = 0; i < breakdown.rows.length; i += 1) {
      const row = breakdown.rows[i]!;
      if (row.kind === "buffer") hasBuffer = true;
      else if (row.kind === "free" && !freeRow) freeRow = row;
      const rowShare = row.share ?? 0;
      if ((row.kind === "used" || row.kind === "buffer") && rowShare > 0) {
        segments.push({
          share: rowShare,
          color: row.kind === "buffer" ? "buffer" : `context${row.tone ?? 0}`,
        });
      }
    }
    if (segments.length > 0) totalRow.segments = segments;
    const free = hasBuffer ? freeRow : undefined;
    for (let index = 0; index < breakdown.rows.length; index += 1) {
      const row = breakdown.rows[index]!;
      const drawn = (row.kind === "used" || row.kind === "buffer") && (row.share ?? 0) > 0;
      const entry: NativeInfoRow = {
        id: `category:${index}:${row.name}`,
        symbol: "square.fill",
        title: row.name,
        trailing: `${tokens.format(row.tokens)} · ${row.share === undefined ? "—" : share.format(row.share)}`,
        tone: row.kind === "used" ? undefined : "muted",
        symbolColor: row.kind === "used" ? `context${row.tone ?? 0}` : row.kind === "buffer" ? "buffer" : "free",
      };
      if (row.kind === "free" && free && input.onCompact) {
        entry.subtitle = t("sessionInfo.context.untilAutoCompact", { tokens: tokens.format(free.tokens) });
      }
      if (drawn) entry.meter = row.share;
      rows.push(entry);
    }
    for (let listIndex = 0; listIndex < breakdown.lists.length; listIndex += 1) {
      const list = breakdown.lists[listIndex]!;
      const open = input.openLists?.has(list.id) === true;
      const toggle = input.onToggleList;
      const listRow: NativeInfoRow = {
        id: `list:${list.id}`,
        symbol: open ? "chevron.down" : "chevron.right",
        title: t(LIST_LABEL[list.id]),
        trailing: String(list.items.length),
      };
      if (toggle) {
        listRow.action = actions.add(`context.toggle:${list.id}`, () => toggle(list.id));
      }
      rows.push(listRow);
      if (open) {
        for (let index = 0; index < list.items.length; index += 1) {
          const item = list.items[index]!;
          const itemRow: NativeInfoRow = {
            id: `list:${list.id}:${index}:${item.name}`,
            title: item.name,
            trailing: tokens.format(item.tokens),
            indent: 1,
          };
          if (item.detail) {
            itemRow.detail = item.detail;
            itemRow.help = item.detail;
            itemRow.hover = { title: item.name, detail: item.detail };
          }
          rows.push(itemRow);
        }
      }
    }
  } else {
    const parts = contextParts(usage);
    for (let i = 0; i < parts.length; i += 1) {
      const part = parts[i]!;
      const isUsed = part.id === "used";
      const partRow: NativeInfoRow = {
        id: part.id,
        symbol: "square.fill",
        symbolColor: isUsed ? "accent" : "free",
        title: t(isUsed ? "sessionInfo.context.used" : "sessionInfo.context.free"),
        trailing: `${tokens.format(part.tokens)} · ${share.format(part.share)}`,
      };
      if (isUsed) partRow.meter = part.share;
      else partRow.tone = "muted";
      rows.push(partRow);
    }
  }
  return {
    id: "context",
    group: "about",
    title,
    symbol: CONTEXT_SYMBOL,
    open: input.open,
    foldable: true,
    reorderable: true,
    rows,
  };
}
