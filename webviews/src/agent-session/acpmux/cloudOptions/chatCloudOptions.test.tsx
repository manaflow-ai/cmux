// A new chat's Cloud options are remembered per project (https://github.com/manaflow-ai/cmux/issues/76080): picking
// a project again restores the size and the other options last picked for it; another project starts with its own.
import { afterEach, beforeEach, expect, mock, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../../test/support/domTeardown";
import { importWithDom } from "../../../../test/support/importWithDom";
import { useChatCloudEnvironment } from "../chatCloudEnvironment";
import { routeCloudMachines, setCloudPlanForTest, setCloudTeamsForTest } from "../cloudMachines";
import { cloudSendAfterCheck, cloudStartTeam, type CloudStart } from "../cloudRun";
import type { CloudPlanHeld } from "../pane/useCloudSend";
import { SandboxTab } from "../sandboxRun";
import {
  MAX_REMEMBERED_PROJECTS,
  saveProjectCloudOptions,
  savedProjectCloudOptions,
  useChatCloudOptions,
} from "./chatCloudOptions";
import type { CloudOptionsPick } from "./types";

const { sendToCloudWith } = await importWithDom(() => import("../pane/useCloudSend"));

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
let latest: ReturnType<typeof useChatCloudOptions> | undefined;
let environment: ReturnType<typeof useChatCloudEnvironment> | undefined;

beforeEach(() => {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
    url: "http://localhost/",
  });
  for (const key of ["window", "document", "localStorage", "IS_REACT_ACT_ENVIRONMENT"]) saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    localStorage: dom.window.localStorage,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  root = createRoot(dom.window.document.getElementById("root")!);
});

