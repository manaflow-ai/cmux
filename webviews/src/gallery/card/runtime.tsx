// 1:1 in-chat interactive gallery card runtime (scripts/gallery/render-card.ts).
// Boots a single real gallery entry inside cmux's sandboxed RenderCard (`cmux-agent://render/frame`)
// with real WebTheme.bootstrapScript, real Ghostty dark/light themes, real scrollers.ts, live
// variant switching, live dark/light toggling, and a compact preview bar.
import { createRoot, type Root } from "react-dom/client";
import themes from "virtual:cmux-gallery/themes";
import webThemeBootstrap from "virtual:cmux-gallery/web-theme";
import { setLinkDownSaidMs } from "../../agent-session/acpmux/afterDelay";
import { applyAgentTheme } from "../../agent-session/shared/theme";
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
import { VariantCommit } from "./VariantCommit";
import "./card.css";

export type CardBootConfig = {
  initialVariant?: string;
  initialScheme: "auto" | "dark" | "light";
  darkThemeName: string;
  lightThemeName: string;
  width?: string;
  bare: boolean;
};

export type CardHostMount = (variant: unknown, context: StageContext) => Promise<void>;
export type CardPaneStringsLoader = () => Promise<void>;

type Scheme = "dark" | "light";

const originalMediaTexts = new WeakMap<CSSMediaRule, string>();
let activeScheme: Scheme = "dark";
let matchMediaInstalled = false;

const DARK_MEDIA_OVERRIDES = {
  "prefers-color-scheme": "dark",
  "prefers-reduced-motion": "no-preference",
  "prefers-contrast": "no-preference",
} as const;

const LIGHT_MEDIA_OVERRIDES = {
  "prefers-color-scheme": "light",
  "prefers-reduced-motion": "no-preference",
  "prefers-contrast": "no-preference",
} as const;

function mediaOverridesFor(scheme: Scheme) {
  return scheme === "dark" ? DARK_MEDIA_OVERRIDES : LIGHT_MEDIA_OVERRIDES;
}

function rewriteRuleForScheme(rule: CSSRule, scheme: Scheme): void {
  if (rule instanceof CSSMediaRule) {
    const raw = originalMediaTexts.get(rule) ?? rule.media.mediaText;
    if (!originalMediaTexts.has(rule)) originalMediaTexts.set(rule, raw);
    const next = rewriteMediaQuery(raw, mediaOverridesFor(scheme));
    if (rule.media.mediaText !== next) rule.media.mediaText = next;
  }
  if ("cssRules" in rule && (rule as CSSGroupingRule).cssRules) {
    const children = (rule as CSSGroupingRule).cssRules;
    for (let i = 0; i < children.length; i += 1) rewriteRuleForScheme(children[i]!, scheme);
  }
  if (rule instanceof CSSImportRule && rule.styleSheet) rewriteSheetForScheme(rule.styleSheet, scheme);
}

function rewriteSheetForScheme(sheet: CSSStyleSheet, scheme: Scheme): void {
  try {
    const rules = sheet.cssRules;
    for (let i = 0; i < rules.length; i += 1) rewriteRuleForScheme(rules[i]!, scheme);
  } catch {
    // Ignore unreadable cross-origin stylesheets (none in self-contained cards).
  }
}

