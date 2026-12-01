import {
  isThreadSessionEnvironmentKey,
  threadSessionEnvironmentSecretName,
} from "@cmux-engine/contracts";
import * as Effect from "effect/Effect";
import * as Option from "effect/Option";
import * as Schema from "effect/Schema";

import type * as ServerSecretStore from "../auth/ServerSecretStore.ts";

const decodeJson = Schema.decodeEffect(Schema.fromJsonString(Schema.Unknown));

/**
 * The values of a thread's `thread.create.sessionOptions.environment`. The thread record keeps only
 * the names; the server secret store keeps the values. Undefined when the thread has none or the
 * store cannot give them (logged). Names are checked again, so a hand-edited file adds nothing.
 */
export const readThreadSessionEnvironment = Effect.fn("readThreadSessionEnvironment")(function* (
  secretStore: Option.Option<ServerSecretStore.ServerSecretStore["Service"]>,
  threadId: string,
) {
  if (Option.isNone(secretStore)) return undefined;
  const stored = yield* secretStore.value
    .get(threadSessionEnvironmentSecretName(threadId))
    .pipe(Effect.option, Effect.map(Option.flatten));
  if (Option.isNone(stored)) return undefined;
  const parsed = yield* decodeJson(new TextDecoder().decode(stored.value)).pipe(
    Effect.orElseSucceed(() => undefined),
  );
  if (typeof parsed !== "object" || parsed === null) {
    yield* Effect.logWarning("Thread session environment is unreadable", { threadId });
    return undefined;
  }
  const environment = Object.fromEntries(
    Object.entries(parsed).filter(
      (entry): entry is [string, string] =>
        isThreadSessionEnvironmentKey(entry[0]) && typeof entry[1] === "string",
    ),
  );
  return Object.keys(environment).length === 0 ? undefined : environment;
});
