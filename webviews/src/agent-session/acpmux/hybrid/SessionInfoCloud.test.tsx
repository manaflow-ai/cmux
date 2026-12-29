// Runs On in the Environment list is a row like its neighbors (cmux#56150): the whole row opens the
// menu and the choice is its muted end value, never a ghost pill, which drew WebKit's grey bezel with
// a white border because the agent pane does not load ui.css.
import { expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { renderToStaticMarkup } from "react-dom/server";
import { translate } from "../i18n";
import { EnvironmentSection } from "../session-info/EnvironmentSection";
import { MOVES } from "../place/fixtures";
import { isRawMachineId, machineDisplayName } from "../machineCardText";
import { setHeaderState } from "../header/headerState";
import { machineMenuEntries } from "../machine/sessionMachineMoves";
import { machinePlaceModes, machinePlaceOpen } from "./machinePlace";
import { SessionInfoCloudRows, type SessionInfoCloudControl } from "./SessionInfoCloud";
import type { HybridPin } from "./hybridModel";
test("the machine row offers Local, AutoCloud and Cloud", () => {
  expect(machinePlaceModes(["local", "auto", "cloud"])).toEqual(["local", "auto", "cloud"]);
  expect(machinePlaceModes(["local", "auto"])).toEqual(["local", "auto"]);
  expect(machinePlaceModes(["cloud", "auto", "local"])).toEqual(["local", "auto", "cloud"]);
});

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
      machineMoves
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

test("the machine row is the symmetric machine dropdown: its name, OS-neutral Local kind, no AutoCloud, and no Runs On row", () => {
  const doc = machineRow("auto");
  const row = doc.querySelector<HTMLElement>("[data-machine]");
  const trigger = row?.querySelector('[data-menu="Machine"]');
  expect(trigger?.getAttribute("aria-haspopup")).toBe("menu");
  expect(trigger?.querySelector(".acpmux-session-info-row__name")?.textContent).toBe("Studio Mac");
  expect(trigger?.querySelector(".acpmux-session-info-row__end")?.textContent).toBe(translate("composer.envLocal"));
  expect(trigger?.textContent?.toLowerCase()).not.toContain("autocloud");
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
  expect(doc.querySelector("[data-machine] [data-machine-kind]")?.textContent).toBe(translate("composer.envLocal"));
  expect(doc.querySelector(".acpmux-machine-place-line [role='radiogroup']")).not.toBeNull();
});

test("with no placement modes: legacy Runs On row is never resurrected", () => {
  const doc = machineRow("local", "menu", []);
  expect(doc.querySelector('[data-menu="MachinePlace"], [data-testid="session-info-machine-place"]')).toBeNull();
  expect(doc.querySelector("[data-machine] [data-machine-kind]")).not.toBeNull();
  expect(doc.querySelector('[data-testid="session-info-runs-on"]')).toBeNull();
});

// Leo, 2026-12-01: "this is not an experiment. dont do off by default"; "cuz this area could also have the move to
// cloud/local we just have to make sure we have the state".
function machineArea(
  extra: Partial<SessionInfoCloudControl>,
  remote = true,
  look: "menu" | "segmented" | "stacked" = "menu",
) {
  const html = renderToStaticMarkup(
    <EnvironmentSection
      machineMoves
      summary={{ sessionId: "s", hostKind: "local", cwd: "/Users/demo/Projects/atlas" }}
      machinePlaceLook={look}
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
  expect(doc.querySelector('[data-menu="Machine"]')).not.toBeNull();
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

// Leo, 2026-12-04: "why do we show all this in progress stuff? we dont need them we just need it to work fast... let's have only the context menu selection thing and put it in session info only".
test("a move draws no progress line under the menu row: the row's menu says it, with Cancel and Retry", () => {
  for (const move of [MOVES.moving, MOVES.failed]) {
    const doc = machineArea({ move, retry: () => undefined, cancel: () => undefined });
    expect(doc.querySelector('[data-menu="Machine"]')).not.toBeNull();
    expect(doc.querySelector(".acpmux-machine-place-move")).toBeNull();
    expect(doc.querySelector('[data-testid="move-cancel"], [data-testid="move-retry"]')).toBeNull();
  }
});

test("the gallery's stacked look still shows a failed move's plain failure and Retry under the row", () => {
  const doc = machineArea({ move: MOVES.failed, retry: () => undefined, cancel: () => undefined }, true, "stacked");
  const move = doc.querySelector<HTMLElement>(".acpmux-machine-place-move");
  expect(move?.dataset.move).toBe("failed");
  expect(move?.textContent).toContain(translate("place.move.failed"));
  expect(move?.querySelector('[data-testid="move-retry"]')).not.toBeNull();
});

test("the gallery's stacked look still shows a move under way's step and Cancel", () => {
  const move = machineArea({ move: MOVES.moving }, true, "stacked").querySelector<HTMLElement>(
    ".acpmux-machine-place-move",
  );
  expect(move?.dataset.move).toBe("moving");
  expect(move?.querySelector('[data-testid="move-cancel"]')).not.toBeNull();
});

test("the machine row's choices keep Remote Control's row: it is the Mac's iPhone switch", () => {
  const doc = machineArea({});
  expect(doc.body.textContent).toContain(translate("sessionInfo.environment.remoteControl"));
});

test("a Cloud machine whose name is a raw id reads as its record's name, else its size, else Cloud", () => {
  expect(isRawMachineId("chat-9e1847ba4db343bc")).toBe(true);
  expect(isRawMachineId("vm_c813daded688a74e806f")).toBe(true);
  expect(isRawMachineId("swift-otter")).toBe(false);
  expect(machineDisplayName("swift-otter", undefined, translate)).toBe("swift-otter");
  expect(machineDisplayName("chat-9e1847ba4db343bc", { name: "atlas-dev", size: { cpu: 4 } }, translate)).toBe(
    "atlas-dev",
  );
  expect(
    machineDisplayName("chat-9e1847ba4db343bc", { name: "chat-9e1847ba4db343bc", size: { cpu: 4 } }, translate),
  ).toBe(`${translate("place.cloud")} · ${translate("machineCard.specCpu", { n: "4" })}`);
  expect(machineDisplayName("chat-9e1847ba4db343bc", undefined, translate)).toBe(translate("place.cloud"));
});

test("the row on a Cloud chat never shows the raw id: the name is Cloud, the id only in its tooltip", () => {
  const html = renderToStaticMarkup(
    <EnvironmentSection
      machineMoves
      summary={{ sessionId: "s", hostKind: "cloud", host: "chat-9e1847ba4db343bc", cwd: "/root/atlas" }}
      machineName="Studio Mac"
    />,
  );
  const doc = new JSDOM(html).window.document;
  const trigger = doc.querySelector('[data-menu="Machine"]');
  expect(trigger?.querySelector(".acpmux-session-info-row__name")?.textContent).toBe(translate("place.cloud"));
  expect(trigger?.getAttribute("title")).toContain("chat-9e1847ba4db343bc");
  expect(trigger?.textContent).not.toContain("chat-9e1847ba4db343bc");
});

test("the native row's menu offers Move to Cloud (disabled without a plan) and Subscribe, never AutoCloud", () => {
  const ran: string[] = [];
  const entries = machineMenuEntries(
    {
      onCloud: false,
      place: undefined,
      offloads: ["move"],
      offloadReasons: {},
      actions: {
        move: (kind) => ran.push(kind),
        moveTo: () => undefined,
        cancel: () => undefined,
        retry: () => undefined,
      },
      choices: {
        modes: ["local", "cloud", "auto"],
        pin: "local",
        blocked: { why: "no-plan" },
        setPin: () => undefined,
      },
    },
    translate,
  );
  expect(entries.map((entry) => entry.id)).toEqual(["move-cloud", "place-gate:no-plan"]);
  expect(entries.map((entry) => entry.label)).toEqual([
    translate("composer.moveToCloud"),
    translate("cloudStart.plans.subscribe"),
  ]);
  expect(entries[0]?.disabled).toBe(true);
  expect(entries.some((entry) => /autocloud/i.test(entry.label))).toBe(false);
  expect(ran).toEqual([]);
});

test("the native row's menu names a move's destination and says why the last move failed above Retry", () => {
  const actions = { move: () => undefined, moveTo: () => undefined, cancel: () => undefined, retry: () => undefined };
  const base = {
    session: "s",
    direction: "toCloud" as const,
    trigger: "person" as const,
    from: "Studio",
    to: "chat-9e1847ba4db343bc",
    state: "moving" as const,
    step: "preflight" as const,
    stepIndex: 0,
    stepCount: 8,
    startedMs: 0,
    elapsedMs: 0,
    budgetMs: 10_000,
    overBudget: false,
    canCancel: true,
    finishing: false,
    runsAt: "local" as const,
    carries: [],
    interruptsTurn: false,
    canRetry: false,
  };
  const moving = machineMenuEntries(
    {
      onCloud: false,
      place: { mode: "local", at: "local", move: base },
      offloads: ["move"],
      offloadReasons: {},
      actions,
    },
    translate,
  );
  expect(moving.map((entry) => ({ label: entry.label, disabled: entry.disabled === true }))).toEqual([
    { label: translate("machineChip.cancelMove", { to: translate("place.cloud") }), disabled: false },
    { label: translate("composer.moveToCloud"), disabled: true },
  ]);
  const back = machineMenuEntries(
    {
      onCloud: true,
      place: { mode: "local", at: "cloud", move: { ...base, direction: "toLocal", to: "", runsAt: "cloud" } },
      offloads: [],
      offloadReasons: {},
      actions,
      localName: "Studio Mac",
    },
    translate,
  );
  expect(back[0]?.label).toBe(translate("machineChip.cancelMove", { to: "Studio Mac" }));
  const failed = machineMenuEntries(
    {
      onCloud: false,
      place: {
        mode: "local",
        at: "local",
        move: { ...base, state: "failed", canCancel: false, canRetry: true, reason: "the folder did not copy" },
      },
      offloads: ["move"],
      offloadReasons: {},
      actions,
    },
    translate,
  );
  expect(failed.map((entry) => entry.id)).toEqual(["failed", "retry"]);
  expect(failed[0]?.label).toBe(translate("machineChip.lastFailed", { reason: "the folder did not copy" }));
  expect(failed[0]?.disabled).toBe(true);
});

test("the shipped machine row is the 1-click machine dropdown when moves or Cloud apply, stays static when no moves exist, and uses OS-neutral Local with zero AutoCloud", () => {
  const withCloud = new JSDOM(
    renderToStaticMarkup(
      <EnvironmentSection
        summary={{ sessionId: "s", hostKind: "local", cwd: "/Users/demo/Projects/atlas" }}
        machineName="Studio Mac"
        cloud={{
          view: { lit: false, pin: "local", at: "local", used: 0, total: 0 },
          setPin: () => undefined,
          modes: ["local", "cloud", "auto"],
          blocked: { why: "no-plan" },
        }}
      />,
    ),
  ).window.document;
  expect(withCloud.querySelector('[data-menu="Machine"]')).not.toBeNull();
  expect(withCloud.querySelector('[data-testid="session-info-runs-on"]')).toBeNull();
  expect(withCloud.querySelector("[data-machine] .acpmux-session-info-row__name")?.textContent).toBe("Studio Mac");
  expect(withCloud.querySelector("[data-machine] [data-machine-kind]")?.textContent).toBe(
    translate("composer.envLocal"),
  );
  expect(withCloud.body.textContent?.toLowerCase()).not.toContain("autocloud");

  const localPlain = new JSDOM(
    renderToStaticMarkup(
      <EnvironmentSection
        summary={{ sessionId: "s", hostKind: "local", cwd: "/Users/demo/Projects/atlas" }}
        machineName="Studio Mac"
      />,
    ),
  ).window.document;
  expect(localPlain.querySelector('[data-menu="Machine"]')).toBeNull();
  expect(localPlain.querySelector("[data-machine] [data-machine-kind]")?.textContent).toBe(
    translate("composer.envLocal"),
  );

  const onCloud = new JSDOM(
    renderToStaticMarkup(
      <EnvironmentSection
        summary={{ sessionId: "s", hostKind: "cloud", host: "swift-otter", cwd: "/root/atlas" }}
        machineName="Studio Mac"
      />,
    ),
  ).window.document;
  expect(onCloud.querySelector('[data-menu="Machine"]')).not.toBeNull();
  expect(onCloud.querySelector("[data-machine] .acpmux-session-info-row__name")?.textContent).toBe("swift-otter");
});

test("machineMenuEntries surfaces bidirectional Move to <machine> and Move to Local targets", () => {
  const moved: string[] = [];
  const actions = {
    move: () => undefined,
    moveTo: (id: string) => {
      moved.push(id);
    },
    cancel: () => undefined,
    retry: () => undefined,
  };
  const fromLocal = machineMenuEntries(
    {
      onCloud: false,
      where: { kind: "local", name: "Studio Mac" },
      place: undefined,
      offloads: ["move"],
      offloadReasons: {},
      targets: [{ id: "peer:cloud-box", label: "cloud-box", kind: "ssh", status: "Connected" }],
      actions,
      localName: "Studio Mac",
    },
    translate,
  );
  expect(
    fromLocal.map((entry) => [
      entry.id,
      entry.label,
      entry.subtitle,
      entry.symbol,
      entry.separatorBefore,
      entry.sectionTitle,
    ]),
  ).toEqual([
    ["move-cloud", "Move to Cloud", undefined, "icloud.and.arrow.up", undefined, undefined],
    ["move-remote:peer:cloud-box", "Move to cloud-box", "Connected", "server.rack", true, "Remote"],
  ]);
  fromLocal[1]!.run();
  expect(moved).toEqual(["peer:cloud-box"]);

  const fromRemote = machineMenuEntries(
    {
      onCloud: false,
      where: { kind: "ssh", name: "cloud-box" },
      place: undefined,
      offloads: [],
      offloadReasons: {},
      targets: [
        { id: "local", label: "", kind: "local" },
        { id: "peer:build-box", label: "build-box", kind: "ssh" },
      ],
      actions,
      localName: "Studio Mac",
    },
    translate,
  );
  expect(
    fromRemote.map((entry) => [
      entry.id,
      entry.label,
      entry.subtitle,
      entry.symbol,
      entry.separatorBefore,
      entry.sectionTitle,
    ]),
  ).toEqual([
    ["move-local", "Move to Local", "Studio Mac", "laptopcomputer", undefined, undefined],
    ["move-remote:peer:build-box", "Move to build-box", undefined, "server.rack", true, "Remote"],
  ]);
  fromRemote[0]!.run();
  expect(moved).toEqual(["peer:cloud-box", "local"]);

  const remoteWithLocalNamedPeer = machineMenuEntries(
    {
      onCloud: false,
      where: { kind: "ssh", name: "cloud-box" },
      place: undefined,
      offloads: [],
      offloadReasons: {},
      targets: [
        { id: "local", label: "", kind: "local" },
        { id: "peer:studio", label: "Studio Mac", kind: "ssh" },
      ],
      actions,
      localName: "Studio Mac",
    },
    translate,
  );
  expect(
    remoteWithLocalNamedPeer.map((entry) => [
      entry.id,
      entry.label,
      entry.subtitle,
      entry.symbol,
      entry.separatorBefore,
      entry.sectionTitle,
    ]),
  ).toEqual([
    ["move-local", "Move to Local", "Studio Mac", "laptopcomputer", undefined, undefined],
    ["move-remote:peer:studio", "Move to Studio Mac", undefined, "server.rack", true, "Remote"],
  ]);
});

test("EnvironmentSection does not render an empty machine dropdown for local-only or self-only moveTargets", () => {
  setHeaderState({
    moves: [],
    moveTargets: [
      { id: "local", label: "Studio Mac", kind: "local" },
      { id: "Studio Mac", label: "Studio Mac", kind: "ssh" },
    ],
  });
  const localOnly = new JSDOM(
    renderToStaticMarkup(
      <EnvironmentSection
        summary={{ sessionId: "s", hostKind: "local", cwd: "/Users/demo/Projects/atlas" }}
        machineName="Studio Mac"
      />,
    ),
  ).window.document;
  expect(localOnly.querySelector('[data-menu="Machine"]')).toBeNull();

  setHeaderState({
    moves: [],
    moveTargets: [{ id: "peer:cloud-box", label: "cloud-box", kind: "ssh", status: "Connected" }],
  });
  const withPeer = new JSDOM(
    renderToStaticMarkup(
      <EnvironmentSection
        summary={{ sessionId: "s", hostKind: "local", cwd: "/Users/demo/Projects/atlas" }}
        machineName="Studio Mac"
      />,
    ),
  ).window.document;
  expect(withPeer.querySelector('[data-menu="Machine"]')).not.toBeNull();
  setHeaderState({ moves: [], moveTargets: [] });
});
