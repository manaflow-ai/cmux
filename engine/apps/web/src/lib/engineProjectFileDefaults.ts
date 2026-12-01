import {
  ENGINE_PROJECT_FILE_NAME,
  type EnvironmentId,
  type ProjectReadFileResult,
  type EngineProjectFile,
} from "@cmux-engine/contracts";
import { parseEngineProjectFile } from "@cmux-engine/shared/engineProjectFile";
import { executeAtomQuery } from "@cmux-engine/client-runtime/state/runtime";
import { AsyncResult } from "effect/reactivity";

import {
  getProjectFileQueryAtom,
  resolveProjectFileQueryData,
} from "~/components/files/projectFilesQueryState";
import { appAtomRegistry } from "~/rpc/atomRegistry";

function toEngineProjectFile(
  environmentId: EnvironmentId,
  workspaceRoot: string,
  result: ProjectReadFileResult | null,
): EngineProjectFile | null {
  const data = resolveProjectFileQueryData(
    environmentId,
    workspaceRoot,
    ENGINE_PROJECT_FILE_NAME,
    result,
  );
  if (data === null || data.exists === false || data.truncated) return null;
  return parseEngineProjectFile(data.contents);
}

export async function readEngineProjectFile(
  environmentId: EnvironmentId,
  workspaceRoot: string,
  signal?: AbortSignal,
): Promise<EngineProjectFile | null> {
  const result = await executeAtomQuery(
    appAtomRegistry,
    getProjectFileQueryAtom(environmentId, workspaceRoot, ENGINE_PROJECT_FILE_NAME),
    { reportDefect: false, reportFailure: false, signal },
  );
  return toEngineProjectFile(
    environmentId,
    workspaceRoot,
    result._tag === "Success" ? result.value : null,
  );
}

/** The project's cmux-engine.json from an earlier read, or `undefined` when none has loaded yet. */
export function peekEngineProjectFile(
  environmentId: EnvironmentId,
  workspaceRoot: string,
): EngineProjectFile | null | undefined {
  const result = appAtomRegistry.get(
    getProjectFileQueryAtom(environmentId, workspaceRoot, ENGINE_PROJECT_FILE_NAME),
  );
  return AsyncResult.isSuccess(result)
    ? toEngineProjectFile(environmentId, workspaceRoot, result.value)
    : undefined;
}
