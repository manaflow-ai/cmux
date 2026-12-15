// l10n-allow-file: bench output labels, not shipped UI.
// The scroll-up duress run (test/support/scrollUpDuress.ts) as a bench, for perf-trend: bench/web-ui-suite.ts lists
// it, and its PERF_ROW lines (reversal count, largest drift, frame interval) become webui.transcript_scroll_up_duress.*
// rows in the perf cron. The same run gates CI in test/transcript-scroll-up-duress.test.ts.
//   ENGINES=webkit,chromium DURESS_TURNS=1200 bun bench/transcript-scroll-up-duress.bench.ts
/// <reference types="bun" />
import { chromium, webkit } from "./browsers";
import { runDuress } from "../test/support/scrollUpDuress";

const ENGINES = (process.env.ENGINES ?? "webkit,chromium").split(",").filter(Boolean);
let failed = false;
for (const name of ENGINES) {
  const result = await runDuress(name === "webkit" ? webkit : chromium, name);
  if (result.jumps.length) failed = true;
}
process.exit(failed ? 1 : 0);
