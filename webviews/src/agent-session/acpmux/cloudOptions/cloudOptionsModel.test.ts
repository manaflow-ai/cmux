import { expect, test } from "bun:test";
import { cloudTeamsFromReply } from "../cloudMachines";
import type { CloudPlanView } from "../cloudPlans";
import { cloudStartFingerprint, startCloudChat, type CloudStart } from "../cloudRun";
import { mergeCloudOptions } from "./chatCloudOptions";
import {
  allowedSize,
  cloudOptionsFace,
  cloudOptionsForSend,
  cloudSizeRows,
  cloudSnapshotsFromReply,
  sendableEnvVars,
  upgradePlanFor,
} from "./cloudOptionsModel";

const plus: CloudPlanView = { state: "active", id: "next_plus", maxSize: "md" };
const unknown: CloudPlanView = { state: "unknown", id: null, maxSize: null };
const teams = [
  { id: "team_00000000000000000000", name: "Personal", personal: true, active: true },
  { id: "acme", name: "Acme", personal: false, active: false },
];

test("sizes past the plan's largest are locked and name the smallest plan that includes them", () => {
  expect(cloudSizeRows(plus)).toEqual([
    { size: "sm", locked: false },
    { size: "md", locked: false },
    { size: "lg", locked: true, upgradePlan: "next_pro" },
    { size: "xl", locked: true, upgradePlan: "next_max" },
    { size: "2xl", locked: true },
  ]);
  expect(upgradePlanFor("md")).toBe("next_plus");
  // cmux NEXT Max stops at 16 vCPU (cmux-platform PAID_PLAN_LIMITS): no plan the card offers makes 2XL.
  expect(upgradePlanFor("xl")).toBe("next_max");
  expect(upgradePlanFor("2xl")).toBeUndefined();
});

test("no Cloud plan locks every size, each naming the smallest plan that includes it", () => {
  expect(cloudSizeRows({ state: "none", id: null, maxSize: null })).toEqual([
    { size: "sm", locked: true, upgradePlan: "next_plus" },
    { size: "md", locked: true, upgradePlan: "next_plus" },
    { size: "lg", locked: true, upgradePlan: "next_pro" },
    { size: "xl", locked: true, upgradePlan: "next_max" },
    { size: "2xl", locked: true },
  ]);
});

test("a plan that names no largest size locks nothing (the server decides)", () => {
  expect(cloudSizeRows(unknown).every((row) => !row.locked)).toBe(true);
  expect(cloudSizeRows({ state: "active", id: "x", maxSize: null }).every((row) => !row.locked)).toBe(true);
});

test("a picked size the plan no longer allows goes as none, so the default applies", () => {
  expect(allowedSize("lg", plus)).toBeUndefined();
  expect(allowedSize("md", plus)).toBe("md");
  expect(allowedSize("huge", plus)).toBeUndefined();
  expect(allowedSize("2xl", unknown)).toBe("2xl");
});

test("the send names the team only when it is not the active one, and a size the plan allows", () => {
  expect(cloudOptionsForSend({ team: "acme", size: "sm", snapshot: "snap_1" }, plus, teams)).toEqual({
    team: "acme",
    size: "sm",
    snapshot: "snap_1",
  });
  expect(cloudOptionsForSend({ team: teams[0]!.id, size: "xl" }, plus, teams)).toEqual({});
  expect(cloudOptionsForSend({}, plus, teams)).toEqual({});
  expect(cloudOptionsForSend({ mcpServers: [] }, plus, teams)).toEqual({ mcpServers: [] });
});

test("only variables with a valid name go, one per name and scope; folder entries by secretRef only", () => {
  expect(
    sendableEnvVars([
      { name: "API_URL", secretRef: "folder:.env#API_URL", value: "leak", scope: "folder" },
      { name: "API_URL", secretRef: "folder:.env.local#API_URL", scope: "folder" },
      { name: "PLAIN", value: "no-ref", scope: "folder" },
      { name: "API_URL", value: "db", secretRef: "env:e1", scope: "dependency" },
      { name: "1BAD", value: "x", scope: "dependency" },
      { name: "EMPTY", scope: "dependency" },
      { name: " TOKEN ", secretRef: "env:e2", scope: "dependency" },
    ]),
  ).toEqual([
    { name: "API_URL", scope: "folder", secretRef: "folder:.env.local#API_URL" },
    { name: "API_URL", scope: "dependency", value: "db", secretRef: "env:e1" },
    { name: "TOKEN", scope: "dependency", secretRef: "env:e2" },
  ]);
});