afterEach(async () => {
  await act(async () => root?.unmount());
  root = undefined;
  latest = undefined;
  environment = undefined;
  routeCloudMachines(undefined);
  setCloudPlanForTest();
  setCloudTeamsForTest([]);
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

function Probe({ chat, project }: { chat: string; project?: string }) {
  latest = useChatCloudOptions(chat, project);
  environment = useChatCloudEnvironment(chat);
  return null;
}

async function show(chat: string, project?: string) {
  await act(async () => root!.render(<Probe chat={chat} {...(project ? { project } : {})} />));
}

async function pick(patch: Parameters<CloudOptionsPick["onChange"]>[0]) {
  await act(async () => latest!.pick.onChange(patch));
}

test("a project's size and options come back when that project is picked again, in a later chat", async () => {
  await show("chat-1", "/Users/me/api");
  expect(latest!.pick.value).toEqual({});
  await pick({ size: "lg", snapshot: "snap_1", mcpServers: ["github"] });
  // Another project: its own (nothing yet), never api's.
  await show("chat-1", "/Users/me/web");
  expect(latest!.pick.value).toEqual({});
  await pick({ size: "sm" });
  // A later chat in api, the folder named with a trailing slash: api's options again.
  await show("chat-2", "/Users/me/api/");
  expect(latest!.pick.value).toEqual({ size: "lg", snapshot: "snap_1", mcpServers: ["github"] });
  expect(latest!.forSend().size).toBe("lg");
  await show("chat-3", "/Users/me/web");
  expect(latest!.pick.value).toEqual({ size: "sm" });
});

test("options picked before the folder are kept, and remembered for it", async () => {
  await show("chat-1");
  await pick({ size: "md" });
  await show("chat-1", "/Users/me/api");
  expect(latest!.pick.value).toEqual({ size: "md" });
  expect(savedProjectCloudOptions("/Users/me/api")).toEqual({ size: "md" });
});

test("no project remembers nothing, and a later chat with no project starts empty", async () => {
  await show("chat-1");
  await pick({ size: "xl" });
  await show("chat-2");
  expect(latest!.pick.value).toEqual({});
});

test("clearing every pick forgets the project; variables are never stored", async () => {
  await show("chat-1", "/Users/me/api");
  await pick({ size: "lg", envVars: [{ name: "TOKEN", value: "secret", scope: "dependency" }] });
  expect(savedProjectCloudOptions("/Users/me/api")).toEqual({ size: "lg" });
  expect(globalThis.localStorage.getItem("cmux.acpmux.cloudOptionsByProject")).not.toContain("secret");
  await pick({ size: undefined, envVars: undefined });
  expect(savedProjectCloudOptions("/Users/me/api")).toEqual({});
});

test("a remembered team the account no longer lists is not sent", async () => {
  saveProjectCloudOptions("/Users/me/api", { team: "gone", size: "md" });
  setCloudTeamsForTest([
    { id: "personal", name: "Personal", personal: true, active: true },
    { id: "acme", name: "Acme", personal: false, active: false },
  ]);
  await show("chat-1", "/Users/me/api");
  expect(latest!.forSend()).toEqual({ size: "md" });
});

function readyCloudSend() {
  const sandbox = new SandboxTab(
    async () => undefined,
    () => undefined,
  );
  sandbox.checked = true;
  const cloudSwitchTeam = cloudStartTeam();
  const beginCloudSend = mock(async (_request: CloudStart) => ({ ok: true as const }));
  const cloudPlanHeld = { current: undefined as CloudPlanHeld | undefined };
  const setCloudStart = mock();
  const send = (start: Omit<CloudStart, "task" | "attachments"> = {}) =>
    sendToCloudWith(
      {
        cloudOfferable: true,
        sandbox,
        composerHandle: { current: null },
        cloudAfterCheck: cloudSendAfterCheck(),
        cloudHeldOnPage: { current: false },
        sendToCloudLatest: { current: mock(() => false) },
        setCloudHeld: mock(),
        sendHeldForPlan: mock(),
        cloudStart: undefined,
        cloudStartPending: { current: false },
        cloudPlanHeldTurn: { current: 0 },
        cloudPlanHeld,
        lastCloudAttempt: { current: undefined },
        setCloudStart,
        cloudEnvironment: environment!,
        cloudOptions: latest!,
        cloudDraftMachineID: { current: undefined },
        cloudSwitchTeam,
        emptyLocalChat: false,
        snapshot: {},
        beginCloudSend,
      },
      "run the tests",
      [],
      start,
    );
  return { beginCloudSend, cloudPlanHeld, cloudSwitchTeam, send, setCloudStart };
}

const teams = [
  { id: "personal", backendId: "personal-backend", name: "Personal", personal: true, active: true },
  { id: "acme", name: "Acme", personal: false, active: false },
];

test("the active plan holds active-team sends and lets another team reach Cloud admission", async () => {
  const plan = { state: "none", id: null, maxSize: null } as const;
  setCloudPlanForTest(plan);
  setCloudTeamsForTest(teams);
  const host = mock(async (_method: string, _params?: Record<string, unknown>) => ({
    signedIn: true,
    plan,
    team: teams[0],
    teams,
  }));
  routeCloudMachines(host);
  await show("chat-1");
  const { beginCloudSend, cloudPlanHeld, cloudSwitchTeam, send, setCloudStart } = readyCloudSend();

  await act(async () => expect(send()).toBe(false));
  expect(cloudPlanHeld.current?.text).toBe("run the tests");
  expect(setCloudStart).toHaveBeenCalledWith(
    expect.objectContaining({ state: "failed", code: "cloud_plan_required", refusedHere: true }),
  );
  expect(beginCloudSend).not.toHaveBeenCalled();

  await pick({ team: "acme", size: "xl" });
  await act(async () => expect(send()).toBe(true));
  expect(beginCloudSend.mock.calls.at(-1)?.[0]).toMatchObject({ team: "acme", size: "xl" });

  await act(async () => expect(send({ team: "personal-backend" })).toBe(false));
  expect(beginCloudSend).toHaveBeenCalledTimes(1);
  expect(host.mock.calls).toEqual([
    ["cloudMachine.list", { fresh: true }],
    ["cloudMachine.list", { fresh: true }],
  ]);

  cloudSwitchTeam.pick("acme");
  await act(async () => expect(send({ team: "personal" })).toBe(true));
  expect(beginCloudSend.mock.calls.at(-1)?.[0]).toMatchObject({ team: "acme", size: "xl" });
});

test("the active plan's size limit only applies to its own team", async () => {
  setCloudPlanForTest({ state: "active", id: "next_plus", maxSize: "md" });
  setCloudTeamsForTest(teams);
  await show("chat-1");
  await pick({ size: "xl" });
  const { beginCloudSend, send } = readyCloudSend();

  await act(async () => expect(send({ team: "personal" })).toBe(true));
  expect(beginCloudSend.mock.calls.at(-1)?.[0]?.size).toBeUndefined();
  await act(async () => expect(send({ team: "acme" })).toBe(true));
  expect(beginCloudSend.mock.calls.at(-1)?.[0]).toMatchObject({ team: "acme", size: "xl" });
});

test("only the most recent projects are remembered", () => {
  for (let i = 0; i <= MAX_REMEMBERED_PROJECTS; i += 1) saveProjectCloudOptions(`/p/${i}`, { size: "md" });
  expect(savedProjectCloudOptions("/p/0")).toEqual({});
  expect(savedProjectCloudOptions(`/p/${MAX_REMEMBERED_PROJECTS}`)).toEqual({ size: "md" });
  // Picking an old project again moves it to the newest.
  saveProjectCloudOptions("/p/1", { size: "lg" });
  saveProjectCloudOptions("/p/new", { size: "sm" });
  expect(savedProjectCloudOptions("/p/1")).toEqual({ size: "lg" });
});
