"use client";

/**
 * Web Audio port of `OnboardingSoundEngine.swift` (manaflow-ai/cmux#75091 + #75193).
 *
 * Plays the 12 real bundled Foley WAV samples from `/onboarding/sfx/` AND synthesizes
 * the Cmaj9 / Lydian acoustic chimes through a 4.2 kHz low-pass filter, 2.2 kHz air shelf,
 * and an algorithmic medium-hall reverb bus (44% wet) matching the native macOS engine.
 */

export type OnboardingSoundCue =
  | "hover"
  | "arrival"
  | "terminalPrint"
  | "logoSwoosh"
  | "stepForward"
  | "stepBack"
  | "tourBeat1"
  | "tourBeat2"
  | "tourBeat3"
  | "tourBeat4"
  | "notification"
  | "interact"
  | "granted"
  | "nudge"
  | "cardShimmer"
  | "finale"
  | "typingSplash"
  | "textBreak"
  | "keystroke"
  | "keyReturn"
  | "mouseClick";

const BUNDLED_SAMPLES = [
  "typing-splash",
  "text-break",
  "key-return",
  "mouse-click",
  "keystroke-01",
  "keystroke-02",
  "keystroke-03",
  "keystroke-04",
  "keystroke-05",
  "keystroke-06",
  "keystroke-07",
  "keystroke-08",
] as const;

type SampleName = (typeof BUNDLED_SAMPLES)[number];

interface SynthNote {
  freq: number;
  delay: number;
  attack: number;
  decay: number;
  gain: number;
  pan: number;
  detuneRatio?: number;
}

class OnboardingSoundEngine {
  private ctx: AudioContext | null = null;
  private masterGain: GainNode | null = null;
  private synthIn: GainNode | null = null;
  private sampleOut: GainNode | null = null;
  private buffers = new Map<SampleName, AudioBuffer>();
  private loadingPromise: Promise<void> | null = null;
  private activeTypingSource: AudioBufferSourceNode | null = null;
  private activeBreakSource: AudioBufferSourceNode | null = null;
  private lastHoverAt = 0;
  private lastKeystrokeIndex = -1;
  private _muted = false;
  private _ready = false;
  private _unlocked = false;
  private pendingUnlockListeners = false;

  get muted(): boolean {
    return this._muted;
  }

  get unlocked(): boolean {
    return this._unlocked;
  }

  setMuted(muted: boolean): void {
    this._muted = muted;
    if (this.masterGain && this.ctx) {
      this.masterGain.gain.setTargetAtTime(muted ? 0 : 0.85, this.ctx.currentTime, 0.015);
    }
    if (muted) {
      this.stopLongSamples();
    }
  }

  private ensureContext(): AudioContext | null {
    if (typeof window === "undefined") return null;
    if (this.ctx) return this.ctx;

    const AudioCtx =
      window.AudioContext ||
      (window as unknown as { webkitAudioContext?: typeof AudioContext }).webkitAudioContext;
    if (!AudioCtx) return null;

    const ctx = new AudioCtx();
    this.ctx = ctx;

    const master = ctx.createGain();
    master.gain.value = this._muted ? 0 : 0.85;
    master.connect(ctx.destination);
    this.masterGain = master;

    // Sample path -> master (dry, crisp mechanical clicks/keystrokes)
    const sampleOut = ctx.createGain();
    sampleOut.gain.value = 1;
    sampleOut.connect(master);
    this.sampleOut = sampleOut;

    // Synth bus: LPF (4200Hz) -> HighShelf (2200Hz, +2dB) -> Dry (56%) + Hall Reverb (44%)
    const synthIn = ctx.createGain();
    synthIn.gain.value = 1;

    const lpf = ctx.createBiquadFilter();
    lpf.type = "lowpass";
    lpf.frequency.value = 4200;
    lpf.Q.value = 0.7;

    const airShelf = ctx.createBiquadFilter();
    airShelf.type = "highshelf";
    airShelf.frequency.value = 2200;
    airShelf.gain.value = 2.0;

    const dryGain = ctx.createGain();
    dryGain.gain.value = 0.56;

    const wetGain = ctx.createGain();
    wetGain.gain.value = 0.44;

    const convolver = ctx.createConvolver();
    convolver.buffer = this.createHallImpulse(ctx, 1.35, 2.8);

    synthIn.connect(lpf);
    lpf.connect(airShelf);
    airShelf.connect(dryGain);
    airShelf.connect(convolver);
    convolver.connect(wetGain);
    dryGain.connect(master);
    wetGain.connect(master);

    this.synthIn = synthIn;
    this._unlocked = ctx.state === "running";
    this.installUnlockHooks();
    return ctx;
  }

