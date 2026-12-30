import { getMediaQuery, REDUCED_MOTION_QUERY } from "../../ui/mediaQuery";
import { observeRootAttributes } from "../../ui/rootAttributeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { observeElementIntersection } from "../../ui/sharedIntersectionObserver";
import { observeElementResize } from "../../ui/sharedResizeObserver";
import { useEffect, useRef } from "react";
import { sceneMotionEnv } from "./motionProps";
import { drawParticles, ParticleField, particlePreset } from "./particleField";
import { sceneColor, sceneNumber } from "./sceneStyle";
import type { SceneNode } from "./store";

function particleColorsKey(colors: unknown): string {
  if (!Array.isArray(colors)) return colors === undefined || colors === null ? "" : JSON.stringify(colors);
  let key = `${colors.length}:`;
  for (let i = 0; i < colors.length; i += 1) {
    const item = colors[i];
    if (typeof item !== "string") return JSON.stringify(colors);
    key += `${item.length}:${item}|`;
  }
  return key;
}

/** The longest step one frame advances the field (a frame after a stall does not jump). */
const MAX_FRAME_SECONDS = 0.05;
const NOOP = () => {};

/** Resolves theme tokens (`accent`, `var(--...)`) to colors a canvas can paint: every color is
 * written to a hidden probe first and all are read after, so the style resolves once. */
function canvasColors(canvas: HTMLCanvasElement, value: unknown): string[] | null {
  if (!Array.isArray(value) || value.length === 0) return null;
  const doc = canvas.ownerDocument;
  const view = doc.defaultView;
  if (!view) return null;
  const limit = Math.min(value.length, 16);
  let holder: HTMLSpanElement | undefined;
  const colors: string[] = [];
  const probes: HTMLSpanElement[] = [];
  for (let i = 0; i < limit; i += 1) {
    const color = sceneColor(value[i]);
    if (!color) continue;
    if (!holder) {
      holder = doc.createElement("span");
      holder.hidden = true;
    }
    const probe = doc.createElement("span");
    probe.style.color = color;
    holder.appendChild(probe);
    colors.push(color);
    probes.push(probe);
  }
  if (!holder) return null;
  canvas.parentElement?.append(holder);
  const resolved: string[] = [];
  for (let i = 0; i < probes.length; i += 1) {
    resolved.push(view.getComputedStyle(probes[i]!).color || colors[i]!);
  }
  holder.remove();
  return resolved;
}

/**
 * `Particles`: one canvas filling the node's frame, one requestAnimationFrame loop that runs only
 * while the canvas is on screen, the page is visible and the app's motion is full (Reduce Motion and
 * `ui.animationSpeed: off` stop it and clear the canvas). Props reach the field through refs, so a
 * prop change never restarts the loop and a frame never renders React.
 */
