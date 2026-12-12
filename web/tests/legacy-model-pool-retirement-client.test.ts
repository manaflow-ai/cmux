import { describe, expect, test } from "bun:test";

import {
  LegacyModelPoolRetirementError,
  createLegacyModelPoolRetirementClient,
  legacyModelPoolRetirementConfig,
} from "../services/modelPool/legacyRetirementClient";

describe("legacy model pool gateway retirement client", () => {
  test("requires the legacy admin credential before retirement", () => {
    expect(() => legacyModelPoolRetirementConfig({
      VERCEL_ENV: "production",
      SUBROUTER_ADMIN_TOKEN: "",
    })).toThrow("legacy model pool gateway retirement is not configured");
  });

  test("has no default legacy source outside production", () => {
    expect(() => legacyModelPoolRetirementConfig({
      VERCEL_ENV: "preview",
      SUBROUTER_ADMIN_TOKEN: "admin",
    })).toThrow("legacy model pool gateway retirement is not configured");
    expect(legacyModelPoolRetirementConfig({
      VERCEL_ENV: "preview",
      SUBROUTER_ADMIN_TOKEN: "admin",
      SUBROUTER_BASE_URL: "https://model-pool.example/",
    }).baseUrl).toBe("https://model-pool.example");
    expect(legacyModelPoolRetirementConfig({
      VERCEL_ENV: "production",
      SUBROUTER_ADMIN_TOKEN: "admin",
    }).baseUrl).toBe("https://subrouter.cmux.dev");
  });

  test("revokes the exact legacy tenant without exposing the credential in the URL", async () => {
    const calls: Parameters<typeof fetch>[] = [];
    const client = createLegacyModelPoolRetirementClient({
      baseUrl: "https://model-pool.example/",
      adminToken: "legacy-admin-secret",
      fetch: (async (...args: Parameters<typeof fetch>) => {
        calls.push(args);
        return Response.json({ ok: true });
      }) as typeof fetch,
    });

    await expect(client.revokeTenant("tenant/a b")).resolves.toEqual({ revoked: true });

    expect(String(calls[0]?.[0])).toBe(
      "https://model-pool.example/admin/tenants/tenant%2Fa%20b/revoke",
    );
    expect(new Headers(calls[0]?.[1]?.headers).get("authorization")).toBe(
      "Bearer legacy-admin-secret",
    );
    expect(String(calls[0]?.[0])).not.toContain("legacy-admin-secret");
  });

  test("treats an already-absent legacy tenant as idempotently retired", async () => {
    const client = createLegacyModelPoolRetirementClient({
      baseUrl: "https://model-pool.example",
      adminToken: "legacy-admin-secret",
      fetch: (async () => new Response("missing", { status: 404 })) as typeof fetch,
    });

    await expect(client.revokeTenant("tenant-1")).resolves.toEqual({ revoked: false });
  });

  test("uses the credential-safe migration endpoint and validates its response", async () => {
    const calls: Parameters<typeof fetch>[] = [];
    const client = createLegacyModelPoolRetirementClient({
      baseUrl: "https://model-pool.example",
      adminToken: "legacy-admin-secret",
      fetch: (async (...args: Parameters<typeof fetch>) => {
        calls.push(args);
        return Response.json({ ok: true, migrated: 4, sourceFinalized: false });
      }) as typeof fetch,
    });

    await expect(client.migrateTenant("tenant-1", {
      destinationUrl: "https://sr.cmux.com",
      tenantKey: "srt_0123456789abcdef0123456789abcdef",
      finalizeSource: false,
    })).resolves.toEqual({ migrated: 4, sourceFinalized: false });

    expect(JSON.parse(String(calls[0]?.[1]?.body))).toEqual({
      destinationUrl: "https://sr.cmux.com",
      tenantKey: "srt_0123456789abcdef0123456789abcdef",
      finalizeSource: false,
    });
  });

  test("does not copy an upstream error body into the thrown error", async () => {
    const client = createLegacyModelPoolRetirementClient({
      baseUrl: "https://model-pool.example",
      adminToken: "legacy-admin-secret",
      fetch: (async () => new Response("credential=secret", { status: 409 })) as typeof fetch,
    });

    const error = await client.revokeTenant("tenant-1").catch((value) => value);
    expect(error).toBeInstanceOf(LegacyModelPoolRetirementError);
    expect(error).toMatchObject({ status: 409 });
    expect(String(error)).not.toContain("credential=secret");
  });
});
