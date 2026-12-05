import { expect, test } from "bun:test";
import type { CloudEnvironment } from "../../pages/cloud/environmentModel";
import {
  environmentRowPick,
  environmentRowPicked,
  environmentRows,
  listedTeam,
  pickedEnvironmentName,
} from "./cloudTeamEnvironments";

const environment = (id: string, name: string, extra: Partial<CloudEnvironment> = {}) =>
  ({ id, name, scope: "team", is_default: false, ...extra }) as CloudEnvironment;

// cmux#74463: the folder menu's environments are the listed team's, its Default first and named as Auto.
test("the team's Default leads and is Auto; the rest follow by name", () => {
  const rows = environmentRows([
    environment("env_z", "zeta"),
    environment("env_d", "Default", { is_default: true }),
    environment("env_a", "api"),
  ]);
  expect(rows.map((row) => row.name)).toEqual(["Default", "api", "zeta"]);
  expect(environmentRowPick(rows[0]!)).toBe("auto");
  expect(environmentRowPick(rows[1]!)).toBe("env_a");
  expect(environmentRowPicked(rows[0]!, "auto")).toBe(true);
  expect(environmentRowPicked(rows[1]!, "auto")).toBe(false);
  expect(environmentRowPicked(rows[1]!, "env_a")).toBe(true);
  expect(pickedEnvironmentName(rows, "auto")).toBeUndefined();
  expect(pickedEnvironmentName(rows, "env_z")).toBe("zeta");
  expect(pickedEnvironmentName(rows, "env_gone")).toBeUndefined();
});

test("the listed team is the picked one the account has, else the active one", () => {
  const teams = [
    { id: "team_me", name: "Personal", personal: true, active: true },
    { id: "team_acme", name: "Acme", personal: false, active: false },
  ];
  expect(listedTeam(teams, undefined)).toBe("team_me");
  expect(listedTeam(teams, "team_acme")).toBe("team_acme");
  expect(listedTeam(teams, "team_left")).toBe("team_me");
  expect(listedTeam([], undefined)).toBeUndefined();
});
