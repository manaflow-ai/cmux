#!/usr/bin/env node
// Stages the minimal runtime-external package.json + pnpm-workspace.yaml for
// agent-engine/apps/server (matching agent-engine/scripts/lib/cli-external-packages.ts)
// and prunes build metadata + foreign platform prebuilds after `pnpm install --prod`.
import fs from "node:fs";
import path from "node:path";
import { createRequire } from "node:module";

const CLI_RUNTIME_EXTERNAL_PREFIXES = [
  "@cursor/sdk",
  "playwright-core",
  "node-pty",
  "ffi-rs",
  "@yuuang/",
  "@ff-labs/",
  "transcribe-cpp",
  "@transcribe-cpp/",
  "koffi",
  "@koromix/",
  "@napi-rs/keyring",
  "node-gyp-build",
  "node-addon-api",
  "bufferutil",
  "utf-8-validate",
];

const CURSOR_RUNTIME_DEPENDENCIES = [
  "@bufbuild/protobuf",
  "@connectrpc/connect",
  "@connectrpc/connect-node",
  "@connectrpc/connect-web",
  "@statsig/js-client",
  "@statsig/client-core",
  "zod",
  "undici",
  "@fastify/busboy",
];

function isRuntimeExternalCliDependency(id) {
  return (
    CLI_RUNTIME_EXTERNAL_PREFIXES.some((prefix) => id.startsWith(prefix)) ||
    CURSOR_RUNTIME_DEPENDENCIES.some((name) => id === name || id.startsWith(`${name}/`))
  );
}

function resolveCatalogDependencies(dependencies, catalog, label) {
  const out = {};
  for (const [name, spec] of Object.entries(dependencies ?? {})) {
    if (typeof spec !== "string" || !spec.startsWith("catalog:")) {
      out[name] = spec;
      continue;
    }
    const catalogKey = spec.slice("catalog:".length).trim();
    const selector = name.split(">").at(-1) ?? name;
    const versionIndex = selector.indexOf("@", 1);
    const packageName = versionIndex === -1 ? selector : selector.slice(0, versionIndex);
    const lookupKey = catalogKey.length > 0 ? catalogKey : packageName;
    const resolved = catalog[lookupKey];
    if (typeof resolved !== "string" || resolved.length === 0) {
      throw new Error(`Unable to resolve '${spec}' for ${label} dependency '${name}' (key '${lookupKey}')`);
    }
    out[name] = resolved;
  }
  return out;
}

function getPatchedPackageName(patchKey) {
  const at = patchKey.lastIndexOf("@");
  return at > 0 ? patchKey.slice(0, at) : patchKey;
}

function parseArgs(argv) {
  const args = {};
  for (let i = 0; i < argv.length; i += 1) {
    const key = argv[i];
    if (!key.startsWith("--")) {
      throw new Error(`Unexpected argument: ${key}`);
    }
    const name = key.slice(2);
    if (name === "prepare" || name === "prune") {
      args.mode = name;
      continue;
    }
    const val = argv[i + 1];
    if (val === undefined) {
      throw new Error(`Missing value for ${key}`);
    }
    args[name] = val;
    i += 1;
  }
  return args;
}

function removeNestedDirsNamed(rootDir, targetName) {
  if (!fs.existsSync(rootDir)) return;
  for (const entry of fs.readdirSync(rootDir, { withFileTypes: true })) {
    const full = path.join(rootDir, entry.name);
    if (entry.name === targetName) {
      fs.rmSync(full, { recursive: true, force: true });
      continue;
    }
    if (entry.isDirectory()) {
      removeNestedDirsNamed(full, targetName);
    }
  }
}

function removeSourceMaps(rootDir) {
  if (!fs.existsSync(rootDir)) return;
  for (const entry of fs.readdirSync(rootDir, { withFileTypes: true })) {
    const full = path.join(rootDir, entry.name);
    if (entry.isDirectory()) {
      removeSourceMaps(full);
    } else if (entry.isFile() && entry.name.endsWith(".map")) {
      fs.rmSync(full, { force: true });
    }
  }
}

const args = parseArgs(process.argv.slice(2));
const engineRoot = path.resolve(args["engine-root"] ?? "");
const stageDir = path.resolve(args["stage-dir"] ?? "");
const targetOs = args["target-os"] ?? "darwin";
const targetCpu = args["target-cpu"] ?? "arm64";
const hostOs = args["host-os"] ?? process.platform;

if (!args.mode || !engineRoot || !stageDir) {
  console.error(
    "Usage: stage-agent-server-externals.mjs (--prepare|--prune) --engine-root DIR --stage-dir DIR [--target-os darwin] [--target-cpu arm64] [--host-os linux]",
  );
  process.exit(2);
}

const serverPkgPath = path.join(engineRoot, "apps/server/package.json");
const serverPkg = JSON.parse(fs.readFileSync(serverPkgPath, "utf8"));

