// Synchronous prerendered New Tab boot script (CMUX-2279).
// Bundled into standalone external `nt-boot.js` (CSP script-src 'self', zero inline script) and
// executed right after `#nt-boot` in `index.html`, before deferred `pane.js` parses or runs.
//
// On chat tabs (no `window.__cmuxNewTabContext`), this exits immediately (<0.1ms) leaving `#nt-boot`
// hidden with zero overhead. On minimal New Tab pages, it populates already-known chrome
// (placeholder, folder/machine chips, +, model/agent chip, Send), reveals `#nt-boot`, focuses
// `#nt-boot-input` immediately so `PageInputReadiness` sees focus at t~0ms, posts early boot paint
// + `newTab.inputReady`, and records typing, selection, IME composition, and queued Enter/Send
// submits for atomic handoff once `NewTabScreen` hydrates.
import { focusRoute } from "../../../ui/focusRoute";
import { HARNESS_CATALOG_STORAGE_KEY } from "../catalogKey";
import { KEPT_TRUST_KEY, keptAnswerDrawsCard } from "../folderTrust";
import { readBootChromeCache, type NewTabBootChromeCache } from "./bootChromeCache";

export type NewTabBootPendingSubmit = {
  cmd: boolean;
  alt: boolean;
};

export type NewTabBootState = {
  value: string;
  selectionStart: number;
  selectionEnd: number;
  selectionDirection: "forward" | "backward" | "none";
  composing: boolean;
  pendingSubmit: NewTabBootPendingSubmit | null;
  touched: boolean;
  focused: boolean;
};

export type NewTabBootHandle = {
  readonly element: HTMLElement;
  readonly input: HTMLTextAreaElement;
  readonly composing: boolean;
  readonly pendingSubmit: NewTabBootPendingSubmit | null;
  readonly touched: boolean;
  readonly inputReadyToken: string | null;
  readonly bootPainted: boolean;
  readonly consumed: boolean;
  readState(): NewTabBootState;
  onCompositionEnd(fn: () => void): () => void;
  consume(): NewTabBootState;
};

type BootLastPick = { harness?: string; model?: string };
type BootFolderPick = BootLastPick & { folder?: string };

type BootNewTabContext = {
  template?: string;
  layout?: string;
  history?: boolean;
  app?: unknown;
  clock?: unknown;
  focusesField?: boolean;
  parked?: boolean;
  inputToken?: string;
  location?: string;
  placeholder?: string;
  cwd?: string;
  home?: string;
  host?: string;
  startedProject?: string;
  lastAgent?: string;
  lastPicks?: { global?: BootLastPick; folders?: BootFolderPick[] };
  startAs?: { harness?: string; model?: string; place?: string };
  /** Where the page's new chat starts (startHint.ts `startFromContext`): the folder its first frame asks trust for. */
  start?: { cwd?: string; chooseFolder?: boolean; noProject?: boolean };
};

type BootWindow = Window & {
  __cmuxAppLanguage?: string | null;
  __cmuxNewTabContext?: BootNewTabContext;
  __cmuxNewTabBoot?: NewTabBootHandle;
  __cmuxPageParked?: boolean;
  webkit?: {
    messageHandlers?: {
      cmuxPage?: { postMessage(message: unknown): unknown };
      agentSession?: { postMessage(message: unknown): unknown };
    };
  };
};

// Keep in sync with `templates.ts` (`NEW_TAB_TEMPLATES` minus `"classic"`): retired templates and
// `"terminal"` all render the Minimal single-composer `NewTabScreen`.
const MINIMAL_TEMPLATES = new Set(["minimal", "cards", "default", "composer", "threads", "console", "terminal"]);
const INPUT_READY_FALLBACK_MS = 300;
const EARLY_CALL_ID_BASE = 1_500_000_000;
const DEFAULT_PLACEHOLDER = "Ask anything, search, or enter a URL";
const LAST_PICK_STORAGE_KEY = "cmux.acpmux.lastPick";
const LAST_CHIPS_STORAGE_KEY = "cmux.acpmux.lastChips";
const START_MODES_STORAGE_KEY = "cmux.acpmux.startModes.v1";
const SVG_NS = "http://www.w3.org/2000/svg";
let nextEarlyCallId = EARLY_CALL_ID_BASE;

