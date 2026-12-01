#!/usr/bin/env node
// Copyright 2026 Manaflow, Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
/**
 * Writes the package.json and pnpm-workspace.yaml of the runtime stage: the server's bundler
 * externals (native addons and filesystem-loaded packages) for one target, installed hoisted so the
 * bundled `bin.mjs` resolves them from `server/node_modules`. Called by build-bundle.sh after the
 * engine workspace is installed (it reads `yaml` from there).
 *
 *   node scripts/stage-runtime.ts <stage-dir> <os> <cpu>      os: darwin|linux, cpu: arm64|x64
 *
 * Mirrors the upstream release archive stage (see UPSTREAM.md): same external list
 * (scripts/lib/cli-external-packages.ts), fff platform binary, patches and overrides.
 */
import { copyFileSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

import { selectCliRuntimeExternalDependencies } from "./lib/cli-external-packages.ts";

const engineDir = join(dirname(fileURLToPath(import.meta.url)), "..");
const require = createRequire(join(engineDir, "apps/server/package.json"));
const YAML = require("yaml") as {
  parse(text: string): unknown;
  stringify(value: unknown): string;
};

const [stageDir, os, cpu] = process.argv.slice(2);
if (!stageDir || (os !== "darwin" && os !== "linux") || (cpu !== "arm64" && cpu !== "x64")) {
  console.error("usage: stage-runtime.ts <stage-dir> <darwin|linux> <arm64|x64>");
  process.exit(2);
}

interface WorkspaceConfig {
  readonly catalog?: Record<string, string>;
  readonly overrides?: Record<string, string>;
  readonly patchedDependencies?: Record<string, string>;
  readonly allowBuilds?: Record<string, boolean>;
}

const workspace = YAML.parse(
  readFileSync(join(engineDir, "pnpm-workspace.yaml"), "utf8"),
) as WorkspaceConfig;
const catalog = workspace.catalog ?? {};
const rootPackage = JSON.parse(readFileSync(join(engineDir, "package.json"), "utf8")) as {
  packageManager: string;
};
const serverPackage = JSON.parse(
  readFileSync(join(engineDir, "apps/server/package.json"), "utf8"),
) as { version: string; dependencies: Record<string, string> };

function resolveCatalog(name: string, spec: string): string {
  if (spec !== "catalog:") return spec;
  const resolved = catalog[name];
  if (resolved === undefined) throw new Error(`No catalog entry for ${name}.`);
  return resolved;
}

const dependencies: Record<string, string> = Object.fromEntries(
  Object.entries(selectCliRuntimeExternalDependencies(serverPackage.dependencies)).map(
    ([name, spec]) => [name, resolveCatalog(name, spec)],
  ),
);
const fffVersion = dependencies["@ff-labs/fff-node"];
if (fffVersion === undefined) throw new Error("apps/server must depend on @ff-labs/fff-node.");
if (os === "darwin") {
  dependencies[`@ff-labs/fff-bin-darwin-${cpu}`] = fffVersion;
} else {
  for (const libc of ["gnu", "musl"]) dependencies[`@ff-labs/fff-bin-linux-${cpu}-${libc}`] = fffVersion;
}

// A patch applies only to a package the stage installs.
const patchedDependencies = Object.fromEntries(
  Object.entries(workspace.patchedDependencies ?? {}).filter(([key]) => {
    const at = key.lastIndexOf("@");
    return Object.hasOwn(dependencies, at > 0 ? key.slice(0, at) : key);
  }),
);
const overrides = Object.fromEntries(
  Object.entries(workspace.overrides ?? {}).map(([name, spec]) => {
    const target = name.split(">").at(-1) ?? name;
    return [name, resolveCatalog(target.replace(/@[^@/]+$/, ""), spec)];
  }),
);
const allowBuilds = { ...workspace.allowBuilds };
// darwin node-pty ships N-API prebuilds; a source build there would target the build host.
// Linux has no prebuild, so node-pty compiles against the build host's Node (same version as the
// bundled one): build-bundle.sh refuses a linux target whose arch is not the host's.
if (os === "darwin") allowBuilds["node-pty"] = false;

mkdirSync(stageDir, { recursive: true });
writeFileSync(
  join(stageDir, "package.json"),
  `${JSON.stringify(
    {
      name: "cmux-engine-runtime",
      version: serverPackage.version,
      private: true,
      packageManager: rootPackage.packageManager,
      dependencies,
    },
    null,
    2,
  )}\n`,
);
writeFileSync(
  join(stageDir, "pnpm-workspace.yaml"),
  YAML.stringify({
    supportedArchitectures:
      os === "linux" ? { os: [os], cpu: [cpu], libc: ["glibc"] } : { os: [os], cpu: [cpu] },
    allowBuilds,
    ...(Object.keys(patchedDependencies).length > 0 ? { patchedDependencies } : {}),
    overrides,
    nodeLinker: "hoisted",
  }),
);
if (Object.keys(patchedDependencies).length > 0) {
  mkdirSync(join(stageDir, "patches"), { recursive: true });
  for (const patch of Object.values(patchedDependencies)) {
    copyFileSync(join(engineDir, patch), join(stageDir, patch));
  }
}
console.log(
  `[stage-runtime] ${os}-${cpu}: ${Object.keys(dependencies).sort().join(", ")}`,
);
