import { utf8ExceedsBytes } from "../../../ui/utf8";
import {
  askText,
  sideQuestionPrompt,
  needsYouModeCapabilities,
  type NeedsYouActions,
  type NeedsYouMode,
} from "../needsYou/needsYouModel";
import type { NeedsYouItem } from "../needsYou/model";
import { translate, type Translate } from "../i18n";
import { HEADER_SYMBOLS } from "./headerSymbols";
import type { HeaderQuickTool } from "./headerQuickTools";
import type { HeaderPullRequest } from "./headerState";
import type { PullRequestOps, HeaderOperationAction } from "./pullRequestOps";
import { pullRequestStatus, checkPresentation } from "./pullRequestOps";
import { intl } from "../../../ui/intl";
import { getLru, touchLru, weakJsonKey } from "../../../ui/runtimeCache";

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
  /// This page draws what the button opens (nativeRowPopup.ts): the host sends the button's frame instead of
  /// drawing `menu` as its own menu. Set for every tool with a click menu; right-click menus stay the host's.
  popup?: boolean;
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

const LINE_BREAK_RE = /[\r\n\v\f\u0085\u2028\u2029]/g;
const MENU_KEYS = ["menu", "contextMenu"] as const;

// Made on first use, not while the pane's modules evaluate ahead of its handshake.
let segmenter: Intl.Segmenter | undefined;
const characters = () => (segmenter ??= intl.Segmenter(undefined, { granularity: "grapheme" }));

/// Match AgentPaneTabRowTools.swift: non-empty, at most 64 graphemes and 256 UTF-8 bytes.
const boundedTexts = new Map<string, string>();

export function boundedNativeText(value: string, fallback = "…"): string {
  const key = `${fallback}\u0000${value}`;
  const kept = getLru(boundedTexts, key);
  if (kept !== undefined) return kept;
  const result = boundTextNow(String(value), fallback);
  if (boundedTexts.size >= 2048) boundedTexts.delete(boundedTexts.keys().next().value!);
  return touchLru(boundedTexts, key, result);
}

