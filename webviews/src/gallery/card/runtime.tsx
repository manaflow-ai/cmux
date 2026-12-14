// 1:1 in-chat interactive gallery card runtime (scripts/gallery/render-card.ts).
// Boots a single real gallery entry inside cmux's sandboxed RenderCard (`cmux-agent://render/frame`)
// with real WebTheme.bootstrapScript, real Ghostty dark/light themes, real scrollers.ts, live
// variant switching, live dark/light toggling, and a compact preview bar.
import { createRoot, type Root } from "react-dom/client";
import themes from "virtual:cmux-gallery/themes";
import webThemeBootstrap from "virtual:cmux-gallery/web-theme";
import { setLinkDownSaidMs } from "../../agent-session/acpmux/afterDelay";
import { applyAgentTheme } from "../../agent-session/shared/theme";
import { AGENT_THEME_VARIABLES } from "../../agent-session/shared/themeVariables";
import { installScrollingMarks } from "../../scrollers";
import { deriveAppTheme } from "../../theme/appTheme";
import { setLastingGrace } from "../../ui/lasting";
import { languageDirection, UiProvider } from "../../ui/UiProvider";
import { installGalleryClock } from "../clock";
import { DEFAULT_ENV, type GalleryEnv, WIDTHS } from "../env";
import type { ComponentEntry, ComponentVariant, GalleryEntry } from "../format";
import { installChipHost } from "../frame/chips";
import type { StageContext } from "../frame/context";
import { rewriteMediaQuery } from "../frame/media";
import { applyOptions } from "../options";
import { DEFAULT_DARK_THEME, DEFAULT_LIGHT_THEME, type GhosttyTheme } from "../theme/ghostty";
import { agentPaneTheme, diffAppearance, themeTokens, webThemePayload } from "../theme/web";
import "./card.css";

export type CardBootConfig = {
  initialVariant?: string;
  initialScheme: "auto" | "dark" | "light";
  darkThemeName: string;
  lightThemeName: string;
  width?: string;
  bare: boolean;
  pairVariants?: [string, string];
  pairSchemes?: boolean;
  pairLabels?: [string, string];
};

export type CardHostMount = (variant: unknown, context: StageContext) => Promise<void>;
export type CardPaneStringsLoader = () => Promise<void>;

type Scheme = "dark" | "light";

const originalMediaTexts = new WeakMap<CSSMediaRule, string>();
let activeScheme: Scheme = "dark";
let matchMediaInstalled = false;

function rewriteRuleForScheme(rule: CSSRule, scheme: Scheme): void {
  const overrides = {
    "prefers-color-scheme": scheme,
    "prefers-reduced-motion": "no-preference" as const,
    "prefers-contrast": "no-preference" as const,
  };
  if (rule instanceof CSSMediaRule) {
    const raw = originalMediaTexts.get(rule) ?? rule.media.mediaText;
    if (!originalMediaTexts.has(rule)) originalMediaTexts.set(rule, raw);
    const next = rewriteMediaQuery(raw, overrides);
    if (rule.media.mediaText !== next) rule.media.mediaText = next;
  }
  if ("cssRules" in rule && (rule as CSSGroupingRule).cssRules) {
    for (const child of Array.from((rule as CSSGroupingRule).cssRules)) rewriteRuleForScheme(child, scheme);
  }
  if (rule instanceof CSSImportRule && rule.styleSheet) rewriteSheetForScheme(rule.styleSheet, scheme);
}

function rewriteSheetForScheme(sheet: CSSStyleSheet, scheme: Scheme): void {
  try {
    for (const rule of Array.from(sheet.cssRules)) rewriteRuleForScheme(rule, scheme);
  } catch {
    // Ignore unreadable cross-origin stylesheets (none in self-contained cards).
  }
}

