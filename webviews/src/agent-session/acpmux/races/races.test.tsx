import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { renderToStaticMarkup } from "react-dom/server";
import { JSDOM } from "jsdom";
import { RaceCompareView } from "./RaceCompareView";
import { RacePanel } from "./RacePanel";
import { fixtureRaceClient, raceFixture } from "./fixtures";
import { newerRace, raceChoices, type RaceRecord } from "./model";

const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, PropertyDescriptor | undefined>();
let dom: JSDOM | undefined;
let root: Root | undefined;
function mount() {
  dom = new JSDOM("<!doctype html><main id=root></main>", { url: "http://localhost/" });
  for (const [key, value] of Object.entries({
    window: dom.window,
    document: dom.window.document,
    HTMLElement: dom.window.HTMLElement,
    IS_REACT_ACT_ENVIRONMENT: true,
  })) {
    saved.set(key, Object.getOwnPropertyDescriptor(scope, key));
    scope[key] = value;
  }
  const container = dom.window.document.getElementById("root")!;
  root = createRoot(container);
  return container;
}
afterEach(async () => {
  if (root) await act(async () => root!.unmount());
  root = undefined;
  dom?.window.close();
  dom = undefined;
  for (const [key, descriptor] of saved) {
    if (descriptor) Object.defineProperty(scope, key, descriptor);
    else delete scope[key];
  }
  saved.clear();
});

test("race model choices preserve model identity and exclude disabled, untrusted and unavailable targets", () => {
  expect(
    raceChoices([
      {
        id: "codex",
        name: "Codex",
        models: [
          { id: "sol", name: "Sol" },
          { id: "bad", unavailable: "missing" },
        ],
      },
      { id: "disabled", name: "Disabled", pickable: false, models: [{ id: "x" }] },
      {
        id: "profile",
        name: "Profile",
        models: [{ id: "x" }],
        folder: { folder: "/project", state: "needs-trust" },
      },
    ]),
  ).toEqual([
    {
      key: JSON.stringify(["codex", "sol"]),
      label: "Codex · Sol",
      target: { harness: "codex", model: "sol" },
    },
  ]);
});

test("older fetches cannot overwrite a newer reviewer decision", () => {
  expect(
    newerRace(raceFixture, {
      ...raceFixture,
      updatedAt: raceFixture.updatedAt - 1,
      state: "running",
    }).state,
  ).toBe("completed");
});

test("an equal-millisecond fetch only preserves a live event received during the read", () => {
  const running = { ...raceFixture, state: "running" as const };
  expect(newerRace(running, raceFixture, true).state).toBe("completed");
  expect(newerRace(running, raceFixture, true, true).state).toBe("running");
  expect(newerRace(running, raceFixture).state).toBe("completed");
});

test("an equal-timestamp completion returned by the initial read repairs the start snapshot", async () => {
  const container = mount();
  const running = { ...raceFixture, state: "running" as const };
  const client = {
    ...fixtureRaceClient(running),
    getRace: async () => raceFixture,
  };
  await act(async () =>
    root!.render(<RaceCompareView parent={running.parent} raceId={running.id} initialRace={running} client={client} />),
  );
  expect(container.textContent).toContain(raceFixture.reason!);
});

test("comparison shows real replies and reviewer winner without manufactured build evidence", () => {
  const html = renderToStaticMarkup(
    <RaceCompareView
      parent={raceFixture.parent}
      raceId={raceFixture.id}
      initialRace={raceFixture}
      client={fixtureRaceClient(raceFixture)}
    />,
  );
  expect(html).toContain("Added a short instruction");
  expect(html).toContain('data-winner="true"');
  expect(html).toContain(raceFixture.reason!);
  expect(html).not.toContain("atlas");
  expect(html).not.toContain("Tests passed");
});

