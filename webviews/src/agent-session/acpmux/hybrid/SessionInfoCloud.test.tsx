// Runs On in the Environment list is a row like its neighbors (cmux#56150): the whole row opens the
// menu and the choice is its muted end value, never a ghost pill, which drew WebKit's grey bezel with
// a white border because the agent pane does not load ui.css.
import { expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { renderToStaticMarkup } from "react-dom/server";
import { translate } from "../i18n";
import { SessionInfoCloudRows } from "./SessionInfoCloud";
import type { HybridPin } from "./hybridModel";

function runsOn(pin: HybridPin): HTMLElement {
  const html = renderToStaticMarkup(
    <ul>
      <SessionInfoCloudRows
        control={{ view: { lit: false, pin, at: "local", used: 0, total: 0 }, setPin: () => undefined }}
      />
    </ul>,
  );
  const host = new JSDOM(html).window.document;
  const row = host.querySelector<HTMLElement>('[data-testid="session-info-runs-on"]');
  if (!row) throw new Error("no Runs On row");
  return row;
}

for (const [pin, key] of [
  ["local", "hybrid.pin.local"],
  ["cloud", "hybrid.pin.cloud"],
  ["auto", "composer.auto"],
] as const) {
  test(`Runs On (${pin}) is a whole-row menu trigger with its choice as the row's end value`, () => {
    const row = runsOn(pin);
    const trigger = row.querySelector("button");
    expect(trigger?.classList.contains("acpmux-session-info-row")).toBe(true);
    expect(trigger?.classList.contains("acpmux-session-info-row--button")).toBe(true);
    expect(trigger?.getAttribute("data-menu")).toBe("RunsOn");
    expect(row.querySelectorAll("button")).toHaveLength(1);
    expect(row.querySelector(".ui-ghost")).toBeNull();
    expect(trigger?.querySelector(".acpmux-session-info-row__name")?.textContent).toBe(translate("hybrid.pin"));
    expect(trigger?.querySelector(".acpmux-session-info-row__end")?.textContent).toBe(translate(key));
  });
}

// The subscription gate (Leo, 2026-11-29: "these features can only be enabled if you have a subscription with us"):
// signed out or no plan, Runs On keeps Local open and AutoCloud and Cloud disabled, Keep Running is not drawn, and
// one line names why with its action.
function gated(why: "signed-out" | "no-plan", gateLook?: "row" | "note" | "menu"): Document {
  const html = renderToStaticMarkup(
    <ul>
      <SessionInfoCloudRows
        gateLook={gateLook}
        control={{
          view: { lit: false, pin: "local", at: "local", used: 0, total: 3 },
          setLit: () => undefined,
          setPin: () => undefined,
          gate: { why },
        }}
      />
    </ul>,
  );
  return new JSDOM(html).window.document;
}

for (const [why, line, action] of [
  ["no-plan", "hybrid.gate.no-plan", "computer.action.upgrade"],
  ["signed-out", "hybrid.gate.signed-out", "harnesses.signIn"],
] as const) {
  test(`a ${why} gate draws one upsell row with its action and no Keep Running`, () => {
    const host = gated(why);
    const row = host.querySelector<HTMLElement>('[data-testid="session-info-gate"]');
    expect(row?.getAttribute("data-why")).toBe(why);
    expect(row?.querySelectorAll("button")).toHaveLength(1);
    expect(row?.querySelector(".acpmux-hybrid-gate__line")?.textContent).toBe(translate(line));
    expect(row?.querySelector(".acpmux-hybrid-gate__action")?.textContent).toBe(translate(action));
    expect(host.querySelector('[data-testid="session-info-keep-running"]')).toBeNull();
    expect(host.querySelector('[data-testid="session-info-runs-on"]')).not.toBeNull();
  });
}

test("the note look is one line with no action word; the menu look draws nothing outside Runs On", () => {
  const note = gated("no-plan", "note").querySelector('[data-testid="session-info-gate"]');
  expect(note?.querySelector(".acpmux-hybrid-gate__action")).toBeNull();
  expect(note?.textContent).toBe(translate("hybrid.gate.no-plan"));
  expect(gated("no-plan", "menu").querySelector('[data-testid="session-info-gate"]')).toBeNull();
});

test("no gate draws no upsell", () => {
  const html = renderToStaticMarkup(
    <ul>
      <SessionInfoCloudRows
        control={{ view: { lit: false, pin: "auto", at: "local", used: 0, total: 3 }, setPin: () => undefined }}
      />
    </ul>,
  );
  expect(new JSDOM(html).window.document.querySelector('[data-testid="session-info-gate"]')).toBeNull();
});