/** Reversible prefers-color-scheme emulation so toggling Dark/Light updates @media rules live. */
function applyCardMediaScheme(scheme: Scheme): void {
  activeScheme = scheme;
  for (const sheet of Array.from(document.styleSheets)) rewriteSheetForScheme(sheet, scheme);
  if (!matchMediaInstalled) {
    matchMediaInstalled = true;
    const realMatchMedia = window.matchMedia.bind(window);
    window.matchMedia = (query: string) => {
      const next = rewriteMediaQuery(query, {
        "prefers-color-scheme": activeScheme,
        "prefers-reduced-motion": "no-preference",
        "prefers-contrast": "no-preference",
      });
      if (next === query) return realMatchMedia(query);
      const list = realMatchMedia(next);
      return new Proxy(list, {
        get: (target, key) => {
          if (key === "media") return query;
          const value = Reflect.get(target, key, target);
          return typeof value === "function" ? value.bind(target) : value;
        },
      });
    };
  }
}

function detectInitialScheme(requested: "auto" | "dark" | "light"): Scheme {
  if (requested === "dark" || requested === "light") return requested;
  // AgentPaneRenderFrame injects `:where(:root){color-scheme:dark|light;...}` before running scripts.
  const injected = getComputedStyle(document.documentElement).colorScheme;
  if (injected.includes("light") && !injected.includes("dark")) return "light";
  if (injected.includes("dark")) return "dark";
  return window.matchMedia?.("(prefers-color-scheme: light)").matches ? "light" : "dark";
}

function resolveWidthStyle(width: string | undefined): string | undefined {
  if (!width || width === "full") return undefined;
  if (width === "narrow" || width === "normal" || width === "wide") return `${WIDTHS[width]}px`;
  const numeric = Number(width);
  if (Number.isFinite(numeric) && numeric > 0) return `${Math.round(numeric)}px`;
  return width;
}

function findTheme(name: string, fallback: string): GhosttyTheme {
  const byName = new Map(themes.map((item) => [item.name, item]));
  return byName.get(name) ?? byName.get(fallback) ?? themes[0]!;
}

function injectWebThemeBootstrap(): void {
  if ((window as unknown as { cmuxTheme?: unknown }).cmuxTheme) return;
  const bootstrap = document.createElement("script");
  bootstrap.textContent = webThemeBootstrap;
  document.head.append(bootstrap);
  bootstrap.remove();
}

function formatAction(method: string, params: unknown): string {
  if (params === undefined) return method;
  try {
    const encoded = JSON.stringify(params);
    return encoded.length > 48 ? `${method}(${encoded.slice(0, 45)}…)` : `${method}(${encoded})`;
  } catch {
    return method;
  }
}

function buildContext(
  scheme: Scheme,
  darkTheme: GhosttyTheme,
  lightTheme: GhosttyTheme,
  onLog: (method: string, params?: unknown) => void,
): StageContext {
  const theme = scheme === "dark" ? darkTheme : lightTheme;
  const tokens = themeTokens(theme, "neutral");
  const pair = { dark: darkTheme, light: lightTheme };
  const env: GalleryEnv = {
    ...DEFAULT_ENV,
    theme: theme.name,
    colorScheme: scheme,
  };
  return {
    env,
    theme,
    pair,
    tokens,
    agentTheme: agentPaneTheme(tokens, false, false),
    appearance: diffAppearance(pair, {}),
    log: onLog,
    options: {},
  };
}

function applyThemeForScheme(
  scheme: Scheme,
  darkTheme: GhosttyTheme,
  lightTheme: GhosttyTheme,
  applyMedia = true,
): StageContext {
  const context = buildContext(scheme, darkTheme, lightTheme, () => undefined);
  if (applyMedia) applyCardMediaScheme(scheme);
  document.documentElement.dataset.cmuxCardScheme = scheme;
  document.documentElement.style.colorScheme = scheme;
  const cmuxTheme = (window as unknown as { cmuxTheme?: { apply(payload: unknown): void } }).cmuxTheme;
  cmuxTheme?.apply(webThemePayload(context.tokens, deriveAppTheme(context.theme, "neutral"), false, {}));
  applyAgentTheme(context.agentTheme as never);
  const bridge = (window as unknown as { cmuxAcpmuxBridge?: { applyTheme(t: unknown): void } }).cmuxAcpmuxBridge;
  bridge?.applyTheme(context.agentTheme);
  return context;
}

