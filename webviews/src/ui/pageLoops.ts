import { pageClocks } from "./pageClock";
import { isPageHidden } from "./visibleInterval";

export type PageLoops = {
  visibilityState: DocumentVisibilityState;
  parked: boolean;
  loops: number;
  hidden_loops: number;
  animations: {
    playState: AnimationPlayState;
    animationName?: string;
    target?: string;
    pseudoElement?: string | null;
  }[];
  clocks: ReturnType<typeof pageClocks>;
};

type DebugWindow = Window & {
  __cmuxPageParked?: boolean;
  cmuxDebug?: { loops?: () => PageLoops };
};

export function pageLoops(doc: Document = document): PageLoops {
  const runningAnimations: PageLoops["animations"] = [];
  if (typeof doc.getAnimations === "function") {
    const animations = doc.getAnimations();
    for (let i = 0; i < animations.length; i += 1) {
      const animation = animations[i]!;
      if (animation.playState !== "running") continue;
      const timing = animation.effect?.getComputedTiming?.();
      if (!timing || (timing.iterations !== Infinity && timing.duration !== Infinity)) continue;
      const effect = animation.effect as KeyframeEffect | null;
      const target = effect?.target;
      runningAnimations.push({
        playState: animation.playState,
        animationName: (animation as CSSAnimation).animationName,
        target: target?.getAttribute("class") || target?.id || target?.tagName,
        pseudoElement: effect?.pseudoElement,
      });
    }
  }
  const parked = (doc.defaultView as DebugWindow | null)?.__cmuxPageParked === true;
  const hidden = isPageHidden(doc);
  const clocks = pageClocks(doc);
  // Only registered clocks and running infinite animations are counted; this is not a
  // global interception of every timer in the page.
  const loops = runningAnimations.length + clocks.running;
  return {
    visibilityState: doc.visibilityState,
    parked,
    loops,
    hidden_loops: hidden ? loops : 0,
    animations: runningAnimations,
    clocks,
  };
}

export function installPageLoops(doc: Document = document): void {
  const target = doc.defaultView as DebugWindow | null;
  if (!target) return;
  if (!target.cmuxDebug) target.cmuxDebug = {};
  target.cmuxDebug.loops = () => pageLoops(doc);
}
