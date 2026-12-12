import { describe, expect, it } from "vitest";
import { platformUserIdFor } from "../src/machine";
import { COMMAND_MAX } from "../src/remoteCommands";
import { Device, STACK_PROJECT, mockOutbound, platformMachines, rawCall, signIn } from "./helpers";

/** A Linux desktop the person joined, signed in with its machine credential and registered. */
async function joinedDesktop(person: { userId: string; sub: string }) {
  const credential = `cmm_${crypto.randomUUID().replace(/-/g, "")}`;
  platformMachines.set(credential, {
    machineId: `machine_${crypto.randomUUID().slice(0, 8)}`,
    teamId: "team_01",
    userId: await platformUserIdFor(STACK_PROJECT, person.sub),
    expiresAt: new Date(Date.now() + 30 * 24 * 3600 * 1000).toISOString(),
  });
  const desktop = await Device.create({ userId: person.userId, session: "" }, "linux-desktop", "linux");
  mockOutbound();
  const res = await rawCall("POST", "/v1/auth/machine", { body: { credential, deviceId: desktop.id } });
  expect(res.status, JSON.stringify(res.json)).toBe(200);
  const machine = await Device.create({ userId: res.json.userId, session: res.json.session }, "linux-desktop", "linux");
  Object.assign(machine, { id: desktop.id, signing: desktop.signing, signingKey: desktop.signingKey, agreementKey: desktop.agreementKey });
  await machine.register();
  return machine;
}

const RUN = { verb: "create-workspace", action: "command", command: "uname -a", result: "ok", viewerMachine: "Studio" };

describe("remote command audit (POST /v1/audit/remote-commands)", () => {
  it("a joined machine records a command it ran for the person's Mac; History shows it on both", async () => {
    const person = await signIn();
    const mac = await Device.create(person, "Studio", "macos");
    await mac.register();
    const machine = await joinedDesktop(person);

    const posted = await machine.call("POST", "/v1/audit/remote-commands", RUN);
    expect(posted.status, JSON.stringify(posted.json)).toBe(200);

    const opened = await machine.call("POST", "/v1/audit/remote-commands", { verb: "new-tab", action: "terminal_opened", result: "no_reply", viewerMachine: "Studio" });
    expect(opened.status, JSON.stringify(opened.json)).toBe(200);

    for (const reader of [mac, machine]) {
      const device = reader === mac ? mac.id : machine.id;
      const entries = (await mac.call("GET", `/v1/audit?device=${device}`)).json.entries.filter((e: any) => e.event === "remote_command");
      expect(entries).toHaveLength(2);
      const ran = entries.find((e: any) => JSON.parse(e.detail).action === "command");
      expect(ran).toMatchObject({ hostId: machine.id, hostName: "linux-desktop", viewerId: mac.id, viewerName: "Studio", scope: "full" });
      expect(JSON.parse(ran.detail)).toEqual({ action: "command", verb: "create-workspace", command: "uname -a", result: "ok", by: "Studio" });
    }
  });

  it("the entry's host is always the caller: a device cannot write about another's terminals", async () => {
    const person = await signIn();
    const mac = await Device.create(person, "Studio", "macos");
    await mac.register();
    const machine = await joinedDesktop(person);
    const res = await mac.call("POST", "/v1/audit/remote-commands", { ...RUN, hostId: machine.id, viewerMachine: "linux-desktop" });
    expect(res.status).toBe(200);
    const entry = (await mac.call("GET", "/v1/audit")).json.entries.find((e: any) => e.event === "remote_command");
    expect(entry).toMatchObject({ hostId: mac.id, viewerId: machine.id });
  });

  it("an unknown or ambiguous asking machine keeps its name in the detail, with no viewer", async () => {
    const person = await signIn();
    const machine = await joinedDesktop(person);
    for (const name of ["Twin", "Twin"]) await (await Device.create(person, name, "macos")).register();
    await machine.call("POST", "/v1/audit/remote-commands", { ...RUN, viewerMachine: "Twin" });
    await machine.call("POST", "/v1/audit/remote-commands", { ...RUN, viewerMachine: "nobody-here" });
    const entries = (await machine.call("GET", "/v1/audit")).json.entries.filter((e: any) => e.event === "remote_command");
    expect(entries.map((e: any) => e.viewerId)).toEqual([null, null]);
    expect(entries.map((e: any) => JSON.parse(e.detail).by).sort()).toEqual(["Twin", "nobody-here"]);
  });

  it("refuses a malformed entry", async () => {
    const person = await signIn();
    const machine = await joinedDesktop(person);
    const bad = [
      { ...RUN, action: "keystrokes" },
      { ...RUN, verb: "send-text" },
      { ...RUN, result: "maybe" },
      { ...RUN, command: undefined },
      { ...RUN, action: "terminal_opened" },
      { ...RUN, command: "x".repeat(COMMAND_MAX + 1) },
      { ...RUN, viewerMachine: "m".repeat(129) },
    ];
    for (const body of bad) {
      const res = await machine.call("POST", "/v1/audit/remote-commands", body);
      expect(res.status, JSON.stringify(body).slice(0, 80)).toBe(400);
    }
  });

  it("is refused without the account's device signature", async () => {
    const res = await rawCall("POST", "/v1/audit/remote-commands", { body: RUN });
    expect(res.status).toBe(401);
  });
});