/**
 * Re-binds custom properties declared on `:root` (e.g. `--page-*`, `--ds-color-*`, `--ui-*`,
 * `--glass-*`) onto `[data-cmux-card-pane]` so each side of a `--pair-schemes` card re-evaluates
 * derived `var(--cmux-*)` and `light-dark(...)` tokens against its own inline scheme tokens.
 */
function installScopedPaneRootRebindings(): void {
  const existing = document.querySelector('style[data-cmux-card-pane-tokens="1"]');
  existing?.remove();

  const baseDecls: string[] = [];
  const darkDecls: string[] = [];
  const lightDecls: string[] = [];

  const isPlainRootSelector = (selectorText: string): boolean =>
    selectorText.split(",").some((part) => /^\s*(?::root|html)\s*$/.test(part));

  const collect = (rules: CSSRuleList, mediaScheme: Scheme | null) => {
    for (const rule of Array.from(rules)) {
      if (rule instanceof CSSStyleRule && isPlainRootSelector(rule.selectorText)) {
        const bucket = mediaScheme === "dark" ? darkDecls : mediaScheme === "light" ? lightDecls : baseDecls;
        for (const prop of Array.from(rule.style)) {
          if (!prop.startsWith("--")) continue;
          const value = rule.style.getPropertyValue(prop).trim();
          if (!value) continue;
          const priority = rule.style.getPropertyPriority(prop);
          bucket.push(`${prop}: ${value}${priority ? ` !${priority}` : ""};`);
        }
      } else if (rule instanceof CSSMediaRule) {
        const text = rule.media.mediaText;
        if (/prefers-color-scheme\s*:\s*dark/i.test(text)) {
          collect(rule.cssRules, "dark");
        } else if (/prefers-color-scheme\s*:\s*light/i.test(text)) {
          collect(rule.cssRules, "light");
        } else if (!/prefers-contrast|prefers-reduced|forced-colors|print/i.test(text)) {
          collect(rule.cssRules, mediaScheme);
        }
      } else if (rule instanceof CSSImportRule && rule.styleSheet) {
        try {
          collect(rule.styleSheet.cssRules, mediaScheme);
        } catch {
          // Ignore unreadable sheets.
        }
      }
    }
  };

  for (const sheet of Array.from(document.styleSheets)) {
    try {
      collect(sheet.cssRules, null);
    } catch {
      // Ignore unreadable cross-origin sheets.
    }
  }

  const blocks: string[] = [];
  if (baseDecls.length > 0) blocks.push(`[data-cmux-card-pane="1"] {\n  ${baseDecls.join("\n  ")}\n}`);
  if (darkDecls.length > 0) blocks.push(`[data-cmux-card-pane-scheme="dark"] {\n  ${darkDecls.join("\n  ")}\n}`);
  if (lightDecls.length > 0) blocks.push(`[data-cmux-card-pane-scheme="light"] {\n  ${lightDecls.join("\n  ")}\n}`);
  if (blocks.length === 0) return;

  const style = document.createElement("style");
  style.setAttribute("data-cmux-card-pane-tokens", "1");
  style.textContent = blocks.join("\n");
  document.head.append(style);
}

