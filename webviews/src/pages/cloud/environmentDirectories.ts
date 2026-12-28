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
  const parts = stripped.split("/");
  if (parts.some((part) => part === "" || part === "." || part === "..")) return null;
  return parts.join("/");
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
  const dirs = new Set<string>();
  for (const file of files ?? []) {
    const normalized = cleanFilePath(file.path);
    if (!normalized.endsWith("/.env")) continue;
    const dir = normalizeDirectory(normalized.slice(0, -5));
    if (dir) dirs.add(dir);
  }
  return [...dirs].sort();
}

/** Reads parsed `KEY=value` pairs from `<directory>/.env` inside `files`. */
export function readDirectoryEnvVars(
  files: readonly EnvironmentFile[] | undefined,
  directory: string,
): EnvironmentVariable[] {
  if (directory === ROOT_DIRECTORY) return [];
  const target = directoryEnvFilePath(directory);
  const file = (files ?? []).find((entry) => cleanFilePath(entry.path) === target);
  if (!file?.content) return [];
  return parseDotenv(file.content) ?? [];
}

/** Serializes variables as a clean `.env` file. */
export function formatDotenv(variables: readonly EnvironmentVariable[]): string {
  if (variables.length === 0) return "";
  return (
    variables
      .map(({ name, value }) => {
        const needsQuotes = value === "" || NEEDS_QUOTES_RE.test(value);
        if (!needsQuotes) return `${name}=${value}`;
        const escaped = value
          .replaceAll("\\", "\\\\")
          .replaceAll('"', '\\"')
          .replaceAll("\n", "\\n")
          .replaceAll("\r", "\\r");
        return `${name}="${escaped}"`;
      })
      .join("\n") + "\n"
  );
}

/** Returns a new `files` array with `<directory>/.env` updated (or removed when empty), keeping other files intact. */
export function writeDirectoryEnvVars(
  files: readonly EnvironmentFile[] | undefined,
  directory: string,
  variables: readonly EnvironmentVariable[],
): EnvironmentFile[] {
  const target = directoryEnvFilePath(directory);
  const otherFiles = (files ?? [])
    .filter((file) => cleanFilePath(file.path) !== target)
    .map((file): EnvironmentFile => ({
      path: file.path,
      ...(file.content !== undefined ? { content: file.content } : {}),
    }));
  const content = formatDotenv(variables);
  return content ? [...otherFiles, { path: target, content }] : otherFiles;
}

/** Moves `<oldDirectory>/.env` to `<newDirectory>/.env`, preserving all other files and merging if target exists. */
export function renameDirectoryEnvFile(
  files: readonly EnvironmentFile[] | undefined,
  oldDirectory: string,
  newDirectory: string,
  overrideVariables?: readonly EnvironmentVariable[],
): EnvironmentFile[] {
  if (oldDirectory === newDirectory || oldDirectory === ROOT_DIRECTORY || newDirectory === ROOT_DIRECTORY) {
    return (files ?? []).map((file): EnvironmentFile => ({
      path: file.path,
      ...(file.content !== undefined ? { content: file.content } : {}),
    }));
  }
  const oldPath = directoryEnvFilePath(oldDirectory);
  const newPath = directoryEnvFilePath(newDirectory);
  const movedVars = overrideVariables ?? readDirectoryEnvVars(files, oldDirectory);
  const existingTargetVars = readDirectoryEnvVars(files, newDirectory);
  const merged = new Map<string, string>();
  for (const item of existingTargetVars) merged.set(item.name, item.value);
  for (const item of movedVars) {
    merged.delete(item.name);
    merged.set(item.name, item.value);
  }
  const otherFiles = (files ?? [])
    .filter((file) => {
      const cleaned = cleanFilePath(file.path);
      return cleaned !== oldPath && cleaned !== newPath;
    })
    .map((file): EnvironmentFile => ({
      path: file.path,
      ...(file.content !== undefined ? { content: file.content } : {}),
    }));
  const content = formatDotenv([...merged].map(([name, value]) => ({ name, value })));
  return content ? [...otherFiles, { path: newPath, content }] : otherFiles;
}
