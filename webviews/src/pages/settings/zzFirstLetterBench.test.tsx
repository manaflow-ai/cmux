// Measurement only (never lands): CPU of buildSidebarSearch per query length, JSC (bun).
import { afterAll, test } from "bun:test";
import { installDom } from "./testDom";
const restore = installDom();
afterAll(() => restore());
const { renderPage } = await import("./testing");
const { buildSidebarSearch } = await import("./components/SidebarSearchResults");
const { filterRows } = await import("./search");
const { valueOf } = await import("./store");

test("bench", async () => {
  const page = await renderPage({ path: "/settings/general" });
  const state = page.store.getSnapshot();
  const queries = ["f", "fo", "fon", "font", "t", "th", "theme", "c", "cu", "cursor", "n", "no", "notification", "s", "sh", "shortcut", "sc", "scroll"];
  // warm every cache once
  for (const q of queries) buildSidebarSearch(q, { ...state });
  const out: string[] = [];
  for (const q of queries) {
    const n = 200;
    let t0 = performance.now();
    for (let i = 0; i < n; i++) buildSidebarSearch(q, { ...state });
    const sidebar = (performance.now() - t0) / n;
    t0 = performance.now();
    let rows = 0;
    for (let i = 0; i < n; i++) {
      const g = filterRows({ query: q, valueOf: (k) => valueOf(state, k), scope: "user", revision: state.revision });
      rows = g.reduce((a, x) => a + x.rows.length, 0);
    }
    const filter = (performance.now() - t0) / n;
    out.push(`${q.padEnd(13)} sidebar ${sidebar.toFixed(3)} ms  filterRows ${filter.toFixed(3)} ms  rows ${rows}`);
  }
  console.log("BENCH\n" + out.join("\n"));
  page.unmount();
});
