import { describe, expect, test } from "bun:test";
import { isUnsupported, readWorktreeProjects } from "../src/pages/settings/store";
import { readExtensionSettings } from "../src/pages/settings/extensionSettings";

describe("Wave 94 — settings store single-pass worktree projects & hoisted unsupported regex", () => {
  test("readWorktreeProjects filters missing entries and attaches saved recipes and repos", () => {
    const result = readWorktreeProjects({
      projects: [
        { path: "/repo/a", name: "Repo A", state: "ok" },
        { path: "/repo/missing", name: "Gone", state: "missing" },
        { path: "/repo/b", state: "ok" },
        null,
      ],
      repos: {},
    });
    expect(result).toEqual([
      { path: "/repo/a", name: "Repo A" },
      { path: "/repo/b", name: "/repo/b" },
    ]);
    expect(isUnsupported({ code: "unknown_op", message: "" })).toBe(true);
    expect(isUnsupported({ code: "foo.operation.unsupported", message: "" })).toBe(true);
    expect(isUnsupported({ code: "invalid_arg", message: "" })).toBe(false);
  });
});

describe("Wave 94 — extensionSettings direct property iteration", () => {
  test("readExtensionSettings parses manifest schemas without Object.entries/flatMap", () => {
    const apps = readExtensionSettings({
      apps: [
        {
          app: "demo",
          name: "Demo App",
          enabled: true,
          schema: {
            properties: {
              flag: { type: "boolean", title: "Enable flag", default: true },
              bad: { type: "object" },
            },
          },
          values: { flag: false },
        },
        {
          app: "empty",
          schema: { properties: {} },
        },
      ],
    });
    expect(apps.length).toBe(1);
    expect(apps[0]!.app).toBe("demo");
    expect(apps[0]!.settings.length).toBe(1);
    expect(apps[0]!.settings[0]!.key).toBe("flag");
  });
});
