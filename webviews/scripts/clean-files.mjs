import { createHash } from "node:crypto";
import { appendFileSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import path from "node:path";

/**
 * Only for deterministic file-local rules. Include all shared inputs in the seed.
 * @param {string} filename
 * @param {string[]} inputs
 * @param {boolean} shadow
 */
export function cleanFiles(filename, inputs, shadow) {
  const seed = createHash("sha256").update(JSON.stringify(inputs));
  const prior = new Set();
  /** @type {string[]} */
  const clean = [];
  let hits = 0;
  let checked = 0;
  let mismatches = 0;
  try {
    const keys = readFileSync(filename, "utf8").split("\n");
    if (keys.every((key) => /^[a-f0-9]{64}$/.test(key))) {
      for (const key of keys) prior.add(key);
    }
  } catch {
    // Missing or unreadable receipts are cold.
  }
  return {
    /**
     * @param {string} file
     * @param {string} source
     * @param {() => string[]} check
     */
    run(file, source, check) {
      const key = seed
        .copy()
        .update(JSON.stringify([file, source]))
        .digest("hex");
      const hit = prior.has(key);
      if (hit) hits++;
      if (!hit || shadow) {
        checked++;
        const findings = check();
        if (findings.length) {
          if (hit) {
            mismatches++;
            console.error("clean-file shadow mismatch", JSON.stringify(file));
          }
          return findings;
        }
      }
      clean.push(key);
      return [];
    },
    finish() {
      const stats = { checked, hits, shadow, mismatches, avoided: shadow ? 0 : hits };
      // stdout/stderr are compared line by line on red checks. Keep counters out of both.
      if (process.env.GITHUB_STEP_SUMMARY) {
        try {
          appendFileSync(
            process.env.GITHUB_STEP_SUMMARY,
            path.basename(filename) + " " + JSON.stringify(stats) + "\n\n",
          );
        } catch {
          // Metrics are optional.
        }
      }
      try {
        mkdirSync(path.dirname(filename), { recursive: true });
        const temp = filename + "." + process.pid;
        writeFileSync(temp, clean.join("\n"), { flag: "wx" });
        renameSync(temp, filename);
      } catch {
        // A cache write failure leaves the verdict intact.
      }
      return stats;
    },
  };
}
