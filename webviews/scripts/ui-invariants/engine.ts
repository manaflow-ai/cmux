import type {
  AnchorRectDelta,
  HitTestPointSample,
  InvariantViolation,
  LayoutShiftEntrySample,
  MediaAuditEntry,
  RuntimeEvent,
  ScrollFslEvent,
  VisibleTextSample,
} from "./types";

/**
 * Evaluates real `document.elementsFromPoint(x, y)` hit-test stacks for a floating overlay
 * (such as the "Add to chat" selection toolbar, popovers, or menus).
 *
 * Catches stacking-context occlusion bugs jsdom cannot see (e.g. a hovered transcript row with
 * `z-index: 1` painting over a floating toolbar).
 */
export function evaluateHitTestSamples(
  scenario: string,
  targetSelector: string,
  samples: readonly HitTestPointSample[],
): InvariantViolation[] {
  const violations: InvariantViolation[] = [];
  if (samples.length === 0) {
    violations.push({
      kind: "hit-test-occluded",
      scenario,
      selector: targetSelector,
      message: `Hit-test target "${targetSelector}" had no visible sample points (zero rect or detached).`,
    });
    return violations;
  }

  for (const sample of samples) {
    const top = sample.stack[0];
    if (!top) {
      violations.push({
        kind: "hit-test-occluded",
        scenario,
        selector: targetSelector,
        message: `Hit-test point "${sample.label}" (${Math.round(sample.x)}, ${Math.round(sample.y)}) returned an empty element stack.`,
        details: { point: sample.label, x: sample.x, y: sample.y },
      });
      continue;
    }
    if (!top.withinTarget) {
      const targetIndex = sample.stack.findIndex((item) => item.withinTarget);
      const occluder = formatElementDescriptor(top);
      violations.push({
        kind: "hit-test-occluded",
        scenario,
        selector: targetSelector,
        message:
          targetIndex > 0
            ? `Floating target "${targetSelector}" is occluded at "${sample.label}" by ${occluder} (target buried at stack depth ${targetIndex}).`
            : `Floating target "${targetSelector}" was not hit at "${sample.label}"; top-most element is ${occluder}.`,
        details: {
          point: sample.label,
          x: sample.x,
          y: sample.y,
          occluder,
          occluderZIndex: top.zIndex ?? "auto",
          targetDepth: targetIndex,
        },
      });
    }
  }
  return violations;
}

function formatElementDescriptor(entry: HitTestPointSample["stack"][number]): string {
  const idPart = entry.id ? `#${entry.id}` : "";
  const classPart = entry.classes.length > 0 ? `.${entry.classes.slice(0, 3).join(".")}` : "";
  const zPart = entry.zIndex && entry.zIndex !== "auto" ? `[z-index=${entry.zIndex}]` : "";
  return `${entry.tag}${idPart}${classPart}${zPart}`;
}

export type LayoutShiftBudget = {
  /** Maximum cumulative layout-shift score across unexpected entries (default 0.001). */
  maxCls?: number;
  /** Maximum allowed vertical top displacement in px for anchored content rows (default 0.5). */
  maxAnchorDeltaPx?: number;
};

/**
 * Evaluates both browser `PerformanceObserver('layout-shift')` entries and explicit bounding-rect
 * vertical deltas across UI state transitions (such as `Working for 6s` <-> `Thinking`).
 */
export function evaluateLayoutShifts(
  scenario: string,
  entries: readonly LayoutShiftEntrySample[],
  anchorDeltas: readonly AnchorRectDelta[],
  budget: LayoutShiftBudget = {},
): { clsScore: number; maxAnchorJumpPx: number; violations: InvariantViolation[] } {
  const maxCls = budget.maxCls ?? 0.001;
  const maxAnchorDeltaPx = budget.maxAnchorDeltaPx ?? 0.5;
  const violations: InvariantViolation[] = [];

  let clsScore = 0;
  for (const entry of entries) {
    if (!entry.hadRecentInput) clsScore += entry.value;
  }

  if (clsScore > maxCls) {
    const sources = Array.from(new Set(entries.filter((e) => !e.hadRecentInput).flatMap((e) => e.sources ?? []))).slice(
      0,
      6,
    );
    violations.push({
      kind: "layout-shift",
      scenario,
      message: `Unexpected Cumulative Layout Shift (${clsScore.toFixed(4)}) exceeded budget (${maxCls}).`,
      details: { clsScore, maxCls, entryCount: entries.length, ...(sources.length > 0 ? { sources } : {}) },
    });
  }

  let maxAnchorJumpPx = 0;
  for (const delta of anchorDeltas) {
    const jumpPx = Math.abs(delta.afterTop - delta.beforeTop);
    if (jumpPx > maxAnchorJumpPx) maxAnchorJumpPx = jumpPx;
    if (jumpPx > maxAnchorDeltaPx) {
      violations.push({
        kind: "layout-shift",
        scenario,
        selector: delta.selector,
        message: `Element "${delta.selector}" jumped vertically by ${jumpPx.toFixed(2)}px during "${delta.transition}" (budget <= ${maxAnchorDeltaPx}px).`,
        details: {
          transition: delta.transition,
          beforeTop: delta.beforeTop,
          afterTop: delta.afterTop,
          jumpPx,
        },
      });
    }
  }

  return { clsScore, maxAnchorJumpPx, violations };
}

