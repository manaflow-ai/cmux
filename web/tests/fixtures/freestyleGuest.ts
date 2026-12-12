import { createHash } from "node:crypto";
import { mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { Effect } from "effect";
import { Freestyle } from "freestyle";
import { FreestyleProvider } from "../../services/vms/drivers/freestyle";
import { installFreestyleGuestCli } from "../../services/vms/drivers/freestyleGuestCli";
import { rollbackFreestyleCreate } from "../../services/vms/drivers/providerCreateCleanup";
import { ProviderError, type CreateOptions } from "../../services/vms/drivers/types";
import type { GuestCliDistribution } from "../../services/vms/guestCliDistribution";
import { runChild } from "../helpers/run-child";

export type GuestExecRequest = {
  command: string;
  timeoutMs: number;
  linuxUser: string;
};

// Built on first use, not with top-level await: several test files import this
// fixture, and a module that suspends during evaluation leaves its exports in
// the temporal dead zone for importers Bun evaluates concurrently.
let testDistribution: Promise<GuestCliDistribution> | undefined;
/** Builds the synthetic guest CLI archive once; a failed build is retried by the next caller. */
const syntheticDistribution = () => (testDistribution ??= (async () => {
  const root = mkdtempSync(join(tmpdir(), "cmux-guest-cli-fixture-"));
  const source = join(root, "source");
  mkdirSync(source);
  const facade = "#!/bin/sh\nprintf 'synthetic facade\\n'\n";
  const core = "#!/bin/sh\nprintf 'synthetic core\\n'\n";
  writeFileSync(join(source, "cmux-cloud-cli"), facade, { mode: 0o755 });
  writeFileSync(join(source, "coderouter"), core, { mode: 0o755 });
  const archive = join(root, "cli.tar.gz");
  const tar = await runChild("tar", ["-czf", archive, "-C", source, "cmux-cloud-cli", "coderouter"], {
    env: { ...process.env, COPYFILE_DISABLE: "1" },
  });
  if (tar.status !== 0) throw new Error("could not create the synthetic guest CLI archive");
  const digest = (value: string | Buffer) => createHash("sha256").update(value).digest("hex");
  return {
    url: pathToFileURL(archive).href,
    archiveSha256: digest(readFileSync(archive)),
    binaries: { "cmux-cloud-cli": digest(facade), coderouter: digest(core) },
  } satisfies GuestCliDistribution;
})().catch((error: unknown) => {
  testDistribution = undefined;
  throw error;
}));

/** Real pinned SDK, synthetic HTTP only. No provider credentials or network. */
export function freestyleGuestFixture(options: {
  exec?: (request: GuestExecRequest, signal?: AbortSignal | null) => Promise<Response>;
  write?: (path: string, bytes: Uint8Array, signal?: AbortSignal | null) => void | Promise<void>;
  remove?: (path: string, signal?: AbortSignal | null) => void | Promise<void>;
  deleteFailure?: boolean;
  idPrefix?: string;
  guestCliDistribution?: GuestCliDistribution;
} = {}) {
  const requests: Array<{ method: string; path: string }> = [];
  const writes: string[] = [];
  const removals: string[] = [];
  const liveVms = new Set<string>();
  let allocations = 0;
  let installPending = false;
  const client = (_timeoutMs?: number, signal?: AbortSignal) => new Freestyle({
    apiKey: "synthetic-test-key",
    baseUrl: "https://provider.invalid",
    fetch: (async (input: RequestInfo | URL, init?: RequestInit) => {
      const url = new URL(String(input));
      const method = init?.method ?? "GET";
      requests.push({ method, path: url.pathname });
      if (method === "POST" && url.pathname === "/v5/vms") {
        const id = `${options.idPrefix ?? "vm-fixture"}-${++allocations}`;
        liveVms.add(id);
        return Response.json({ id, state: "running", resources: { cpu: 2, memory: 8192, storage: 32768 }, vpcs: [{ ipv4: "192.0.2.10" }] });
      }
      if (url.pathname.endsWith("/fs/write")) {
        const path = url.searchParams.get("path")!;
        writes.push(path);
        await options.write?.(path, new Uint8Array(await new Response(init?.body).arrayBuffer()), signal ?? init?.signal);
        installPending = true;
        return Response.json({});
      }
      if (url.pathname.endsWith("/fs/remove")) {
        const path = url.searchParams.get("path")!;
        removals.push(path);
        await options.remove?.(path, signal ?? init?.signal);
        return Response.json({});
      }
      if (url.pathname.endsWith("/exec-await")) {
        const request = JSON.parse(String(init?.body)) as GuestExecRequest;
        if (installPending) {
          installPending = false;
          return options.exec?.(request, signal ?? init?.signal) ?? Response.json({ statusCode: 0 });
        }
        return Response.json({ statusCode: 0, stdout: "", stderr: "" });
      }
      if (url.pathname.endsWith("/resize")) {
        return Response.json({ id: url.pathname.split("/").at(-2), state: "running", resources: JSON.parse(String(init?.body)) });
      }
      if (method === "DELETE" && /^\/v5\/vms\/[a-z0-9-]+-\d+$/.test(url.pathname)) {
        if (options.deleteFailure) return Response.json({ code: "UNAVAILABLE", message: "synthetic delete failure" }, { status: 503 });
        liveVms.delete(url.pathname.split("/").at(-1)!);
        return new Response(null, { status: 204 });
      }
      throw new Error(`Unexpected synthetic provider request: ${method} ${url.pathname}`);
    }) as typeof fetch,
  });
  const provider = new FreestyleProvider({
    client,
  });
  /**
   * Exercise guest bootstrap as a separate workflow. The production provider's
   * create path follows snapshot-v2 and intentionally performs no guest setup.
   */
  const createWithGuestInstall = async (createOptions: CreateOptions) => {
    // Resolve the archive first: a failed build must not leave a live VM behind.
    const distribution = options.guestCliDistribution ?? await syntheticDistribution();
    const handle = await provider.create(createOptions);
    const install = await Effect.runPromise(Effect.either(installFreestyleGuestCli(
      client,
      handle.providerVmId,
      createOptions.promptIdentity,
      distribution,
    )));
    if (install._tag === "Right") {
      return handle;
    }
    const rollback = await Effect.runPromise(Effect.either(
      rollbackFreestyleCreate(client, handle.providerVmId, install.left),
    ));
    if (rollback._tag === "Left") throw rollback.left;
    throw new ProviderError("freestyle", "guest bootstrap failed", install.left);
  };
  return {
    provider,
    client,
    createWithGuestInstall,
    requests,
    writes,
    removals,
    liveVms,
    allocations: () => allocations,
  };
}

export const guestCreateOptions = {
  image: "sh-synthetic",
  network: { id: "vpc-fixture" },
  imageSize: { name: "md", cpu: 2, memoryMb: 8192, storageMb: 32768 },
} as const;
