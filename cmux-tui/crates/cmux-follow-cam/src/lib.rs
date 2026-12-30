//! The follow camera: a crop of one aspect (9:16, 4:5, 1:1) that follows
//! what the person on the shared screen is doing, for the iPhone
//! screen-share viewer's Follow mode and for vertical cuts of recordings.
//!
//! - Focus: the newest of the text caret and a moving pointer, else recent
//!   damage (where pixels changed) inside the focused window, else the
//!   focused window, else the screen ([`Camera::focus`]).
//! - Cut: a change of focused window (an app or window switch) or an
//!   explicit [`Signal::Cut`] snaps the crop to the new focus. Signals for
//!   [`Config::cut_settle_us`] after a cut snap too, so the caret of the new window
//!   lands in the same shot.
//! - Dead zone: while the focus stays inside the middle [`Config::dead_zone`]
//!   of the crop's goal, the goal does not move (a locked shot).
//! - Pan: when the focus leaves the dead zone, the goal recentres on it and
//!   the crop moves there with bounded speed and acceleration
//!   ([`Config::max_speed`], [`Config::max_accel`]), braking so it stops on
//!   the goal instead of passing it.
//! - Manual: [`Camera::manual`] (a pinch or drag) holds the crop where the
//!   person put it and keeps its size; [`Camera::resume`] (a tap) pans back
//!   to the focus from there.
//! - Lookahead: a recording's cut ([`path`]) knows what comes next, so it
//!   can see caret and pointer moves [`Config::lookahead_us`] early.
//!
//! No I/O, no threads, no clock: every time is the caller's monotonic clock
//! in microseconds, and the same events give the same path at any frame
//! rate (the motion steps at [`STEP_US`]). Coordinates are the shared
//! screen's pixels, origin top left.

pub mod damage;
pub mod video;

use std::borrow::Cow;
use std::collections::VecDeque;

use serde::{Deserialize, Serialize};

/// The motion's fixed step: 240 Hz.
pub const STEP_US: u64 = 1_000_000 / 240;
/// After a cut, how long new focus signals still snap instead of pan, by
/// default ([`Config::cut_settle_us`]).
pub const CUT_SETTLE_US: u64 = 200_000;
/// Damage rects kept for the focus (newest last).
const MAX_DAMAGE: usize = 64;
/// A longer gap between two `advance` calls (a backgrounded viewer) puts
/// the crop on its goal instead of replaying every step.
const MAX_CATCH_UP_US: u64 = 10_000_000;
/// A pointer move shorter than this (pixels) is jitter, not intent.
const POINTER_MOVE_PX: f64 = 3.0;
const POINTER_MOVE_PX_SQ: f64 = POINTER_MOVE_PX * POINTER_MOVE_PX;
/// Closer than this (pixels) at a speed under one step's acceleration, the
/// crop is on its goal.
const SETTLE_PX: f64 = 0.5;

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct Rect {
    pub x: f64,
    pub y: f64,
    pub w: f64,
    pub h: f64,
}

impl Rect {
    pub const fn new(x: f64, y: f64, w: f64, h: f64) -> Self {
        Self { x, y, w, h }
    }

    pub fn center(&self) -> (f64, f64) {
        (self.x + self.w / 2.0, self.y + self.h / 2.0)
    }

    fn area(&self) -> f64 {
        self.w.max(0.0) * self.h.max(0.0)
    }

    fn union(&self, other: &Rect) -> Rect {
        let x = self.x.min(other.x);
        let y = self.y.min(other.y);
        let r = (self.x + self.w).max(other.x + other.w);
        let b = (self.y + self.h).max(other.y + other.h);
        Rect::new(x, y, r - x, b - y)
    }

    fn intersect(&self, other: &Rect) -> Option<Rect> {
        let x = self.x.max(other.x);
        let y = self.y.max(other.y);
        let r = (self.x + self.w).min(other.x + other.w);
        let b = (self.y + self.h).min(other.y + other.h);
        (r > x && b > y).then(|| Rect::new(x, y, r - x, b - y))
    }
}

