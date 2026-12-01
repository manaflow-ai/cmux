import { describe, expect, test } from "bun:test";
import type { CloudEnvironment } from "../../../pages/cloud/environmentModel";
import {
  dependencyEnvironments,
  dependencyPicked,
  envVarsForStart,
  folderPicked,
  readFolderEnv,
  withAllFolder,
  withDependency,
  withFolder,
  type CloudEnvVar,
} from "./envVars";

function environment(id: string, vars: Record<string, string>): CloudEnvironment {
  return {
    id,
    scope: "personal",
    name: id,
    is_default: false,
    setup_script: null,
    env_vars: Object.entries(vars).map(([name, value]) => ({ name, value })),
    secrets: [{ name: "HIDDEN", updated_at: "" }],
    network: { mode: "full", package_managers: true, domains: [] },
    created_at: "",
    updated_at: "",
    updated_by: "",
  };
}

describe("folder variables", () => {
  test("a plain pick is a reference to the file, never a value; secret-shaped folder vars are refused", () => {
    const vars = withFolder(undefined, { name: "PORT", file: ".env.local", secret: false }, true);
    expect(vars).toEqual([{ name: "PORT", scope: "folder", secretRef: "folder:.env.local#PORT" }]);
    expect(folderPicked(vars, "PORT")).toBe(true);
    expect(withFolder(vars, { name: "PORT", file: ".env.local", secret: false }, false)).toEqual([]);

    // Credential-shaped or secret-flagged local .env entries never enter plaintext VM delivery.
    expect(withFolder(undefined, { name: "API_KEY", file: ".env.local", secret: true }, true)).toEqual([]);
    expect(withFolder(undefined, { name: "OPENAI_API_KEY", file: ".env.local", secret: false }, true)).toEqual([]);
  });

  test("include all picks only plain variables and clears them", () => {
    const variables = [
      { name: "PORT", file: ".env", secret: false },
      { name: "NODE_ENV", file: ".env", secret: false },
      { name: "STRIPE_SECRET", file: ".env", secret: true },
    ];
    const all = withAllFolder(withFolder(undefined, variables[0]!, true), variables, true);
    expect(all.map((v) => v.name)).toEqual(["PORT", "NODE_ENV"]);
    expect(withAllFolder(all, variables, false)).toEqual([]);
  });

  test("the start strips any value a folder entry holds and drops secret-shaped folder names", () => {
    const vars: CloudEnvVar[] = [
      { name: "PORT", scope: "folder", secretRef: "folder:.env#PORT", value: "leak" },
      { name: "GITHUB_TOKEN", scope: "folder", secretRef: "folder:.env#GITHUB_TOKEN" },
      { name: "B", scope: "dependency", value: "plain", secretRef: "env:e1" },
    ];
    expect(envVarsForStart(vars)).toEqual([
      { name: "PORT", scope: "folder", secretRef: "folder:.env#PORT" },
      { name: "B", scope: "dependency", value: "plain", secretRef: "env:e1" },
    ]);
    expect(envVarsForStart([])).toBeUndefined();
  });

  test("reads names from the host and drops malformed rows", async () => {
    const calls: unknown[] = [];
    const answer = await readFolderEnv(async (method, params) => {
      calls.push([method, params]);
      return { files: [".env", 3], variables: [{ name: "A", file: ".env", secret: false }, { name: 1 }] };
    }, "/repo");
    expect(calls).toEqual([["cloud.folderEnv.read", { cwd: "/repo" }]]);
    expect(answer).toEqual({ files: [".env"], variables: [{ name: "A", file: ".env", secret: false }] });
  });
});

describe("dependency variables", () => {
  const api = environment("env_api", { API_URL: "http://api", SHARED: "api" });
  const web = environment("env_web", { SHARED: "web" });

  test("lists other environments with variables", () => {
    const empty = environment("env_empty", {});
    expect(dependencyEnvironments([api, web, empty], "env_web").map((e) => e.id)).toEqual(["env_api"]);
  });

  test("attaches plain variables only, the last attached winning a shared name", () => {
    let vars = withDependency(undefined, api, true);
    expect(vars.map((v) => v.name)).toEqual(["API_URL", "SHARED"]);
    expect(vars.some((v) => v.name === "HIDDEN")).toBe(false);
    vars = withDependency(vars, web, true);
    expect(vars.filter((v) => v.name === "SHARED")).toEqual([
      { name: "SHARED", value: "web", scope: "dependency", secretRef: "env:env_web" },
    ]);
    expect(dependencyPicked(vars, "env_api")).toBe(true);
    expect(withDependency(vars, api, false).map((v) => v.name)).toEqual(["SHARED"]);
  });
});