function isMinimalBootContext(ctx: BootNewTabContext | undefined): ctx is BootNewTabContext {
  if (!ctx || typeof ctx !== "object") return false;
  if (ctx.history || ctx.app || ctx.clock || ctx.focusesField === false || ctx.parked === true) return false;
  if (typeof ctx.template === "string" && ctx.template.length > 0) return MINIMAL_TEMPLATES.has(ctx.template);
  return ctx.layout !== "a";
}

function postEarlyNative(win: BootWindow, method: string, params: Record<string, unknown>): boolean {
  const handlers = win.webkit?.messageHandlers;
  if (handlers?.cmuxPage) {
    void Promise.resolve(
      handlers.cmuxPage.postMessage({
        t: "call",
        id: nextEarlyCallId++,
        op: `cmux.agent.${method}`,
        params,
      }),
    ).catch(() => undefined);
    return true;
  }
  if (handlers?.agentSession) {
    void Promise.resolve(
      handlers.agentSession.postMessage({
        id: `nt-boot-${nextEarlyCallId++}`,
        method,
        params,
      }),
    ).catch(() => undefined);
    return true;
  }
  return false;
}

/// Whether the page that hydrates will draw a trust card over its composer for the folder its new chat starts in,
/// by the last answer this page's storage keeps for it (useFolderTrustAsk.ts: the page's first render draws the
/// card from the same list, before any read). The boot frame lays its box out for a page with no card; with one,
/// the composer ends lower by the card's height, so a box drawn here would jump. No start folder, no storage, or
/// no kept answer: false.
function cardWillPushTheComposer(ctx: BootNewTabContext, win: Window): boolean {
  const cwd = ctx.start?.cwd;
  if (typeof cwd !== "string" || cwd.length === 0) return false;
  try {
    return keptAnswerDrawsCard(win.localStorage.getItem(KEPT_TRUST_KEY), cwd);
  } catch {
    return false;
  }
}

function normalizeDirection(value: string | null | undefined): "forward" | "backward" | "none" {
  if (value === "forward" || value === "backward" || value === "none") return value;
  return "none";
}

function trimTrailingSlash(p: string): string {
  return p.replace(/\/+$/, "");
}

function resolveStartFolder(ctx: BootNewTabContext): string | undefined {
  if (ctx.start?.noProject === true) return undefined;
  const candidate = ctx.start?.cwd || ctx.startedProject || ctx.cwd;
  if (!candidate || typeof candidate !== "string") return undefined;
  const clean = trimTrailingSlash(candidate);
  if (!clean) return undefined;
  if (ctx.home && clean === trimTrailingSlash(ctx.home)) return undefined;
  if (/^\/(?:(?:Users|home)(?:\/[^/]+)?)?$/.test(clean)) return undefined;
  if (/\/\.cmux\/agent-home(?:\/|$)/.test(clean)) return undefined;
  return clean;
}

function folderBasename(folder: string): string {
  const idx = folder.lastIndexOf("/");
  return idx >= 0 ? folder.slice(idx + 1) : folder;
}

type StoredCatalogEntry = {
  id?: string;
  name?: string;
  models?: Array<{ id?: string; name?: string; shortName?: string }>;
};

function readStoredCatalog(win: Window): StoredCatalogEntry[] {
  try {
    const raw = win.localStorage.getItem(HARNESS_CATALOG_STORAGE_KEY);
    if (!raw) return [];
    const parsed = JSON.parse(raw) as { catalog?: unknown } | null;
    return Array.isArray(parsed?.catalog) ? (parsed.catalog as StoredCatalogEntry[]) : [];
  } catch {
    return [];
  }
}

function readStoredLastPick(win: Window): { global?: BootLastPick; folders?: Record<string, BootLastPick> } {
  try {
    const raw = win.localStorage.getItem(LAST_PICK_STORAGE_KEY);
    if (!raw) return {};
    const parsed = JSON.parse(raw) as { global?: BootLastPick; folders?: Record<string, BootLastPick> } | null;
    return parsed && typeof parsed === "object" ? parsed : {};
  } catch {
    return {};
  }
}