test("the environment section's pick goes with the send; Auto names none", () => {
  expect(cloudOptionsForSend({ environment: "env_1" }, plus, teams).environment).toBe("env_1");
  expect(cloudOptionsForSend({ environment: "auto" }, plus, teams).environment).toBeUndefined();
});

test("the chip names the picked team, size and snapshot, or nothing when nothing is picked", () => {
  expect(cloudOptionsFace({}, teams)).toBeUndefined();
  expect(cloudOptionsFace({ team: "acme", size: "lg" }, teams)).toBe("Acme · L");
  expect(cloudOptionsFace({ team: teams[0]!.id, size: "2xl", snapshot: "s" }, teams, "nightly")).toBe("2XL · nightly");
});

test("snapshots read from a wrapped or bare list, newest first, malformed rows dropped", () => {
  const rows = [
    { id: "a", name: "old", createdAt: "2026-01-01T00:00:00Z" },
    { id: "b", created_at: "2026-11-01T00:00:00Z" },
    { name: "no id" },
    null,
  ];
  expect(cloudSnapshotsFromReply({ snapshots: rows })).toEqual([
    { id: "b", name: "b", createdAt: "2026-11-01T00:00:00Z" },
    { id: "a", name: "old", createdAt: "2026-01-01T00:00:00Z" },
  ]);
  expect(cloudSnapshotsFromReply(rows).map((row) => row.id)).toEqual(["b", "a"]);
  expect(cloudSnapshotsFromReply(undefined)).toEqual([]);
});

test("the reply's teams become rows with the active one marked, by id first", () => {
  const reply = [
    { id: "t1", name: " Acme ", personal: false },
    { id: "t2", name: "Acme" },
    { id: "", name: "bad" },
  ];
  expect(cloudTeamsFromReply({ id: "t2", name: "Acme" }, reply)).toEqual([
    { id: "t1", name: "Acme", personal: false, active: false },
    { id: "t2", name: "Acme", personal: false, active: true },
  ]);
  expect(cloudTeamsFromReply({ name: "Acme" }, reply).map((row) => row.active)).toEqual([true, true]);
  expect(cloudTeamsFromReply(undefined, undefined)).toEqual([]);
});

test("a patch that sets a field to undefined clears it", () => {
  expect(mergeCloudOptions({ team: "acme", size: "lg" }, { size: undefined, snapshot: "s" })).toEqual({
    team: "acme",
    snapshot: "s",
  });
});

test("cloud.startChat carries size, snapshot, variables and MCP servers when picked, nothing when not", async () => {
  const calls: Record<string, unknown>[] = [];
  const call = async (_method: string, params: Record<string, unknown>) => {
    calls.push(params);
    return {};
  };
  const start: CloudStart = {
    task: "hi",
    home: true,
    size: "lg",
    snapshot: "snap_1",
    envVars: [{ name: "A", value: "1", scope: "folder" }],
    mcpServers: ["linear"],
  };
  await startCloudChat(call, start, "k1");
  await startCloudChat(call, { task: "hi", home: true }, "k2");
  expect(calls[0]).toMatchObject({
    size: "lg",
    snapshot: "snap_1",
    envVars: [{ name: "A", value: "1", scope: "folder" }],
    mcpServers: ["linear"],
  });
  for (const field of ["size", "snapshot", "envVars", "mcpServers"]) expect(calls[1]).not.toHaveProperty(field);
});

test("another size or snapshot is another start key; none keeps the old one", () => {
  const base: CloudStart = { task: "hi", home: true };
  expect(cloudStartFingerprint({ ...base })).toBe(cloudStartFingerprint(base));
  expect(cloudStartFingerprint({ ...base, size: "lg" })).not.toBe(cloudStartFingerprint(base));
  expect(cloudStartFingerprint({ ...base, snapshot: "s" })).not.toBe(cloudStartFingerprint(base));
  expect(cloudStartFingerprint({ ...base, size: "lg" })).not.toBe(cloudStartFingerprint({ ...base, size: "xl" }));
});
