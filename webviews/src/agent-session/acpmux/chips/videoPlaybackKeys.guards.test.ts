import { describe, expect, test } from "bun:test";
import type { KeyboardEvent as ReactKeyboardEvent } from "react";
import { onPlaybackKeyDown } from "./videoPlaybackKeys";
import { playbackKey } from "./videoPlaybackModel";

describe("playbackKey and onPlaybackKeyDown guards", () => {
  test("ignores defaultPrevented, IME composition, modified chords, and Shift+Space", () => {
    expect(playbackKey({ key: " ", defaultPrevented: true })).toBeUndefined();
    expect(playbackKey({ key: " ", isComposing: true })).toBeUndefined();
    expect(playbackKey({ key: " ", keyCode: 229 })).toBeUndefined();
    expect(playbackKey({ key: "k", nativeEvent: { isComposing: true } })).toBeUndefined();
    expect(playbackKey({ key: "l", nativeEvent: { keyCode: 229 } })).toBeUndefined();
    expect(playbackKey({ key: " ", shiftKey: true })).toBeUndefined();
    expect(playbackKey({ key: "k", metaKey: true })).toBeUndefined();
    expect(playbackKey({ key: " ", ctrlKey: true })).toBeUndefined();
    expect(playbackKey({ key: ".", altKey: true })).toBeUndefined();
  });

  test("accepts plain playback keys and Shift+K/L", () => {
    expect(playbackKey({ key: " " })).toEqual({ kind: "toggle" });
    expect(playbackKey({ key: "K", shiftKey: true })).toEqual({ kind: "toggle" });
    expect(playbackKey({ key: "L", shiftKey: true })).toEqual({ kind: "loop" });
    expect(playbackKey({ key: "." })).toEqual({ kind: "step", direction: 1 });
  });

  test("onPlaybackKeyDown yields to editable controls for all playback keys", () => {
    let paused = false;
    let prevented = false;
    const video = {
      paused: false,
      currentTime: 0,
      duration: 10,
      playbackRate: 1,
      loop: false,
      play: () => Promise.resolve(),
      pause: () => {
        paused = true;
      },
    } as unknown as HTMLVideoElement;
    const editableEvent = {
      key: ".",
      target: { closest: (sel: string) => (sel.includes("textarea") ? {} : null) },
      preventDefault: () => {
        prevented = true;
      },
      stopPropagation: () => {},
    } as unknown as ReactKeyboardEvent<HTMLElement>;
    onPlaybackKeyDown(editableEvent, () => [video]);
    expect(paused).toBe(false);
    expect(prevented).toBe(false);
  });
});
