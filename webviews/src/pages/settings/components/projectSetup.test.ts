import { expect, test } from "bun:test";
import type { CloudEnvironment } from "../../cloud/environmentModel";
import { mockCmuxAccount } from "../mockProvider";
import { cmuxSignedIn, orderedEnvironments, projectSetupAccess, selectedEnvironment } from "./projectSetup";

test("the account row's buttons say whether cmux is signed in", () => {
  expect(cmuxSignedIn(mockCmuxAccount.signedIn)).toBe(true);
  expect(cmuxSignedIn(mockCmuxAccount.signedOut)).toBe(false);
  // A sign-in still running is not signed in.
  expect(cmuxSignedIn(mockCmuxAccount.signingIn)).toBe(false);
  expect(cmuxSignedIn(undefined)).toBeUndefined();
  expect(cmuxSignedIn({ ...mockCmuxAccount.signedIn, buttons: [] })).toBeUndefined();
});

test("the page opens only for a signed-in account", () => {
  expect(projectSetupAccess(mockCmuxAccount.signedIn, true)).toBe("open");
  expect(projectSetupAccess(mockCmuxAccount.signedOut, true)).toBe("signIn");
  expect(projectSetupAccess(mockCmuxAccount.signingIn, false)).toBe("signIn");
  // Not read yet: wait, and ask for nothing.
  expect(projectSetupAccess(undefined, false)).toBe("checking");
  // Read, but a row that proves nothing: held, never opened on a guess.
  expect(projectSetupAccess({ ...mockCmuxAccount.signedIn, buttons: [] }, true)).toBe("signIn");
  // An older host with no account row: the app's own refusal decides (`cloud_disabled`).
  expect(projectSetupAccess(undefined, true)).toBe("open");
});

const environment = (id: string, name: string, extra: Partial<CloudEnvironment> = {}): CloudEnvironment => ({
  id,
  scope: "personal",
  name,
  is_default: false,
  setup_script: null,
  env_vars: [],
  secrets: [],
  network: { mode: "full", package_managers: true, domains: [] },
  created_at: "2026-12-01T00:00:00Z",
  updated_at: "2026-12-01T00:00:00Z",
  updated_by: "user_example",
  ...extra,
});

test("the Default comes first, then personal before team, then by name", () => {
  const rows = orderedEnvironments([
    environment("t", "alpha", { scope: "team" }),
    environment("b", "beta"),
    environment("d", "Default", { is_default: true }),
    environment("a", "alpha"),
  ]);
  expect(rows.map((row) => row.id)).toEqual(["d", "a", "b", "t"]);
});

test("the picked environment shows while it is listed, else the Default", () => {
  const rows = [environment("d", "Default", { is_default: true }), environment("a", "api")];
  expect(selectedEnvironment(rows, "a")?.id).toBe("a");
  expect(selectedEnvironment(rows, null)?.id).toBe("d");
  expect(selectedEnvironment(rows, "gone")?.id).toBe("d");
  expect(selectedEnvironment([environment("a", "api")], null)?.id).toBe("a");
  expect(selectedEnvironment([], null)).toBeUndefined();
});