function readStoredStartModeLabel(
  win: Window,
  harness: string | undefined,
  folder: string | undefined,
): string | undefined {
  if (!harness) return undefined;
  try {
    const raw = win.localStorage.getItem(START_MODES_STORAGE_KEY);
    if (!raw) return undefined;
    const parsed = JSON.parse(raw) as Record<string, { modeId?: string; name?: string } | null> | null;
    if (!parsed || typeof parsed !== "object") return undefined;
    const exact = parsed[`${harness}\u0000${folder ?? ""}`];
    if (exact && typeof exact.name === "string" && exact.name.length > 0) return exact.name;
    return undefined;
  } catch {
    return undefined;
  }
}

function readStoredEffortLabel(win: Window, harness: string | undefined, onCloud: boolean): string | undefined {
  if (!harness) return undefined;
  try {
    const raw = win.localStorage.getItem(LAST_CHIPS_STORAGE_KEY);
    if (!raw) return undefined;
    const parsed = JSON.parse(raw) as Record<string, { effort?: string } | undefined> | null;
    const key = onCloud ? `cloud:${harness}` : harness;
    const effort = parsed && typeof parsed === "object" ? parsed[key]?.effort : undefined;
    return typeof effort === "string" && effort.length > 0 ? effort : undefined;
  } catch {
    return undefined;
  }
}

function resolveKnownAgent(
  ctx: BootNewTabContext,
  folder: string | undefined,
  win: Window,
  cache: NewTabBootChromeCache,
): { harness?: string; label?: string } {
  const stored = readStoredLastPick(win);
  let harness: string | undefined;
  let model: string | undefined;

  if (ctx.startAs?.harness) {
    harness = ctx.startAs.harness;
    model = ctx.startAs.model;
  }
  if (!harness && folder) {
    const folderPick = stored.folders?.[folder] ?? ctx.lastPicks?.folders?.find((entry) => entry.folder === folder);
    if (folderPick?.harness) {
      harness = folderPick.harness;
      model = folderPick.model;
    }
  }
  if (!harness) {
    const globalPick = stored.global ?? ctx.lastPicks?.global;
    if (globalPick?.harness) {
      harness = globalPick.harness;
      model = globalPick.model;
    }
  }
  if (!harness && ctx.lastAgent) {
    harness = ctx.lastAgent;
  }
  if (!harness && !model) return {};

  const catalog = readStoredCatalog(win);
  const entry = harness ? catalog.find((item) => item.id === harness) : undefined;
  if (model && model !== "default") {
    const modelEntry = entry?.models?.find((item) => item.id === model);
    if (modelEntry?.shortName) return { harness, label: modelEntry.shortName };
    if (modelEntry?.name) return { harness, label: modelEntry.name };
    if (cache.modelLabels?.[model]) return { harness, label: cache.modelLabels[model] };
  }
  if (entry?.name) return { harness, label: entry.name };
  if (harness && cache.harnessLabels?.[harness]) return { harness, label: cache.harnessLabels[harness] };
  return { harness, label: harness };
}

const MACBOOK_GLYPH_PATH =
  "M7.9118 3.68825 L8.08467 3.68825 C8.18838 3.68825 8.2437 3.73665 8.2437 3.85419 L8.2437 3.93026 C8.2437 4.22067 8.43731 4.41427 8.72772 4.41427 L11.28611 4.41427 C11.56961 4.41427 11.74939 4.22067 11.74939 3.93026 L11.74939 3.85419 C11.74939 3.73665 11.8047 3.68825 11.92225 3.68825 L12.09511 3.68825 L12.09511 3.11434 L7.9118 3.11434 Z M0.02919 13.03674 C0.02919 13.47236 0.38184 13.825 0.81054 13.825 L19.18946 13.825 C19.61816 13.825 19.97081 13.47236 19.97081 13.03674 C19.97081 12.60112 19.61816 12.24848 19.18946 12.24848 L17.67517 12.24848 L17.67517 4.04089 C17.67517 3.07285 17.15658 2.575 16.19545 2.575 L3.80455 2.575 C2.89183 2.575 2.32483 3.07285 2.32483 4.04089 L2.32483 12.24848 L0.81054 12.24848 C0.38184 12.24848 0.02919 12.60112 0.02919 13.03674 Z M3.43808 12.24848 L3.43808 4.35204 C3.43808 3.90951 3.65934 3.68825 4.10187 3.68825 L15.89813 3.68825 C16.34066 3.68825 16.56192 3.90951 16.56192 4.35204 L16.56192 12.24848 Z";

