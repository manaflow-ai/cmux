// Build-time prerendered minimal New Tab HTML and inline critical CSS (CMUX-2279).
// Used by `scripts/cmux-next/build-agent-pane-web.sh` so cold New Tab loads paint an interactive,
// themed composer matching hydrated `NewTabScreen` geometry immediately on HTML parse, before
// deferred `pane.js` finishes downloading/parsing/mounting React.
//
// Zero inline <script> — strictly compliant with `webviews/test/fixtures/agent-page-csp.txt`
// (`script-src 'self' 'wasm-unsafe-eval'; style-src 'self' 'unsafe-inline'`).
import path from "node:path";
import { fileURLToPath } from "node:url";

/**
 * Compact inline critical CSS (< 2.3 KB) matching `.nt-screen[data-minimal]` / `.nt-composer` /
 * `.nt-box` / `.nt-input[data-split]` / `.nt-field` / footer geometry from `newtab/screen.css`.
 * Visual fallback rules use zero-specificity `:where(...)` and derive from `WebTheme`'s
 * document-start `--cmux-surface-solid` / `--cmux-text` / `data-cmux-see-through` tokens so they
 * never override `pane.css` (`.ui-glass`, `.nt-composer-surface`, `.nt-box`) with an unthemed
 * fallback once `pane.css` loads.
 */
export function criticalNewTabCss() {
  return [
    ":root{color-scheme:light dark}",
    "#nt-boot[hidden]{display:none!important}",
    "html[data-nt-boot-active] #root{visibility:hidden;pointer-events:none}",
    "#nt-boot{position:fixed;inset:0;z-index:2147482000;overflow:hidden;container-type:inline-size}",
    ":where(#nt-boot){--d:var(--nt-density,1);box-sizing:border-box;display:flex;flex-direction:column;align-items:center;gap:12px;padding:max(32px,calc(50vh - 150px)) var(--nt-screen-inset,max(16px,calc((100% - var(--cmux-composer-column,720px)*var(--cmux-composer-zoom,1))/2))) 0;color:var(--cmux-text,light-dark(#1a1a1a,#eee));font-family:var(--font-ui,system-ui)}",
    ":where(#nt-boot>*){width:100%;min-width:0}",
    ":where(#nt-boot>.nt-composer-room){flex:none;height:calc(var(--text-heading--line-height,26px) + 6px)}",
    ":where(#nt-boot>.nt-composer){width:calc(100cqw/var(--cmux-composer-zoom,1));margin-inline:auto;display:flex;flex-direction:column;gap:calc(6px*var(--d));zoom:var(--cmux-composer-zoom,1)}",
    ":where(#nt-boot .nt-above){min-height:var(--uc-chip-h,26px)}",
    ":where(#nt-boot .nt-box){--b:var(--cmux-surface-solid,light-dark(#fafafa,#1f1f1f));display:flex;flex-direction:column;border-radius:calc(22px*var(--d));background:var(--acpmux-composer-surface,light-dark(color-mix(in srgb,var(--b) 42%,#fff),color-mix(in srgb,currentColor 4.5%,var(--b))))}",
    ":where([data-cmux-see-through] #nt-boot .nt-box){background:var(--glass-tint,color-mix(in srgb,var(--b) 68%,#0000));backdrop-filter:var(--glass-backdrop,blur(20px))}",
    ":where(#nt-boot .nt-input){display:grid;grid:'a a a' auto 'b c d' var(--uc-bar-h,42px)/max-content minmax(0,1fr) max-content;column-gap:4px}",
    ":where(#nt-boot .nt-field-slot){grid-area:a;display:flex;padding:0 calc(18px*var(--d))}",
    ":where(#nt-boot-input){--t:var(--text-content,14px);flex:1;min-width:0;border:0;outline:0;resize:none;background:0 0;padding:calc(15px*var(--d)) 0 calc(8px*var(--d));min-height:calc(21px + 23px*var(--d));max-height:40vh;font:inherit;font-size:calc(var(--t)*14.5/14);line-height:calc(var(--t)*1.5);color:inherit}",
    ":where(#nt-boot-input)::placeholder{color:var(--cmux-text-tertiary,color-mix(in srgb,currentColor 45%,#0000))}",
    ":where(#nt-boot .nt-foot){grid-area:c;display:flex;align-items:center;height:var(--acpmux-composer-control,28px);margin-top:4px}",
    "#nt-boot[data-bare] .nt-box{opacity:0}",
  ].join("");
}

/**
 * Static prerendered `<section id="nt-boot">` placed before `<main id="root"></main>`.
 * Starts `hidden` so chat tabs pay zero layout/paint cost; `nt-boot.js` unhides, populates
 * already-known chrome (placeholder, folder/machine, model/agent, +, Send), and focuses it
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