  private createHallImpulse(ctx: AudioContext, durationSec: number, decayExp: number): AudioBuffer {
    const rate = ctx.sampleRate;
    const length = Math.floor(rate * durationSec);
    const impulse = ctx.createBuffer(2, length, rate);
    for (let ch = 0; ch < 2; ch++) {
      const data = impulse.getChannelData(ch);
      let seed = ch === 0 ? 918273 : 372819;
      const nextRand = () => {
        seed = (seed * 1664525 + 1013904223) >>> 0;
        return (seed / 0xffffffff) * 2 - 1;
      };
      for (let i = 0; i < length; i++) {
        const t = i / length;
        const env = Math.pow(1 - t, decayExp);
        // Gentle early reflection warmth
        const early = i < rate * 0.04 ? 0.45 : 1.0;
        data[i] = nextRand() * env * early * 0.42;
      }
    }
    return impulse;
  }

  private installUnlockHooks(): void {
    if (this.pendingUnlockListeners || typeof window === "undefined") return;
    this.pendingUnlockListeners = true;
    const unlock = () => {
      this.unlock();
      if (this._unlocked) {
        window.removeEventListener("pointerdown", unlock, true);
        window.removeEventListener("keydown", unlock, true);
        this.pendingUnlockListeners = false;
      }
    };
    window.addEventListener("pointerdown", unlock, true);
    window.addEventListener("keydown", unlock, true);
  }

  async unlock(): Promise<boolean> {
    const ctx = this.ensureContext();
    if (!ctx) return false;
    if (ctx.state === "suspended") {
      try {
        await ctx.resume();
      } catch {
        return false;
      }
    }
    this._unlocked = ctx.state === "running";
    if (this._unlocked) {
      void this.preload();
    }
    return this._unlocked;
  }

  async preload(): Promise<void> {
    if (this._ready) return;
    this.installUnlockHooks();
    if (!this._unlocked || !this.ctx) return;
    if (this.loadingPromise) return this.loadingPromise;

    const ctx = this.ctx;
    this.loadingPromise = (async () => {
      await Promise.all(
        BUNDLED_SAMPLES.map(async (name) => {
          if (this.buffers.has(name)) return;
          try {
            const resp = await fetch(`/onboarding/sfx/${name}.wav`);
            if (!resp.ok) return;
            const arr = await resp.arrayBuffer();
            const decoded = await ctx.decodeAudioData(arr);
            this.buffers.set(name, decoded);
          } catch {
            // Gracefully fall back if a sample fails to decode
          }
        }),
      );
      this._ready = true;
    })();
    return this.loadingPromise;
  }

  stopLongSamples(): void {
    try {
      this.activeTypingSource?.stop();
    } catch {
      // ignore
    }
    this.activeTypingSource = null;
    try {
      this.activeBreakSource?.stop();
    } catch {
      // ignore
    }
    this.activeBreakSource = null;
  }