/** Reversible prefers-color-scheme emulation so toggling Dark/Light updates @media rules live. */
function applyCardMediaScheme(scheme: Scheme): void {
  activeScheme = scheme;
  const sheets = document.styleSheets;
  for (let i = 0; i < sheets.length; i += 1) rewriteSheetForScheme(sheets[i]!, scheme);
  if (!matchMediaInstalled) {
    matchMediaInstalled = true;
    const realMatchMedia = window.matchMedia.bind(window);
    window.matchMedia = (query: string) => {
      const next = rewriteMediaQuery(query, mediaOverridesFor(activeScheme));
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

let cachedThemesByName: Map<string, GhosttyTheme> | undefined;

function getThemesByName(): Map<string, GhosttyTheme> {
  if (!cachedThemesByName) {
    cachedThemesByName = new Map();
    for (let i = 0; i < themes.length; i += 1) {
      const item = themes[i]!;
      cachedThemesByName.set(item.name, item);
    }
  }
  return cachedThemesByName;
}

function findTheme(name: string, fallback: string): GhosttyTheme {
  const byName = getThemesByName();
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

function applyThemeForScheme(scheme: Scheme, darkTheme: GhosttyTheme, lightTheme: GhosttyTheme): StageContext {
  const context = buildContext(scheme, darkTheme, lightTheme, () => undefined);
  applyCardMediaScheme(scheme);
  document.documentElement.dataset.cmuxCardScheme = scheme;
  document.documentElement.style.colorScheme = scheme;
  const cmuxTheme = (window as unknown as { cmuxTheme?: { apply(payload: unknown): void } }).cmuxTheme;
  cmuxTheme?.apply(webThemePayload(context.tokens, deriveAppTheme(context.theme, "neutral"), false, {}));
  applyAgentTheme(context.agentTheme as never);
  const bridge = (window as unknown as { cmuxAcpmuxBridge?: { applyTheme(t: unknown): void } }).cmuxAcpmuxBridge;
  bridge?.applyTheme(context.agentTheme);
  return context;
}

function markVariantReady(entry: string, variant: string): void {
  const dataset = document.documentElement.dataset;
  dataset.galleryEntry = entry;
  dataset.galleryVariant = variant;
  dataset.galleryCardReady = "1";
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
    if (variantNames.length === 0) throw new Error(`Gallery entry ${entry.id} defines no variants.`);
    if (config.initialVariant !== undefined && !Object.hasOwn(entry.variants, config.initialVariant)) {
      throw new Error(
        `Gallery entry ${entry.id} has no variant ${JSON.stringify(config.initialVariant)}. Choose: ${variantNames.join(", ")}.`,
      );
    }
    let currentVariant = config.initialVariant ?? variantNames[0]!;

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

    if (!config.bare) {
      const bar = document.createElement("header");
      bar.setAttribute("data-cmux-card-bar", "1");
      const left = document.createElement("div");
      left.setAttribute("data-cmux-card-bar-left", "1");
      const badge = document.createElement("span");
      badge.setAttribute("data-cmux-card-badge", "1");
      badge.textContent = "1:1 live";
      const title = document.createElement("span");
      title.setAttribute("data-cmux-card-title", "1");
      title.textContent = entry.title;
      title.title = `${entry.id} (${entry.host})`;
      left.append(badge, title);

      const right = document.createElement("div");
      right.setAttribute("data-cmux-card-bar-right", "1");
      right.append(logEl);
      if (entry.host === "component" && variantNames.length > 1) right.append(variantSelect);
      right.append(themeBtn);
      bar.append(left, right);
      app.append(bar);
    }
    app.append(stageWrap);

    applyThemeForScheme(currentScheme, darkTheme, lightTheme);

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
      // Re-apply media scheme after stylesheets arrive so newly inserted @media rules match.
      applyCardMediaScheme(currentScheme);

      const reactRoot: Root = createRoot(stageRoot);
      let componentAcceptsTheme = false;
      for (const key in componentEntry.variants) {
        if (!Object.hasOwn(componentEntry.variants, key)) continue;
        const props = (componentEntry.variants[key] as ComponentVariant<Record<string, unknown>>).props;
        if (props?.theme === "dark" || props?.theme === "light") {
          componentAcceptsTheme = true;
          break;
        }
      }
      const renderComponentVariant = () => {
        const variant = componentEntry.variants[currentVariant] as ComponentVariant<Record<string, unknown>>;
        installChipHost(variant.chipHost);
        if (variant.experiments) {
          globalThis.cmuxExperiments = { ...globalThis.cmuxExperiments, ...variant.experiments };
        }
        const ctx = buildContext(currentScheme, darkTheme, lightTheme, recordLog);
        const merged = {
          ...(applyOptions(componentEntry.options, ctx.options, variant.props) as Record<string, unknown>),
        };
        // Forward active scheme when the component declares a `theme` prop across its variants.
        if (componentAcceptsTheme && (schemeOverriddenByUser || !("theme" in merged))) {
          merged.theme = currentScheme;
        }
        reactRoot.render(
          <VariantCommit entry={entry.id} variant={currentVariant} onCommit={markVariantReady}>
            <UiProvider container={stageRoot} dir={languageDirection(ctx.env.locale)}>
              <Component key={currentVariant} {...merged} />
            </UiProvider>
          </VariantCommit>,
        );
      };

      // If the initial variant specifies its own theme (e.g. `light`) and caller asked for `auto`, align chrome.
      const initialVariantObj = componentEntry.variants[currentVariant] as ComponentVariant<Record<string, unknown>>;
      if (
        !schemeOverriddenByUser &&
        (initialVariantObj.props.theme === "light" || initialVariantObj.props.theme === "dark")
      ) {
        currentScheme = initialVariantObj.props.theme;
        syncThemeButton();
        applyThemeForScheme(currentScheme, darkTheme, lightTheme);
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
        applyThemeForScheme(currentScheme, darkTheme, lightTheme);
        renderComponentVariant();
      });
    } else if (mountHost) {
      const ctx = buildContext(currentScheme, darkTheme, lightTheme, recordLog);
      await mountHost(entry.variants[currentVariant], ctx);
      applyCardMediaScheme(currentScheme);
      markVariantReady(entry.id, currentVariant);
      themeBtn.addEventListener("click", () => {
        currentScheme = currentScheme === "dark" ? "light" : "dark";
        schemeOverriddenByUser = true;
        syncThemeButton();
        applyThemeForScheme(currentScheme, darkTheme, lightTheme);
      });
    } else {
      throw new Error(`No gallery card host wired for ${entry.id} (host: ${entry.host}).`);
    }
  } catch (error) {
    document.documentElement.dataset.galleryCardReady = "error";
    const pre = document.createElement("pre");
    pre.setAttribute("data-cmux-card-error", "1");
    pre.textContent = error instanceof Error ? (error.stack ?? error.message) : String(error);
    app.replaceChildren(pre);
    throw error;
  }
}