function svgIcon(
  doc: Document,
  paths: string[],
  size = 14,
  opts?: { className?: string; strokeWidth?: string; viewBox?: string },
): SVGSVGElement {
  const svg = doc.createElementNS(SVG_NS, "svg");
  if (opts?.className) svg.setAttribute("class", opts.className);
  svg.setAttribute("width", String(size));
  svg.setAttribute("height", String(size));
  svg.setAttribute("viewBox", opts?.viewBox ?? "0 0 16 16");
  svg.setAttribute("fill", "none");
  svg.setAttribute("aria-hidden", "true");
  for (const d of paths) {
    const path = doc.createElementNS(SVG_NS, "path");
    path.setAttribute("d", d);
    path.setAttribute("stroke", "currentColor");
    path.setAttribute("stroke-width", opts?.strokeWidth ?? "1.4");
    path.setAttribute("stroke-linecap", "round");
    path.setAttribute("stroke-linejoin", "round");
    svg.appendChild(path);
  }
  return svg;
}

function macBookSvg(doc: Document): SVGSVGElement {
  const svg = doc.createElementNS(SVG_NS, "svg");
  svg.setAttribute("class", "acpmux-icon acpmux-location-icon ui-ghost-icon acpmux-macbook-icon acpmux-device-icon");
  svg.setAttribute("width", "14");
  svg.setAttribute("height", "14");
  svg.setAttribute("viewBox", "0 0 20 16");
  svg.setAttribute("fill", "none");
  svg.setAttribute("aria-hidden", "true");
  const path = doc.createElementNS(SVG_NS, "path");
  path.setAttribute("d", MACBOOK_GLYPH_PATH);
  path.setAttribute("transform", "translate(1.75 1.435) scale(0.825)");
  path.setAttribute("fill", "currentColor");
  path.setAttribute("stroke", "none");
  svg.appendChild(path);
  return svg;
}

function chevronSvg(doc: Document, className = "acpmux-chevron"): SVGSVGElement {
  return svgIcon(doc, ["M4.5 6.25 8 9.75l3.5-3.5"], 12, { className, strokeWidth: "1.5" });
}

function micSvg(doc: Document): SVGSVGElement {
  const svg = svgIcon(doc, ["M3.5 7.4a4.5 4.5 0 0 0 9 0M8 11.9v2.2"], 14, { strokeWidth: "1.5" });
  const rect = doc.createElementNS(SVG_NS, "rect");
  rect.setAttribute("x", "5.7");
  rect.setAttribute("y", "1.9");
  rect.setAttribute("width", "4.6");
  rect.setAttribute("height", "7.6");
  rect.setAttribute("rx", "2.3");
  rect.setAttribute("stroke", "currentColor");
  rect.setAttribute("stroke-width", "1.5");
  svg.insertBefore(rect, svg.firstChild);
  return svg;
}

