// l10n-allow-file: test fixtures.
import { expect, test } from "bun:test";
import { retryParts, retryQuietMs } from "./conversation/thinkingModel";
import { readTurnRetry } from "./direct/records";
import { translatorFor } from "./i18n";

const t = (key: string, vars?: Record<string, unknown>) => `${key}${vars ? JSON.stringify(vars) : ""}`;

test("a classified outage keeps the line short and names the host in its tooltip", () => {
  const retry = readTurnRetry({
    attempt: 3,
    maxRetries: 10,
    cause: "dns",
    host: "api.anthropic.com",
    retryAt: 100_000,
    line: "unavailable",
    showAfterMs: 10_000,
  });
  expect(retry.cause).toBe("dns");
  expect(retry.line).toBe("unavailable");
  const parts = retryParts(t as never, retry);
  expect(parts.label).toBe("turn.live.retry.unavailable");
  expect(parts.detail).toContain("outage.dns");
  expect(parts.detail).toContain("api.anthropic.com");
  expect(retryQuietMs(retry)).toBe(10_000);
});

test("acpmux decides busy or unavailable; an older one's record is read the same way", () => {
  expect(retryParts(t as never, { attempt: 1, maxRetries: 10, errorStatus: 503 }).label).toBe(
    "turn.live.retry.unavailable",
  );
  expect(retryParts(t as never, { errorStatus: 503, line: "busy" }).label).toBe("capacity.live");
  expect(retryParts(t as never, { errorStatus: 529, line: "unavailable" }).label).toBe("turn.live.retry.unavailable");
  // A busy model says so at once; one out of reach waits the bound, so a quick recovery draws nothing.
  expect(retryQuietMs({ errorStatus: 529 })).toBe(0);
  expect(retryQuietMs({ errorStatus: 502 })).toBe(10_000);
  expect(retryQuietMs({ errorStatus: 502, showAfterMs: 4_000 })).toBe(4_000);
});

test("an outage with no host reads as one whole sentence in each language", () => {
  // Before, "the API" was put into "Can't reach {host}", so no language could order its own words.
  const ja = translatorFor("ja");
  expect(retryParts(ja, { cause: "refused", errorStatus: 502 }).detail).toContain("API に接続できません");
  expect(retryParts(ja, { cause: "dns", errorStatus: 502 }).detail).toContain("API に接続できません (DNS)");
  expect(retryParts(translatorFor("en"), { cause: "refused" }).detail).toContain("Can't reach the API");
});
