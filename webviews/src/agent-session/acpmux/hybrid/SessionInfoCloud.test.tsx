// Runs On in the Environment list is a row like its neighbors (cmux#56150): the whole row opens the
// menu and the choice is its muted end value, never a ghost pill, which drew WebKit's grey bezel with
// a white border because the agent pane does not load ui.css.
import { expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { renderToStaticMarkup } from "react-dom/server";
import { translate } from "../i18n";
import { EnvironmentSection } from "../session-info/EnvironmentSection";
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

// Leo, 2026-11-29: "the toggle for moving chats from local to autocloud/forced cloud should be near the
// top in session info". With AutoCloud's choices the machine row carries the place; Runs On is not drawn.
function machineRow(
  pin: HybridPin,
  look?: "menu" | "segmented" | "stacked",
  modes: readonly HybridPin[] = ["auto", "local", "cloud"],
) {
  const picks: HybridPin[] = [];
  const html = renderToStaticMarkup(
    <EnvironmentSection
      summary={{ sessionId: "s", hostKind: "local", cwd: "/Users/demo/Projects/atlas" }}
      machineName="Studio Mac"
      cloud={{
        view: { lit: false, pin, at: "local", used: 0, total: 0 },
        setPin: (next) => picks.push(next),
        modes,
      }}
      machinePlaceLook={look}
    />,
  );
  return new JSDOM(html).window.document;
}

test("AutoCloud on: the machine row keeps its name and its end is the place, with no Runs On row", () => {
  const doc = machineRow("auto");
  const row = doc.querySelector<HTMLElement>("[data-machine]");
  expect(row?.querySelector(".acpmux-session-info-row__name")?.textContent).toBe("Studio Mac");
  const place = row?.querySelector('[data-menu="MachinePlace"]');
  expect(place?.textContent).toBe(translate("sessionInfo.place.autoCloud"));
  expect(row?.querySelector("[data-machine-kind]")).toBeNull();
  expect(doc.querySelector('[data-testid="session-info-runs-on"]')).toBeNull();
});

test("the segmented look offers Local, AutoCloud and Cloud in that order, the pick checked", () => {
  const doc = machineRow("cloud", "segmented");
  const radios = [...doc.querySelectorAll('[data-testid="session-info-machine-place"] [role="radio"]')];
  expect(radios.map((radio) => radio.textContent)).toEqual([
    translate("place.local"),
    translate("sessionInfo.place.autoCloud"),
    translate("place.cloud"),
  ]);
  expect(radios.map((radio) => radio.getAttribute("aria-checked"))).toEqual(["false", "false", "true"]);
});

test("the stacked look keeps the kind word on the row and puts the choices on a line under it", () => {
  const doc = machineRow("local", "stacked");
  expect(doc.querySelector("[data-machine] [data-machine-kind]")?.textContent).toBe(translate("place.local"));
  expect(doc.querySelector(".acpmux-machine-place-line [role='radiogroup']")).not.toBeNull();
});

test("AutoCloud off (no modes): the machine row and Runs On are as before", () => {
  const doc = machineRow("local", "menu", []);
  expect(doc.querySelector('[data-menu="MachinePlace"], [data-testid="session-info-machine-place"]')).toBeNull();
  expect(doc.querySelector("[data-machine] [data-machine-kind]")).not.toBeNull();
  expect(doc.querySelector('[data-testid="session-info-runs-on"]')).not.toBeNull();
});
