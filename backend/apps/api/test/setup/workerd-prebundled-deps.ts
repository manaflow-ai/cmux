/**
 * External npm dependencies pre-bundled once per Vitest run by Vite's SSR
 * dependency optimizer (`test.deps.optimizer.ssr`) for the `workerd` project.
 *
 * `@cloudflare/vitest-plugin` sets `test.server.deps.inline = true`, so without
 * pre-bundling every fresh `workerd` test-file isolate transforms and loads
 * ~1,500+ individual ESM files from `node_modules` (`typebox`, `effect`,
 * `openai`, `drizzle-orm`, `jose`, `@earendil-works/*`, `agents`, etc.) over
 * the Vite module-runner RPC on every file startup.
 *
 * Keep this list limited to direct non-workspace npm dependencies that are
 * never targeted by `vi.mock()` / `vi.doMock()` in `test/` (e.g. `pg` and
 * `mysql2` are intentionally omitted because tests mock them). Enforced by
 * `test-node/workerd-prebundled-deps.test.ts`.
 */
export const WORKERD_PREBUNDLED_DEPS = [
  "@earendil-works/chord/context",
  "@earendil-works/pi-ai",
  "@earendil-works/pi-ai/api/anthropic-messages.lazy",
  "@earendil-works/pi-ai/api/openai-completions.lazy",
  "@earendil-works/pi-ai/models",
  "@earendil-works/pi-ai/providers/anthropic.models",
  "@earendil-works/pi-ai/providers/faux",
  "@earendil-works/pi-ai/providers/openrouter.models",
  "@earendil-works/pi-durable",
  "@upstash/qstash",
  "@upstash/workflow",
  "@upstash/workflow/cloudflare",
  "agents/harness/pi",
  "agents/lifecycle",
  "agents/models/pi-ai",
  "croner",
  "drizzle-orm",
  "drizzle-orm/mysql-core",
  "drizzle-orm/mysql-proxy",
  "drizzle-orm/pg-core",
  "drizzle-orm/pg-proxy",
  "effect",
  "effect/http",
  "effect/http-api",
  "jose"
] as const
