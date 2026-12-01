import * as Context from "effect/Context";
import * as Effect from "effect/Effect";
import * as FileSystem from "effect/FileSystem";
import * as Layer from "effect/Layer";
import * as Option from "effect/Option";
import * as Path from "effect/Path";
import * as Schema from "effect/Schema";

import { ENGINE_PROJECT_FILE_NAME, type EngineProjectFile } from "@cmux-engine/contracts";
import { EngineProjectFileFromJson } from "@cmux-engine/shared/engineProjectFile";

const decodeEngineProjectFileJson = Schema.decodeEffect(EngineProjectFileFromJson);

export class EngineProjectFileLoadError extends Schema.TaggedError<EngineProjectFileLoadError>()(
  "EngineProjectFileLoadError",
  {
    operation: Schema.Literals(["read", "decode"]),
    workspaceRoot: Schema.String,
    filePath: Schema.String,
    cause: Schema.Defect(),
  },
) {
  override get message(): string {
    return `Failed to ${this.operation} ${ENGINE_PROJECT_FILE_NAME} at ${this.filePath}.`;
  }
}

export class EngineProjectFileLoader extends Context.Service<
  EngineProjectFileLoader,
  {
    /** Never fails; missing/unreadable/invalid files return none, with warnings for invalid files. */
    readonly load: (workspaceRoot: string) => Effect.Effect<Option.Option<EngineProjectFile>>;
  }
>()("cmux-engine/project/EngineProjectFileLoader") {}

const logEngineProjectFileLoadError = (error: EngineProjectFileLoadError) =>
  Effect.logWarning(error).pipe(
    Effect.annotateLogs({
      operation: error.operation,
      workspaceRoot: error.workspaceRoot,
      filePath: error.filePath,
      errorTag: error._tag,
    }),
  );

/** @public */
export const make = Effect.gen(function* () {
  const fileSystem = yield* FileSystem.FileSystem;
  const path = yield* Path.Path;

  const load: EngineProjectFileLoader["Service"]["load"] = Effect.fn("EngineProjectFileLoader.load")(
    function* (workspaceRoot) {
      const filePath = path.join(workspaceRoot, ENGINE_PROJECT_FILE_NAME);
      const raw = yield* fileSystem.readFileString(filePath).pipe(
        Effect.asSome,
        Effect.catchTags({
          PlatformError: (error) =>
            error.reason._tag === "NotFound"
              ? Effect.succeed(Option.none<string>())
              : logEngineProjectFileLoadError(
                  new EngineProjectFileLoadError({
                    operation: "read",
                    workspaceRoot,
                    filePath,
                    cause: error,
                  }),
                ).pipe(Effect.as(Option.none<string>())),
        }),
      );
      if (Option.isNone(raw)) {
        return Option.none<EngineProjectFile>();
      }
      return yield* decodeEngineProjectFileJson(raw.value).pipe(
        Effect.asSome,
        Effect.catchTags({
          SchemaError: (error) =>
            logEngineProjectFileLoadError(
              new EngineProjectFileLoadError({
                operation: "decode",
                workspaceRoot,
                filePath,
                cause: error,
              }),
            ).pipe(Effect.as(Option.none<EngineProjectFile>())),
        }),
      );
    },
  );

  return EngineProjectFileLoader.of({ load });
});

export const layer = Layer.effect(EngineProjectFileLoader, make);
