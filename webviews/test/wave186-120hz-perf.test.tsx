import { describe, expect, test } from "bun:test";
import React from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { VaultLists } from "../src/pages/settings/components/EnvironmentVaultCard";
import type { VaultEntry } from "../src/pages/settings/ops";

describe("wave 186 120Hz perf parity", () => {
  test("VaultLists partitions variables and secrets and reserves exact windowed heights", () => {
    const entries: VaultEntry[] = [
      { name: "APP_ENV", delivery: "env", hosts: [], updatedAt: "2026-12-29T00:00:00Z" } as unknown as VaultEntry,
      { name: "NODE_ENV", delivery: "env", hosts: [], updatedAt: "2026-12-29T00:00:00Z" } as unknown as VaultEntry,
      {
        name: "OPENAI_API_KEY",
        delivery: "proxy",
        hosts: ["api.openai.com"],
        updatedAt: "2026-12-29T00:00:00Z",
      } as unknown as VaultEntry,
    ];
    const html = renderToStaticMarkup(
      <VaultLists
        entries={entries}
        busy={false}
        failure={null}
        clearFailure={() => {}}
        run={async () => true}
        runMany={async () => null}
        refuse={() => {}}
      />,
    );
    expect(html).toContain('data-vault-list="env"');
    expect(html).toContain('data-vault-list="proxy"');
    expect(html).toContain("padding-bottom:128px");
    expect(html).toContain("padding-bottom:64px");
  });
});