/// One focus signal from the shared screen.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum Signal {
    /// The shared screen's size changed.
    Source { w: f64, h: f64 },
    /// The pointer's position.
    Pointer { x: f64, y: f64 },
    /// The text caret (insertion point) of the focused text.
    Caret { x: f64, y: f64, w: f64, h: f64 },
    /// The focused window's frame. A new `id` is a cut.
    Window { id: u64, x: f64, y: f64, w: f64, h: f64 },
    /// A region whose pixels changed.
    Damage { x: f64, y: f64, w: f64, h: f64 },
    /// A cut the source knows about (a scene change in a recording).
    Cut,
}

/// A signal at a time: one line of a trace file.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct Event {
    pub t_us: u64,
    #[serde(flatten)]
    pub signal: Signal,
}

/// Reads a trace: one JSON [`Event`] per line, blank lines skipped.
pub fn read_trace(text: &str) -> Result<Vec<Event>, serde_json::Error> {
    text.lines().filter(|line| !line.trim().is_empty()).map(serde_json::from_str).collect()
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct Config {
    /// The crop's width over its height: 9/16, 4/5, 1.
    pub aspect: f64,
    /// 1 is the largest crop of `aspect` the screen holds; 2 is half that.
    pub zoom: f64,
    /// The middle share of the crop (each axis) the focus may move in
    /// without moving the camera.
    pub dead_zone: f64,
    /// Top speed, in crop widths per second.
    pub max_speed: f64,
    /// Top acceleration, in crop widths per second squared.
    pub max_accel: f64,
    /// How long a caret or pointer move stays the focus.
    pub intent_hold_us: u64,
    /// How long damage stays the focus.
    pub damage_hold_us: u64,
    /// Damage covering more than this share of the screen (a full redraw,
    /// a scroll of everything) says nothing about where to look.
    pub damage_max_share: f64,
    /// After a cut, how long new focus still snaps instead of panning: short
    /// live, where the new window's caret comes at once; longer for a
    /// recording, where a new scene's first typing can come a second later.
    #[serde(default = "default_cut_settle_us")]
    pub cut_settle_us: u64,
    /// For a recording cut ([`path`]) only: how far ahead the caret and the
    /// pointer are seen, so a pan to a far caret ends as its typing starts
    /// instead of setting off then. It never reaches back past a cut. 0 (live,
    /// where nothing is known ahead) is off.
    #[serde(default)]
    pub lookahead_us: u64,
}

fn default_cut_settle_us() -> u64 {
    CUT_SETTLE_US
}

impl Default for Config {
    fn default() -> Self {
        Self {
            aspect: 9.0 / 16.0,
            zoom: 1.0,
            dead_zone: 0.6,
            max_speed: 3.0,
            max_accel: 12.0,
            intent_hold_us: 3_000_000,
            damage_hold_us: 800_000,
            damage_max_share: 0.4,
            cut_settle_us: CUT_SETTLE_US,
            lookahead_us: 0,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Mode {
    Follow,
    Manual,
}

#[derive(Debug, Clone, Copy, Default)]
struct Axis {
    pos: f64,
    vel: f64,
}

#[derive(Debug, Clone, Copy)]
struct StepParams {
    dt: f64,
    vmax: f64,
    dv_max: f64,
    half: f64,
    half_sq: f64,
    two_amax: f64,
}

impl StepParams {
    #[inline]
    fn new(config: &Config, crop_w: f64) -> Self {
        let dt = STEP_US as f64 / 1e6;
        let vmax = config.max_speed * crop_w;
        let amax = config.max_accel * crop_w;
        let dv_max = amax * dt;
        let half = dv_max * 0.5;
        Self { dt, vmax, dv_max, half, half_sq: half * half, two_amax: 2.0 * amax }
    }
}

impl Axis {
    #[inline]
    fn is_settled(&self, goal: f64) -> bool {
        self.pos == goal && self.vel == 0.0
    }

    /// One step toward `goal`: the speed the remaining distance allows to
    /// still stop on the goal, capped at `vmax`, reached with at most
    /// `amax` of acceleration.
    #[inline]
    fn step(&mut self, goal: f64, p: StepParams) {
        if self.is_settled(goal) {
            return;
        }
        let d = goal - self.pos;
        if d.abs() < SETTLE_PX && self.vel.abs() <= p.dv_max {
            self.pos = goal;
            self.vel = 0.0;
            return;
        }
        // The fastest speed that still stops within `d` when it loses
        // `dv_max` a step: v^2 / 2a + v dt / 2 = d.
        let brake = (p.half_sq + p.two_amax * d.abs()).sqrt() - p.half;
        let want = d.signum() * p.vmax.min(brake);
        self.vel += (want - self.vel).clamp(-p.dv_max, p.dv_max);
        let next = self.pos + self.vel * p.dt;
        if (goal - next).signum() != d.signum() && self.vel.abs() <= p.dv_max {
            // The last, slowest step lands on the goal instead of past it.
            self.pos = goal;
            self.vel = 0.0;
        } else {
            self.pos = next;
        }
    }
}

/// The follow camera. Feed it events in time order with [`Camera::push`]
/// and read the crop at any time with [`Camera::advance`].
#[derive(Debug, Clone)]
pub struct Camera {
    config: Config,
    source: (f64, f64),
    mode: Mode,
    /// The crop size; set by `zoom`, or by the person in manual mode.
    size: (f64, f64),
    x: Axis,
    y: Axis,
    /// Where the crop's top left is going.
    goal: (f64, f64),
    now_us: u64,
    /// The motion's time: the last [`STEP_US`] grid step it ran.
    sim_us: u64,
    /// Timestamp of the last `retarget` evaluation (used to skip no-op retargets).
    last_retarget_us: u64,
    /// Cached earliest timestamp `> last_retarget_us` when any hold or snap window can expire.
    next_expiry_us: Option<u64>,
    started: bool,
    window: Option<(u64, Rect)>,
    caret: Option<(u64, Rect)>,
    pointer: Option<(u64, f64, f64)>,
    /// When the pointer last moved more than `POINTER_MOVE_PX`.
    pointer_moved_us: Option<u64>,
    damage: VecDeque<(u64, Rect)>,
    /// Cached sum of damage areas pushed at `instant_at` for O(1) redraw checks.
    instant_at: Option<u64>,
    instant_area: f64,
    /// Signals up to this time snap.
    snap_until_us: Option<u64>,
    /// The best focus the shot since the last cut has framed.
    shot: Option<Rank>,
    /// The time of the last full redraw: its other rects are dropped too.
    redraw_at: Option<u64>,
}

/// How much a focus says about where the person looks, least first.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Rank {
    Window,
    Damage,
    Intent,
}

impl Camera {
    pub fn new(config: Config, source_w: f64, source_h: f64) -> Self {
        let mut camera = Self {
            config,
            source: (source_w, source_h),
            mode: Mode::Follow,
            size: (0.0, 0.0),
            x: Axis::default(),
            y: Axis::default(),
            goal: (0.0, 0.0),
            now_us: 0,
            sim_us: 0,
            last_retarget_us: 0,
            next_expiry_us: None,
            started: false,
            window: None,
            caret: None,
            pointer: None,
            pointer_moved_us: None,
            damage: VecDeque::new(),
            instant_at: None,
            instant_area: 0.0,
            snap_until_us: None,
            shot: None,
            redraw_at: None,
        };
        camera.size = camera.zoom_size(config.zoom);
        camera.center_on(source_w / 2.0, source_h / 2.0, true);
        camera
    }

    pub fn config(&self) -> &Config {
        &self.config
    }

    pub fn mode(&self) -> Mode {
        self.mode
    }

    /// The crop now, without moving time.
    pub fn rect(&self) -> Rect {
        self.clamp(self.x.pos, self.y.pos)
    }

    /// The crop's size for a zoom: the largest rect of `aspect` inside the
    /// screen, divided by `zoom`.
    fn zoom_size(&self, zoom: f64) -> (f64, f64) {
        let (sw, sh) = self.source;
        let zoom = zoom.max(1.0);
        let (w, h) = if sw / sh > self.config.aspect {
            (sh * self.config.aspect, sh)
        } else {
            (sw, sw / self.config.aspect)
        };
        (w / zoom, h / zoom)
    }

    fn clamp(&self, x: f64, y: f64) -> Rect {
        let (sw, sh) = self.source;
        let (w, h) = self.size;
        Rect::new(x.clamp(0.0, (sw - w).max(0.0)), y.clamp(0.0, (sh - h).max(0.0)), w, h)
    }

    fn center_on(&mut self, cx: f64, cy: f64, snap: bool) {
        let r = self.clamp(cx - self.size.0 / 2.0, cy - self.size.1 / 2.0);
        self.goal = (r.x, r.y);
        if snap {
            self.x = Axis { pos: r.x, vel: 0.0 };
            self.y = Axis { pos: r.y, vel: 0.0 };
        }
    }

    /// Applies one event, after moving the camera up to its time. Events
    /// older than the camera's time apply at the camera's time.
    pub fn push(&mut self, event: Event) {
        self.advance(event.t_us);
        let t = self.now_us;
        match event.signal {
            Signal::Source { w, h } => {
                self.source = (w, h);
                // The person's crop keeps its size (inside the new screen).
                self.size = match self.mode {
                    Mode::Manual => (self.size.0.min(w), self.size.1.min(h)),
                    Mode::Follow => self.zoom_size(self.config.zoom),
                };
                self.cut(t);
            }
            Signal::Pointer { x, y } => {
                // The first position says where the pointer rests, not
                // that anyone moved it.
                match self.pointer {
                    Some((_, px, py)) => {
                        let dx = x - px;
                        let dy = y - py;
                        let dist_sq = dx * dx + dy * dy;
                        let jitter = if dist_sq.is_finite() {
                            dist_sq < POINTER_MOVE_PX_SQ
                        } else {
                            dx.hypot(dy) < POINTER_MOVE_PX
                        };
                        if !jitter {
                            self.pointer = Some((t, x, y));
                            self.pointer_moved_us = Some(t);
                        }
                    }
                    None => self.pointer = Some((t, x, y)),
                }
            }
            Signal::Caret { x, y, w, h } => self.caret = Some((t, Rect::new(x, y, w, h))),
            Signal::Window { id, x, y, w, h } => {
                let switched = self.window.is_none_or(|(old, _)| old != id);
                self.window = Some((id, Rect::new(x, y, w, h)));
                if switched {
                    self.cut(t);
                }
            }
            Signal::Damage { x, y, w, h } => {
                // A redraw arrives as many rects at one time: judge the
                // share of the screen the whole instant covers, not each rect.
                let rect = Rect::new(x, y, w, h);
                let area = rect.area();
                let limit = self.source.0 * self.source.1 * self.config.damage_max_share;
                let instant = if self.instant_at == Some(t) { self.instant_area } else { 0.0 };
                if self.redraw_at == Some(t) {
                } else if instant + area > limit {
                    self.damage.retain(|(at, _)| *at != t);
                    self.instant_at = Some(t);
                    self.instant_area = 0.0;
                    self.redraw_at = Some(t);
                } else if area > 0.0 {
                    if self.damage.len() == MAX_DAMAGE
                        && let Some((evicted_at, evicted_r)) = self.damage.pop_front()
                        && evicted_at == t
                        && self.instant_at == Some(t)
                    {
                        self.instant_area = (self.instant_area - evicted_r.area()).max(0.0);
                    }
                    self.damage.push_back((t, rect));
                    if self.instant_at == Some(t) {
                        self.instant_area += area;
                    } else {
                        self.instant_at = Some(t);
                        self.instant_area = area;
                    }
                }
            }
            Signal::Cut => self.cut(t),
        }
        self.started = true;
        self.retarget();
    }

    /// A cut: what the old shot followed no longer counts, and the next
    /// focus snaps.
    fn cut(&mut self, t: u64) {
        self.caret = None;
        self.pointer_moved_us = None;
        self.damage.clear();
        self.instant_at = None;
        self.instant_area = 0.0;
        self.snap_until_us = Some(t.saturating_add(self.config.cut_settle_us));
        self.shot = None;
    }

    /// Earliest timestamp strictly greater than `after_us` at which any active hold or snap
    /// window can expire and alter `retarget()`.
    #[inline]
    fn next_expiry_after(&self, after_us: u64) -> Option<u64> {
        let mut best: Option<u64> = None;
        let mut consider = |exp: u64| {
            if exp > after_us {
                best = Some(match best {
                    Some(cur) => cur.min(exp),
                    None => exp,
                });
            }
        };
        if let Some((at, _)) = self.caret {
            consider(at.saturating_add(self.config.intent_hold_us).saturating_add(1));
        }
        if let Some(moved) = self.pointer_moved_us {
            consider(moved.saturating_add(self.config.intent_hold_us).saturating_add(1));
        }
        if let Some(until) = self.snap_until_us {
            consider(until.saturating_add(1));
        }
        if let Some(&(at, _)) = self.damage.front() {
            consider(at.saturating_add(self.config.damage_hold_us).saturating_add(1));
        }
        best
    }

    #[inline]
    fn prune_expired_damage(&mut self) {
        let t = self.now_us;
        let hold = self.config.damage_hold_us;
        while let Some(&(at, _)) = self.damage.front() {
            if t.saturating_sub(at) > hold {
                self.damage.pop_front();
            } else {
                break;
            }
        }
    }

    /// What the camera should look at now: the newest intent (caret or a
    /// moving pointer), else recent damage in the focused window, else the
    /// focused window, else nothing.
    pub fn focus(&self) -> Option<Rect> {
        self.ranked_focus().map(|(_, rect)| rect)
    }

    fn ranked_focus(&self) -> Option<(Rank, Rect)> {
        let t = self.now_us;
        let hold = self.config.intent_hold_us;
        let caret = self.caret.filter(|(at, _)| t.saturating_sub(*at) <= hold);
        let pointer = self
            .pointer
            .zip(self.pointer_moved_us)
            .filter(|(_, moved)| t.saturating_sub(*moved) <= hold)
            .map(|((_, x, y), moved)| (moved, Rect::new(x, y, 0.0, 0.0)));
        let intent = match (caret, pointer) {
            (Some(c), Some(p)) => Some(if p.0 > c.0 { p.1 } else { c.1 }),
            (c, p) => c.or(p).map(|(_, r)| r),
        };
        if let Some(intent) = intent {
            return Some((Rank::Intent, intent));
        }
        let window = self.window.map(|(_, r)| r);
        let damage = self
            .damage
            .iter()
            .filter(|(at, _)| t.saturating_sub(*at) <= self.config.damage_hold_us)
            .filter_map(|(_, r)| match window {
                Some(w) => r.intersect(&w),
                None => Some(*r),
            })
            .reduce(|a, b| a.union(&b));
        damage.map(|r| (Rank::Damage, r)).or(window.map(|r| (Rank::Window, r)))
    }

    /// Moves the goal when the focus has left the dead zone. Right after a
    /// cut the move is a snap, and a better focus than the shot's (the new
    /// window's caret after its frame) recentres even inside the dead zone.
    fn retarget(&mut self) {
        self.last_retarget_us = self.now_us;
        self.next_expiry_us = self.next_expiry_after(self.last_retarget_us);
        if self.mode == Mode::Manual {
            return;
        }
        let Some((rank, focus)) = self.ranked_focus() else { return };
        let (fx, fy) = focus.center();
        let snap = self.snap_until_us.is_some_and(|until| self.now_us <= until);
        let better = snap && self.shot.is_none_or(|shot| rank > shot);
        if snap {
            self.shot = self.shot.max(Some(rank));
        }
        if !better {
            let (w, h) = self.size;
            let margin_x = w * (1.0 - self.config.dead_zone) / 2.0;
            let margin_y = h * (1.0 - self.config.dead_zone) / 2.0;
            let (gx, gy) = self.goal;
            let inside = fx >= gx + margin_x
                && fx <= gx + w - margin_x
                && fy >= gy + margin_y
                && fy <= gy + h - margin_y;
            if inside {
                return;
            }
        }
        self.center_on(fx, fy, snap);
    }

    /// Moves time to `now_us` and returns the crop then.
    pub fn advance(&mut self, now_us: u64) -> Rect {
        let now_us = now_us.max(self.now_us);
        // The motion steps on a fixed grid, so where the caller samples
        // never changes the path; the crop shows the last grid step.
        let rem = now_us.checked_rem(STEP_US).unwrap_or(0);
        let grid = now_us.saturating_sub(rem);
        if !self.started || grid.saturating_sub(self.sim_us) > MAX_CATCH_UP_US {
            self.sim_us = grid;
            self.x = Axis { pos: self.goal.0, vel: 0.0 };
            self.y = Axis { pos: self.goal.1, vel: 0.0 };
        }
        if self.sim_us < grid {
            // Fast path: already settled and no hold/snap expires before `grid`.
            let initially_settled = self.mode == Mode::Manual
                || (self.x.is_settled(self.goal.0) && self.y.is_settled(self.goal.1));
            if initially_settled && self.next_expiry_us.is_none_or(|exp| exp > grid) {
                self.sim_us = grid;
            } else {
                let params = StepParams::new(&self.config, self.size.0);
                while self.sim_us < grid {
                    let settled = self.mode == Mode::Manual
                        || (self.x.is_settled(self.goal.0) && self.y.is_settled(self.goal.1));
                    if settled {
                        match self.next_expiry_us {
                            None => {
                                self.sim_us = grid;
                                break;
                            }
                            Some(exp) if exp > grid => {
                                self.sim_us = grid;
                                break;
                            }
                            Some(exp) => {
                                let before = exp.saturating_sub(1);
                                let before_rem = before.checked_rem(STEP_US).unwrap_or(0);
                                let jump = before.saturating_sub(before_rem);
                                if jump > self.sim_us {
                                    self.sim_us = jump;
                                }
                            }
                        }
                    }
                    self.sim_us = self.sim_us.saturating_add(STEP_US);
                    self.now_us = self.now_us.max(self.sim_us);
                    // Holds expire with time: a stale caret hands the focus on.
                    if self.next_expiry_us.is_some_and(|exp| self.now_us >= exp) {
                        self.prune_expired_damage();
                        self.retarget();
                    }
                    if self.mode == Mode::Follow {
                        self.x.step(self.goal.0, params);
                        self.y.step(self.goal.1, params);
                    }
                }
            }
        }
        self.now_us = now_us;
        if self.snap_until_us.is_some_and(|until| self.now_us > until) {
            self.snap_until_us = None;
        }
        self.rect()
    }

    /// The person took the camera (a pinch or a drag): hold `rect` (its
    /// size too) until [`Camera::resume`].
    pub fn manual(&mut self, rect: Rect) {
        self.mode = Mode::Manual;
        if rect.w > 0.0 && rect.h > 0.0 {
            self.size = (rect.w.min(self.source.0), rect.h.min(self.source.1));
        }
        let r = self.clamp(rect.x, rect.y);
        self.x = Axis { pos: r.x, vel: 0.0 };
        self.y = Axis { pos: r.y, vel: 0.0 };
        self.goal = (r.x, r.y);
    }

    /// Hands the camera back (a tap): pan from where the person left it to
    /// the focus, keeping their crop size.
    pub fn resume(&mut self) {
        self.mode = Mode::Follow;
        self.snap_until_us = None;
        self.next_expiry_us = self.next_expiry_after(self.last_retarget_us);
        if let Some(focus) = self.focus() {
            let (fx, fy) = focus.center();
            self.center_on(fx, fy, false);
        }
    }
}

/// One frame of a cut's camera path.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct Frame {
    pub t_us: u64,
    pub rect: Rect,
}

#[inline]
fn f64_to_u64_clamped(v: f64) -> u64 {
    if v.is_nan() || v < 1.0 {
        return 0;
    }
    let bits = v.to_bits();
    let exp = ((bits >> 52) & 0x7FF).wrapping_sub(1023);
    if exp >= 64 {
        return u64::MAX;
    }
    let mant = (bits & 0x000F_FFFF_FFFF_FFFF) | 0x0010_0000_0000_0000;
    if exp <= 52 { mant >> 52u64.wrapping_sub(exp) } else { mant << exp.wrapping_sub(52) }
}

/// The camera path over a whole trace, one frame every `1/fps` second from
/// the first event to the last: what a recording cutter crops by.
pub fn path(
    config: Config,
    source_w: f64,
    source_h: f64,
    events: &[Event],
    fps: f64,
) -> Vec<Frame> {
    let mut camera = Camera::new(config, source_w, source_h);
    let (Some(first), Some(last)) = (events.first(), events.last()) else {
        return Vec::new();
    };
    let ahead = look_ahead(events, config.lookahead_us);
    let frame_us = 1e6 / fps.max(1.0);
    let est =
        usize::try_from(f64_to_u64_clamped(last.t_us.saturating_sub(first.t_us) as f64 / frame_us))
            .unwrap_or(0)
            .saturating_add(2)
            .min(1 << 20);
    let mut frames = Vec::with_capacity(est);
    let mut next = ahead.iter().peekable();
    for i in 0u32.. {
        let offset = f64_to_u64_clamped((f64::from(i) * frame_us).round());
        let t = first.t_us.saturating_add(offset);
        if t > last.t_us {
            break;
        }
        while let Some(event) = next.next_if(|e| e.t_us <= t) {
            camera.push(*event);
        }
        frames.push(Frame { t_us: t, rect: camera.advance(t) });
    }
    frames
}

/// A trace with every caret and pointer signal `lookahead_us` earlier, but
/// never before the cut (a window switch, a [`Signal::Cut`], a new screen
/// size) it follows, so no shot shows what comes after the next cut.
fn look_ahead(events: &[Event], lookahead_us: u64) -> Cow<'_, [Event]> {
    if lookahead_us == 0 {
        return Cow::Borrowed(events);
    }
    let mut window = None;
    let mut cut_us = 0;
    let mut moved: Vec<(bool, Event)> = events
        .iter()
        .map(|event| {
            let t = event.t_us;
            match event.signal {
                Signal::Window { id, .. } if window != Some(id) => {
                    window = Some(id);
                    cut_us = t;
                }
                Signal::Cut | Signal::Source { .. } => cut_us = t,
                _ => {}
            }
            let intent = matches!(event.signal, Signal::Caret { .. } | Signal::Pointer { .. });
            let t_us = if intent { t.saturating_sub(lookahead_us).max(cut_us) } else { t };
            (intent, Event { t_us, ..*event })
        })
        .collect();
    // Stable: at one time a cut goes before the intent moved onto it.
    moved.sort_by_key(|(intent, event)| (event.t_us, *intent));
    Cow::Owned(moved.into_iter().map(|(_, event)| event).collect())
}

#[cfg(test)]
#[path = "bench_tests.rs"]
mod bench_tests;
