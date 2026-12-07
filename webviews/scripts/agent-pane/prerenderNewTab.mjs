// Build-time prerendered minimal New Tab HTML and inline critical CSS (CMUX-2279).
// Used by `scripts/cmux-next/build-agent-pane-web.sh` so cold New Tab loads paint an interactive
// composer matching hydrated `NewTabScreen` geometry immediately on HTML parse, before deferred
// `pane.js` finishes downloading/parsing/mounting React.
//
// Zero inline <script> — strictly compliant with `webviews/test/fixtures/agent-page-csp.txt`
// (`script-src 'self' 'wasm-unsafe-eval'; style-src 'self' 'unsafe-inline'`).
import path from "node:path";
import { fileURLToPath } from "node:url";

/**
 * Compact inline critical CSS (~1.7 KB) matching `.nt-screen[data-minimal]` / `.nt-composer` /
 * `.nt-box` / `.nt-input[data-split]` / `.nt-field` / footer geometry from `newtab/screen.css`
 * with `color-scheme: light dark` and `light-dark(...)` + `--cmux-*` fallbacks so neither light
 * nor dark mode flashes before `pane.js` or `AgentPageEvent.theme`.
 */
export function criticalNewTabCss() {
  return [
    ":root{color-scheme:light dark}",
    "#nt-boot[hidden]{display:none!important}",
    "html[data-nt-boot-active] #root{visibility:hidden;pointer-events:none}",
    "#nt-boot{--d:var(--nt-density,1);container-type:inline-size;position:fixed;inset:0;z-index:2147482000;box-sizing:border-box;height:100%;overflow:hidden;display:flex;flex-direction:column;align-items:center;gap:var(--ds-space-3,12px);padding:max(32px,calc(50vh - 150px)) max(var(--cv-edge,16px),calc((100% - var(--cmux-composer-column,calc(var(--cv-column,720px)*var(--cmux-composer-zoom,1))))/2)) 0;background:transparent;color:var(--cmux-text,light-dark(#1a1a1a,#ececec));font-family:var(--font-ui,-apple-system,system-ui,sans-serif);-webkit-font-smoothing:antialiased}",
    ":where(#nt-boot>*){width:100%;min-width:0}",
    "#nt-boot>.nt-composer-room{flex:none;height:calc(var(--text-heading--line-height,26px) + 6px)}",
    "#nt-boot>.nt-composer{display:flex;flex-direction:column;gap:calc(6px*var(--d));width:calc(100cqw/var(--cmux-composer-zoom,1));zoom:var(--cmux-composer-zoom,1)}",
    "#nt-boot .nt-above{height:var(--acpmux-strip-height,26px)}",
    "#nt-boot .nt-box{flex:none;display:flex;flex-direction:column;box-sizing:border-box;border-radius:calc(22px*var(--d));background:var(--cmux-composer-fill,light-dark(#fafafa,#1f1f1f));box-shadow:var(--cmux-composer-shadow,0 1px 2px rgb(0 0 0/7%))}",
    "#nt-boot .nt-input{display:grid;grid-template:auto var(--uc-bar-h,42px)/max-content minmax(0,1fr) max-content;grid-template-areas:'f f f' 'p c k';column-gap:4px}",
    "#nt-boot .nt-field-slot{grid-area:f;display:flex;padding:0 calc(18px*var(--d))}",
    "#nt-boot-input{flex:1;width:100%;min-width:0;box-sizing:border-box;field-sizing:content;margin:0;border:0;outline:0;resize:none;background:transparent;padding:calc(15px*var(--d)) 0 calc(8px*var(--d));min-height:calc(21px + 23px*var(--d));max-height:40vh;overflow-y:auto;font:inherit;font-size:calc(var(--text-content,14px)*14.5/14);line-height:calc(var(--text-content,14px)*1.5);letter-spacing:-.006em;color:inherit;caret-color:var(--cmux-caret,currentColor);user-select:text}",
    "#nt-boot-input::placeholder{color:var(--cmux-text-tertiary,color-mix(in srgb,currentColor 45%,transparent));opacity:1}",
    "#nt-boot .nt-foot{grid-area:c;min-height:34px;height:var(--acpmux-composer-control,28px);margin-top:4px}",
  ].join("");
}

/**
 * Static prerendered `<section id="nt-boot">` placed before `<main id="root"></main>`.
 * Starts `hidden` so chat tabs pay zero layout/paint cost; `nt-boot.js` unhides and focuses it
 * synchronously on minimal New Tab pages.
 */
export function prerenderNewTabHtml() {
  return (
    '<section id="nt-boot" class="nt-screen" data-minimal hidden>' +
    '<div class="nt-composer-room" aria-hidden="true"></div>' +
    '<div class="nt-composer">' +
    '<div class="nt-above" aria-hidden="true"><div class="acpmux-composer-strip"></div></div>' +
    '<div class="ui-glass ui-glass-floats nt-composer-surface nt-box">' +
    '<div class="nt-input" data-split>' +
    '<div class="nt-field-slot">' +
    '<textarea id="nt-boot-input" class="nt-field" rows="1" autocapitalize="off" autocorrect="off" spellcheck="false" autocomplete="off"></textarea>' +
    "</div>" +
    '<div class="nt-foot" aria-hidden="true"></div>' +
    "</div>" +
    "</div>" +
    "</div>" +
    "</section>"
  );
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const mode = process.argv[2];
  if (mode === "--css") {
    process.stdout.write(criticalNewTabCss());
  } else if (mode === "--html") {
    process.stdout.write(prerenderNewTabHtml());
  } else {
    process.stderr.write("usage: prerenderNewTab.mjs (--css | --html)\n");
    process.exit(2);
  }
}
