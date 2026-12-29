// Lazy chunk loaders for non-first-frame agent-pane modules (ModelPicker, LocationPicker's
// Combobox popup, ComposerQueue, CloudOptionsMenu, ThreadMinimap, ChatFindBar, WorkflowSideTab,
// ArtifactPanel, ComputerUsePreviewCard, PastChat, NewTabAppSlot, SceneMount, and AnnotationOverlay).
// Each loader is registered with `lazyChunk` so `bun test` preloads them in beforeAll while
// production `pane.js` keeps them out of its synchronous cold-open entry graph.
import { lazyChunk } from "../../lazyChunk";

type ModelPickerModule = typeof import("./ModelPicker");
type LocationPickerComboboxModule = typeof import("./LocationPickerCombobox");
type ComposerQueueModule = typeof import("./ComposerQueue");
type CloudOptionsMenuModule = typeof import("./cloudOptions/CloudOptionsMenu");
type ThreadMinimapModule = typeof import("./threadMinimap/ThreadMinimap");
type ChatFindBarModule = typeof import("./conversation/ChatFindBar");
type WorkflowSideTabModule = typeof import("./summary/WorkflowSideTab");
type ArtifactPanelModule = typeof import("./conversation/ArtifactPanel");
type ComputerUsePreviewCardModule = typeof import("./computerUse/ComputerUsePreviewCard");
type PastChatModule = typeof import("./PastChat");
type NewTabAppSlotModule = typeof import("./newtab/NewTabAppSlot");
type ScenePanelsModule = typeof import("../../apps/scene/panels");
type AnnotationOverlayModule = typeof import("../../annotations/AnnotationOverlay");

function makeChunkSlot<T>(importer: () => Promise<T>): {
  load: () => Promise<T>;
  get: () => T | undefined;
} {
  let loaded: T | undefined;
  let inflight: Promise<T> | undefined;
  const load = lazyChunk((): Promise<T> => {
    if (loaded) return Promise.resolve(loaded);
    if (!inflight) {
      inflight = importer().then(
        (mod) => {
          loaded = mod;
          return mod;
        },
        (error: unknown) => {
          inflight = undefined;
          throw error;
        },
      );
    }
    return inflight;
  });
  return {
    load,
    get: () => loaded,
  };
}

const modelPickerSlot = makeChunkSlot<ModelPickerModule>(() => import("./ModelPicker"));
export const loadModelPicker = modelPickerSlot.load;
export const loadedModelPicker = modelPickerSlot.get;

const locationPickerComboboxSlot = makeChunkSlot<LocationPickerComboboxModule>(
  () => import("./LocationPickerCombobox"),
);
export const loadLocationPickerCombobox = locationPickerComboboxSlot.load;
export const loadedLocationPickerCombobox = locationPickerComboboxSlot.get;

const composerQueueSlot = makeChunkSlot<ComposerQueueModule>(() => import("./ComposerQueue"));
export const loadComposerQueue = composerQueueSlot.load;
export const loadedComposerQueue = composerQueueSlot.get;

const cloudOptionsMenuSlot = makeChunkSlot<CloudOptionsMenuModule>(() => import("./cloudOptions/CloudOptionsMenu"));
export const loadCloudOptionsMenu = cloudOptionsMenuSlot.load;
export const loadedCloudOptionsMenu = cloudOptionsMenuSlot.get;

const threadMinimapSlot = makeChunkSlot<ThreadMinimapModule>(() => import("./threadMinimap/ThreadMinimap"));
export const loadThreadMinimap = threadMinimapSlot.load;
export const loadedThreadMinimap = threadMinimapSlot.get;

const chatFindBarSlot = makeChunkSlot<ChatFindBarModule>(() => import("./conversation/ChatFindBar"));
export const loadChatFindBar = chatFindBarSlot.load;
export const loadedChatFindBar = chatFindBarSlot.get;

const workflowSideTabSlot = makeChunkSlot<WorkflowSideTabModule>(() => import("./summary/WorkflowSideTab"));
export const loadWorkflowSideTab = workflowSideTabSlot.load;
export const loadedWorkflowSideTab = workflowSideTabSlot.get;

const artifactPanelSlot = makeChunkSlot<ArtifactPanelModule>(() => import("./conversation/ArtifactPanel"));
export const loadArtifactPanel = artifactPanelSlot.load;
export const loadedArtifactPanel = artifactPanelSlot.get;

const computerUsePreviewCardSlot = makeChunkSlot<ComputerUsePreviewCardModule>(
  () => import("./computerUse/ComputerUsePreviewCard"),
);
export const loadComputerUsePreviewCard = computerUsePreviewCardSlot.load;
export const loadedComputerUsePreviewCard = computerUsePreviewCardSlot.get;

const pastChatSlot = makeChunkSlot<PastChatModule>(() => import("./PastChat"));
export const loadPastChat = pastChatSlot.load;
export const loadedPastChat = pastChatSlot.get;

const newTabAppSlot = makeChunkSlot<NewTabAppSlotModule>(() => import("./newtab/NewTabAppSlot"));
export const loadNewTabAppSlot = newTabAppSlot.load;
export const loadedNewTabAppSlot = newTabAppSlot.get;

const scenePanelsSlot = makeChunkSlot<ScenePanelsModule>(() => import("../../apps/scene/panels"));
export const loadScenePanels = scenePanelsSlot.load;
export const loadedScenePanels = scenePanelsSlot.get;

const annotationOverlaySlot = makeChunkSlot<AnnotationOverlayModule>(
  () => import("../../annotations/AnnotationOverlay"),
);
export const loadAnnotationOverlay = annotationOverlaySlot.load;
export const loadedAnnotationOverlay = annotationOverlaySlot.get;
