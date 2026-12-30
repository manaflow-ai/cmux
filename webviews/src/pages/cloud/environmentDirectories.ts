import { parseDotenv } from "../shared/dotenv";
import type { EnvironmentFile, EnvironmentVariable } from "./environmentModel";

/** Root directory key (rendered as `/`); nested directories are normalized relative paths like `apps/web`. */
export const ROOT_DIRECTORY = "";

/** Normalizes a user-typed directory path (`./apps/web/`, `apps/web/.env` -> `apps/web`, `/` -> `""`).
 *  Returns null for invalid traversal (`..`) or control characters. */
export function normalizeDirectory(raw: string): string | null {
  const cleaned = raw.trim().replaceAll("\\", "/");
  for (let i = 0; i < cleaned.length; i += 1) {
    const code = cleaned.charCodeAt(i);
    if (code < 0x20 || code === 0x7f) return null;
  }
  let stripped = cleaned.replace(LEADING_DOT_SLASH_RE, "").replace(EDGE_SLASH_RE, "").replace(MULTI_SLASH_RE, "/");
  if (stripped === "" || stripped === "." || stripped === ".env") return ROOT_DIRECTORY;
  if (stripped.endsWith("/.env")) stripped = stripped.slice(0, -5).replace(TRAILING_SLASH_RE, "");
  if (stripped === "" || stripped === ".") return ROOT_DIRECTORY;
  let start = 0;
  while (start <= stripped.length) {
    const slash = stripped.indexOf("/", start);
    const end = slash < 0 ? stripped.length : slash;
    const len = end - start;
    if (
      len === 0 ||
      (len === 1 && stripped.charCodeAt(start) === 46) ||
      (len === 2 && stripped.charCodeAt(start) === 46 && stripped.charCodeAt(start + 1) === 46)
    ) {
      return null;
    }
    if (slash < 0) break;
    start = slash + 1;
  }
  return stripped;
}

/** Relative `.env` path in `environment.files` for a non-root directory (`apps/web` -> `apps/web/.env`). */
export const directoryEnvFilePath = (directory: string) => `${directory}/.env`;

const LEADING_DOT_SLASH_RE = /^(\.\/)+/;
const EDGE_SLASH_RE = /^\/+|\/+$/g;
const MULTI_SLASH_RE = /\/{2,}/g;
const TRAILING_SLASH_RE = /\/+$/g;
const LEADING_SLASH_RE = /^\/+/;
const NEEDS_QUOTES_RE = /[\s#"'`\\\r\n]/;

const cleanFilePath = (path: string) =>
  path.replaceAll("\\", "/").replace(LEADING_DOT_SLASH_RE, "").replace(LEADING_SLASH_RE, "");

/** All nested directories that currently have a `<dir>/.env` file stored in `files`. */
export function nestedEnvDirectoriesFromFiles(files: readonly EnvironmentFile[] | undefined): string[] {
  if (!files || files.length === 0) return [];
  const dirs = new Set<string>();
  for (let i = 0; i < files.length; i += 1) {
    const normalized = cleanFilePath(files[i]!.path);
    if (!normalized.endsWith("/.env")) continue;
    const dir = normalizeDirectory(normalized.slice(0, -5));
    if (dir) dirs.add(dir);
  }
  if (dirs.size === 0) return [];
  const out = Array.from(dirs);
  if (out.length > 1) out.sort();
  return out;
}

/** Reads parsed `KEY=value` pairs from `<directory>/.env` inside `files`. */
export function readDirectoryEnvVars(
  files: readonly EnvironmentFile[] | undefined,
  directory: string,
): EnvironmentVariable[] {
  if (directory === ROOT_DIRECTORY || !files || files.length === 0) return [];
  const target = directoryEnvFilePath(directory);
  let file: EnvironmentFile | undefined;
  for (let i = 0; i < files.length; i += 1) {
    const entry = files[i]!;
    if (cleanFilePath(entry.path) === target) {
      file = entry;
      break;
    }
  }
  if (!file?.content) return [];
  return parseDotenv(file.content) ?? [];
}

/** Serializes variables as a clean `.env` file. */
export function formatDotenv(variables: readonly EnvironmentVariable[]): string {
  if (variables.length === 0) return "";
  let out = "";
  for (let i = 0; i < variables.length; i += 1) {
    const { name, value } = variables[i]!;
    if (value !== "" && !NEEDS_QUOTES_RE.test(value)) {
      out += `${name}=${value}\n`;
      continue;
    }
    const escaped = value
      .replaceAll("\\", "\\\\")
      .replaceAll('"', '\\"')
      .replaceAll("\n", "\\n")
      .replaceAll("\r", "\\r");
    out += `${name}="${escaped}"\n`;
  }
  return out;
}

function cloneEnvFile(file: EnvironmentFile): EnvironmentFile {
  return file.content !== undefined ? { path: file.path, content: file.content } : { path: file.path };
}

/** Returns a new `files` array with `<directory>/.env` updated (or removed when empty), keeping other files intact. */
export function writeDirectoryEnvVars(
  files: readonly EnvironmentFile[] | undefined,
  directory: string,
  variables: readonly EnvironmentVariable[],
): EnvironmentFile[] {
  const target = directoryEnvFilePath(directory);
  const out: EnvironmentFile[] = [];
  if (files) {
    for (let i = 0; i < files.length; i += 1) {
      const file = files[i]!;
      if (cleanFilePath(file.path) !== target) out.push(cloneEnvFile(file));
    }
  }
  const content = formatDotenv(variables);
  if (content) out.push({ path: target, content });
  return out;
}

/** Moves `<oldDirectory>/.env` to `<newDirectory>/.env`, preserving all other files and merging if target exists. */
export function renameDirectoryEnvFile(
  files: readonly EnvironmentFile[] | undefined,
  oldDirectory: string,
  newDirectory: string,
  overrideVariables?: readonly EnvironmentVariable[],
): EnvironmentFile[] {
  if (oldDirectory === newDirectory || oldDirectory === ROOT_DIRECTORY || newDirectory === ROOT_DIRECTORY) {
    const copy: EnvironmentFile[] = [];
    if (files) for (let i = 0; i < files.length; i += 1) copy.push(cloneEnvFile(files[i]!));
    return copy;
  }
  const oldPath = directoryEnvFilePath(oldDirectory);
  const newPath = directoryEnvFilePath(newDirectory);
  const movedVars = overrideVariables ?? readDirectoryEnvVars(files, oldDirectory);
  const existingTargetVars = readDirectoryEnvVars(files, newDirectory);
  const merged = new Map<string, string>();
  for (let i = 0; i < existingTargetVars.length; i += 1) {
    const item = existingTargetVars[i]!;
    merged.set(item.name, item.value);
  }
  for (let i = 0; i < movedVars.length; i += 1) {
    const item = movedVars[i]!;
    merged.delete(item.name);
    merged.set(item.name, item.value);
  }
  const out: EnvironmentFile[] = [];
  if (files) {
    for (let i = 0; i < files.length; i += 1) {
      const file = files[i]!;
      const cleaned = cleanFilePath(file.path);
      if (cleaned !== oldPath && cleaned !== newPath) out.push(cloneEnvFile(file));
    }
  }
  const mergedVars: EnvironmentVariable[] = [];
  for (const [name, value] of merged) mergedVars.push({ name, value });
  const content = formatDotenv(mergedVars);
  if (content) out.push({ path: newPath, content });
  return out;
}