export function SceneParticles({ node }: { node: SceneNode }) {
  const canvasRef = useRef<HTMLCanvasElement>(null);
  const field = useRef<ParticleField | null>(null);
  const kick = useRef<() => void>(NOOP);
  const lastBurst = useRef<number | undefined>(undefined);
  const preset = particlePreset(node.props.preset);
  const rate = sceneNumber(node.props.rate);
  const burst = sceneNumber(node.props.burst);
  const colors = node.props.colors;

  // The field and its loop live as long as the preset does.
  useEffect(() => {
    const canvas = canvasRef.current;
    const doc = canvas?.ownerDocument;
    const view = doc?.defaultView;
    if (!canvas || !doc || !view || !preset) return;
    // No observer, no frames: a host that cannot say the canvas is on screen never runs the loop.
    if (typeof view.IntersectionObserver !== "function" || typeof view.requestAnimationFrame !== "function") return;
    const current = new ParticleField(preset, canvasColors(canvas, colors));
    current.setRate(rate);
    field.current = current;
    let context: CanvasRenderingContext2D | null = null;
    let onScreen = false;
    let frame = 0;
    let last = 0;
    let scale = 1;
    let warmed = false;
    // Read when the loop starts and when a switch changes, never per frame.
    let env = sceneMotionEnv(doc, canvas);

    const allowed = () => onScreen && !isPageHidden(doc) && env.mode === "full";
    const clear = () => context?.clearRect(0, 0, current.width, current.height);
    const stop = () => {
      if (frame) view.cancelAnimationFrame(frame);
      frame = 0;
    };
    const tick = (now: number) => {
      frame = 0;
      if (!allowed()) {
        clear();
        current.particles.length = 0;
        return;
      }
      const dt = last ? Math.min((now - last) / 1000, MAX_FRAME_SECONDS) / env.speed : 0;
      last = now;
      current.step(dt);
      if (context) drawParticles(context, current.shapes(), current.width, current.height);
      if (current.active) frame = view.requestAnimationFrame(tick);
      else clear();
    };
    const start = () => {
      if (frame || !allowed()) return;
      if (!context) context = canvas.getContext("2d");
      if (!context) return;
      if (!warmed) {
        warmed = true;
        current.prewarm(3);
      }
      context.setTransform(scale, 0, 0, scale, 0, 0);
      last = 0;
      frame = view.requestAnimationFrame(tick);
    };
    kick.current = start;

    let sawPositiveSize = false;
    const planResize = (fromObserver = false): (() => void) | undefined => {
      const rect = canvas.getBoundingClientRect();
      // Ignore hidden-tab 0x0 collapse once a positive canvas size has been measured.
      if (fromObserver && rect.width <= 0 && rect.height <= 0 && sawPositiveSize) return undefined;
      const nextScale = Math.min(view.devicePixelRatio || 1, 3);
      const nextWidth = Math.max(1, Math.round(rect.width * nextScale));
      const nextHeight = Math.max(1, Math.round(rect.height * nextScale));
      const cssWidth = rect.width;
      const cssHeight = rect.height;
      return () => {
        if (!canvas.isConnected) return;
        if (cssWidth > 0 && cssHeight > 0) sawPositiveSize = true;
        scale = nextScale;
        if (canvas.width !== nextWidth) canvas.width = nextWidth;
        if (canvas.height !== nextHeight) canvas.height = nextHeight;
        current.resize(cssWidth, cssHeight);
        context?.setTransform(scale, 0, 0, scale, 0, 0);
      };
    };
    planResize(false)?.();
    const stopResize = observeElementResize(canvas, () => planResize(true));
    const stopVisibility = observeElementIntersection(canvas, (entry) => {
      onScreen = entry.isIntersecting;
      if (onScreen) start();
      else stop();
    });
    // The app's motion switch and Reduce Motion can change while the field runs.
    const recheck = () => {
      env = sceneMotionEnv(doc, canvas);
      if (allowed()) start();
      else {
        stop();
        clear();
        current.particles.length = 0;
      }
    };
    const stopSwitches = observeRootAttributes(doc, ["data-cmux-motion", "data-agent-motion"], recheck);
    const reduced = getMediaQuery(REDUCED_MOTION_QUERY, view);
    reduced?.addEventListener?.("change", recheck);
    const stopPageVisibility = onPageVisibilityChange(recheck, doc);
    return () => {
      stop();
      stopResize();
      stopVisibility();
      stopSwitches();
      reduced?.removeEventListener?.("change", recheck);
      stopPageVisibility();
      kick.current = NOOP;
      field.current = null;
    };
    // oxlint-disable-next-line react-hooks/exhaustive-deps -- rate, colors and bursts reach the running field below; only a new preset makes a new field
  }, [preset]);

  useEffect(() => {
    field.current?.setRate(rate);
    kick.current();
  }, [rate]);

  const colorKey = particleColorsKey(colors);
  useEffect(() => {
    const canvas = canvasRef.current;
    if (canvas && field.current) field.current.setColors(canvasColors(canvas, colors));
    // oxlint-disable-next-line react-hooks/exhaustive-deps -- `colorKey` is the colors' value; a new array with the same colors changes nothing
  }, [colorKey]);

  // `burst` is a counter: each increase fires one burst; the first value fires nothing.
  useEffect(() => {
    const previous = lastBurst.current;
    lastBurst.current = burst;
    if (burst === undefined || previous === undefined || burst <= previous) return;
    const canvas = canvasRef.current;
    if (!canvas || !field.current || sceneMotionEnv(canvas.ownerDocument, canvas).mode !== "full") return;
    field.current.burst();
    kick.current();
  }, [burst]);

  return <canvas ref={canvasRef} className="cmux-app-scene-particles-canvas" aria-hidden="true" />;
}
