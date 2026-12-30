import { describe, expect, test } from "bun:test";
import React from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { TokenChart, LineChart, BandChart } from "../src/pages/chief-usage/charts";
import { acpmuxSendCalls } from "../src/agent-session/acpmux/conversation/acpmuxSends";
import type { Strings } from "../src/pages/shared/i18n";

const mockStrings = {
  language: "en",
  t: (key: string) => key,
} as unknown as Strings;

function bashTool(command: string) {
  return {
    id: "t1",
    title: command,
    kind: "execute",
    status: "completed",
    command,
  } as unknown as Parameters<typeof acpmuxSendCalls>[0];
}

describe("wave 189 120Hz perf parity", () => {
  test("chief-usage TokenChart, LineChart, and BandChart render cleanly", () => {
    const series = [
      {
        t: 1700000000,
        input: 100,
        output: 50,
        cache_read: 20,
        cache_write: 10,
        usd: 0.42,
        hit: 0.8,
        ms_p50: 120,
        ms_p95: 340,
      },
      {
        t: 1700003600,
        input: 200,
        output: 90,
        cache_read: 40,
        cache_write: 5,
        usd: 0.95,
        hit: 0.9,
        ms_p50: 110,
        ms_p95: 290,
      },
    ] as unknown as Parameters<typeof TokenChart>[0]["series"];
    const tHtml = renderToStaticMarkup(<TokenChart series={series} bucket="hour" strings={mockStrings} withCost />);
    expect(tHtml).toContain("cu-chart");
    const lHtml = renderToStaticMarkup(<LineChart series={series} bucket="hour" strings={mockStrings} measure="usd" />);
    expect(lHtml).toContain("cu-line-chart");
    const bHtml = renderToStaticMarkup(<BandChart series={series} bucket="hour" strings={mockStrings} />);
    expect(bHtml).toContain("cu-band-chart");
  });

  test("acpmuxSends parses wrapped and direct send calls and ignores --status/-h", () => {
    const ok = acpmuxSendCalls(bashTool('/usr/local/bin/acpmux send peer/agent "hello world"'));
    expect(ok?.length).toBe(1);
    expect(ok?.[0]?.target).toBe("peer/agent");

    const wrapped = acpmuxSendCalls(bashTool('env FOO=1 timeout 30s acpmux send --no-wait peer/agent "ping"'));
    expect(wrapped?.length).toBe(1);
    expect(wrapped?.[0]?.target).toBe("peer/agent");

    expect(acpmuxSendCalls(bashTool("acpmux send --status 12345"))).toBeUndefined();
    expect(acpmuxSendCalls(bashTool("acpmux send -h"))).toBeUndefined();
  });
});
