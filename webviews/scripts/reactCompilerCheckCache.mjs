import crypto from "node:crypto";
import { mkdirSync, readFileSync, renameSync, utimesSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";

/**
 * Default content-addressed cache directory for React Compiler check scripts
 * (`check-stable-ref-reads.mjs`, `check-compiler-bails.mjs`).
 *
 * Follows the same precedence as `scripts/cmux-next/build-web-bundles.sh`:
 * - Explicit `CMUX_VITE_TRANSFORM_CACHE` wins (including `""` to disable caching).
 * - Otherwise `${CMUX_CI_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/cmux}/webviews-transform-cache`.
 *
 * @param {NodeJS.ProcessEnv} [env]
 * @returns {string | null}
 */
export function resolveCompilerCheckCacheDir(env = process.env) {
  if (env.CMUX_VITE_TRANSFORM_CACHE !== undefined) {
    return env.CMUX_VITE_TRANSFORM_CACHE || null;
  }
  const base = env.CMUX_CI_CACHE_DIR || path.join(env.XDG_CACHE_HOME || path.join(os.homedir(), ".cache"), "cmux");
  return path.join(base, "webviews-transform-cache");
}

/**
 * Computes a deterministic salt over all shared inputs that can affect per-file findings.
 * Returns `null` if any required global input cannot be read (forcing uncached execution).
 *
 * @param {string} namespace
 * @param {string} root
 * @param {string[]} globalInputFiles
 * @param {string[]} [extraSalt]
 * @returns {string | null}
 */
export function computeCheckCacheSalt(namespace, root, globalInputFiles, extraSalt = []) {
  const hash = crypto.createHash("sha256");
  hash.update(JSON.stringify([namespace, ...extraSalt]));
  for (const rel of globalInputFiles) {
    try {
      hash
        .update("\0")
        .update(rel)
        .update("\0")
        .update(readFileSync(path.join(root, rel)));
    } catch {
      return null;
    }
  }
  return hash.digest("hex");
}

/**
 * Content-addressed per-file findings cache under `<cacheDir>/<namespace>/<xx>/<key>.json`.
 * Entries are keyed by `(salt, relPath, source)` and written atomically via temp-file + rename so
 * concurrent CI jobs sharing one cache directory never observe partial writes.
 *
 * @param {{ cacheDir: string | null | undefined, namespace: string, salt: string | null }} options
 */
export function createCheckDiskCache({ cacheDir, namespace, salt }) {
  if (!cacheDir || !salt) return null;
  const baseDir = path.join(cacheDir, namespace);

  /** @param {string} relPath @param {string} source */
  const entryPath = (relPath, source) => {
    const key = crypto
      .createHash("sha256")
      .update(salt)
      .update("\0")
      .update(relPath)
      .update("\0")
      .update(source)
      .digest("hex");
    return path.join(baseDir, key.slice(0, 2), `${key}.json`);
  };

  return {
    /** @param {string} relPath @param {string} source @returns {string[] | null} */
    read(relPath, source) {
      const file = entryPath(relPath, source);
      try {
        const parsed = JSON.parse(readFileSync(file, "utf8"));
        if (!Array.isArray(parsed) || !parsed.every((item) => typeof item === "string")) return null;
        try {
          const now = new Date();
          utimesSync(file, now, now);
        } catch {}
        return parsed;
      } catch {
        return null;
      }
    },

    /** @param {string} relPath @param {string} source @param {string[]} findings */
    write(relPath, source, findings) {
      const file = entryPath(relPath, source);
      try {
        mkdirSync(path.dirname(file), { recursive: true });
        const temporary = `${file}.${process.pid}.${crypto.randomUUID()}`;
        writeFileSync(temporary, JSON.stringify(findings));
        renameSync(temporary, file);
      } catch {
        // Cache write failures never change the check verdict.
      }
    },
  };
}
