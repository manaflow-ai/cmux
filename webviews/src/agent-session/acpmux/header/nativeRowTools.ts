import {
  askText,
  sideQuestionPrompt,
  needsYouModeCapabilities,
  type NeedsYouActions,
  type NeedsYouMode,
} from "../needsYou/needsYouModel";
import type { NeedsYouItem } from "../../../chat/transcript/needsYou/model";
import { translate, type Translate } from "../../../chat/transcript/i18n";
import { HEADER_SYMBOLS } from "./headerSymbols";
import type { HeaderQuickTool } from "../../../chat/transcript/header/headerQuickTools";
import type { HeaderPullRequest } from "../../../chat/transcript/header/headerState";
import type { PullRequestOps, HeaderOperationAction } from "./pullRequestOps";
import type { WorktreeOps } from "./worktreeOps";
import { pullRequestStatus, checkPresentation } from "./pullRequestOps";
import type { HeaderWorktree } from "./worktreePillModel";
import { intl } from "../../../ui/intl";

export const NATIVE_MAX_TOOLS = 16;
export const NATIVE_MAX_MENU_ITEMS = 32;
export const NATIVE_MAX_TOTAL_MENU_ITEMS = 256;
export const NATIVE_MAX_DEPTH = 2;
export const NATIVE_MAX_TEXT_GRAPHEMES = 64;
export const NATIVE_MAX_TEXT_BYTES = 256;
export const NATIVE_MAX_VISIBLE_TEXT_GRAPHEMES = 32;
export const NATIVE_MAX_VISIBLE_TEXT_BYTES = 128;
export const NATIVE_MAX_URL_BYTES = 2048;

export interface NativeRowTool {
  id: string;
  symbol: string;
  label: string;
  enabled: boolean;
  toggled: boolean;
  badge?: string;
  text?: string;
  menu?: NativeRowMenuItem[];
  contextMenu?: NativeRowMenuItem[];
  /// The glass toolbar experiment asks the host to draw this native control on its chrome glass.
  /// Omitted when the experiment is off so the default payload remains unchanged.
  glass?: boolean;
}
export interface NativeRowMenuItem {
  id: string;
  label: string;
  enabled: boolean;
  checked?: boolean;
  url?: string;
  role?: "destructive";
  children?: NativeRowMenuItem[];
  separatorBefore?: boolean;
}
export interface NativeRowPanel {
  id: "inspector" | "summary";
  label: string;
  toggled: boolean;
  run?: () => void;
}
export interface NativeRowNeedsYou {
  items: readonly NeedsYouItem[];
  mode: NeedsYouMode;
  actions: NeedsYouActions;
  /// Opt in only when every row action is representable by the native menu. The production
  /// header leaves the pinned editable Ask about this flow in the web popover.
  nativeMenu?: boolean;
  /// Native actions have no DOM row to own the rejection state, so the header feeds it back here.
  failure?: { itemId: string; action: "answer" | "ask"; reason?: string };
  onFailure?: (item: NeedsYouItem, action: "answer" | "ask", error: unknown) => void;
}
export interface NativeRowExtras {
  worktree?: { value: HeaderWorktree; ops: WorktreeOps };
  pullRequest?: { value: HeaderPullRequest; ops: PullRequestOps };
  needsYou?: NativeRowNeedsYou;
}
export interface RowToolBinding {
  tool: NativeRowTool;
  run?: () => void;
  runMenu?: (id: string) => void;
  /// A future publisher can reserve these rows before variable menus consume the aggregate budget.
  menuPriority?: "fixed" | "variable";
  /// Checks or asks folded after the fixed rows, at whole rows, with a "+N more" summary.
  variableMenu?: NativeRowMenuItem[];
}

// Made on first use, not while the pane's modules evaluate ahead of its handshake.
let segmenter: Intl.Segmenter | undefined;
const characters = () => (segmenter ??= intl.Segmenter(undefined, { granularity: "grapheme" }));
const encoder = new TextEncoder();

/// Match AgentPaneTabRowTools.swift: non-empty, at most 64 graphemes and 256 UTF-8 bytes.
/// The pane builds the native row's menus on every render (a tool call's output update too), from
/// the same labels each time: each answer is kept, in a bounded cache.
const boundedTexts = new Map<string, string>();

export function boundedNativeText(value: string, fallback = "…"): string {
  const key = `${fallback}\u0000${value}`;
  const kept = boundedTexts.get(key);
  if (kept !== undefined) return kept;
  const result = boundTextNow(String(value), fallback);
  if (boundedTexts.size >= 2048) boundedTexts.clear();
  boundedTexts.set(key, result);
  return result;
}

