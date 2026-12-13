import { Effect, Schema } from "effect";
import { UpstreamError, UpstreamVm, type UpstreamClientService } from "./client.ts";
import { proofSegment, type UpstreamHttp } from "./live-http.ts";

/** -1 (never) reads back as null or a negative value (live-create.ts sameIdleTimeout). */
const applied = (vm: UpstreamVm, seconds: number): boolean =>
  vm.idleTimeoutSeconds === seconds || (seconds < 0 && (vm.idleTimeoutSeconds === null || vm.idleTimeoutSeconds === undefined || vm.idleTimeoutSeconds < 0));

/**
 * The idle timeout of a VM that already exists (PATCH /v5/vms/{id}), confirmed by a read. A VM made with none gets one
 * in place. Idle means no network traffic at all, so a VM with a live connection keeps running. The PATCH never starts
 * or wakes the VM.
 */
export const makeSetIdleTimeout = (http: UpstreamHttp): Pick<UpstreamClientService, "setIdleTimeout"> => ({
  setIdleTimeout: (_vm, { owns }, seconds) => Effect.gen(function* () {
    const path = `/v5/vms/${proofSegment(owns)}`;
    const fail = (status: number | null) => new UpstreamError({ operation: "setIdleTimeout", status });
    yield* http.json("setIdleTimeout", "PATCH", path, { idleTimeoutSeconds: seconds }).pipe(
      Effect.mapError((error) => error instanceof UpstreamError ? error : fail(null)),
    );
    const after = yield* http.json("setIdleTimeout", "GET", path).pipe(
      Effect.flatMap(Schema.decodeUnknown(UpstreamVm)), Effect.mapError((error) => error instanceof UpstreamError ? error : fail(null)),
    );
    return applied(after, seconds) ? after : yield* Effect.fail(fail(null));
  }),
});