function populateBootChrome(
  doc: Document,
  win: Window,
  section: HTMLElement,
  input: HTMLTextAreaElement,
  ctx: BootNewTabContext,
  bare: boolean,
): HTMLButtonElement | null {
  const cache = readBootChromeCache(win);
  const placeholder =
    (typeof ctx.placeholder === "string" && ctx.placeholder.length > 0 ? ctx.placeholder : undefined) ??
    cache.placeholder ??
    DEFAULT_PLACEHOLDER;
  input.placeholder = placeholder;

  const folder = resolveStartFolder(ctx);
  const strip = section.querySelector(".nt-above .acpmux-composer-strip");
  if (!bare && strip && strip.childElementCount === 0) {
    const context = doc.createElement("div");
    context.className = "acpmux-composer-context";
    const leading = doc.createElement("div");
    leading.className = "acpmux-location-leading";

    const folderPicker = doc.createElement("span");
    folderPicker.className = "acpmux-location-picker";
    const folderLabel = folder ? folderBasename(folder) : (cache.noFolder ?? "No folder");
    const folderChip = doc.createElement("span");
    folderChip.className = "acpmux-location-button nt-boot-chip";
    folderChip.appendChild(
      svgIcon(
        doc,
        [
          "M1.9 4.6c0-.8.6-1.4 1.4-1.4h2.6l1.5 1.6h5.3c.8 0 1.4.6 1.4 1.4v5.6c0 .8-.6 1.4-1.4 1.4H3.3c-.8 0-1.4-.6-1.4-1.4Z",
        ],
        14,
        { className: "acpmux-icon acpmux-location-icon ui-ghost-icon", strokeWidth: "1.25" },
      ),
    );
    const folderText = doc.createElement("span");
    folderText.className = "acpmux-location-label";
    folderText.textContent = folderLabel;
    folderChip.appendChild(folderText);
    folderChip.appendChild(chevronSvg(doc, "acpmux-icon ui-ghost-icon"));
    folderPicker.appendChild(folderChip);
    leading.appendChild(folderPicker);

    const machinePicker = doc.createElement("span");
    machinePicker.className = "acpmux-location-picker";
    machinePicker.dataset.kind = "computer";
    const onCloud = ctx.startAs?.place === "cloud";
    const machineLabel = onCloud
      ? (cache.cloudMachine ?? "Cloud")
      : ((typeof ctx.host === "string" && ctx.host.length > 0 ? ctx.host : undefined) ??
        cache.localMachine ??
        "This Mac");
    const machineChip = doc.createElement("span");
    machineChip.className = "acpmux-location-button nt-boot-chip";
    machineChip.appendChild(
      onCloud
        ? svgIcon(
            doc,
            ["M3.2 4h9.6a1 1 0 0 1 1 1v5.6a1 1 0 0 1-1 1H3.2a1 1 0 0 1-1-1V5a1 1 0 0 1 1-1Z", "M1.8 12.8h12.4"],
            14,
            { className: "acpmux-icon acpmux-location-icon ui-ghost-icon", strokeWidth: "1.25" },
          )
        : macBookSvg(doc),
    );
    const machineText = doc.createElement("span");
    machineText.className = "acpmux-location-label";
    machineText.textContent = machineLabel;
    machineChip.appendChild(machineText);
    machineChip.appendChild(chevronSvg(doc, "acpmux-icon ui-ghost-icon"));
    machinePicker.appendChild(machineChip);
    leading.appendChild(machinePicker);

    context.appendChild(leading);
    strip.appendChild(context);
  }

  const inputRow = section.querySelector(".nt-input");
  const foot = section.querySelector(".nt-foot");
  if (inputRow && foot) {
    if (!inputRow.querySelector("[data-nt-boot-plus]")) {
      const plusWrap = doc.createElement("div");
      plusWrap.className = "acpmux-picker acpmux-newtab-plus nt-split-plus nt-boot-plus";
      plusWrap.setAttribute("data-nt-boot-plus", "");
      plusWrap.setAttribute("aria-hidden", "true");
      const plusBtn = doc.createElement("button");
      plusBtn.type = "button";
      plusBtn.className = "acpmux-picker-button";
      plusBtn.tabIndex = -1;
      plusBtn.appendChild(svgIcon(doc, ["M8 3.2v9.6", "M3.2 8h9.6"], 14));
      plusWrap.appendChild(plusBtn);
      inputRow.insertBefore(plusWrap, foot);
    }

    const onCloud = ctx.startAs?.place === "cloud";
    const knownAgent = resolveKnownAgent(ctx, folder, win, cache);
    const accessLabel = onCloud ? undefined : readStoredStartModeLabel(win, knownAgent.harness, folder);
    const effortLabel = readStoredEffortLabel(win, knownAgent.harness, onCloud);
    if ((accessLabel || knownAgent.label) && foot.childElementCount === 0) {
      const footInner = doc.createElement("div");
      footInner.className = "acpmux-composer-foot";
      if (accessLabel) {
        const accessWrap = doc.createElement("span");
        accessWrap.className = "acpmux-mode acpmux-access";
        const trigger = doc.createElement("span");
        trigger.className = "acpmux-picker-button acpmux-access-trigger nt-boot-chip";
        trigger.appendChild(
          svgIcon(doc, ["M8 2.2 3.2 4.1v3.7c0 3 2 5.4 4.8 6.1 2.8-.7 4.8-3.1 4.8-6.1V4.1L8 2.2Z"], 14, {
            strokeWidth: "1.25",
          }),
        );
        const modeText = doc.createElement("span");
        modeText.className = "acpmux-mode-text";
        modeText.textContent = accessLabel;
        trigger.appendChild(modeText);
        trigger.appendChild(chevronSvg(doc));
        accessWrap.appendChild(trigger);
        footInner.appendChild(accessWrap);
      }
      if (knownAgent.label) {
        const modelWrap = doc.createElement("div");
        modelWrap.className = "acpmux-model";
        const chip = doc.createElement("span");
        chip.className = "acpmux-picker-button nt-boot-chip";
        const markSlot = doc.createElement("span");
        markSlot.className = "agent-mark nt-boot-mark";
        markSlot.setAttribute("aria-hidden", "true");
        chip.appendChild(markSlot);
        const name = doc.createElement("span");
        name.className = "acpmux-model-name";
        name.textContent = knownAgent.label;
        chip.appendChild(name);
        if (effortLabel) {
          const detail = doc.createElement("span");
          detail.className = "acpmux-model-detail";
          detail.textContent = effortLabel;
          chip.appendChild(detail);
        }
        chip.appendChild(chevronSvg(doc));
        modelWrap.appendChild(chip);
        footInner.appendChild(modelWrap);
      }
      foot.appendChild(footInner);
    }

    let sendBtn = inputRow.querySelector<HTMLButtonElement>("[data-nt-boot-send]");
    if (!sendBtn) {
      const area = doc.createElement("div");
      area.className = "acpmux-chrome-area nt-boot-pick";
      const pickers = doc.createElement("div");
      pickers.className = "nt-pickers";
      const actions = doc.createElement("span");
      actions.className = "acpmux-composer-actions";
      if (cache.showDictation !== false) {
        const micBtn = doc.createElement("button");
        micBtn.type = "button";
        micBtn.className = "acpmux-mic nt-boot-mic";
        micBtn.tabIndex = -1;
        micBtn.setAttribute("aria-hidden", "true");
        micBtn.appendChild(micSvg(doc));
        actions.appendChild(micBtn);
      }
      sendBtn = doc.createElement("button");
      sendBtn.type = "button";
      sendBtn.className = "acpmux-send nt-send nt-boot-send";
      sendBtn.setAttribute("data-nt-boot-send", "");
      sendBtn.setAttribute("aria-label", "Send");
      sendBtn.disabled = true;
      sendBtn.appendChild(svgIcon(doc, ["M8 12.5V3.8", "M4.5 7.2 8 3.7l3.5 3.5"], 14, { strokeWidth: "1.5" }));
      actions.appendChild(sendBtn);
      pickers.appendChild(actions);
      area.appendChild(pickers);
      inputRow.appendChild(area);
    }
    return sendBtn;
  }
  return null;
}