function boundTextNow(value: string, fallback: string): string {
  // Only the first graphemes are read: a long label (a prompt) is not segmented whole.
  const parts: string[] = [];
  for (const part of characters().segment(value.trim())) {
    if (parts.length >= NATIVE_MAX_TEXT_GRAPHEMES) break;
    parts.push(part.segment);
  }
  let result = parts.join("");
  while (result && encoder.encode(result).byteLength > NATIVE_MAX_TEXT_BYTES) {
    parts.pop();
    result = parts.join("");
  }
  if (result) return result;
  const safeFallback =
    Array.from(characters().segment(fallback), (part) => part.segment)
      .slice(0, 1)
      .join("") || "…";
  return encoder.encode(safeFallback).byteLength <= NATIVE_MAX_TEXT_BYTES ? safeFallback : "…";
}
/// Visible text has a tighter budget than accessibility/menu labels. Keep both ends of branch names.
export function nativeVisibleText(value: string, fallback = "…"): string {
  const clean = (value || fallback).replace(/[\r\n\v\f\u0085\u2028\u2029]/g, " ").trim() || "…";
  const parts = Array.from(characters().segment(clean), (part) => part.segment);
  let left = Math.ceil(parts.length / 2),
    right = Math.floor(parts.length / 2);
  if (
    parts.length <= NATIVE_MAX_VISIBLE_TEXT_GRAPHEMES &&
    encoder.encode(clean).byteLength <= NATIVE_MAX_VISIBLE_TEXT_BYTES
  )
    return clean;
  let result = "";
  do {
    if (left >= right) left--;
    else right--;
    result = parts.slice(0, left).join("") + "…" + (right ? parts.slice(-right).join("") : "");
  } while (
    left + right + 1 > NATIVE_MAX_VISIBLE_TEXT_GRAPHEMES ||
    encoder.encode(result).byteLength > NATIVE_MAX_VISIBLE_TEXT_BYTES
  );
  return result;
}
/// The host owns navigation; omit unsupported links rather than sending a descriptor it refuses.
function nativeMenuURL(value: string | undefined): string | undefined {
  if (!value || encoder.encode(value).byteLength > NATIVE_MAX_URL_BYTES) return;
  try {
    const url = new URL(value);
    if (
      (url.protocol === "http:" || url.protocol === "https:") &&
      encoder.encode(url.href).byteLength <= NATIVE_MAX_URL_BYTES
    )
      return url.href;
  } catch {
    // Invalid URL: keep the row as information, without a link action.
  }
}
type NativeMenuKey = (value: string) => string;
let nextMenuKey = 0n;
/// One hook owns a scope. Exact values keep their IDs across unchanged renders; values absent
/// from the next build are forgotten. The page-wide counter never reuses a retired ID, including
/// across unmounts. Only the current descriptor inputs are retained, not a history of targets.
export function createNativeMenuKeys(): () => NativeMenuKey {
  let previous = new Map<string, string>();
  return () => {
    const prior = previous;
    const current = new Map<string, string>();
    previous = current;
    return (value) => {
      const id = current.get(value) ?? prior.get(value) ?? (++nextMenuKey).toString(36);
      current.set(value, id);
      return id;
    };
  };
}
const menuLabel = (label: string, fallback = "…") => boundedNativeText(label, fallback);
function menuCost(item: NativeRowMenuItem): number {
  return 1 + (item.children?.reduce((sum, child) => sum + menuCost(child), 0) ?? 0);
}
function moreItem(id: string, count: number): NativeRowMenuItem {
  return { id, label: `+${count} more`, enabled: false };
}
/// Fit whole variable rows, reserving the summary slot before adding any of them.
function fitVariable(items: NativeRowMenuItem[], slots: number, budget: number, id: string): NativeRowMenuItem[] {
  const total = items.reduce((sum, item) => sum + menuCost(item), 0);
  if (items.length <= slots && total <= budget) return items;
  const kept: NativeRowMenuItem[] = [];
  let spent = 0;
  for (const item of items) {
    const cost = menuCost(item);
    if (kept.length >= slots - 1 || spent + cost > budget - 1) break;
    kept.push(item);
    spent += cost;
  }
  if (slots > 0 && budget > 0) kept.push(moreItem(id, items.length - kept.length));
  return kept;
}
/// Reserve fixed operation rows across every tool before spending the remaining aggregate budget
/// on checks or asks. These variable lists can never displace Merge, Apply or Remove.
function fitMenus(bindings: RowToolBinding[]): RowToolBinding[] {
  let remaining =
    NATIVE_MAX_TOTAL_MENU_ITEMS -
    bindings.reduce((sum, { tool }) => sum + (tool.menu?.reduce((n, item) => n + menuCost(item), 0) ?? 0), 0);
  let lists = bindings.filter((binding) => binding.variableMenu?.length).length;
  return bindings.map(({ variableMenu, ...binding }) => {
    if (!variableMenu?.length) return binding;
    lists--;
    const fixed = binding.tool.menu ?? [];
    const variable = fitVariable(
      variableMenu,
      NATIVE_MAX_MENU_ITEMS - fixed.length,
      remaining - lists,
      `more:${binding.tool.id}`,
    );
    remaining -= variable.reduce((sum, item) => sum + menuCost(item), 0);
    return { ...binding, tool: { ...binding.tool, menu: [...fixed, ...variable] } };
  });
}
function addAction(
  menu: NativeRowMenuItem[],
  runs: Map<string, () => void>,
  id: string,
  action?: HeaderOperationAction,
) {
  if (!action) return;
  menu.push({ id, label: menuLabel(action.label), enabled: action.enabled });
  runs.set(id, action.run);
}
function addMessages(menu: NativeRowMenuItem[], prefix: string, messages: string[]) {
  messages.forEach((message, index) =>
    menu.push({ id: `${prefix}.message:${index}`, label: menuLabel(message), enabled: false }),
  );
}
function worktreeBinding(
  extra: NonNullable<NativeRowExtras["worktree"]>,
  t: Translate,
  key: NativeMenuKey,
): RowToolBinding {
  const { value, ops } = extra;
  const identity = key(ops.identity || "worktree");
  const menu: NativeRowMenuItem[] = [],
    runs = new Map<string, () => void>();
  // Like the DOM popover, a new chat still opens the worktree facts before mutations are available.
  const detail = value.base
    ? t("header.worktreeFrom", { main: value.mainRoot, base: value.base })
    : t("header.worktreeOf", { main: value.mainRoot });
  addMessages(menu, "worktree.facts", [value.branch, detail]);
  addAction(menu, runs, `worktree.apply:${identity}`, ops.apply);
  addAction(menu, runs, `worktree.${ops.keep ? "removeAnyway" : "remove"}:${identity}`, ops.remove);
  addAction(menu, runs, `worktree.keep:${identity}`, ops.keep);
  addMessages(menu, "worktree", ops.messages);
  return {
    tool: {
      id: "worktree",
      symbol: HEADER_SYMBOLS["git.worktree"]!,
      label: boundedNativeText(value.branch, "Worktree"),
      text: nativeVisibleText(value.branch, "Worktree"),
      enabled: true,
      toggled: false,
      menu,
    },
    runMenu: (id) => runs.get(id)?.(),
  };
}
function pullRequestBinding(
  extra: NonNullable<NativeRowExtras["pullRequest"]>,
  t: Translate,
  key: NativeMenuKey,
): RowToolBinding {
  const { ops } = extra;
  const value = ops.displayed ?? extra.value;
  const identity = key(ops.identity || "pullRequest");
  const revision = key(JSON.stringify(value.checkList));
  const menu: NativeRowMenuItem[] = [],
    runs = new Map<string, () => void>();
  const openId = `pullRequest.open:${identity}`;
  const url = nativeMenuURL(value.url);
  menu.push({
    id: openId,
    label: menuLabel(value.title || `#${value.number}`),
    enabled: !!url,
    ...(url ? { url } : {}),
  });
  addAction(menu, runs, `pullRequest.merge:${identity}`, ops.start);
  addAction(menu, runs, `pullRequest.confirm:${identity}`, ops.confirm);
  addAction(menu, runs, `pullRequest.cancel:${identity}`, ops.cancel);
  ops.actions?.forEach((action) => addAction(menu, runs, `pullRequest.action:${identity}:${action.id}`, action));
  if (ops.headSha) addMessages(menu, "pullRequest.head", [ops.headSha]);
  addMessages(menu, "pullRequest.action", ops.actionMessages ?? []);
  addMessages(menu, "pullRequest", ops.question ? [ops.question, ...ops.messages] : ops.messages);
  const variableMenu = value.checkList.map((check, index) => {
    const id = `pullRequest.check:${identity}:${revision}:${index}`;
    const url = nativeMenuURL(check.url);
    return { id, label: menuLabel(checkPresentation(check, t)), enabled: !!url, ...(url ? { url } : {}) };
  });
  const status = pullRequestStatus(value, t);
  return {
    tool: {
      id: "pullRequest",
      symbol: HEADER_SYMBOLS["git.pullrequest"]!,
      label: boundedNativeText(status.label),
      text: nativeVisibleText(status.badge),
      enabled: true,
      toggled: value.state === "open",
      menu,
    },
    runMenu: (id) => runs.get(id)?.(),
    variableMenu,
  };
}
function needsYouBinding(extra: NativeRowNeedsYou, t: Translate, key: NativeMenuKey): RowToolBinding | undefined {
  if (extra.mode === "off") return undefined;
  const capabilities = needsYouModeCapabilities(extra.mode);
  const runs = new Map<string, () => void>();
  const revision = key(JSON.stringify([extra.mode, extra.items]));
  const menu = extra.items.map((item, itemIndex) => {
    const itemKey = `${revision}:${itemIndex}`,
      children: NativeRowMenuItem[] = [];
    for (const [choiceIndex, choice] of (capabilities.answers ? item.answers : []).entries()) {
      const id = `needsYou:${itemKey}:answer:${choiceIndex}`;
      children.push({
        id,
        label: menuLabel(
          choice.id === "resume" && item.kind === "held" ? (t?.("needsYou.resume") ?? "Resume") : choice.label,
        ),
        enabled: true,
      });
      runs.set(
        id,
        () => void extra.actions.answer(item, choice).catch((error) => extra.onFailure?.(item, "answer", error)),
      );
    }
    const goId = `needsYou:${itemKey}:goToSource`;
    children.push({ id: goId, label: menuLabel(t?.("needsYou.goToSource") ?? "Go to source"), enabled: true });
    runs.set(goId, () => extra.actions.goTo(item));
    if (capabilities.askAbout) {
      const askId = `needsYou:${itemKey}:askAbout`;
      children.push({ id: askId, label: menuLabel(t?.("needsYou.askAbout") ?? "Ask about this"), enabled: true });
      runs.set(
        askId,
        () =>
          void extra.actions
            .ask(item, sideQuestionPrompt(item, t?.("needsYou.askSeed") ?? "What is going on here?"))
            .catch((error) => extra.onFailure?.(item, "ask", error)),
      );
    }
    if (extra.failure?.itemId === item.id) {
      const label = extra.failure.reason
        ? extra.failure.reason
        : extra.failure.action === "ask"
          ? (t?.("needsYou.askFailed") ?? "Ask failed")
          : (t?.("needsYou.answerFailed") ?? "Answer failed");
      children.push({ id: `needsYou:${itemKey}:failure`, label: menuLabel(label), enabled: false });
    }
    return {
      id: `needsYou:${itemKey}`,
      label: menuLabel(
        [
          askText(item, t ?? ((key) => key)),
          item.who.chief ? t?.("needsYou.chief") : item.who.name,
          capabilities.detail && item.detail ? item.detail : undefined,
        ]
          .filter(Boolean)
          .join(" · "),
      ),
      enabled: true,
      children: fitVariable(children, NATIVE_MAX_MENU_ITEMS, NATIVE_MAX_TOTAL_MENU_ITEMS, `more:${itemKey}`),
    };
  });
  return {
    tool: {
      id: "needsYou",
      symbol: HEADER_SYMBOLS.inbox!,
      label: boundedNativeText(t?.("needsYou.title") ?? "Needs you", "Needs you"),
      enabled: true,
      toggled: false,
      badge: boundedNativeText(String(extra.items.length), "0"),
      menu: menu.length
        ? []
        : [
            {
              id: "needsYou.empty",
              label: menuLabel(t?.("needsYou.empty") ?? "Nothing needs you right now"),
              enabled: false,
            },
          ],
    },
    runMenu: (id) => runs.get(id)?.(),
    variableMenu: menu,
  };
}
function boundedMenu(items: readonly NativeRowMenuItem[]): NativeRowMenuItem[] {
  return items.slice(0, NATIVE_MAX_MENU_ITEMS).map((item) => ({
    ...item,
    id: boundedNativeText(item.id, "item"),
    label: boundedNativeText(item.label),
    ...(item.children ? { children: boundedMenu(item.children) } : {}),
  }));
}

