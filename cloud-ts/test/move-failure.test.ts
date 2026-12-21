import { expect, test } from "bun:test";
import { failureOf } from "../apps/cmux-bridge/src/moves.ts";
import { CloudError } from "../packages/client/src/index.ts";

test("a move the server refused keeps the refusal's details, so `move --json` and the app show why", () => {
  const edge = { host: "coderouter.cmux.internal", addr: "none", curl: "6", kick: "unresolved" };
  const refused = new CloudError(502, "Codex is not set up for Cloud", false, { code: "cloud_setup_required", details: { family: "codex", reason: "team-unreachable", edge } });
  expect(failureOf(refused)).toEqual({ code: "http_502", message: "Codex is not set up for Cloud", details: { family: "codex", reason: "team-unreachable", edge } });
  // A structured record refusal keeps its server code; a plain 404 still identifies a missing route.
  expect(failureOf(new CloudError(404, "no such chat", false, { code: "not_found" }))).toEqual({ code: "not_found", message: "no such chat" });
  expect(failureOf(new CloudError(404, "Not Found", true))).toEqual({ code: "http_404", message: "Not Found" });
  // No details: the failure is as before.
  expect(failureOf(new CloudError(502, "boom"))).toEqual({ code: "http_502", message: "boom" });
  expect(failureOf(new CloudError(409, "a turn is running"))).toEqual({ code: "busy", message: "a turn is running" });
});
