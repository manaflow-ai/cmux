// Copyright 2026 Manaflow, Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
/**
 * cmux builds have no server-side preview browser: no headless Chromium is bundled or downloaded
 * and the engine does not depend on a browser automation library. The service stays so the
 * WebSocket API keeps its shape; every viewer request fails and nothing registers as a browser
 * host with the preview automation broker. The environment does not advertise `serverBrowser`,
 * so clients never offer the server preview.
 */
import type {
  PreviewClearProfileError,
  PreviewReportProfilesInput,
} from "@cmux-engine/contracts";
import * as Context from "effect/Context";
import * as Effect from "effect/Effect";
import * as Layer from "effect/Layer";
import * as Option from "effect/Option";
import type * as Queue from "effect/Queue";
import * as Schema from "effect/Schema";
import type * as Scope from "effect/Scope";

export class ServerBrowserTabNotFoundError extends Schema.TaggedError<ServerBrowserTabNotFoundError>()(
  "ServerBrowserTabNotFoundError",
  { threadId: Schema.String, tabId: Schema.String },
) {
  override get message(): string {
    return "The server preview tab does not exist.";
  }
}

export class ServerBrowserLaunchError extends Schema.TaggedError<ServerBrowserLaunchError>()(
  "ServerBrowserLaunchError",
  { cause: Schema.Defect() },
) {
  override get message(): string {
    return "This environment has no server preview browser.";
  }
}

export type ServerBrowserViewerOutput = { readonly _tag: "gone" };

export interface ServerBrowserViewer {
  readonly output: Queue.Dequeue<ServerBrowserViewerOutput>;
  readonly input: (message: unknown) => Effect.Effect<void>;
}

export type ProfileReporter = (input: PreviewReportProfilesInput) => Effect.Effect<void>;

export class ServerBrowser extends Context.Service<
  ServerBrowser,
  {
    readonly attachViewer: (input: {
      readonly threadId: string;
      readonly tabId: string;
      readonly maxWidth: number;
      readonly maxHeight: number;
      readonly quality: number;
      readonly canOperate: boolean;
    }) => Effect.Effect<
      ServerBrowserViewer,
      ServerBrowserTabNotFoundError | ServerBrowserLaunchError,
      Scope.Scope
    >;
    readonly answerFileChooser: (input: {
      readonly threadId: string;
      readonly tabId: string;
      readonly chooserId: string;
      readonly files: ReadonlyArray<{
        readonly name: string;
        readonly mimeType: string;
        readonly buffer: Buffer;
      }>;
    }) => Effect.Effect<boolean>;
    readonly openDownload: (input: {
      readonly threadId: string;
      readonly tabId: string;
      readonly downloadId: string;
    }) => Effect.Effect<Option.Option<{ readonly path: string; readonly fileName: string }>>;
    readonly clearProfile: (profileId: string) => Effect.Effect<void, PreviewClearProfileError>;
    readonly profileReporter: Effect.Effect<ProfileReporter, never, Scope.Scope>;
  }
>()("cmux-engine/preview/ServerBrowser") {}

export const layer = Layer.succeed(
  ServerBrowser,
  ServerBrowser.of({
    attachViewer: Effect.fn("ServerBrowser.attachViewer")(function* () {
      return yield* new ServerBrowserLaunchError({ cause: "no server preview browser" });
    }),
    answerFileChooser: Effect.fn("ServerBrowser.answerFileChooser")(function* () {
      return false;
    }),
    openDownload: Effect.fn("ServerBrowser.openDownload")(function* () {
      return Option.none();
    }),
    clearProfile: Effect.fn("ServerBrowser.clearProfile")(function* () {}),
    profileReporter: Effect.succeed(() => Effect.void),
  }),
);