/// Bound every native menu in one payload. Fixed menus are reserved first; variable menus are
/// truncated at whole rows so the aggregate decoder budget remains valid for every publisher.
export function fitNativeRowMenus(bindings: readonly RowToolBinding[]): RowToolBinding[] {
  let remaining = NATIVE_MAX_TOTAL_MENU_ITEMS;
  const order = bindings
    .map((binding, index) => ({ binding, index }))
    .sort((a, b) => Number(b.binding.menuPriority === "fixed") - Number(a.binding.menuPriority === "fixed"));
  const result = bindings.slice();
  for (const { binding, index } of order) {
    const boundTool = { ...binding.tool };
    for (const key of ["menu", "contextMenu"] as const) {
      const source = boundTool[key];
      if (!source) continue;
      const kept: NativeRowMenuItem[] = [];
      for (const item of boundedMenu(source)) {
        const cost = menuCost(item);
        if (cost <= remaining && kept.length < NATIVE_MAX_MENU_ITEMS) {
          kept.push(item);
          remaining -= cost;
        }
      }
      boundTool[key] = kept;
    }
    boundTool.label = boundedNativeText(boundTool.label, "Tool");
    if (boundTool.badge !== undefined) boundTool.badge = boundedNativeText(boundTool.badge, "0");
    result[index] = { ...binding, tool: boundTool };
  }
  return result;
}

