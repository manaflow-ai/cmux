// A new chat's Cloud options are remembered per project (https://github.com/manaflow-ai/cmux/issues/76080): picking
// a project again restores the size and the other options last picked for it; another project starts with its own.
import { afterEach, beforeEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { setCloudTeamsForTest } from "../cloudMachines";
import { settleReact } from "../../../../test/support/domTeardown";
import {
  MAX_REMEMBERED_PROJECTS,
  projectForCloudOptions,
  saveProjectCloudOptions,
  savedProjectCloudOptions,
  useChatCloudOptions,
} from "./chatCloudOptions";
import type { CloudOptionsPick } from "./types";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
let latest: { pick: CloudOptionsPick; forSend(): { size?: string; team?: string } } | undefined;

beforeEach(() => {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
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
  return null;
}

function SourceProbe({
  chat,
  generation,
  projectDraft,
  newTabProject,
}: {
  chat: string;
  generation: number;
  projectDraft?: string;
  newTabProject?: { page: number; project?: string };
}) {
  latest = useChatCloudOptions(chat, projectForCloudOptions(projectDraft, newTabProject, generation));
  return null;
}

async function show(chat: string, project?: string) {
  await act(async () => root!.render(<Probe chat={chat} {...(project ? { project } : {})} />));
}

async function showSources(
  chat: string,
  generation: number,
  projectDraft: string | undefined,
  newTabProject: { page: number; project?: string } | undefined,
) {
  await act(async () =>
    root!.render(
      <SourceProbe
        chat={chat}
        generation={generation}
        {...(projectDraft === undefined ? {} : { projectDraft })}
        {...(newTabProject === undefined ? {} : { newTabProject })}
      />,
    ),
  );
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

test("the current composer project wins over a stale New Tab project", async () => {
  await showSources("chat-1", 1, "/Users/me/api", { page: 1, project: "/Users/me/web" });
  await pick({ size: "lg", snapshot: "snap_1" });

  await showSources("chat-1", 1, "/Users/me/web", { page: 1, project: "/Users/me/api" });
  expect(latest!.pick.value).toEqual({});
  await pick({ size: "sm" });

  await showSources("chat-1", 1, "/Users/me/api", { page: 1, project: "/Users/me/web" });
  expect(latest!.pick.value).toEqual({ size: "lg", snapshot: "snap_1" });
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

test("only the most recent projects are remembered", () => {
  for (let i = 0; i <= MAX_REMEMBERED_PROJECTS; i += 1) saveProjectCloudOptions(`/p/${i}`, { size: "md" });
  expect(savedProjectCloudOptions("/p/0")).toEqual({});
  expect(savedProjectCloudOptions(`/p/${MAX_REMEMBERED_PROJECTS}`)).toEqual({ size: "md" });
  // Picking an old project again moves it to the newest.
  saveProjectCloudOptions("/p/1", { size: "lg" });
  saveProjectCloudOptions("/p/new", { size: "sm" });
  expect(savedProjectCloudOptions("/p/1")).toEqual({ size: "lg" });
});