  private playSample(
    name: SampleName,
    volume: number,
    playbackRate = 1.0,
    trackSlot?: "typing" | "break",
  ): void {
    if (this._muted) return;
    const ctx = this.ensureContext();
    if (!ctx || !this.sampleOut) return;
    if (ctx.state === "suspended") {
      void ctx.resume().catch(() => {});
    }
    if (ctx.state !== "running") return;

    const buffer = this.buffers.get(name);
    if (!buffer) return;

    if (trackSlot === "typing") {
      try {
        this.activeTypingSource?.stop();
      } catch {
        // ignore
      }
    } else if (trackSlot === "break") {
      try {
        this.activeBreakSource?.stop();
      } catch {
        // ignore
      }
    }

    const src = ctx.createBufferSource();
    src.buffer = buffer;
    src.playbackRate.value = playbackRate;

    const g = ctx.createGain();
    g.gain.value = volume;

    src.connect(g);
    g.connect(this.sampleOut);
    src.start(ctx.currentTime);

    if (trackSlot === "typing") {
      this.activeTypingSource = src;
      src.onended = () => {
        if (this.activeTypingSource === src) this.activeTypingSource = null;
      };
    } else if (trackSlot === "break") {
      this.activeBreakSource = src;
      src.onended = () => {
        if (this.activeBreakSource === src) this.activeBreakSource = null;
      };
    }
  }

  private playBellNote(note: SynthNote): void {
    if (this._muted) return;
    const ctx = this.ensureContext();
    if (!ctx || !this.synthIn || ctx.state !== "running") return;

    const now = ctx.currentTime + note.delay;
    const dur = note.attack + note.decay + 0.05;

    const panner = ctx.createStereoPanner ? ctx.createStereoPanner() : null;
    if (panner) {
      panner.pan.value = Math.max(-1, Math.min(1, note.pan));
      panner.connect(this.synthIn);
    }
    const dest = panner ?? this.synthIn;

    // Warm glass-bell voice: fundamental + subtle octave shimmer + faint 3rd harmonic
    const harmonics: Array<{ ratio: number; weight: number; decayMul: number }> = [
      { ratio: 1.0, weight: 1.0, decayMul: 1.0 },
      { ratio: 2.0, weight: 0.24, decayMul: 0.62 },
      { ratio: 3.0, weight: 0.07, decayMul: 0.36 },
    ];
    if (note.detuneRatio) {
      harmonics.push({ ratio: note.detuneRatio, weight: 0.35, decayMul: 0.85 });
    }

    for (const h of harmonics) {
      const osc = ctx.createOscillator();
      osc.type = "sine";
      osc.frequency.setValueAtTime(note.freq * h.ratio, now);

      const env = ctx.createGain();
      const peak = note.gain * h.weight;
      env.gain.setValueAtTime(0.0001, now);
      env.gain.linearRampToValueAtTime(peak, now + Math.max(0.003, note.attack));
      env.gain.exponentialRampToValueAtTime(
        0.0001,
        now + Math.max(0.005, note.attack) + Math.max(0.04, note.decay * h.decayMul),
      );

      osc.connect(env);
      env.connect(dest);
      osc.start(now);
      osc.stop(now + dur);
    }
  }

  private playFilteredSwoosh(): void {
    if (this._muted) return;
    const ctx = this.ensureContext();
    if (!ctx || !this.synthIn || ctx.state !== "running") return;

    const now = ctx.currentTime;
    const dur = 0.42;
    const len = Math.floor(ctx.sampleRate * dur);
    const buf = ctx.createBuffer(1, len, ctx.sampleRate);
    const data = buf.getChannelData(0);
    for (let i = 0; i < len; i++) {
      data[i] = Math.random() * 2 - 1;
    }

    const src = ctx.createBufferSource();
    src.buffer = buf;

    const bp = ctx.createBiquadFilter();
    bp.type = "bandpass";
    bp.Q.value = 2.6;
    bp.frequency.setValueAtTime(420, now);
    bp.frequency.exponentialRampToValueAtTime(2400, now + 0.19);
    bp.frequency.exponentialRampToValueAtTime(880, now + dur);

    const g = ctx.createGain();
    g.gain.setValueAtTime(0.0001, now);
    g.gain.linearRampToValueAtTime(0.11, now + 0.11);
    g.gain.exponentialRampToValueAtTime(0.0001, now + dur);

    src.connect(bp);
    bp.connect(g);
    g.connect(this.synthIn);
    src.start(now);
    src.stop(now + dur);
  }