/**
 * A document that became a chat (`markDocumentBecameChat`) is a chat when it reloads: the host's commit may
 * still name it a New Tab page, but its boot composer would sit focused over the loading transcript.
 */
function documentBecameChat(win: Window): boolean {
  try {
    return win.sessionStorage?.getItem("__cmuxBecameChat") === "1";
  } catch {
    return false;
  }
}

/**
 * Activates the prerendered `#nt-boot` overlay when `window.__cmuxNewTabContext` describes a minimal
 * New Tab page. Returns the active handle, or `undefined` when left hidden (chat tabs, parked spares,
 * non-minimal templates).
 */
export function initNewTabBoot(doc: Document = document, win: Window = window): NewTabBootHandle | undefined {
  const bootWin = win as BootWindow;
  const ctx = bootWin.__cmuxNewTabContext;
  if (!isMinimalBootContext(ctx) || bootWin.__cmuxPageParked === true || documentBecameChat(win)) return undefined;

  const section = doc.getElementById("nt-boot");
  const input = doc.getElementById("nt-boot-input") as HTMLTextAreaElement | null;
  if (!section || !input) return undefined;

  if (typeof ctx.location === "string" && ctx.location.length > 0) {
    input.value = ctx.location;
  }
  // A box that would jump is not drawn: the field under it still takes the keys (focus, typing, IME and Enter
  // are recorded and handed over as ever), and no boot paint is reported, so the host shows the page at its own
  // first frame, card and composer in place, as it does for a page with no boot frame.
  const bare = cardWillPushTheComposer(ctx, win);
  const sendBtn = populateBootChrome(doc, win, section, input, ctx, bare);

  const chosenLang = bootWin.__cmuxAppLanguage;
  const earlyLang =
    typeof chosenLang === "string" && chosenLang && chosenLang !== "system"
      ? chosenLang.replace(/_/g, "-")
      : win.navigator?.language?.replace(/_/g, "-");
  if (earlyLang && doc.documentElement.lang !== earlyLang) {
    doc.documentElement.lang = earlyLang;
  }
  if (bare) section.dataset.bare = "1";
  section.hidden = false;
  doc.documentElement.dataset.ntBootActive = "1";

  let composing = false;
  let pendingSubmit: NewTabBootPendingSubmit | null = null;
  let touched = false;
  let inputReadyToken: string | null = null;
  let bootPainted = false;
  let consumed = false;
  const compositionWaiters = new Set<() => void>();
  const cleanups: Array<() => void> = [];

  const syncSendReady = () => {
    if (!sendBtn) return;
    const ready = input.value.trim().length > 0;
    sendBtn.disabled = !ready;
    sendBtn.classList.toggle("acpmux-send-ready", ready);
  };
  syncSendReady();

  let lastLength = input.value.length;
  let lastHeight = 0;
  const syncHeight = () => {
    const nextLength = input.value.length;
    const shrinking = nextLength < lastLength;
    lastLength = nextLength;
    if (shrinking && lastHeight > 0) {
      input.style.height = "auto";
      const nextHeight = input.scrollHeight;
      if (nextHeight <= 0) return;
      input.style.height = `${nextHeight}px`;
      lastHeight = nextHeight;
      return;
    }
    const nextHeight = input.scrollHeight;
    if (nextHeight <= 0 || nextHeight === lastHeight) return;
    if (lastHeight === 0 && nextHeight <= input.clientHeight) {
      lastHeight = nextHeight;
      return;
    }
    input.style.height = `${nextHeight}px`;
    lastHeight = nextHeight;
  };

  const onCompositionStart = () => {
    composing = true;
    touched = true;
  };
  const onCompositionUpdate = () => {
    composing = true;
  };
  const onCompositionEndEvent = () => {
    composing = false;
    syncSendReady();
    if (compositionWaiters.size === 0) return;
    const waiters = Array.from(compositionWaiters);
    compositionWaiters.clear();
    // Wait one microtask so the browser commits composed text into `input.value` before handoff reads it.
    queueMicrotask(() => {
      if (consumed) return;
      for (const waiter of waiters) waiter();
    });
  };
  const onInput = () => {
    // Enter applies only to the draft the person saw when they pressed it.
    pendingSubmit = null;
    touched = true;
    syncHeight();
    syncSendReady();
  };
  const onPaste = () => {
    touched = true;
    queueMicrotask(syncSendReady);
  };
  const onKeyDown = (event: KeyboardEvent) => {
    if (event.key === "Enter" && !event.shiftKey && !event.isComposing && event.keyCode !== 229 && !composing) {
      event.preventDefault();
      pendingSubmit = { cmd: event.metaKey || event.ctrlKey, alt: event.altKey };
      touched = true;
      if (sendBtn && input.value.trim().length > 0) sendBtn.dataset.starting = "";
    }
  };
  const onSendClick = () => {
    if (consumed || input.value.trim().length === 0) return;
    pendingSubmit = { cmd: false, alt: false };
    touched = true;
    if (sendBtn) sendBtn.dataset.starting = "";
  };

  input.addEventListener("compositionstart", onCompositionStart);
  input.addEventListener("compositionupdate", onCompositionUpdate);
  input.addEventListener("compositionend", onCompositionEndEvent);
  input.addEventListener("input", onInput);
  input.addEventListener("paste", onPaste);
  input.addEventListener("keydown", onKeyDown);
  sendBtn?.addEventListener("click", onSendClick);

  cleanups.push(() => {
    input.removeEventListener("compositionstart", onCompositionStart);
    input.removeEventListener("compositionupdate", onCompositionUpdate);
    input.removeEventListener("compositionend", onCompositionEndEvent);
    input.removeEventListener("input", onInput);
    input.removeEventListener("paste", onPaste);
    input.removeEventListener("keydown", onKeyDown);
    sendBtn?.removeEventListener("click", onSendClick);
  });

  // Focus synchronously so `PageInputReadiness` sees `focusin` on TEXTAREA at t~0ms.
  focusRoute(input, "system", "prerendered new tab boot input", { preventScroll: true });
  if (typeof ctx.location === "string" && ctx.location.length > 0) {
    input.select();
  }

  // Send early `newTab.inputReady` as soon as the window has focus (mirroring `inputReady.ts`).
  if (typeof ctx.inputToken === "string" && ctx.inputToken.length > 0) {
    const token = ctx.inputToken;
    let readySent = false;
    let readyTimer: ReturnType<typeof setTimeout> | undefined;
    const sendReady = () => {
      if (readySent || consumed) return;
      readySent = true;
      win.removeEventListener("focus", sendReady);
      if (readyTimer !== undefined) {
        clearTimeout(readyTimer);
        readyTimer = undefined;
      }
      if (postEarlyNative(bootWin, "newTab.inputReady", { token })) {
        inputReadyToken = token;
      }
    };
    if (doc.hasFocus()) {
      sendReady();
    } else {
      win.addEventListener("focus", sendReady, { once: true });
      readyTimer = setTimeout(sendReady, INPUT_READY_FALLBACK_MS);
      cleanups.push(() => {
        win.removeEventListener("focus", sendReady);
        if (readyTimer !== undefined) {
          clearTimeout(readyTimer);
          readyTimer = undefined;
        }
      });
    }
  }

  // Reveal `#nt-boot` natively after one animation frame so cold opens drop `loadingView` immediately
  // without waiting for deferred `pane.js` to parse and mount React.
  const raf = typeof win.requestAnimationFrame === "function" ? win.requestAnimationFrame.bind(win) : undefined;
  if (raf && !bare) {
    const rafId = raf(() => {
      if (consumed) return;
      bootPainted = true;
      postEarlyNative(bootWin, "pane.painted", { newTabDrawn: true, boot: true });
    });
    if (typeof win.cancelAnimationFrame === "function") {
      cleanups.push(() => win.cancelAnimationFrame(rafId));
    }
  }

  const readState = (): NewTabBootState => ({
    value: input.value,
    selectionStart: input.selectionStart ?? input.value.length,
    selectionEnd: input.selectionEnd ?? input.value.length,
    selectionDirection: normalizeDirection(input.selectionDirection),
    composing,
    pendingSubmit: pendingSubmit ? { ...pendingSubmit } : null,
    touched,
    focused: doc.activeElement === input,
  });

  const handle: NewTabBootHandle = {
    element: section,
    input,
    get composing() {
      return composing;
    },
    get pendingSubmit() {
      return pendingSubmit ? { ...pendingSubmit } : null;
    },
    get touched() {
      return touched;
    },
    get inputReadyToken() {
      return inputReadyToken;
    },
    get bootPainted() {
      return bootPainted;
    },
    get consumed() {
      return consumed;
    },
    readState,
    onCompositionEnd(fn: () => void): () => void {
      if (consumed) return () => {};
      if (!composing) {
        let cancelled = false;
        queueMicrotask(() => {
          if (!cancelled && !consumed) fn();
        });
        return () => {
          cancelled = true;
        };
      }
      compositionWaiters.add(fn);
      return () => {
        compositionWaiters.delete(fn);
      };
    },
    consume(): NewTabBootState {
      const state = readState();
      if (consumed) return state;
      consumed = true;
      compositionWaiters.clear();
      for (const cleanup of cleanups.splice(0)) cleanup();
      delete doc.documentElement.dataset.ntBootActive;
      section.remove();
      if (bootWin.__cmuxNewTabBoot === handle) {
        delete bootWin.__cmuxNewTabBoot;
      }
      return state;
    },
  };

  bootWin.__cmuxNewTabBoot = handle;
  return handle;
}

if (typeof window !== "undefined" && typeof document !== "undefined" && document.getElementById("nt-boot")) {
  initNewTabBoot(document, window);
}