test("only a completed winner opens its daemon-provided chat", async () => {
  const container = mount();
  const opened: string[] = [];
  const render = (race: RaceRecord) =>
    root!.render(
      <RaceCompareView
        parent={race.parent}
        raceId={race.id}
        initialRace={race}
        client={fixtureRaceClient(race)}
        onOpenSession={(id) => opened.push(id)}
      />,
    );
  await act(async () => render(raceFixture));
  const buttons = [...container.querySelectorAll("button")];
  expect(buttons.map((button) => button.textContent)).toEqual(["Open chat"]);
  await act(async () => buttons[0]!.click());
  expect(opened).toEqual(["winner-demo"]);
  await act(async () => render({ ...raceFixture, state: "reviewing" }));
  expect(container.textContent).not.toContain("Open chat");
});

test("live equal-timestamp event wins over delayed get and cleanup removes subscription", async () => {
  const container = mount();
  let resolve!: (race: RaceRecord) => void;
  let listener: ((race: RaceRecord) => void) | undefined;
  let removed = 0;
  const client = {
    ...fixtureRaceClient(raceFixture),
    getRace: () =>
      new Promise<RaceRecord>((done) => {
        resolve = done;
      }),
    watchRaces: (next: (race: RaceRecord) => void) => {
      listener = next;
      return () => {
        removed++;
      };
    },
  };
  await act(async () =>
    root!.render(<RaceCompareView parent={raceFixture.parent} raceId={raceFixture.id} client={client} />),
  );
  await act(async () => listener!(raceFixture));
  await act(async () =>
    resolve({
      ...raceFixture,
      state: "running",
      winnerId: undefined,
      reason: undefined,
    }),
  );
  expect(container.textContent).toContain(raceFixture.reason!);
  await act(async () => root!.render(<RaceCompareView parent="other" raceId="other" client={client} />));
  expect(container.textContent).not.toContain(raceFixture.reason!);
  expect(removed).toBe(1);
  await act(async () => root!.unmount());
  root = undefined;
  expect(removed).toBe(2);
});

test("reconnect reconciles the recent list and an open comparison", async () => {
  const container = mount();
  const running = { ...raceFixture, state: "running" as const, reason: undefined };
  let serverRace: RaceRecord = running;
  let listCalls = 0;
  let detailCalls = 0;
  const client = {
    ...fixtureRaceClient(running),
    listRaces: async () => {
      listCalls++;
      return [serverRace];
    },
    getRace: async () => {
      detailCalls++;
      return serverRace;
    },
  };
  const render = (connected: boolean) =>
    root!.render(
      <RacePanel parent={running.parent} catalog={[]} client={connected ? client : undefined} onClose={() => {}} />,
    );
  await act(async () => render(true));
  await act(async () => container.querySelector<HTMLButtonElement>("nav button")!.click());
  expect(container.querySelector("output")?.textContent).toBe("Running");
  await act(async () => render(false));
  expect([listCalls, detailCalls]).toEqual([1, 1]);
  expect(container.querySelector<HTMLButtonElement>(".race-heading output + button")?.disabled).toBe(true);
  serverRace = raceFixture;
  await act(async () => render(true));
  expect([listCalls, detailCalls]).toEqual([2, 2]);
  expect(container.textContent).toContain(raceFixture.reason!);
  await act(async () =>
    [...container.querySelectorAll("button")].find((button) => button.textContent === "New race")!.click(),
  );
  expect(container.querySelector("nav button")?.textContent).toContain("Completed");
});

test("a cancelled race retries pending cleanup on a single explicit click", async () => {
  const container = mount();
  const pending: RaceRecord = { ...raceFixture, state: "cancelled", cleanupPending: true };
  const calls: string[][] = [];
  const client = {
    ...fixtureRaceClient(pending),
    cancelRace: async (parent: string, id: string) => {
      calls.push([parent, id]);
      return { ...pending, cleanupPending: false, updatedAt: pending.updatedAt + 1 };
    },
  };
  await act(async () =>
    root!.render(<RaceCompareView parent={pending.parent} raceId={pending.id} initialRace={pending} client={client} />),
  );
  const retry = container.querySelector("button")!;
  expect(retry.textContent).toBe("Retry");
  await act(async () => retry.click());
  expect(calls).toEqual([[pending.parent, pending.id]]);
  expect(container.querySelector("button")).toBeNull();
});