export type ScrollFslBudget = {
  /** Maximum allowed write->read forced synchronous layouts in any single rAF scroll frame (default 0). */
  maxFslPerFrame?: number;
  /** Maximum total write->read forced synchronous layouts across the entire scroll burst (default 0). */
  maxTotalFsl?: number;
};

/**
 * Evaluates DOM-write -> synchronous-layout-read interleaving recorded inside `requestAnimationFrame`
 * frames during 120Hz scroll/wheel bursts.
 */
export function evaluateScrollFsl(
  scenario: string,
  events: readonly ScrollFslEvent[],
  budget: ScrollFslBudget = {},
): { totalFsl: number; peakFslPerFrame: number; violations: InvariantViolation[] } {
  const maxFslPerFrame = budget.maxFslPerFrame ?? 0;
  const maxTotalFsl = budget.maxTotalFsl ?? 0;
  const violations: InvariantViolation[] = [];

  const byFrame = new Map<number, ScrollFslEvent[]>();
  for (const ev of events) {
    const bucket = byFrame.get(ev.frame);
    if (bucket) bucket.push(ev);
    else byFrame.set(ev.frame, [ev]);
  }

  let peakFslPerFrame = 0;
  for (const [frame, frameEvents] of byFrame) {
    if (frameEvents.length > peakFslPerFrame) peakFslPerFrame = frameEvents.length;
    if (frameEvents.length > maxFslPerFrame) {
      const sample = frameEvents[0]!;
      violations.push({
        kind: "forced-sync-layout",
        scenario,
        selector: sample.target,
        message: `Frame ${frame} triggered ${frameEvents.length} forced synchronous layout(s) during scroll (e.g. ${sample.writeKind} -> ${sample.readKind} on ${sample.target}; budget <= ${maxFslPerFrame}).`,
        details: {
          frame,
          count: frameEvents.length,
          firstWrite: sample.writeKind,
          firstRead: sample.readKind,
        },
      });
    }
  }

  if (events.length > maxTotalFsl && violations.length === 0) {
    violations.push({
      kind: "forced-sync-layout",
      scenario,
      message: `Scroll burst triggered ${events.length} total forced synchronous layout(s) (budget <= ${maxTotalFsl}).`,
      details: { totalFsl: events.length, maxTotalFsl },
    });
  }

  return { totalFsl: events.length, peakFslPerFrame, violations };
}

/**
 * Matches untranslated dotted i18n keys rendered verbatim in visible UI copy (e.g.
 * `settings.developer.apiTokens`, `composer.addToChat`, `agentSession.status.working`) while
 * ignoring domains, file paths, versions (`v1.2.3`), and URLs.
 */