  play(cue: OnboardingSoundCue): void {
    if (this._muted) return;
    if (!this._unlocked || !this.ctx) return;
    const ctx = this.ctx;
    if (ctx.state === "suspended") {
      void ctx.resume().catch(() => {});
    }

    switch (cue) {
      case "typingSplash":
        this.playSample("typing-splash", 0.34, 1.0, "typing");
        return;

      case "textBreak":
        this.playSample("text-break", 0.28, 1.0, "break");
        return;

      case "keyReturn":
        this.playSample("key-return", 0.36, 1.0);
        return;

      case "mouseClick":
        this.playSample("mouse-click", 0.32, 0.96 + Math.random() * 0.08);
        return;

      case "keystroke": {
        let idx = Math.floor(Math.random() * 8);
        if (idx === this.lastKeystrokeIndex) idx = (idx + 1) % 8;
        this.lastKeystrokeIndex = idx;
        const name = `keystroke-0${idx + 1}` as SampleName;
        this.playSample(name, 0.28, 0.96 + Math.random() * 0.08);
        return;
      }

      case "hover": {
        const nowMs = performance.now();
        if (nowMs - this.lastHoverAt < 90) return;
        this.lastHoverAt = nowMs;
        this.playBellNote({
          freq: 1174.66, // D6
          delay: 0,
          attack: 0.004,
          decay: 0.095,
          gain: 0.032,
          pan: 0,
        });
        return;
      }

      case "arrival":
        this.playBellNote({ freq: 261.63, delay: 0.0, attack: 0.015, decay: 0.95, gain: 0.09, pan: -0.15 });
        this.playBellNote({ freq: 392.0, delay: 0.045, attack: 0.012, decay: 0.85, gain: 0.08, pan: 0.1 });
        this.playBellNote({ freq: 587.33, delay: 0.11, attack: 0.01, decay: 0.9, gain: 0.075, pan: 0.2 });
        return;

      case "terminalPrint":
        this.playBellNote({ freq: 523.25, delay: 0.0, attack: 0.006, decay: 0.22, gain: 0.05, pan: -0.1 });
        this.playBellNote({ freq: 783.99, delay: 0.055, attack: 0.006, decay: 0.26, gain: 0.045, pan: 0.12 });
        return;

      case "logoSwoosh":
        this.playFilteredSwoosh();
        this.playBellNote({ freq: 523.25, delay: 0.03, attack: 0.02, decay: 0.72, gain: 0.09, pan: -0.18 });
        this.playBellNote({ freq: 659.25, delay: 0.08, attack: 0.02, decay: 0.75, gain: 0.085, pan: 0.06 });
        this.playBellNote({ freq: 987.77, delay: 0.14, attack: 0.016, decay: 0.82, gain: 0.075, pan: 0.22 });
        return;

      case "stepForward":
        this.playBellNote({ freq: 523.25, delay: 0.0, attack: 0.008, decay: 0.32, gain: 0.07, pan: -0.12 });
        this.playBellNote({ freq: 659.25, delay: 0.065, attack: 0.008, decay: 0.42, gain: 0.075, pan: 0.14 });
        return;

      case "stepBack":
        this.playBellNote({ freq: 659.25, delay: 0.0, attack: 0.008, decay: 0.26, gain: 0.06, pan: 0.12 });
        this.playBellNote({ freq: 493.88, delay: 0.06, attack: 0.008, decay: 0.34, gain: 0.06, pan: -0.14 });
        return;

      case "tourBeat1":
        this.playBellNote({ freq: 392.0, delay: 0.0, attack: 0.014, decay: 0.65, gain: 0.08, pan: -0.16 });
        this.playBellNote({ freq: 523.25, delay: 0.07, attack: 0.012, decay: 0.7, gain: 0.085, pan: 0.04 });
        this.playBellNote({ freq: 783.99, delay: 0.14, attack: 0.01, decay: 0.78, gain: 0.07, pan: 0.2 });
        return;

      case "tourBeat2":
        this.playBellNote({ freq: 523.25, delay: 0.0, attack: 0.009, decay: 0.48, gain: 0.07, pan: -0.12 });
        this.playBellNote({ freq: 659.25, delay: 0.06, attack: 0.009, decay: 0.52, gain: 0.072, pan: 0.08 });
        this.playBellNote({ freq: 783.99, delay: 0.12, attack: 0.008, decay: 0.58, gain: 0.065, pan: 0.18 });
        return;

      case "tourBeat3":
        this.playBellNote({ freq: 587.33, delay: 0.0, attack: 0.01, decay: 0.5, gain: 0.072, pan: -0.14 });
        this.playBellNote({ freq: 739.99, delay: 0.065, attack: 0.009, decay: 0.56, gain: 0.07, pan: 0.06 });
        this.playBellNote({ freq: 987.77, delay: 0.13, attack: 0.008, decay: 0.65, gain: 0.062, pan: 0.2 });
        return;

      case "tourBeat4":
        this.playBellNote({ freq: 523.25, delay: 0.0, attack: 0.01, decay: 0.46, gain: 0.068, pan: -0.1 });
        this.playBellNote({ freq: 783.99, delay: 0.06, attack: 0.008, decay: 0.54, gain: 0.074, pan: 0.14 });
        return;

      case "notification":
        this.playBellNote({ freq: 880.0, delay: 0.0, attack: 0.006, decay: 0.34, gain: 0.085, pan: -0.12 });
        this.playBellNote({ freq: 1174.66, delay: 0.085, attack: 0.006, decay: 0.52, gain: 0.09, pan: 0.14 });
        return;

      case "interact":
        this.playBellNote({ freq: 783.99, delay: 0.0, attack: 0.005, decay: 0.19, gain: 0.055, pan: 0 });
        return;

      case "granted":
        this.playBellNote({ freq: 523.25, delay: 0.0, attack: 0.007, decay: 0.36, gain: 0.072, pan: -0.14 });
        this.playBellNote({ freq: 659.25, delay: 0.065, attack: 0.007, decay: 0.4, gain: 0.078, pan: 0.0 });
        this.playBellNote({ freq: 1046.5, delay: 0.13, attack: 0.006, decay: 0.56, gain: 0.082, pan: 0.16 });
        return;

      case "nudge":
        this.playBellNote({ freq: 311.13, delay: 0.0, attack: 0.006, decay: 0.15, gain: 0.065, pan: -0.08 });
        this.playBellNote({ freq: 277.18, delay: 0.075, attack: 0.006, decay: 0.19, gain: 0.06, pan: 0.08 });
        return;

      case "cardShimmer":
        this.playBellNote({ freq: 659.25, delay: 0.0, attack: 0.012, decay: 0.55, gain: 0.06, pan: -0.16 });
        this.playBellNote({ freq: 987.77, delay: 0.07, attack: 0.01, decay: 0.62, gain: 0.055, pan: 0.16 });
        return;

      case "finale":
        // Lush Cmaj9 resolution
        this.playBellNote({ freq: 261.63, delay: 0.0, attack: 0.02, decay: 1.55, gain: 0.1, pan: -0.25 });
        this.playBellNote({ freq: 392.0, delay: 0.05, attack: 0.018, decay: 1.45, gain: 0.088, pan: -0.1 });
        this.playBellNote({ freq: 493.88, delay: 0.105, attack: 0.016, decay: 1.4, gain: 0.082, pan: 0.05 });
        this.playBellNote({ freq: 587.33, delay: 0.165, attack: 0.014, decay: 1.45, gain: 0.078, pan: 0.16 });
        this.playBellNote({ freq: 659.25, delay: 0.225, attack: 0.012, decay: 1.5, gain: 0.074, pan: 0.24 });
        this.playBellNote({ freq: 1046.5, delay: 0.295, attack: 0.01, decay: 1.65, gain: 0.065, pan: 0.0 });
        return;
    }
  }
}

export const soundEngine = new OnboardingSoundEngine();
