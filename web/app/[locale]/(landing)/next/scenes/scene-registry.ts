import type { ComponentType } from "react";
import { BROWSER_USE_SCENE_SPEC, BrowserUseScene } from "./scene-browser-use";
import { CHIEF_SCENE_SPEC, ChiefScene } from "./scene-chief";
import { COMPUTER_USE_SCENE_SPEC, ComputerUseScene } from "./scene-computer-use";
import { DIFF_VIEWER_SCENE_SPEC, DiffViewerScene } from "./scene-diff-viewer";
import { GROUPS_SCREENS_SCENE_SPEC, GroupsScreensScene } from "./scene-groups-screens";
import { LINKED_CHATS_SCENE_SPEC, LinkedChatsScene } from "./scene-linked-chats";

export type CmuxSceneId =
  | "chief"
  | "groups-screens"
  | "diff-viewer"
  | "browser-use"
  | "computer-use"
  | "linked-chats";

export type RegisteredScene = {
  id: CmuxSceneId;
  title: string;
  width: number;
  height: number;
  Component: ComponentType<{ label: string }>;
};

/**
 * Central registry of reusable component-built cmux demos.
 * Add a new SceneSpec + component here to reuse it across /next, docs, or captures.
 */
export const CMUX_SCENES: Record<CmuxSceneId, RegisteredScene> = {
  chief: {
    id: "chief",
    title: CHIEF_SCENE_SPEC.title,
    width: CHIEF_SCENE_SPEC.width,
    height: CHIEF_SCENE_SPEC.height,
    Component: ChiefScene,
  },
  "groups-screens": {
    id: "groups-screens",
    title: GROUPS_SCREENS_SCENE_SPEC.title,
    width: GROUPS_SCREENS_SCENE_SPEC.width,
    height: GROUPS_SCREENS_SCENE_SPEC.height,
    Component: GroupsScreensScene,
  },
  "diff-viewer": {
    id: "diff-viewer",
    title: DIFF_VIEWER_SCENE_SPEC.title,
    width: DIFF_VIEWER_SCENE_SPEC.width,
    height: DIFF_VIEWER_SCENE_SPEC.height,
    Component: DiffViewerScene,
  },
  "browser-use": {
    id: "browser-use",
    title: BROWSER_USE_SCENE_SPEC.title,
    width: BROWSER_USE_SCENE_SPEC.width,
    height: BROWSER_USE_SCENE_SPEC.height,
    Component: BrowserUseScene,
  },
  "computer-use": {
    id: "computer-use",
    title: COMPUTER_USE_SCENE_SPEC.title,
    width: COMPUTER_USE_SCENE_SPEC.width,
    height: COMPUTER_USE_SCENE_SPEC.height,
    Component: ComputerUseScene,
  },
  "linked-chats": {
    id: "linked-chats",
    title: LINKED_CHATS_SCENE_SPEC.title,
    width: LINKED_CHATS_SCENE_SPEC.width,
    height: LINKED_CHATS_SCENE_SPEC.height,
    Component: LinkedChatsScene,
  },
};