if (args.mode === "prepare") {
  const rootPkg = JSON.parse(fs.readFileSync(path.join(engineRoot, "package.json"), "utf8"));
  const requireFromServer = createRequire(serverPkgPath);
  const YAML = requireFromServer("yaml");
  const workspace = YAML.parse(fs.readFileSync(path.join(engineRoot, "pnpm-workspace.yaml"), "utf8")) ?? {};
  const catalog = workspace.catalog ?? {};

  const serverDeps = resolveCatalogDependencies(serverPkg.dependencies ?? {}, catalog, "apps/server");
  const dependencies = {};
  for (const [name, spec] of Object.entries(serverDeps)) {
    if (isRuntimeExternalCliDependency(name)) {
      dependencies[name] = spec;
    }
  }

  const fffVersion = serverDeps["@ff-labs/fff-node"];
  if (fffVersion) {
    if (targetOs === "darwin") {
      dependencies[`@ff-labs/fff-bin-darwin-${targetCpu}`] = fffVersion;
    } else if (targetOs === "linux") {
      dependencies[`@ff-labs/fff-bin-linux-${targetCpu}-gnu`] = fffVersion;
    }
  }

  const patchedDependencies = {};
  for (const [patchKey, patchRel] of Object.entries(workspace.patchedDependencies ?? {})) {
    if (Object.hasOwn(dependencies, getPatchedPackageName(patchKey))) {
      patchedDependencies[patchKey] = patchRel;
    }
  }

  const overrides = resolveCatalogDependencies(workspace.overrides ?? {}, catalog, "overrides");
  const allowBuilds = { ...(workspace.allowBuilds ?? {}) };
  // Cross-staging for macOS on Linux must not invoke Linux node-gyp for node-pty;
  // node-pty already ships darwin-arm64 prebuilds in its tarball.
  if (hostOs !== targetOs) {
    allowBuilds["node-pty"] = false;
  }

  fs.mkdirSync(stageDir, { recursive: true });
  fs.writeFileSync(
    path.join(stageDir, "package.json"),
    `${JSON.stringify(
      {
        name: "cmux-agent-server-runtime",
        version: serverPkg.version ?? "0.0.0",
        private: true,
        type: "module",
        ...(rootPkg.packageManager ? { packageManager: rootPkg.packageManager } : {}),
        dependencies,
      },
      null,
      2,
    )}\n`,
  );

  const stageWorkspace = {
    nodeLinker: "hoisted",
    supportedArchitectures: {
      os: [targetOs],
      cpu: [targetCpu],
      ...(targetOs === "linux" ? { libc: ["glibc"] } : {}),
    },
    ...(Object.keys(allowBuilds).length > 0 ? { allowBuilds } : {}),
    ...(Object.keys(patchedDependencies).length > 0 ? { patchedDependencies } : {}),
    ...(Object.keys(overrides).length > 0 ? { overrides } : {}),
    ...(Array.isArray(workspace.minimumReleaseAgeExclude)
      ? { minimumReleaseAgeExclude: workspace.minimumReleaseAgeExclude }
      : {}),
  };
  fs.writeFileSync(path.join(stageDir, "pnpm-workspace.yaml"), YAML.stringify(stageWorkspace));

  for (const patchRel of Object.values(patchedDependencies)) {
    const src = path.join(engineRoot, patchRel);
    const dst = path.join(stageDir, patchRel);
    fs.mkdirSync(path.dirname(dst), { recursive: true });
    fs.copyFileSync(src, dst);
  }

  console.error(
    `[stage-externals] prepared ${Object.keys(dependencies).length} runtime externals (${Object.keys(dependencies).sort().join(", ")}) for ${targetOs}-${targetCpu}`,
  );
} else if (args.mode === "prune") {
  const platformKey = `${targetOs}-${targetCpu}`;
  const prebuildsDir = path.join(stageDir, "node_modules/node-pty/prebuilds");
  if (fs.existsSync(prebuildsDir)) {
    for (const entry of fs.readdirSync(prebuildsDir)) {
      if (entry !== platformKey) {
        fs.rmSync(path.join(prebuildsDir, entry), { recursive: true, force: true });
      }
    }
  }

  for (const rel of [
    "pnpm-workspace.yaml",
    "pnpm-lock.yaml",
    "patches",
    "node_modules/.pnpm",
    "node_modules/.modules.yaml",
    "node_modules/.pnpm-workspace-state-v1.json",
    "node_modules/.bin",
  ]) {
    fs.rmSync(path.join(stageDir, rel), { recursive: true, force: true });
  }
  removeNestedDirsNamed(path.join(stageDir, "node_modules"), ".bin");
  removeSourceMaps(path.join(stageDir, "dist"));

  fs.writeFileSync(
    path.join(stageDir, "package.json"),
    `${JSON.stringify(
      {
        name: serverPkg.name ?? "t3",
        version: serverPkg.version ?? "0.0.0",
        private: true,
        type: "module",
      },
      null,
      2,
    )}\n`,
  );

  // Verify required target native prebuilds are present.
  const expectedPtyPrebuild = path.join(prebuildsDir, platformKey);
  if (!fs.existsSync(expectedPtyPrebuild)) {
    throw new Error(`Missing expected node-pty prebuild directory: ${expectedPtyPrebuild}`);
  }
  if (targetOs === "darwin") {
    const expectedFffBin = path.join(stageDir, `node_modules/@ff-labs/fff-bin-darwin-${targetCpu}`);
    if (!fs.existsSync(expectedFffBin)) {
      throw new Error(`Missing expected fff native binary package: ${expectedFffBin}`);
    }
  }
  console.error(`[stage-externals] pruned runtime node_modules for ${platformKey}`);
}