function boundTextNow(value: string, fallback: string): string {
  // Only the first graphemes are read: a long label (a prompt) is not segmented whole.
  const trimmed = value.trim();
  if (trimmed) {
    if (trimmed.length <= NATIVE_MAX_TEXT_GRAPHEMES && !utf8ExceedsBytes(trimmed, NATIVE_MAX_TEXT_BYTES)) {
      return trimmed;
    }
    const parts: string[] = [];
    for (const part of characters().segment(trimmed)) {
      if (parts.length >= NATIVE_MAX_TEXT_GRAPHEMES) break;
      parts.push(part.segment);
    }
    let result = parts.join("");
    while (result && utf8ExceedsBytes(result, NATIVE_MAX_TEXT_BYTES)) {
      parts.pop();
      result = parts.join("");
    }
    if (result) return result;
  }
  let safeFallback = "…";
  if (fallback) {
    for (const part of characters().segment(fallback)) {
      safeFallback = part.segment || "…";
      break;
    }
  }
  return !utf8ExceedsBytes(safeFallback, NATIVE_MAX_TEXT_BYTES) ? safeFallback : "…";
}
/// Visible text has a tighter budget than accessibility/menu labels. Keep both ends of branch names.
export function nativeVisibleText(value: string, fallback = "…"): string {
  const clean = (value || fallback).replace(LINE_BREAK_RE, " ").trim() || "…";
  if (clean.length <= NATIVE_MAX_VISIBLE_TEXT_GRAPHEMES && !utf8ExceedsBytes(clean, NATIVE_MAX_VISIBLE_TEXT_BYTES)) {
    return clean;
  }
  const parts: string[] = [];
  for (const part of characters().segment(clean)) parts.push(part.segment);
  let left = Math.ceil(parts.length / 2),
    right = Math.floor(parts.length / 2);
  if (parts.length <= NATIVE_MAX_VISIBLE_TEXT_GRAPHEMES && !utf8ExceedsBytes(clean, NATIVE_MAX_VISIBLE_TEXT_BYTES))
    return clean;
  let result = "";
  do {
    if (left >= right) left--;
    else right--;
    result = parts.slice(0, left).join("") + "…" + (right ? parts.slice(-right).join("") : "");
  } while (
    left + right + 1 > NATIVE_MAX_VISIBLE_TEXT_GRAPHEMES ||
    utf8ExceedsBytes(result, NATIVE_MAX_VISIBLE_TEXT_BYTES)
  );
  return result;
}
/// The host owns navigation; omit unsupported links rather than sending a descriptor it refuses.
function nativeMenuURL(value: string | undefined): string | undefined {
  if (!value || utf8ExceedsBytes(value, NATIVE_MAX_URL_BYTES)) return;
  try {
    const url = new URL(value);
    if ((url.protocol === "http:" || url.protocol === "https:") && !utf8ExceedsBytes(url.href, NATIVE_MAX_URL_BYTES))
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
  let total = 1;
  const children = item.children;
  if (children) {
    for (let i = 0; i < children.length; i += 1) total += menuCost(children[i]!);
  }
  return total;
}
function menuListCost(items: readonly NativeRowMenuItem[] | undefined): number {
  if (!items) return 0;
  let total = 0;
  for (let i = 0; i < items.length; i += 1) total += menuCost(items[i]!);
  return total;
}
function moreItem(id: string, count: number): NativeRowMenuItem {
  return { id, label: `+${count} more`, enabled: false };
}
/// Fit whole variable rows, reserving the summary slot before adding any of them.
function fitVariable(items: NativeRowMenuItem[], slots: number, budget: number, id: string): NativeRowMenuItem[] {
  const total = menuListCost(items);
  if (items.length <= slots && total <= budget) return items;
  const kept: NativeRowMenuItem[] = [];
  let spent = 0;
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i]!;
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
  let fixedTotal = 0;
  let lists = 0;
  for (let i = 0; i < bindings.length; i += 1) {
    const binding = bindings[i]!;
    fixedTotal += menuListCost(binding.tool.menu);
    if (binding.variableMenu?.length) lists += 1;
  }
  let remaining = NATIVE_MAX_TOTAL_MENU_ITEMS - fixedTotal;
  const out: RowToolBinding[] = [];
  for (let i = 0; i < bindings.length; i += 1) {
    const { variableMenu, ...binding } = bindings[i]!;
    if (!variableMenu?.length) {
      out.push(binding);
      continue;
    }
    lists -= 1;
    const fixed = binding.tool.menu ?? [];
    const variable = fitVariable(
      variableMenu,
      NATIVE_MAX_MENU_ITEMS - fixed.length,
      remaining - lists,
      `more:${binding.tool.id}`,
    );
    remaining -= menuListCost(variable);
    out.push({ ...binding, tool: { ...binding.tool, menu: fixed.concat(variable) } });
  }
  return out;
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
function addMessages(menu: NativeRowMenuItem[], prefix: string, messages: readonly string[], offset = 0) {
  for (let i = 0; i < messages.length; i += 1) {
    menu.push({ id: `${prefix}.message:${i + offset}`, label: menuLabel(messages[i]!), enabled: false });
  }
}
function pullRequestBinding(
  extra: NonNullable<NativeRowExtras["pullRequest"]>,
  t: Translate,
  key: NativeMenuKey,
): RowToolBinding {
  const { ops } = extra;
  const value = ops.displayed ?? extra.value;
  const identity = key(ops.identity || "pullRequest");
  const revision = key(weakJsonKey(value.checkList));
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
  if (ops.actions) {
    for (let i = 0; i < ops.actions.length; i += 1) {
      const action = ops.actions[i]!;
      addAction(menu, runs, `pullRequest.action:${identity}:${action.id}`, action);
    }
  }
  if (ops.headSha) {
    menu.push({ id: "pullRequest.head.message:0", label: menuLabel(ops.headSha), enabled: false });
  }
  if (ops.actionMessages?.length) addMessages(menu, "pullRequest.action", ops.actionMessages);
  if (ops.question) {
    menu.push({ id: "pullRequest.message:0", label: menuLabel(ops.question), enabled: false });
    addMessages(menu, "pullRequest", ops.messages, 1);
  } else {
    addMessages(menu, "pullRequest", ops.messages);
  }
  const variableMenu: NativeRowMenuItem[] = [];
  for (let index = 0; index < value.checkList.length; index += 1) {
    const check = value.checkList[index]!;
    const id = `pullRequest.check:${identity}:${revision}:${index}`;
    const url = nativeMenuURL(check.url);
    variableMenu.push({
      id,
      label: menuLabel(checkPresentation(check, t)),
      enabled: !!url,
      ...(url ? { url } : {}),
    });
  }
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
  const revision = key(`${extra.mode}:${weakJsonKey(extra.items)}`);
  const fallbackT: Translate = t ?? ((k) => k);
  const menu: NativeRowMenuItem[] = [];
  for (let itemIndex = 0; itemIndex < extra.items.length; itemIndex += 1) {
    const item = extra.items[itemIndex]!;
    const itemKey = `${revision}:${itemIndex}`,
      children: NativeRowMenuItem[] = [];
    if (capabilities.answers) {
      for (let choiceIndex = 0; choiceIndex < item.answers.length; choiceIndex += 1) {
        const choice = item.answers[choiceIndex]!;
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
    let itemLabel = askText(item, fallbackT);
    const who = item.who.chief ? t?.("needsYou.chief") : item.who.name;
    if (who) itemLabel = itemLabel ? `${itemLabel} · ${who}` : who;
    const detail = capabilities.detail && item.detail ? item.detail : undefined;
    if (detail) itemLabel = itemLabel ? `${itemLabel} · ${detail}` : detail;
    menu.push({
      id: `needsYou:${itemKey}`,
      label: menuLabel(itemLabel),
      enabled: true,
      children: fitVariable(children, NATIVE_MAX_MENU_ITEMS, NATIVE_MAX_TOTAL_MENU_ITEMS, `more:${itemKey}`),
    });
  }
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
  const limit = items.length < NATIVE_MAX_MENU_ITEMS ? items.length : NATIVE_MAX_MENU_ITEMS;
  const out: NativeRowMenuItem[] = [];
  for (let i = 0; i < limit; i += 1) {
    const item = items[i]!;
    out.push({
      ...item,
      id: boundedNativeText(item.id, "item"),
      label: boundedNativeText(item.label),
      ...(item.children ? { children: boundedMenu(item.children) } : {}),
    });
  }
  return out;
}

/// Bound every native menu in one payload. Fixed menus are reserved first; variable menus are
/// truncated at whole rows so the aggregate decoder budget remains valid for every publisher.
export function fitNativeRowMenus(bindings: readonly RowToolBinding[]): RowToolBinding[] {
  let remaining = NATIVE_MAX_TOTAL_MENU_ITEMS;
  const result = bindings.slice();
  for (let pass = 0; pass < 2; pass += 1) {
    const wantFixed = pass === 0;
    for (let index = 0; index < bindings.length; index += 1) {
      const binding = bindings[index]!;
      if ((binding.menuPriority === "fixed") !== wantFixed) continue;
      const boundTool = { ...binding.tool };
      for (let k = 0; k < MENU_KEYS.length; k += 1) {
        const key = MENU_KEYS[k]!;
        const source = boundTool[key];
        if (!source) continue;
        const bounded = boundedMenu(source);
        const kept: NativeRowMenuItem[] = [];
        for (let i = 0; i < bounded.length; i += 1) {
          const item = bounded[i]!;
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
  const bindings: RowToolBinding[] = [];
  if (extras?.pullRequest) bindings.push(pullRequestBinding(extras.pullRequest, t, key));
  if (panel && bindings.length < NATIVE_MAX_TOOLS) {
    bindings.push({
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
    });
  }
  if (extras?.needsYou?.nativeMenu && bindings.length < NATIVE_MAX_TOOLS) {
    const binding = needsYouBinding(extras.needsYou, t, key);
    if (binding !== undefined) bindings.push(binding);
  }
  for (let i = 0; i < quick.length && bindings.length < NATIVE_MAX_TOOLS; i += 1) {
    const { id, icon, label, pressed, run } = quick[i]!;
    bindings.push({
      tool: {
        id,
        symbol: HEADER_SYMBOLS[icon]!,
        label: boundedNativeText(label, id),
        enabled: !!run,
        toggled: pressed === true,
        ...(glass ? { glass: true } : {}),
      },
      run,
    });
  }
  const result = fitNativeRowMenus(fitMenus(bindings));
  if (glass) {
    for (let i = 0; i < result.length; i += 1) {
      result[i]!.tool.glass = true;
    }
  }
  return result;
}
function findMenuItem(items: readonly NativeRowMenuItem[] | undefined, id: string): NativeRowMenuItem | undefined {
  if (!items) return undefined;
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i]!;
    if (item.id === id) return item;
    const child = findMenuItem(item.children, id);
    if (child) return child;
  }
  return undefined;
}
export function dispatchNativeRowTool(value: unknown, bindings: readonly RowToolBinding[]): void {
  if (!value || typeof value !== "object") return;
  const event = value as { id?: unknown; menuItemId?: unknown };
  if (typeof event.id !== "string") return;
  let binding: RowToolBinding | undefined;
  for (let i = 0; i < bindings.length; i += 1) {
    if (bindings[i]!.tool.id === event.id) {
      binding = bindings[i];
      break;
    }
  }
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
let listenersSnapshot: ((value: unknown) => void)[] | null = null;
export function receiveNativeRowToolInvocation(value: unknown): void {
  const size = listeners.size;
  if (size === 0) return;
  if (size === 1) {
    listeners.values().next().value!(value);
    return;
  }
  let snapshot = listenersSnapshot;
  if (snapshot === null) {
    snapshot = [...listeners];
    listenersSnapshot = snapshot;
  }
  for (let i = 0; i < snapshot.length; i += 1) {
    const listener = snapshot[i]!;
    if (listeners.has(listener)) listener(value);
  }
}
export function onNativeRowToolInvocation(listener: (value: unknown) => void): () => void {
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
}
