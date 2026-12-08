// Runs On in the Environment list is a row like its neighbors (cmux#56150): the whole row opens the
// menu and the choice is its muted end value, never a ghost pill, which drew WebKit's grey bezel with
// a white border because the agent pane does not load ui.css.
import { expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { renderToStaticMarkup } from "react-dom/server";
import { translate } from "../i18n";
import { EnvironmentSection } from "../session-info/EnvironmentSection";
import { setCloudMachinesForTest, setCloudMachinesForTestAccount } from "../cloudMachines";
import { MOVES } from "../place/fixtures";
import { isRawMachineId, machineDisplayName } from "../machineCardText";
import { machineMenuEntries } from "../machine/sessionMachineMoves";
import { machinePlaceModes, machinePlaceOpen } from "./machinePlace";
import { SessionInfoCloudRows, type SessionInfoCloudControl } from "./SessionInfoCloud";
import type { HybridPin } from "./hybridModel";
import { setChatDisplay } from "../chatDisplay";

// AutoCloud is behind its feature flag (`labs.autoCloud`, default off); these tests draw it on.
setChatDisplay({ "labs.autoCloud": true });

test("with AutoCloud's feature flag off, the machine row offers Local and Cloud only", () => {
  setChatDisplay({});
  try {
    expect(machinePlaceModes(["local", "auto", "cloud"])).toEqual(["local", "cloud"]);
    // Only Local left: nothing to pick.
    expect(machinePlaceModes(["local", "auto"])).toEqual([]);
  } finally {
    setChatDisplay({ "labs.autoCloud": true });
  }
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

test("the machine row is the composer machine chip's menu: its name, the place at its end, and no Runs On row", () => {
  const doc = machineRow("auto");
  const row = doc.querySelector<HTMLElement>("[data-machine]");
  const trigger = row?.querySelector('[data-menu="Machine"]');
  expect(trigger?.getAttribute("aria-haspopup")).toBe("menu");
  expect(trigger?.querySelector(".acpmux-session-info-row__name")?.textContent).toBe("Studio Mac");
  expect(trigger?.querySelector(".acpmux-session-info-row__end")?.textContent).toBe(
    translate("sessionInfo.place.autoCloud"),
  );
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
  expect(doc.querySelector("[data-machine] [data-machine-kind]")?.textContent).toBe(translate("place.thisMac"));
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

// Leo, 2026-12-04: "just get rid of the pickers in the composer and put the good refined one in session info".
test("the native row's menu is one choice list: Cloud is the move, so no separate Move to Cloud; Cloud and AutoCloud greyed without a plan", () => {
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
  expect(entries.map((entry) => entry.id)).toEqual(["place:local", "place:auto", "place:cloud"]);
  expect(entries.filter((entry) => entry.disabled).map((entry) => entry.id)).toEqual(["place:auto", "place:cloud"]);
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
  expect(moving.map((entry) => entry.label)).toEqual([
    translate("machineChip.cancelMove", { to: translate("place.cloud") }),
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

// https://github.com/manaflow-ai/cmux/issues/76198: for now Session Info's machine row moves nothing. It names the
// machine and says where the chat runs (This Mac or Cloud), with no dropdown, no Runs On and no gate line.
test("the shipped machine row is no dropdown: the machine's name and This Mac or Cloud at its end", () => {
  const local = new JSDOM(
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
  expect(local.querySelector('[data-menu="Machine"], [data-menu="MachinePlace"], [aria-haspopup="menu"]')).toBeNull();
  expect(local.querySelector('[data-testid="session-info-runs-on"]')).toBeNull();
  expect(local.querySelector(".acpmux-machine-place-gate")).toBeNull();
  expect(local.querySelector("[data-machine] .acpmux-session-info-row__name")?.textContent).toBe("Studio Mac");
  expect(local.querySelector("[data-machine] [data-machine-kind]")?.textContent).toBe(translate("place.thisMac"));
  const onCloud = new JSDOM(
    renderToStaticMarkup(
      <EnvironmentSection
        summary={{ sessionId: "s", hostKind: "cloud", host: "swift-otter", cwd: "/root/atlas" }}
        machineName="Studio Mac"
      />,
    ),
  ).window.document;
  expect(onCloud.querySelector('[data-menu="Machine"]')).toBeNull();
  expect(onCloud.querySelector("[data-machine] .acpmux-session-info-row__name")?.textContent).toBe("swift-otter");
  expect(onCloud.querySelector("[data-machine] [data-machine-kind]")?.textContent).toBe(translate("composer.cloud"));
});

// https://github.com/manaflow-ai/cmux/issues/77326: the Cloud machine card under the machine row never repeats the
// machine name, omits empty cards with no specs/status, and omits redundant trailing kind words across Cloud, SSH
// and Local states.
test("Cloud machine card shows specs and state without duplicating the machine name", () => {
  setCloudMachinesForTestAccount(true);
  setCloudMachinesForTest([
    {
      id: "m_31",
      name: "machine-31",
      stage: "ready",
      size: { cpu: 2, memoryMb: 4096, diskMb: 20480 },
    },
  ]);
  try {
    const doc = new JSDOM(
      renderToStaticMarkup(
        <EnvironmentSection
          summary={{
            sessionId: "s",
            harness: "cloud-v2",
            hostKind: "cloud",
            host: "Cloud",
            cwd: "/root/atlas",
            cloudV2: {
              machineId: "m_31",
              status: "ready",
              size: { id: "sm", vcpu: 2, memGiB: 4, diskGiB: 20 },
            },
          }}
          machineName="Studio Mac"
        />,
      ),
    ).window.document;
    expect(doc.querySelector("[data-machine] .acpmux-session-info-row__name")?.textContent).toBe("machine-31");
    expect(doc.querySelector("[data-machine] [data-machine-kind]")?.textContent).toBe(translate("composer.cloud"));
    const card = doc.querySelector('[data-testid="session-info-machine-card"]');
    expect(card).not.toBeNull();
    expect(card?.querySelector(".acpmux-machine-card-name")).toBeNull();
    expect(card?.querySelector(".acpmux-machine-card-specs")?.textContent).toBe(
      [
        translate("machineCard.specCpu", { n: "2" }),
        translate("machineCard.specMemory", { n: "4" }),
        translate("machineCard.specDisk", { n: "20" }),
      ].join(" · "),
    );
    expect(card?.querySelector(".acpmux-machine-card-status")?.textContent).toBe(translate("machineCard.awake"));
    expect(card?.textContent).not.toContain("machine-31");
    const fullText = doc.querySelector('[data-section="environment"]')?.textContent ?? "";
    expect(fullText.split("machine-31").length - 1).toBe(1);
  } finally {
    setCloudMachinesForTest([]);
    setCloudMachinesForTestAccount(false);
  }
});

test("asleep Cloud machine without specs shows status and Wake without repeating the machine name", () => {
  setCloudMachinesForTestAccount(true);
  setCloudMachinesForTest([{ id: "m_2", name: "swift-otter", stage: "paused" }]);
  try {
    const doc = new JSDOM(
      renderToStaticMarkup(
        <EnvironmentSection
          summary={{ sessionId: "s", hostKind: "cloud", host: "swift-otter", cwd: "/root/atlas" }}
          machineName="Studio Mac"
        />,
      ),
    ).window.document;
    expect(doc.querySelector("[data-machine] .acpmux-session-info-row__name")?.textContent).toBe("swift-otter");
    const card = doc.querySelector('[data-testid="session-info-machine-card"]');
    expect(card).not.toBeNull();
    expect(card?.querySelector(".acpmux-machine-card-name")).toBeNull();
    expect(card?.querySelector(".acpmux-machine-card-specs")).toBeNull();
    expect(card?.querySelector(".acpmux-machine-card-status")?.textContent).toBe(translate("machineCard.asleep"));
    expect(card?.querySelector('[data-action="machine-wake"]')?.textContent).toBe(translate("machineCard.wake"));
    expect(card?.textContent).not.toContain("swift-otter");
  } finally {
    setCloudMachinesForTest([]);
    setCloudMachinesForTestAccount(false);
  }
});

test("deduplicated machine rows across Cloud (unknown record and raw id), SSH and Local", () => {
  setCloudMachinesForTest([]);
  setCloudMachinesForTestAccount(false);
  // Cloud with no account record yet: no redundant empty machine card below the row.
  const cloudNoRecord = new JSDOM(
    renderToStaticMarkup(
      <EnvironmentSection
        summary={{ sessionId: "s", hostKind: "cloud", host: "swift-otter", cwd: "/root/atlas" }}
        machineName="Studio Mac"
      />,
    ),
  ).window.document;
  expect(cloudNoRecord.querySelector("[data-machine] .acpmux-session-info-row__name")?.textContent).toBe("swift-otter");
  expect(cloudNoRecord.querySelector("[data-machine] [data-machine-kind]")?.textContent).toBe(
    translate("composer.cloud"),
  );
  expect(cloudNoRecord.querySelector('[data-testid="session-info-machine-card"]')).toBeNull();

  // Cloud raw id falling back to "Cloud": never renders "Cloud" twice on the row, and omits empty card.
  const cloudRaw = new JSDOM(
    renderToStaticMarkup(
      <EnvironmentSection
        summary={{ sessionId: "s", hostKind: "cloud", host: "chat-9e1847ba4db343bc", cwd: "/root/atlas" }}
        machineName="Studio Mac"
      />,
    ),
  ).window.document;
  expect(cloudRaw.querySelector("[data-machine] .acpmux-session-info-row__name")?.textContent).toBe(
    translate("place.cloud"),
  );
  expect(cloudRaw.querySelector("[data-machine] [data-machine-kind]")).toBeNull();
  expect(cloudRaw.querySelector('[data-testid="session-info-machine-card"]')).toBeNull();

  // SSH: machine name + SSH, no machine card; if host literally equals "SSH", omit duplicate kind word.
  const ssh = new JSDOM(
    renderToStaticMarkup(
      <EnvironmentSection
        summary={{ sessionId: "s", peer: "build-box", cwd: "/srv/atlas" }}
        peerKinds={{ "build-box": "ssh" }}
        machineName="Studio Mac"
      />,
    ),
  ).window.document;
  expect(ssh.querySelector("[data-machine] .acpmux-session-info-row__name")?.textContent).toBe("build-box");
  expect(ssh.querySelector("[data-machine] [data-machine-kind]")?.textContent).toBe(translate("composer.envSSH"));
  expect(ssh.querySelector('[data-testid="session-info-machine-card"]')).toBeNull();

  const sshDup = new JSDOM(
    renderToStaticMarkup(
      <EnvironmentSection
        summary={{ sessionId: "s", peer: translate("composer.envSSH"), cwd: "/srv/atlas" }}
        peerKinds={{ [translate("composer.envSSH")]: "ssh" }}
        machineName="Studio Mac"
      />,
    ),
  ).window.document;
  expect(sshDup.querySelector("[data-machine] [data-machine-kind]")).toBeNull();

  // Local: machine name + This Mac, no machine card; if machineName equals "This Mac", omit duplicate kind word.
  const local = new JSDOM(
    renderToStaticMarkup(
      <EnvironmentSection
        summary={{ sessionId: "s", hostKind: "local", cwd: "/Users/demo/Projects/atlas" }}
        machineName="Studio Mac"
      />,
    ),
  ).window.document;
  expect(local.querySelector("[data-machine] .acpmux-session-info-row__name")?.textContent).toBe("Studio Mac");
  expect(local.querySelector("[data-machine] [data-machine-kind]")?.textContent).toBe(translate("place.thisMac"));
  expect(local.querySelector('[data-testid="session-info-machine-card"]')).toBeNull();

  const localDup = new JSDOM(
    renderToStaticMarkup(
      <EnvironmentSection
        summary={{ sessionId: "s", hostKind: "local", cwd: "/Users/demo/Projects/atlas" }}
        machineName={translate("place.thisMac")}
      />,
    ),
  ).window.document;
  expect(localDup.querySelector("[data-machine] [data-machine-kind]")).toBeNull();
});
