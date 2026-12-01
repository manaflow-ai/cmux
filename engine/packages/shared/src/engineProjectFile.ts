import * as Exit from "effect/Exit";
import * as Schema from "effect/Schema";

import { EngineProjectFile, ENGINE_PROJECT_FILE_SCHEMA_URL } from "@cmux-engine/contracts";

import { fromLenientJson } from "./schemaJson.ts";

export const EngineProjectFileFromJson = fromLenientJson(EngineProjectFile);

const decodeEngineProjectFile = Schema.decodeExit(EngineProjectFileFromJson);

export function parseEngineProjectFile(contents: string): EngineProjectFile | null {
  const decoded = decodeEngineProjectFile(contents);
  return Exit.isSuccess(decoded) ? decoded.value : null;
}

export function buildEngineProjectFileJsonSchema(): Record<string, unknown> {
  const document = Schema.toJsonSchemaDocument(EngineProjectFile, { onExcessProperty: "error" });
  const jsonSchema: Record<string, unknown> = {
    $schema: "https://json-schema.org/draft/2020-12/schema",
    $id: ENGINE_PROJECT_FILE_SCHEMA_URL,
    ...document.schema,
  };
  if (document.definitions && Object.keys(document.definitions).length > 0) {
    jsonSchema.$defs = document.definitions;
  }
  return jsonSchema;
}