function applyScopedPaneTheme(
  pane: HTMLElement,
  scheme: Scheme,
  darkTheme: GhosttyTheme,
  lightTheme: GhosttyTheme,
): StageContext {
  const context = buildContext(scheme, darkTheme, lightTheme, () => undefined);
  pane.dataset.theme = scheme;
  pane.dataset.cmuxCardPaneScheme = scheme;
  pane.classList.toggle("dark", scheme === "dark");
  pane.classList.toggle("light", scheme === "light");
  pane.style.colorScheme = scheme;
  const payload = webThemePayload(context.tokens, deriveAppTheme(context.theme, "neutral"), false, {}) as {
    variables?: Record<string, string>;
  };
  for (const [key, value] of Object.entries(payload.variables ?? {})) {
    pane.style.setProperty(key, value);
  }
  const surfaceBg = payload.variables?.["--cmux-surface-background"] ?? payload.variables?.["--cmux-surface-solid"];
  if (surfaceBg) {
    pane.style.setProperty("--cmux-bg", surfaceBg);
    pane.style.setProperty("--cmux-window-background", surfaceBg);
  }
  if (payload.variables?.["--cmux-elevated-background"]) {
    pane.style.setProperty("--cmux-card", payload.variables["--cmux-elevated-background"]);
  }
  if (payload.variables?.["--cmux-text"]) {
    pane.style.setProperty("--cmux-text-primary", payload.variables["--cmux-text"]);
  }
  const agent = context.agentTheme as Record<string, unknown>;
  for (const [key, variable] of Object.entries(AGENT_THEME_VARIABLES)) {
    const value = agent[key];
    if (variable && typeof value === "string") pane.style.setProperty(variable, value);
  }
  return context;
}

