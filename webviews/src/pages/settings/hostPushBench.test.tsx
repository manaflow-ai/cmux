// Bench: host pushes that change only `machines`, delivered as the app delivers them (the bridge
// JSON-parses every event, so every section arrives as a fresh object). Prints wall time per push
// and how many elements re-rendered per push. Skipped unless HOST_PUSH_BENCH=1:
//   HOST_PUSH_BENCH=1 bun test src/pages/settings/hostPushBench.test.tsx
import { act } from "react";
import { afterAll, expect, test } from "bun:test";
import { installDom } from "./testDom";

const restore = installDom();
afterAll(() => restore());
const { renderPage, settle } = await import("./testing");

const propsOf = (el: Element) => {
  const key = Object.keys(el).find((name) => name.startsWith("__reactProps$"));
  return key ? (el as unknown as Record<string, unknown>)[key] : undefined;
};

const PATHS = [
  "/settings/appearance",
  "/settings/general",
  "/settings/models",
  "/settings/updates",
  "/settings/devices",
  "/settings/accounts",
];
const PUSHES = 30;

test.skipIf(!process.env.HOST_PUSH_BENCH)(
  "host push wall time and re-renders per section",
  async () => {
    for (const path of PATHS) {
      const page = await renderPage({ path });
      await settle();
      const base = page.provider.host;
      const machines = base.machines;
      const times: number[] = [];
      let rerendered = 0;
      let elements = 0;
      for (let index = 0; index < PUSHES; index += 1) {
        const els = Array.from(page.container.querySelectorAll("*"));
        elements = els.length;
        const before = els.map((el) => propsOf(el));
        const next = JSON.parse(JSON.stringify({ ...base, machines: index % 2 === 0 ? [] : machines }));
        const t0 = performance.now();
        await act(async () => page.provider.setHost(next));
        await settle();
        times.push(performance.now() - t0);
        els.forEach((el, n) => {
          if (before[n] !== undefined && el.isConnected && propsOf(el) !== before[n]) rerendered += 1;
        });
      }
      times.sort((a, b) => a - b);
      const at = (q: number) => times[Math.min(times.length - 1, Math.floor(q * times.length))]!.toFixed(2);
      const mean = (times.reduce((a, b) => a + b, 0) / times.length).toFixed(2);
      console.log(
        `HOSTPUSH ${path} elements=${elements} p50=${at(0.5)}ms p90=${at(0.9)}ms mean=${mean}ms rerendered/push=${(rerendered / PUSHES).toFixed(0)}`,
      );
      page.unmount();
    }
    expect(true).toBe(true);
  },
  600_000,
);
