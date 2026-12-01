// Runs On in the Environment list is a row like its neighbors (cmux#56150): the whole row opens the
// menu and the choice is its muted end value, never a ghost pill, which drew WebKit's grey bezel with
// a white border because the agent pane does not load ui.css.
import { expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { renderToStaticMarkup } from "react-dom/server";
import { translate } from "../i18n";
import { EnvironmentSection } from "../session-info/EnvironmentSection";
import { MOVES } from "../place/fixtures";
import { machinePlaceOpen } from "./machinePlace";
import { keepOfThreshold, thresholdOfKeep } from "./autoCloudThresholdModel";
import { SessionInfoCloudRows, type SessionInfoCloudControl } from "./SessionInfoCloud";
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

// Leo, 2026-12-01: "this is not an experiment. dont do off by default"; "cuz this area could also have the move to
// cloud/local we just have to make sure we have the state".
function machineArea(extra: Partial<SessionInfoCloudControl>, remote = true) {
  const html = renderToStaticMarkup(
    <EnvironmentSection
      summary={{ sessionId: "s", hostKind: "local", cwd: "/Users/demo/Projects/atlas" }}
      machineName="Studio Mac"
      cloud={{
        view: { lit: false, pin: "local", at: "local", used: 0, total: 0 },
        setPin: () => undefined,
        modes: ["local", "cloud", "auto"],
        ...extra,
      }}
      {...(remote ? { remoteControl: { on: false, set: () => undefined } } : {})}
    />,
  );
  return new JSDOM(html).window.document;
}

test("no plan: the choices still show, Local stays open, and one line under the row says what they need with Subscribe", () => {
  const doc = machineArea({ blocked: { why: "no-plan" } });
  expect(doc.querySelector('[data-menu="MachinePlace"]')).not.toBeNull();
  const gate = doc.querySelector<HTMLElement>(".acpmux-machine-place-gate");
  expect(gate?.dataset.gate).toBe("no-plan");
  expect(gate?.textContent).toContain(translate("hybrid.gate.no-plan"));
  expect(gate?.querySelector("button")?.textContent).toBe(translate("cloudStart.plans.subscribe"));
  expect(machinePlaceOpen("local", { why: "no-plan" })).toBe(true);
  expect(machinePlaceOpen("cloud", { why: "no-plan" })).toBe(false);
  expect(machinePlaceOpen("auto", { why: "signed-out" })).toBe(false);
  expect(machinePlaceOpen("cloud", undefined)).toBe(true);
});

test("signed out: the line offers Sign In", () => {
  const gate = machineArea({ blocked: { why: "signed-out" } }).querySelector(".acpmux-machine-place-gate");
  expect(gate?.querySelector("button")?.textContent).toBe(translate("hybrid.blocked.signed-out"));
});

test("a failed move shows the plain failure, where the chat still runs, and Retry under the machine row", () => {
  const doc = machineArea({ move: MOVES.failed, retry: () => undefined, cancel: () => undefined });
  const move = doc.querySelector<HTMLElement>(".acpmux-machine-place-move");
  expect(move?.dataset.move).toBe("failed");
  expect(move?.textContent).toContain(translate("place.move.failed"));
  expect(move?.querySelector('[data-testid="move-retry"]')).not.toBeNull();
});

test("a move under way shows its step and Cancel", () => {
  const move = machineArea({ move: MOVES.moving }).querySelector<HTMLElement>(".acpmux-machine-place-move");
  expect(move?.dataset.move).toBe("moving");
  expect(move?.querySelector('[data-testid="move-cancel"]')).not.toBeNull();
});

test("the machine row's choices alone keep Remote Control's row until the threshold replaces it", () => {
  const doc = machineArea({});
  expect(doc.body.textContent).toContain(translate("sessionInfo.environment.remoteControl"));
});

test("AutoCloud's threshold is the reserve setting seen from the other side, on its four stops", () => {
  expect(thresholdOfKeep(0.25)).toBe(0.75);
  expect(thresholdOfKeep(0)).toBe(1);
  expect(keepOfThreshold(0.5)).toBe(0.5);
  expect(keepOfThreshold(0.75)).toBe(0.25);
  // Off a stop, the kept share snaps down as the Rust setting does: more room for agents, never less.
  expect(thresholdOfKeep(0.6)).toBe(0.5);
  const html = renderToStaticMarkup(
    <EnvironmentSection
      summary={{ sessionId: "s", hostKind: "local", cwd: "/Users/demo/Projects/atlas" }}
      machineName="Studio Mac"
      remoteControl={{ on: false, set: () => undefined }}
      threshold={{ keep: 0.25, reading: 0.81, look: "meter", set: () => undefined }}
    />,
  );
  const doc = new JSDOM(html).window.document;
  const row = doc.querySelector<HTMLElement>('[data-testid="session-info-autocloud-threshold"]');
  expect(row?.querySelector(".acpmux-threshold")?.getAttribute("data-over")).toBe("true");
  expect(doc.body.textContent).not.toContain(translate("sessionInfo.environment.remoteControl"));
});
