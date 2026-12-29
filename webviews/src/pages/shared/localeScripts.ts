// The per-locale string scripts a page whose shipped build splits its table (split-strings.mjs:
// `locales/<code>.js` beside index.html, the Settings page and the agent pane) loads after its
// <head>: one loader for the agent pane's recovery (acpmux/i18n.ts `recoverStrings`) and for a
// live language switch (appLanguage.ts).
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";

/** The `locales/en.js` and `pane-locales/en.js` script tags the head loads, as written there
 *  (`locales/en.js`, `pane-locales/en.js`, or a page's own prefix such as `/g/locales/en.js`). */
const ENGLISH_SCRIPT = /(^|\/)(?:pane-)?locales\/en\.js(\?.*)?$/;
const LOCALE_EN_SUFFIX = /en\.js(\?.*)?$/;
/** An Apple localization code, the only text that goes into a script path. */
export const LANGUAGE_CODE = /^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})*$/;
/** Retry delays after a failed load; the third failure gives up. */
const RETRY_MS = [250, 1000];

/** The source of every English strings script in `doc`'s head, in document order. */
export function englishScriptSources(doc: Document): string[] {
  const scripts = doc.querySelectorAll<HTMLScriptElement>("script[src]");
  const sources: string[] = [];
  for (let i = 0; i < scripts.length; i += 1) {
    const src = scripts[i]!.getAttribute("src") ?? "";
    if (ENGLISH_SCRIPT.test(src)) sources.push(src);
  }
  return sources;
}

/** The script beside `english` (`locales/en.js`) that holds `language`'s table. */
export function localeScriptSource(english: string, language: string): string {
  return english.replace(LOCALE_EN_SUFFIX, `${language}.js$1`);
}

/** Whether `doc` already has a script tag for `src` (the head loader's, or an earlier load). */
export function hasScript(doc: Document, src: string): boolean {
  const scripts = doc.querySelectorAll<HTMLScriptElement>("script[src]");
  for (let i = 0; i < scripts.length; i += 1) {
    if (scripts[i]!.getAttribute("src") === src) return true;
  }
  return false;
}

function scheduleRetry(doc: Document, delay: number, run: () => void): void {
  const view = doc.defaultView ?? globalThis;
  const nowAt = Date.now();
  const dueAt = nowAt + delay;
  let timer: ReturnType<typeof setTimeout> | undefined;
  let fired = false;

  const fire = () => {
    if (fired) return;
    fired = true;
    stopVisibility();
    if (timer !== undefined) {
      view.clearTimeout(timer);
      timer = undefined;
    }
    run();
  };

  const arm = (waitMs: number) => {
    if (fired || timer !== undefined) return;
    // timeout: retry failed locale strings script load while document is visible
    timer = view.setTimeout(() => {
      timer = undefined;
      if (fired || isPageHidden(doc)) return;
      const remaining = dueAt - Date.now();
      if (remaining > 0) {
        arm(remaining);
        return;
      }
      fire();
    }, waitMs);
  };

  const stopVisibility = onPageVisibilityChange((hidden) => {
    if (fired) return;
    if (hidden) {
      if (timer !== undefined) {
        view.clearTimeout(timer);
        timer = undefined;
      }
      return;
    }
    const remaining = dueAt - Date.now();
    if (remaining > 0) arm(remaining);
    else fire();
  }, doc);

  if (!isPageHidden(doc)) arm(delay);
}

/** Appends a script for `src`, retrying a failed load twice; `done(ok)` runs once, when it loaded
 *  or after the last failure. Retry timers hibernate while `doc` is hidden. */
export function loadScript(doc: Document, src: string, done: (ok: boolean) => void): void {
  const load = (attempt: number) => {
    const script = doc.createElement("script");
    script.src = src;
    script.addEventListener("load", () => done(true), { once: true });
    script.addEventListener(
      "error",
      () => {
        script.remove();
        const delay = RETRY_MS[attempt];
        if (delay === undefined) {
          done(false);
          return;
        }
        scheduleRetry(doc, delay, () => load(attempt + 1));
      },
      { once: true },
    );
    doc.head.appendChild(script);
  };
  load(0);
}
