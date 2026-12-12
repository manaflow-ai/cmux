// Cloud options > MCP servers: the account's connected servers from `cloudMachine.mcpServers`, every one on
// until the person turns one off, and the choice as the session env acpmux narrows the hosted tools by
// (hosted_mcp_select.rs).
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../../test/support/domTeardown";
import { McpSection } from "./McpSection";
import { setMcpSettingsOpener } from "./mcpSettingsOpener";
import {
  BUILTIN_MCP_ID,
  mcpServersFromReply,
  mcpSessionEnv,
  readCloudMcpServers,
  toggleMcp,
  type CloudMcpServers,
} from "./mcpServers";
import type { CloudOptionsState } from "./types";

const LISTED: CloudMcpServers = {
  available: true,
  servers: [
    { id: "mcps_a1", name: "linear", title: "Linear", owner: "me", tools: 12 },
    { id: "mcps_b2", name: "wiki", title: "wiki", owner: "team" },
  ],
};

test("a reply keeps only well-formed rows, never the builtin id or a duplicate", () => {
  const reply = {
    available: true,
    builtin: BUILTIN_MCP_ID,
    servers: [
      { id: "mcps_a1", name: "linear", title: "Linear", owner: "me", tools: 12 },
      { id: "mcps_a1", name: "again", title: "Again" },
      { id: BUILTIN_MCP_ID, name: "spoof" },
      { id: "mcps_b2", name: "wiki", title: "", owner: "team", tools: -1 },
      { id: 3, name: "bad" },
      null,
    ],
  };
  expect(mcpServersFromReply(reply)).toEqual(LISTED);
  expect(mcpServersFromReply(null)).toEqual({ available: false, servers: [] });
});

test("an older app that refuses the method lists none", async () => {
  const refused = await readCloudMcpServers(() => Promise.reject(new Error("unsupported")));
  expect(refused).toEqual({ available: false, servers: [] });
  const asked: string[] = [];
  await readCloudMcpServers((method) => {
    asked.push(method);
    return Promise.resolve({ available: true, servers: [] });
  });
  expect(asked).toEqual(["cloudMachine.mcpServers"]);
});

test("everything is on until one is turned off; naming all again goes back to everything", () => {
  const off = toggleMcp(undefined, LISTED, "mcps_a1", false);
  expect(off).toEqual([BUILTIN_MCP_ID, "mcps_b2"]);
  expect(toggleMcp(off, LISTED, "mcps_a1", true)).toBeUndefined();
  const noBuiltin = toggleMcp(undefined, LISTED, BUILTIN_MCP_ID, false);
  expect(noBuiltin).toEqual(["mcps_a1", "mcps_b2"]);
});

test("the start's session env names the choice, and nothing for everything", () => {
  expect(mcpSessionEnv(undefined)).toEqual({});
  expect(mcpSessionEnv([BUILTIN_MCP_ID, "mcps_b2"])).toEqual({ CMUX_HOSTED_MCP_SERVERS: "cmux-hosted,mcps_b2" });
  expect(mcpSessionEnv([])).toEqual({ CMUX_HOSTED_MCP_SERVERS: "" });
});

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
const KEYS = ["window", "document", "navigator", "Node", "HTMLElement", "Element", "IS_REACT_ACT_ENVIRONMENT"] as const;

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of KEYS) saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return dom.window.document.getElementById("root")!;
}

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
  root = undefined;
  setMcpSettingsOpener(undefined);
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

test("the section lists cmux's tools and each server with a switch, and a switch changes the choice", async () => {
  const host = installDom();
  let value: CloudOptionsState = {};
  const patches: Partial<CloudOptionsState>[] = [];
  const read = () => Promise.resolve(LISTED);
  root = createRoot(host);
  await act(async () => {
    root!.render(<McpSection value={value} onChange={(p) => patches.push(p)} read={read} />);
  });
  const rows = [...host.querySelectorAll("[data-mcp-server]")].map((r) => r.getAttribute("data-mcp-server"));
  expect(rows).toEqual([BUILTIN_MCP_ID, "mcps_a1", "mcps_b2"]);
  expect(host.querySelectorAll("[data-mcp-on]").length).toBe(3);
  // No opener wired: no Settings link.
  expect(host.querySelector(".cloud-options-mcp-manage")).toBeNull();
  const linear = host.querySelector('[data-mcp-server="mcps_a1"] [role="switch"]') as HTMLElement;
  await act(async () => linear.click());
  expect(patches.at(-1)).toEqual({ mcpServers: [BUILTIN_MCP_ID, "mcps_b2"] });
  value = { mcpServers: [BUILTIN_MCP_ID, "mcps_b2"] };
  let opened = 0;
  await act(async () => {
    setMcpSettingsOpener(() => opened++);
    root!.render(<McpSection value={value} onChange={(p) => patches.push(p)} read={read} />);
  });
  expect(host.querySelector('[data-mcp-server="mcps_a1"]')?.hasAttribute("data-mcp-on")).toBe(false);
  await act(async () => (host.querySelector(".cloud-options-mcp-manage") as HTMLElement).click());
  expect(opened).toBe(1);
});