const RAW_I18N_KEY_PATTERN =
  /(?:^|[\s([{"'])([a-z][a-zA-Z0-9]*(?:\.[a-z][a-zA-Z0-9]*){2,}|(?:settings|composer|agentSession|agentPane|transcript|sidebar|palette|onboarding|annotations|notifications|header|footer|menu|dialog|modal|button|toast|status|error)\.[a-z][a-zA-Z0-9]+(?:\.[a-zA-Z0-9_-]+)*)(?=$|[\s)\]}"',:;!?])/g;

const IGNORED_DOTTED_SUFFIXES = new Set([
  "ts",
  "tsx",
  "js",
  "jsx",
  "mjs",
  "cjs",
  "css",
  "html",
  "json",
  "md",
  "py",
  "rs",
  "swift",
  "sh",
  "toml",
  "yaml",
  "yml",
  "com",
  "org",
  "net",
  "io",
  "dev",
  "ai",
  "app",
  "local",
]);

export function findLeakedI18nKeys(text: string): string[] {
  const leaks: string[] = [];
  for (const match of text.matchAll(RAW_I18N_KEY_PATTERN)) {
    const candidate = match[1];
    if (!candidate) continue;
    const segments = candidate.split(".");
    const last = segments[segments.length - 1]?.toLowerCase() ?? "";
    if (IGNORED_DOTTED_SUFFIXES.has(last)) continue;
    if (candidate.startsWith("http.") || candidate.startsWith("www.")) continue;
    leaks.push(candidate);
  }
  return Array.from(new Set(leaks));
}

export type RuntimeHygieneOptions = {
  /** Optional allowlist regex patterns for known benign console messages. */
  ignoreConsolePatterns?: readonly RegExp[];
};

/**
 * Evaluates runtime console errors, uncaught pageerrors, broken images/zero-sized visible icons,
 * and leaked raw i18n keys.
 */
export function evaluateRuntimeHygiene(
  scenario: string,
  events: readonly RuntimeEvent[],
  media: readonly MediaAuditEntry[],
  visibleTexts: readonly VisibleTextSample[],
  options: RuntimeHygieneOptions = {},
): InvariantViolation[] {
  const violations: InvariantViolation[] = [];
  const ignorePatterns = options.ignoreConsolePatterns ?? [];

  for (const event of events) {
    if (event.kind === "console-error" && ignorePatterns.some((rx) => rx.test(event.text))) continue;
    violations.push({
      kind: event.kind,
      scenario,
      message:
        event.kind === "page-error" ? `Uncaught page error: ${event.text}` : `Console error emitted: ${event.text}`,
    });
  }

  for (const item of media) {
    if (!item.visible) continue;
    if (item.tag === "img" && (!item.complete || (item.naturalWidth ?? 0) === 0)) {
      violations.push({
        kind: "broken-media",
        scenario,
        selector: item.selector,
        message: `Visible <img> "${item.selector}" failed to load (complete=${String(item.complete)}, naturalWidth=${String(item.naturalWidth ?? 0)}).`,
      });
    } else if (item.tag === "svg" && (item.width === 0 || item.height === 0)) {
      violations.push({
        kind: "broken-media",
        scenario,
        selector: item.selector,
        message: `Visible <svg> "${item.selector}" rendered with collapsed box (${item.width}x${item.height}).`,
      });
    }
  }

  for (const sample of visibleTexts) {
    const leaks = findLeakedI18nKeys(sample.text);
    if (leaks.length > 0) {
      violations.push({
        kind: "i18n-leak",
        scenario,
        selector: sample.selector,
        message: `Visible element "${sample.selector}" rendered untranslated i18n key(s): ${leaks.join(", ")}.`,
        details: { keys: leaks },
      });
    }
  }

  return violations;
}

/**
 * Browser init script injected via `context.addInitScript(...)`.
 *
 * Installs:
 * 1. A `PerformanceObserver` capturing `layout-shift` entries into `window.__cmuxLayoutShifts`.
 * 2. A low-overhead write->read Forced Synchronous Layout (FSL) detector active only while
 *    `window.__cmuxTrackScrollFsl === true` inside `requestAnimationFrame` callbacks.
 */
export function buildBrowserInvariantInitScript(): string {
  return `(() => {
  if (globalThis.__cmuxInvariantProbesInstalled) return;
  globalThis.__cmuxInvariantProbesInstalled = true;
  globalThis.__cmuxLayoutShifts = [];
  globalThis.__cmuxScrollFslEvents = [];
  globalThis.__cmuxTrackScrollFsl = false;
  globalThis.__cmuxResetLayoutShifts = () => {
    globalThis.__cmuxLayoutShifts = [];
  };

  try {
    const describeShiftSource = (src) => {
      const node = src && src.node;
      let label = "#unknown";
      if (node && typeof node.tagName === "string") {
        const tag = node.tagName.toLowerCase();
        const id = node.id ? "#" + node.id : "";
        const cls = typeof node.className === "string" && node.className.trim()
          ? "." + node.className.trim().split(/\\s+/).slice(0, 2).join(".")
          : "";
        label = tag + id + cls;
      }
      const p = src && src.previousRect;
      const c = src && src.currentRect;
      if (p && c) {
        return label + " (" + Math.round(p.x) + "," + Math.round(p.y) + " " + Math.round(p.width) + "x" + Math.round(p.height) + " -> " + Math.round(c.x) + "," + Math.round(c.y) + " " + Math.round(c.width) + "x" + Math.round(c.height) + ")";
      }
      return label;
    };
    const obs = new PerformanceObserver((list) => {
      for (const entry of list.getEntries()) {
        globalThis.__cmuxLayoutShifts.push({
          value: entry.value || 0,
          hadRecentInput: Boolean(entry.hadRecentInput),
          startTime: entry.startTime || 0,
          sources: Array.isArray(entry.sources) ? entry.sources.slice(0, 4).map(describeShiftSource) : [],
        });
      }
    });
    obs.observe({ type: "layout-shift", buffered: true });
    globalThis.__cmuxResetLayoutShifts = () => {
      try {
        obs.takeRecords();
      } catch {
        // Ignore engines without takeRecords support.
      }
      globalThis.__cmuxLayoutShifts = [];
    };
  } catch {
    // PerformanceObserver layout-shift unsupported in this engine.
  }

  let inRaf = false;
  let frameIndex = 0;
  let dirtyWriteKind = null;

  const describeNode = (el) => {
    if (!el || typeof el.tagName !== "string") return "window";
    const tag = el.tagName.toLowerCase();
    const id = el.id ? "#" + el.id : "";
    const cls = typeof el.className === "string" && el.className.trim()
      ? "." + el.className.trim().split(/\\s+/).slice(0, 2).join(".")
      : "";
    return tag + id + cls;
  };

  const markWrite = (kind) => {
    if (inRaf && globalThis.__cmuxTrackScrollFsl) {
      dirtyWriteKind = kind;
    }
  };

  const recordRead = (kind, el) => {
    if (inRaf && globalThis.__cmuxTrackScrollFsl && dirtyWriteKind !== null) {
      globalThis.__cmuxScrollFslEvents.push({
        frame: frameIndex,
        writeKind: dirtyWriteKind,
        readKind: kind,
        target: describeNode(el),
      });
      dirtyWriteKind = null;
    }
  };

  const nativeRaf = globalThis.requestAnimationFrame.bind(globalThis);
  globalThis.requestAnimationFrame = (cb) =>
    nativeRaf((ts) => {
      frameIndex += 1;
      inRaf = true;
      dirtyWriteKind = null;
      try {
        cb(ts);
      } finally {
        inRaf = false;
        dirtyWriteKind = null;
      }
    });

  const origSetProperty = CSSStyleDeclaration.prototype.setProperty;
  CSSStyleDeclaration.prototype.setProperty = function (...args) {
    markWrite("style.setProperty(" + String(args[0]) + ")");
    return origSetProperty.apply(this, args);
  };

  const origSetAttribute = Element.prototype.setAttribute;
  Element.prototype.setAttribute = function (name, value) {
    if (name === "style" || name === "class") markWrite("setAttribute(" + name + ")");
    return origSetAttribute.call(this, name, value);
  };

  for (const method of ["add", "remove", "toggle", "replace"]) {
    const orig = DOMTokenList.prototype[method];
    DOMTokenList.prototype[method] = function (...args) {
      markWrite("classList." + method);
      return orig.apply(this, args);
    };
  }

  const styleProtos = [
    globalThis.CSSStyleProperties?.prototype,
    CSSStyleDeclaration.prototype,
  ].filter(Boolean);

  for (const styleProto of styleProtos) {
    for (const prop of ["transform", "top", "left", "height", "width", "display", "opacity", "paddingTop", "cssText"]) {
      const desc = Object.getOwnPropertyDescriptor(styleProto, prop);
      if (desc && desc.set) {
        Object.defineProperty(styleProto, prop, {
          configurable: true,
          get: desc.get,
          set(v) {
            markWrite("style." + prop);
            return desc.set.call(this, v);
          },
        });
      }
    }
  }

  const origGetBCR = Element.prototype.getBoundingClientRect;
  Element.prototype.getBoundingClientRect = function () {
    recordRead("getBoundingClientRect", this);
    return origGetBCR.call(this);
  };

  const origGetCS = globalThis.getComputedStyle;
  globalThis.getComputedStyle = function (el, pseudo) {
    recordRead("getComputedStyle", el);
    return origGetCS.call(this, el, pseudo);
  };

  for (const [proto, prop] of [
    [HTMLElement.prototype, "offsetHeight"],
    [HTMLElement.prototype, "offsetWidth"],
    [HTMLElement.prototype, "offsetTop"],
    [Element.prototype, "scrollHeight"],
    [Element.prototype, "clientHeight"],
    [Element.prototype, "scrollTop"],
  ]) {
    const desc = Object.getOwnPropertyDescriptor(proto, prop);
    if (desc && desc.get) {
      Object.defineProperty(proto, prop, {
        configurable: true,
        get() {
          recordRead(prop, this);
          return desc.get.call(this);
        },
        set: desc.set
          ? function (v) {
              markWrite("set:" + prop);
              return desc.set.call(this, v);
            }
          : undefined,
      });
    }
  }
})();`;
}