/** Boots a single gallery entry into `#cmux-card-app` with optional interactive preview bar. */
export async function bootGalleryCard(
  entry: GalleryEntry,
  config: CardBootConfig,
  mountHost?: CardHostMount,
  loadPaneStrings?: CardPaneStringsLoader,
): Promise<void> {
  const app = document.getElementById("cmux-card-app");
  if (!app) return;

  try {
    installGalleryClock();
    setLastingGrace(0);
    setLinkDownSaidMs(0);
    injectWebThemeBootstrap();
    installScrollingMarks(document);

    const darkTheme = findTheme(config.darkThemeName, DEFAULT_DARK_THEME);
    const lightTheme = findTheme(config.lightThemeName, DEFAULT_LIGHT_THEME);
    const variantNames = Object.keys(entry.variants);
    let currentVariant =
      config.initialVariant && Object.hasOwn(entry.variants, config.initialVariant)
        ? config.initialVariant
        : (variantNames[0] ?? "");
    if (!currentVariant) throw new Error(`Gallery entry ${entry.id} defines no variants.`);

    let currentScheme: Scheme = detectInitialScheme(config.initialScheme);
    let schemeOverriddenByUser = config.initialScheme !== "auto";

    const logEl = document.createElement("span");
    logEl.setAttribute("data-cmux-card-log", "1");
    logEl.hidden = true;
    const recordLog = (method: string, params?: unknown) => {
      logEl.textContent = formatAction(method, params);
      logEl.title = logEl.textContent;
      logEl.hidden = false;
    };

    const stageWrap = document.createElement("div");
    stageWrap.setAttribute("data-cmux-card-stage-wrap", "1");
    if (config.bare) stageWrap.setAttribute("data-cmux-card-bare", "1");
    if (entry.host === "component") stageWrap.setAttribute("data-cmux-card-component", "1");

    const stageRoot = document.createElement("main");
    stageRoot.id = "root";
    const maxWidth = resolveWidthStyle(config.width);
    if (maxWidth) stageRoot.style.maxWidth = maxWidth;
    stageWrap.append(stageRoot);

    const themeBtn = document.createElement("button");
    themeBtn.type = "button";
    themeBtn.setAttribute("data-cmux-card-btn", "1");
    const syncThemeButton = () => {
      themeBtn.textContent = currentScheme === "dark" ? "Light" : "Dark";
      themeBtn.setAttribute("aria-label", `Switch preview to ${currentScheme === "dark" ? "light" : "dark"} theme`);
    };
    syncThemeButton();

    const variantSelect = document.createElement("select");
    variantSelect.setAttribute("data-cmux-card-select", "1");
    variantSelect.setAttribute("aria-label", "Preview variant");
    for (const name of variantNames) {
      const option = document.createElement("option");
      option.value = name;
      option.textContent = name;
      if (name === currentVariant) option.selected = true;
      variantSelect.append(option);
    }

    const isPaired = Boolean(config.pairVariants || config.pairSchemes);
    const badgeText = isPaired ? "1:1 live pair" : "1:1 live";
    if (!config.bare) {
      const bar = document.createElement("header");
      bar.setAttribute("data-cmux-card-bar", "1");
      const left = document.createElement("div");
      left.setAttribute("data-cmux-card-bar-left", "1");
      const badge = document.createElement("span");
      badge.setAttribute("data-cmux-card-badge", "1");
      badge.textContent = badgeText;
      const title = document.createElement("span");
      title.setAttribute("data-cmux-card-title", "1");
      title.textContent = entry.title;
      title.title = `${entry.id} (${entry.host})`;
      left.append(badge, title);

      const right = document.createElement("div");
      right.setAttribute("data-cmux-card-bar-right", "1");
      right.append(logEl);
      if (entry.host === "component" && variantNames.length > 1 && !config.pairVariants) right.append(variantSelect);
      if (!config.pairSchemes) right.append(themeBtn);
      bar.append(left, right);
      app.append(bar);
    }
    app.append(stageWrap);

    applyThemeForScheme(currentScheme, darkTheme, lightTheme, !config.pairSchemes);

    if (entry.host === "component") {
      const componentEntry = entry as ComponentEntry<Record<string, unknown>>;
      if (componentEntry.pane) {
        await loadPaneStrings?.();
        document.documentElement.dataset.cmuxWebviewKind = "acpmux-agent-session";
      }
      await import("../../pages/shared/desktop");
      if (componentEntry.pane) await import("virtual:cmux-gallery/agent-pane.css");
      await import("../../pages/shared/pageBase.css");
      await import("../../ui/ui.css");
      await componentEntry.styles?.();
      const Component = await componentEntry.load();
      // Re-apply media scheme after stylesheets arrive so newly inserted @media rules match;
      // when pairing Dark and Light simultaneously, re-bind `:root` derived tokens onto each pane
      // so `--page-*`, `--ds-color-*`, `--ui-*`, and `--glass-*` resolve against each pane's own scheme.
      if (config.pairSchemes) {
        installScopedPaneRootRebindings();
      } else {
        applyCardMediaScheme(currentScheme);
      }

      const componentAcceptsTheme = Object.values(componentEntry.variants).some((item) => {
        const props = (item as ComponentVariant<Record<string, unknown>>).props;
        return props?.theme === "dark" || props?.theme === "light";
      });

      const mountOne = (target: HTMLElement, reactRoot: Root, variantKey: string, scheme: Scheme) => {
        const variant = componentEntry.variants[variantKey] as ComponentVariant<Record<string, unknown>> | undefined;
        if (!variant) throw new Error(`Gallery entry ${entry.id} has no variant ${JSON.stringify(variantKey)}.`);
        installChipHost(variant.chipHost);
        if (variant.experiments) {
          globalThis.cmuxExperiments = { ...globalThis.cmuxExperiments, ...variant.experiments };
        }
        const ctx = buildContext(scheme, darkTheme, lightTheme, recordLog);
        const merged = {
          ...(applyOptions(componentEntry.options, ctx.options, variant.props) as Record<string, unknown>),
        };
        if (componentAcceptsTheme && (schemeOverriddenByUser || config.pairSchemes || !("theme" in merged))) {
          merged.theme = scheme;
        }
        reactRoot.render(
          <UiProvider container={target} dir={languageDirection(ctx.env.locale)}>
            <Component {...merged} />
          </UiProvider>,
        );
      };

      if (isPaired) {
        const specs: Array<{ variantKey: string; scheme: Scheme; label: string }> = config.pairVariants
          ? [
              {
                variantKey: config.pairVariants[0],
                scheme: currentScheme,
                label: config.pairLabels?.[0] ?? config.pairVariants[0],
              },
              {
                variantKey: config.pairVariants[1],
                scheme: currentScheme,
                label: config.pairLabels?.[1] ?? config.pairVariants[1],
              },
            ]
          : [
              { variantKey: currentVariant, scheme: "dark", label: config.pairLabels?.[0] ?? "Dark" },
              { variantKey: currentVariant, scheme: "light", label: config.pairLabels?.[1] ?? "Light" },
            ];
        const pairGrid = document.createElement("div");
        pairGrid.setAttribute("data-cmux-card-pair", "1");
        stageRoot.remove();
        stageWrap.append(pairGrid);
        const slots = specs.map((spec) => {
          const pane = document.createElement("section");
          pane.setAttribute("data-cmux-card-pane", "1");
          const heading = document.createElement("div");
          heading.setAttribute("data-cmux-card-pane-label", "1");
          heading.textContent = spec.label;
          const body = document.createElement("div");
          body.setAttribute("data-cmux-card-pane-body", "1");
          if (maxWidth) body.style.maxWidth = maxWidth;
          pane.append(heading, body);
          pairGrid.append(pane);
          if (config.pairSchemes) applyScopedPaneTheme(pane, spec.scheme, darkTheme, lightTheme);
          return { pane, body, root: createRoot(body), spec };
        });
        const renderPair = () => {
          for (const slot of slots) {
            const scheme = config.pairSchemes ? slot.spec.scheme : currentScheme;
            const variantKey = config.pairVariants ? slot.spec.variantKey : currentVariant;
            if (config.pairSchemes) applyScopedPaneTheme(slot.pane, scheme, darkTheme, lightTheme);
            mountOne(slot.body, slot.root, variantKey, scheme);
          }
        };
        renderPair();
        variantSelect.addEventListener("change", () => {
          currentVariant = variantSelect.value;
          renderPair();
        });
        themeBtn.addEventListener("click", () => {
          currentScheme = currentScheme === "dark" ? "light" : "dark";
          schemeOverriddenByUser = true;
          syncThemeButton();
          applyThemeForScheme(currentScheme, darkTheme, lightTheme, !config.pairSchemes);
          renderPair();
        });
      } else {
        const reactRoot: Root = createRoot(stageRoot);
        const renderComponentVariant = () => mountOne(stageRoot, reactRoot, currentVariant, currentScheme);

        // If the initial variant specifies its own theme (e.g. `light`) and caller asked for `auto`, align chrome.
        const initialVariantObj = componentEntry.variants[currentVariant] as ComponentVariant<Record<string, unknown>>;
        if (
          !schemeOverriddenByUser &&
          (initialVariantObj.props.theme === "light" || initialVariantObj.props.theme === "dark")
        ) {
          currentScheme = initialVariantObj.props.theme;
          syncThemeButton();
          applyThemeForScheme(currentScheme, darkTheme, lightTheme, !config.pairSchemes);
        }
        renderComponentVariant();

        variantSelect.addEventListener("change", () => {
          currentVariant = variantSelect.value;
          renderComponentVariant();
        });
        themeBtn.addEventListener("click", () => {
          currentScheme = currentScheme === "dark" ? "light" : "dark";
          schemeOverriddenByUser = true;
          syncThemeButton();
          applyThemeForScheme(currentScheme, darkTheme, lightTheme, !config.pairSchemes);
          renderComponentVariant();
        });
      }
    } else if (mountHost) {
      const ctx = buildContext(currentScheme, darkTheme, lightTheme, recordLog);
      await mountHost(entry.variants[currentVariant], ctx);
      applyCardMediaScheme(currentScheme);
      themeBtn.addEventListener("click", () => {
        currentScheme = currentScheme === "dark" ? "light" : "dark";
        schemeOverriddenByUser = true;
        syncThemeButton();
        applyThemeForScheme(currentScheme, darkTheme, lightTheme, !config.pairSchemes);
      });
    } else {
      throw new Error(`No gallery card host wired for ${entry.id} (host: ${entry.host}).`);
    }

    document.documentElement.dataset.galleryCardReady = "1";
    document.documentElement.dataset.galleryEntry = entry.id;
    document.documentElement.dataset.galleryVariant = currentVariant;
  } catch (error) {
    document.documentElement.dataset.galleryCardReady = "error";
    const pre = document.createElement("pre");
    pre.setAttribute("data-cmux-card-error", "1");
    pre.textContent = error instanceof Error ? (error.stack ?? error.message) : String(error);
    app.replaceChildren(pre);
    throw error;
  }
}
