// The Non-ZDR "more usage" composer hint was removed: `includedZdrHintTimes` always returns undefined and the
// composer never renders an IncludedZdrHint or "See how" trigger.
import { afterEach, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../test/support/domTeardown";
import { includedZdrHint, includedZdrHintTimes, useIncludedZdrHintClosed } from "./includedZdrHintModel";
import type { InferenceTiers } from "./inferenceConsent";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
const KEYS = ["window", "document", "navigator", "Node", "HTMLElement", "Element", "localStorage"];

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of [...KEYS, "IS_REACT_ACT_ENVIRONMENT"]) if (!saved.has(key)) saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    localStorage: dom.window.localStorage,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return dom.window.document.getElementById("root")!;
}

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
  root = undefined;
  includedZdrHint.reset();
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

type Retention = NonNullable<InferenceTiers["retention"]>;
const tiers = (over: Partial<InferenceTiers> = {}, retention: Partial<Retention> = {}): InferenceTiers =>
  ({
    state: "included",
    tier: "zdr",
    offer: [
      {
        id: "included:one",
        agent: "claude",
        model: "included-1",
        name: "Included 1",
        provider: "P",
        tier: "zdr",
        rank: 0,
      },
      {
        id: "included:two",
        agent: "claude",
        model: "included-2",
        name: "Included 2",
        provider: "P",
        tier: "zdr",
        rank: 1,
      },
    ],
    retention: {
      available: true,
      active: false,
      providers: ["P"],
      models: [{ id: "included-1", name: "Included 1" }],
      retained_multiplier: 3,
      team_required: false,
      team_enabled: false,
      can_manage_team: false,
      ...retention,
    },
    ...over,
  }) as InferenceTiers;
const shown = { cloud: true, tiers: tiers(), model: "claude/included-1", dismissed: false };

test("includedZdrHintTimes always returns undefined even when a backend reports a multiplier", () => {
  expect(includedZdrHintTimes(shown)).toBeUndefined();
  expect(includedZdrHintTimes({ ...shown, tiers: tiers({}, { retained_multiplier: 5 }) })).toBeUndefined();
  expect(includedZdrHintTimes({ ...shown, tiers: tiers({}, { retained_multiplier: 1.5 }) })).toBeUndefined();
  expect(includedZdrHintTimes({ ...shown, model: "claude/included-2" })).toBeUndefined();
  expect(includedZdrHintTimes({ ...shown, cloud: false })).toBeUndefined();
  expect(includedZdrHintTimes({ ...shown, dismissed: true })).toBeUndefined();
  expect(includedZdrHintTimes({ ...shown, tiers: undefined })).toBeUndefined();
});

test("App and PaneComposer never wire or render the Non-ZDR more-usage composer hint", () => {
  const app = readFileSync(new URL("./App.tsx", import.meta.url), "utf8");
  const composer = readFileSync(new URL("./pane/PaneComposer.tsx", import.meta.url), "utf8");
  expect(app).not.toContain("includedZdrTimes");
  expect(app).not.toContain("includedZdrHintModel");
  expect(composer).not.toContain("IncludedZdrHint");
  expect(composer).not.toContain("included-zdr-hint");
  expect(composer).not.toContain("includedZdrTimes");
});

test("includedZdrHint storage state stays clean for existing installs", async () => {
  const container = installDom();
  function Probe() {
    const closed = useIncludedZdrHintClosed();
    return <span data-testid="state">{closed ? "closed" : "open"}</span>;
  }
  root = createRoot(container);
  await act(async () => root!.render(<Probe />));
  expect(container.querySelector('[data-testid="state"]')?.textContent).toBe("open");
  await act(async () => includedZdrHint.close());
  expect(container.querySelector('[data-testid="state"]')?.textContent).toBe("closed");
  expect(dom!.window.localStorage.getItem("cmux.cloudIncluded.zdrHint.closed")).toBe("1");
});
