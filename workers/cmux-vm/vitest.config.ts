import { cloudflareTest } from "@cloudflare/vitest-pool-workers";
import { tmpdir } from "node:os";
import { defineConfig } from "vitest/config";
import { NODE_COMPATIBLE_WORKER_TESTS } from "./test/support/node-compatible-worker-tests.ts";

// workerd's SQLite writes its temp files to SQLITE_TMPDIR, else TMPDIR, else /var/tmp: on a runner whose /var/tmp was
// unlinked that failed Durable Object writes with SQLITE_CANTOPEN (backend/apps/api/vitest.config.ts has the runs).
process.env.SQLITE_TMPDIR ||= process.env.RUNNER_TEMP || tmpdir();

const nodeCompatibleWorkerTests = [...NODE_COMPATIBLE_WORKER_TESTS];

// Pure in-memory harness suites run in Node without per-file workerd isolate startup;
// Durable Object, WebSocketPair, and FixedLengthStream suites run inside workerd.
export default defineConfig({
  test: {
    // A file's first Durable Object calls pay workerd's cold start; on a shared runner two create-ledger-do tests
    // passed 5 s (cmux-vm.yml run 44898774325), which made `check` red and would roll back a Cloud image.
    testTimeout: 30_000,
    projects: [
      {
        test: {
          name: "node",
          environment: "node",
          pool: "threads",
          include: nodeCompatibleWorkerTests,
          testTimeout: 30_000,
          // gdp-ts ships TypeScript sources; let Vite transform them.
          server: { deps: { inline: [/@gdp-ts\/core/] } },
        },
      },
      {
        plugins: [cloudflareTest({ wrangler: { configPath: "./wrangler.jsonc" } })],
        test: {
          name: "workerd",
          include: ["test/workers/**/*.test.ts"],
          exclude: nodeCompatibleWorkerTests,
          testTimeout: 30_000,
          // gdp-ts ships TypeScript sources; let Vite transform them for workerd.
          server: { deps: { inline: [/@gdp-ts\/core/] } },
        },
      },
    ],
  },
});