export function nativeRowToolBindings(
  quick: readonly HeaderQuickTool[],
  panel?: NativeRowPanel,
  extras?: NativeRowExtras,
  t: Translate = translate,
  menuKeys = createNativeMenuKeys(),
  glass = false,
): RowToolBinding[] {
  const key = menuKeys();
  const bindings: RowToolBinding[] = [
    ...(extras?.worktree ? [worktreeBinding(extras.worktree, t, key)] : []),
    ...(extras?.pullRequest ? [pullRequestBinding(extras.pullRequest, t, key)] : []),
    ...(panel
      ? [
          {
            tool: {
              id: panel.id,
              // The pack's two-row list, as the web header draws it (Leo 2026-11-04: "make our session
              // info button 2 rows too"). No SF Symbol has two rows, so PaneToolbarView draws pack names.
              symbol: "view.list.short",
              label: boundedNativeText(panel.label, "Panel"),
              enabled: !!panel.run,
              toggled: panel.toggled,
            },
            run: panel.run,
          },
        ]
      : []),
    ...(extras?.needsYou?.nativeMenu
      ? [needsYouBinding(extras.needsYou, t, key)].filter((binding): binding is RowToolBinding => binding !== undefined)
      : []),
    ...quick.map(({ id, icon, label, pressed, run }) => ({
      tool: {
        id,
        symbol: HEADER_SYMBOLS[icon]!,
        label: boundedNativeText(label, id),
        enabled: !!run,
        toggled: pressed === true,
        ...(glass ? { glass: true } : {}),
      },
      run,
    })),
  ];
  const result = fitNativeRowMenus(fitMenus(bindings.slice(0, NATIVE_MAX_TOOLS)));
  return glass ? result.map((binding) => ({ ...binding, tool: { ...binding.tool, glass: true } })) : result;
}
function findMenuItem(items: readonly NativeRowMenuItem[] | undefined, id: string): NativeRowMenuItem | undefined {
  for (const item of items ?? []) {
    if (item.id === id) return item;
    const child = findMenuItem(item.children, id);
    if (child) return child;
  }
}
export function dispatchNativeRowTool(value: unknown, bindings: readonly RowToolBinding[]): void {
  if (!value || typeof value !== "object") return;
  const event = value as { id?: unknown; menuItemId?: unknown };
  if (typeof event.id !== "string") return;
  const binding = bindings.find(({ tool }) => tool.id === event.id);
  if (!binding?.tool.enabled) return;
  if (event.menuItemId !== undefined) {
    if (typeof event.menuItemId !== "string") return;
    // Only a row the host was actually sent, and that is enabled, runs: stale or truncated ids do nothing.
    const item =
      findMenuItem(binding.tool.menu, event.menuItemId) ?? findMenuItem(binding.tool.contextMenu, event.menuItemId);
    if (!item?.enabled) return;
    binding.runMenu?.(event.menuItemId);
    return;
  }
  if (binding.tool.menu?.length) return;
  binding.run?.();
}
const listeners = new Set<(value: unknown) => void>();
export function receiveNativeRowToolInvocation(value: unknown): void {
  for (const listener of listeners) listener(value);
}
export function onNativeRowToolInvocation(listener: (value: unknown) => void): () => void {
  listeners.add(listener);
  return () => listeners.delete(listener);
}
