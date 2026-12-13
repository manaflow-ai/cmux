//! VideoToolbox H.264 encoder for macOS hosts (the hardware media engine), behind the
//! same `H264Encoder` trait as x264 and openh264. Low-latency rate control, real time,
//! no frame reordering, infinite GOP with IDR on request; output converted from the
//! length-prefixed (AVCC) form to Annex-B with SPS/PPS before every IDR.

use crate::frame_guard::{FrameGuard, keyframe_max_bytes, next_keyframe_floor};
use crate::spend_ceiling::SpendCeiling;
use crate::{H264Encoder, I420, Res};

mod surface;
use std::ffi::c_void;
use std::os::raw::{c_int, c_long};
use std::ptr::{null, null_mut};
use std::sync::Mutex;
pub use surface::{ColorTag, SurfaceEncoder, SurfaceFormat, SurfaceFrame, SurfaceRect};

type CFTypeRef = *const c_void;
type CFStringRef = *const c_void;
type CFDictionaryRef = *const c_void;
type CFAllocatorRef = *const c_void;
type CFNumberRef = *const c_void;
type CFBooleanRef = *const c_void;
type CFArrayRef = *const c_void;
type OSStatus = i32;
type VTCompressionSessionRef = *mut c_void;
type CVPixelBufferRef = *mut c_void;
type CMSampleBufferRef = *mut c_void;
type CMBlockBufferRef = *mut c_void;
type CMFormatDescriptionRef = *mut c_void;
type CVPixelBufferPoolRef = *mut c_void;
type VTPixelTransferSessionRef = *mut c_void;

#[repr(C)]
#[derive(Clone, Copy)]
struct CMTime {
    value: i64,
    timescale: i32,
    flags: u32,
    epoch: i64,
}

const K_CM_TIME_FLAGS_VALID: u32 = 1;
const INVALID_TIME: CMTime = CMTime { value: 0, timescale: 0, flags: 0, epoch: 0 };
const CODEC_H264: u32 = u32::from_be_bytes(*b"avc1");
const CODEC_HEVC: u32 = u32::from_be_bytes(*b"hvc1");

/// HEVC instead of H.264, for a measurement only (`CMUX_RD_VT_CODEC=hevc`, read once): the
/// encode self-test's cost of the other codec on the same hardware. Unset (or anything else)
/// keeps H.264, the only codec the viewer decodes.
fn hevc_requested() -> bool {
    static HEVC: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *HEVC.get_or_init(|| {
        std::env::var("CMUX_RD_VT_CODEC").is_ok_and(|v| v.trim().eq_ignore_ascii_case("hevc"))
    })
}
const PIXEL_420V: u32 = u32::from_be_bytes(*b"420v");
const CF_NUMBER_SINT32: c_long = 3;
const CF_NUMBER_FLOAT64: c_long = 6;
/// H.264's largest QP: a ceiling there is no ceiling.
const H264_MAX_QP: u8 = 51;

#[repr(C)]
struct CFDictionaryKeyCallBacks {
    _p: [u8; 0],
}
#[repr(C)]
struct CFDictionaryValueCallBacks {
    _p: [u8; 0],
}

type OutputCallback = extern "C" fn(*mut c_void, *mut c_void, OSStatus, u32, CMSampleBufferRef);

crate::framework! {
    mod cf_sys = "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation" {
        static kCFBooleanTrue: CFBooleanRef;
        static kCFBooleanFalse: CFBooleanRef;
        ref kCFTypeDictionaryKeyCallBacks: CFDictionaryKeyCallBacks;
        ref kCFTypeDictionaryValueCallBacks: CFDictionaryValueCallBacks;
        ref kCFTypeArrayCallBacks: c_void;
        fn CFDictionaryCreate(a: CFAllocatorRef, keys: *const CFTypeRef, values: *const CFTypeRef, n: c_long, kcb: *const CFDictionaryKeyCallBacks, vcb: *const CFDictionaryValueCallBacks) -> CFDictionaryRef;
        fn CFNumberCreate(a: CFAllocatorRef, t: c_long, v: *const c_void) -> CFNumberRef;
        fn CFArrayGetCount(a: CFArrayRef) -> c_long;
        fn CFArrayGetValueAtIndex(a: CFArrayRef, i: c_long) -> CFTypeRef;
        fn CFArrayCreate(a: CFAllocatorRef, values: *const CFTypeRef, n: c_long, callbacks: *const c_void) -> CFArrayRef;
        fn CFDictionaryGetValue(d: CFDictionaryRef, k: CFTypeRef) -> CFTypeRef;
        fn CFNumberGetValue(n: CFNumberRef, t: c_long, out: *mut c_void) -> u8;
        fn CFDictionaryContainsKey(d: CFDictionaryRef, k: CFTypeRef) -> u8;
        fn CFRelease(v: CFTypeRef);
    }
}
use cf_sys::*;

crate::framework! {
    mod cv_sys = "/System/Library/Frameworks/CoreVideo.framework/CoreVideo" {
        static kCVPixelBufferIOSurfacePropertiesKey: CFStringRef;
        static kCVImageBufferColorPrimaries_ITU_R_709_2: CFStringRef;
        static kCVImageBufferColorPrimaries_P3_D65: CFStringRef;
        static kCVImageBufferTransferFunction_ITU_R_709_2: CFStringRef;
        static kCVImageBufferYCbCrMatrix_ITU_R_709_2: CFStringRef;
        fn CVPixelBufferCreate(a: CFAllocatorRef, w: usize, h: usize, fmt: u32, attrs: CFDictionaryRef, out: *mut CVPixelBufferRef) -> i32;
        fn CVPixelBufferLockBaseAddress(pb: CVPixelBufferRef, flags: u64) -> i32;
        fn CVPixelBufferUnlockBaseAddress(pb: CVPixelBufferRef, flags: u64) -> i32;
        fn CVPixelBufferGetBaseAddressOfPlane(pb: CVPixelBufferRef, plane: usize) -> *mut u8;
        fn CVPixelBufferGetBytesPerRowOfPlane(pb: CVPixelBufferRef, plane: usize) -> usize;
        fn CVPixelBufferCreateWithIOSurface(a: CFAllocatorRef, surface: *mut c_void, attrs: CFDictionaryRef, out: *mut CVPixelBufferRef) -> i32;
    }
}
use cv_sys::*;

crate::framework! {
    mod iosurface_sys = "/System/Library/Frameworks/IOSurface.framework/IOSurface" {
        fn IOSurfaceGetWidth(surface: *mut c_void) -> usize;
        fn IOSurfaceGetHeight(surface: *mut c_void) -> usize;
        fn IOSurfaceGetPixelFormat(surface: *mut c_void) -> u32;
    }
}
use iosurface_sys::*;

crate::framework! {
    mod cm_sys = "/System/Library/Frameworks/CoreMedia.framework/CoreMedia" {
        static kCMSampleAttachmentKey_NotSync: CFStringRef;
        fn CMSampleBufferGetDataBuffer(sb: CMSampleBufferRef) -> CMBlockBufferRef;
        fn CMSampleBufferGetFormatDescription(sb: CMSampleBufferRef) -> CMFormatDescriptionRef;
        fn CMSampleBufferGetSampleAttachmentsArray(sb: CMSampleBufferRef, create: u8) -> CFArrayRef;
        fn CMBlockBufferGetDataLength(b: CMBlockBufferRef) -> usize;
        fn CMBlockBufferCopyDataBytes(b: CMBlockBufferRef, off: usize, len: usize, dst: *mut c_void) -> OSStatus;
        fn CMVideoFormatDescriptionGetH264ParameterSetAtIndex(d: CMFormatDescriptionRef, i: usize, ptr: *mut *const u8, size: *mut usize, count: *mut usize, nal_header_len: *mut c_int) -> OSStatus;
    }
}
use cm_sys::*;

// HEVC's parameter sets, bound apart from `cm_sys` so an OS without the call keeps H.264 as
// before; only a `CMUX_RD_VT_CODEC=hevc` measurement uses it.
crate::framework! {
    mod cm_hevc_sys = "/System/Library/Frameworks/CoreMedia.framework/CoreMedia" {
        fn CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(d: CMFormatDescriptionRef, i: usize, ptr: *mut *const u8, size: *mut usize, count: *mut usize, nal_header_len: *mut c_int) -> OSStatus;
    }
}

crate::framework! {
    mod vt_sys = "/System/Library/Frameworks/VideoToolbox.framework/VideoToolbox" {
        static kVTVideoEncoderSpecification_EnableLowLatencyRateControl: CFStringRef;
        static kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: CFStringRef;
        static kVTCompressionPropertyKey_RealTime: CFStringRef;
        static kVTCompressionPropertyKey_AllowFrameReordering: CFStringRef;
        static kVTCompressionPropertyKey_MaxKeyFrameInterval: CFStringRef;
        static kVTCompressionPropertyKey_ExpectedFrameRate: CFStringRef;
        static kVTCompressionPropertyKey_AverageBitRate: CFStringRef;
        static kVTCompressionPropertyKey_DataRateLimits: CFStringRef;
        static kVTCompressionPropertyKey_ProfileLevel: CFStringRef;
        static kVTProfileLevel_H264_High_AutoLevel: CFStringRef;
        static kVTProfileLevel_H264_ConstrainedBaseline_AutoLevel: CFStringRef;
        static kVTEncodeFrameOptionKey_ForceKeyFrame: CFStringRef;
        static kVTCompressionPropertyKey_ColorPrimaries: CFStringRef;
        static kVTCompressionPropertyKey_TransferFunction: CFStringRef;
        static kVTCompressionPropertyKey_YCbCrMatrix: CFStringRef;
        fn VTCompressionSessionCreate(a: CFAllocatorRef, w: i32, h: i32, codec: u32, spec: CFDictionaryRef, src_attrs: CFDictionaryRef, data_alloc: CFAllocatorRef, cb: OutputCallback, refcon: *mut c_void, out: *mut VTCompressionSessionRef) -> OSStatus;
        fn VTSessionSetProperty(s: *mut c_void, key: CFStringRef, value: CFTypeRef) -> OSStatus;
        fn VTCompressionSessionEncodeFrame(s: VTCompressionSessionRef, pb: CVPixelBufferRef, pts: CMTime, duration: CMTime, props: CFDictionaryRef, frame_refcon: *mut c_void, info: *mut u32) -> OSStatus;
        fn VTCompressionSessionCompleteFrames(s: VTCompressionSessionRef, until: CMTime) -> OSStatus;
        fn VTCompressionSessionPrepareToEncodeFrames(s: VTCompressionSessionRef) -> OSStatus;
        fn VTCompressionSessionInvalidate(s: VTCompressionSessionRef);
    }
}

crate::framework! {
    mod vt_ltr_sys = "/System/Library/Frameworks/VideoToolbox.framework/VideoToolbox" {
        static kVTCompressionPropertyKey_EnableLTR: CFStringRef;
        static kVTEncodeFrameOptionKey_AcknowledgedLTRTokens: CFStringRef;
        static kVTEncodeFrameOptionKey_ForceLTRRefresh: CFStringRef;
        static kVTSampleAttachmentKey_RequireLTRAcknowledgementToken: CFStringRef;
    }
}
use vt_sys::*;

// Speed keys bound apart from `vt_sys`: one missing on an older macOS (PrioritizeEncodingSpeed-
// OverQuality is macOS 12+) must not fail `frameworks()`; the session is then built without it.
crate::framework! {
    mod vt_speed_sys = "/System/Library/Frameworks/VideoToolbox.framework/VideoToolbox" {
        static kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality: CFStringRef;
        static kVTCompressionPropertyKey_MaxFrameDelayCount: CFStringRef;
    }
}

// The power-efficiency key (macOS 14+), bound apart like the speed keys: without it the session
// keeps VideoToolbox's default.
crate::framework! {
    mod vt_power_sys = "/System/Library/Frameworks/VideoToolbox.framework/VideoToolbox" {
        static kVTCompressionPropertyKey_MaximizePowerEfficiency: CFStringRef;
    }
}

// The sRGB transfer key, bound apart from `cv_sys` like the speed keys: were it missing, the
// session would tag BT.709 transfer as before rather than fail `frameworks()`.
crate::framework! {
    mod cv_srgb_sys = "/System/Library/Frameworks/CoreVideo.framework/CoreVideo" {
        static kCVImageBufferTransferFunction_sRGB: CFStringRef;
    }
}

// The QP ceiling (macOS 12+), bound apart for the same reason: without it the session has
// no ceiling and `set_max_qp` counts as refused.
crate::framework! {
    mod vt_qp_sys = "/System/Library/Frameworks/VideoToolbox.framework/VideoToolbox" {
        static kVTCompressionPropertyKey_MaxAllowedFrameQP: CFStringRef;
    }
}

// The quality hint, bound apart like the speed keys: only an ultra measurement
// (`CMUX_RD_VT_ULTRA_QUALITY`) sets it, and without it that session is built as before.
crate::framework! {
    mod vt_quality_sys = "/System/Library/Frameworks/VideoToolbox.framework/VideoToolbox" {
        static kVTCompressionPropertyKey_Quality: CFStringRef;
    }
}

// Scaling a captured surface down to the resolution ladder's picture (surface.rs): the
// GPU's pixel transfer into pooled IOSurface-backed buffers. Bound apart from `vt_sys` and
// `cv_sys`: only a scaled encode needs them, so a missing symbol fails that encode, not
// `frameworks()`.
crate::framework! {
    mod vt_transfer_sys = "/System/Library/Frameworks/VideoToolbox.framework/VideoToolbox" {
        fn VTPixelTransferSessionCreate(a: CFAllocatorRef, out: *mut VTPixelTransferSessionRef) -> OSStatus;
        fn VTPixelTransferSessionTransferImage(s: VTPixelTransferSessionRef, src: CVPixelBufferRef, dst: CVPixelBufferRef) -> OSStatus;
        fn VTPixelTransferSessionInvalidate(s: VTPixelTransferSessionRef);
    }
}

crate::framework! {
    mod cv_pool_sys = "/System/Library/Frameworks/CoreVideo.framework/CoreVideo" {
        static kCVPixelBufferPixelFormatTypeKey: CFStringRef;
        static kCVPixelBufferWidthKey: CFStringRef;
        static kCVPixelBufferHeightKey: CFStringRef;
        fn CVPixelBufferPoolCreate(a: CFAllocatorRef, pool_attrs: CFDictionaryRef, pb_attrs: CFDictionaryRef, out: *mut CVPixelBufferPoolRef) -> i32;
        fn CVPixelBufferPoolCreatePixelBuffer(a: CFAllocatorRef, pool: CVPixelBufferPoolRef, out: *mut CVPixelBufferRef) -> i32;
    }
}

// Ultra's QP floor, bound apart for the same reason (MinAllowedFrameQP is a newer key): without
// it an ultra session keeps its frame budget and has no floor.
crate::framework! {
    mod vt_min_qp_sys = "/System/Library/Frameworks/VideoToolbox.framework/VideoToolbox" {
        static kVTCompressionPropertyKey_MinAllowedFrameQP: CFStringRef;
    }
}

// Ultra holds frame rate first (fleet sweep, 2026-11-16: at a 120 fps cap past 100 Mbps the
// encoder grew frames, 164 to 236 KB, instead of fps, and an uncapped target made 0.8-3.7 MB
// frames that took 13-45 ms to encode). So each frame gets about target/fps (DataRateLimits over
// one frame interval), never more than a per-pixel ceiling, and no QP ceiling fights that
// budget; extra rate buys fps first and then quality.
//
// That budget needs the regular hardware encoder. Under EnableLowLatencyRateControl
// VideoToolbox picks its realtime encoder, which refuses DataRateLimits (-12900): on an M4 Pro
// it dropped 112-116 of 120 scrolled-text frames at 1080p60 instead of shrinking them, and its
// slice QP never went below 16. The regular encoder (an ultra session) takes DataRateLimits,
// goes down to QP 11-15 on text, and encoded in 4.6 ms a frame against 5.6.

/// Ultra's QP floor: none (0). A floor only costs text (QP 18 held scrolled 1080p text to 43 dB
/// luma PSNR with errors up to 50 levels, where the encoder's own choice gave 62 dB and 2), and
/// the frame budget, not a floor, is what bounds the rate. `CMUX_RD_VT_ULTRA_MIN_QP` sets one
/// for the sweep.
pub const ULTRA_MIN_QP: i32 = NO_MIN_QP;
/// No floor.
const NO_MIN_QP: i32 = 0;
/// The most bits per pixel one ultra frame may take, whatever the target: about 0.78 MB at
/// 1080p, so a rate the link can carry never turns into frames too large to encode at the
/// frame rate.
const ULTRA_MAX_BITS_PER_PIXEL: u64 = 3;
/// Ultra's refinement frame may take this many frame budgets (within the per-pixel ceiling):
/// the screen is still, so the next frame interval has room for it.
const ULTRA_REFINE_BUDGETS: u64 = 4;
/// Ultra's QP floor for a keyframe: a 1080p IDR of dense text is 4.6 MB at the encoder's own
/// QP and still 1.8 MB at QP 22, and the encoder lets an IDR overrun DataRateLimits, so the
/// keyframe alone gets QP 30 or more; the frames after it bring the detail back.
pub const ULTRA_IDR_MIN_QP: i32 = 30;

/// Ultra's QP floor: `CMUX_RD_VT_ULTRA_MIN_QP` when it is a QP in 1-51, else [`ULTRA_MIN_QP`]
/// (none).
fn ultra_min_qp(env: Option<&str>) -> i32 {
    env.and_then(|v| v.trim().parse::<i32>().ok())
        .filter(|qp| (1..=51).contains(qp))
        .unwrap_or(ULTRA_MIN_QP)
}

/// A QP floor no higher than the session's QP ceiling (`None`: no ceiling). VideoToolbox fails
/// each frame whose MinAllowedFrameQP passes its MaxAllowedFrameQP with -12902
/// (kVTParameterErr): the frame-size guard's floor reaches 51 on a small budget, and the
/// resolution ladder's ceiling is 40.
fn floor_under_ceiling(floor: i32, ceiling: Option<u8>) -> i32 {
    ceiling.map_or(floor, |c| floor.min(i32::from(c)))
}

/// Whether a profile runs the frame-size guard: on unless its env var says `off` (a sweep).
/// The power-efficiency hint `CMUX_RD_VT_POWER_EFFICIENT` asks for: `1` on, `0` off, anything
/// else (or unset) none, which leaves VideoToolbox's default.
fn power_efficiency(env: Option<&str>) -> Option<bool> {
    match env.map(str::trim) {
        Some("1") => Some(true),
        Some("0") => Some(false),
        _ => None,
    }
}

/// How many throwaway frames `CMUX_RD_VT_KEEPWARM` asks [`VideoToolbox::prepare`] to encode:
/// `1` the default warm-up, a number that many (capped), anything else (or unset) none.
fn keepwarm_frames(env: Option<&str>) -> u32 {
    match env.map(str::trim) {
        Some("1") => KEEPWARM_FRAMES,
        Some(n) => n.parse::<u32>().map_or(0, |n| n.min(KEEPWARM_MAX_FRAMES)),
        None => 0,
    }
}

/// The idle threshold `CMUX_RD_VT_REWARM_IDLE_MS` asks [`H264Encoder::rewarm_if_idle`] to keep
/// (ms, 1 to [`REWARM_IDLE_MAX_MS`]); anything else (or unset) none, which leaves it off.
fn rewarm_idle_ms(env: Option<&str>) -> Option<u32> {
    env.and_then(|v| v.trim().parse::<u32>().ok())
        .filter(|ms| (1..=REWARM_IDLE_MAX_MS).contains(ms))
}

const REWARM_IDLE_MAX_MS: u32 = 10_000;

/// The warm-up's length: the r12 pair runs settled about 10 frames after a keyframe.
const KEEPWARM_FRAMES: u32 = 12;
const KEEPWARM_MAX_FRAMES: u32 = 60;

fn guard_enabled(env: Option<&str>) -> bool {
    env.map(str::trim) != Some("off")
}

/// Ultra settings a measurement may change, each read once when the encoder is made; unset,
/// the ultra session is built as before. They ask why the regular encoder spends about a sixth
/// of ultra's frame budget on churn (the ultra loopback runs of 2026-12-10 encoded about 20
/// Mbps against 68-130 Mbps targets, guard on or off).
#[derive(Clone, Copy, Debug, Default, PartialEq)]
struct UltraKnobs {
    /// `CMUX_RD_VT_ULTRA_MAX_QP`: a QP ceiling (MaxAllowedFrameQP) on the ultra session.
    max_qp: Option<u8>,
    /// `CMUX_RD_VT_ULTRA_SPEED`: `Some(false)` builds the ultra session without
    /// PrioritizeEncodingSpeedOverQuality.
    speed: Option<bool>,
    /// `CMUX_RD_VT_ULTRA_QUALITY`: the session's Quality hint (0.0-1.0).
    quality: Option<f64>,
}

impl UltraKnobs {
    fn from_env() -> Self {
        let var = |k: &str| std::env::var(k).ok();
        Self {
            max_qp: ultra_max_qp(var("CMUX_RD_VT_ULTRA_MAX_QP").as_deref()),
            speed: power_efficiency(var("CMUX_RD_VT_ULTRA_SPEED").as_deref()),
            quality: ultra_quality(var("CMUX_RD_VT_ULTRA_QUALITY").as_deref()),
        }
    }
}

/// Ultra's QP ceiling `CMUX_RD_VT_ULTRA_MAX_QP` asks for: a QP in 1-51, anything else (or
/// unset) none.
fn ultra_max_qp(env: Option<&str>) -> Option<u8> {
    env.and_then(|v| v.trim().parse::<u8>().ok()).filter(|qp| (1..=H264_MAX_QP).contains(qp))
}

/// The Quality hint `CMUX_RD_VT_ULTRA_QUALITY` asks for: a number in 0.0-1.0, anything else
/// (or unset) none.
fn ultra_quality(env: Option<&str>) -> Option<f64> {
    env.and_then(|v| v.trim().parse::<f64>().ok()).filter(|q| (0.0..=1.0).contains(q))
}

/// The lower of two QP ceilings (`None`: no ceiling).
fn lower_ceiling(a: Option<u8>, b: Option<u8>) -> Option<u8> {
    match (a, b) {
        (Some(a), Some(b)) => Some(a.min(b)),
        (a, b) => a.or(b),
    }
}

/// Loads the frameworks the encoder binds at run time (crate::dynlib); an error says which
/// framework or symbol is missing.
// Each module's `available` also arrives through its glob import; the path names which one.
#[allow(unused_qualifications)]
fn frameworks() -> Res<()> {
    cf_sys::available()?;
    cv_sys::available()?;
    iosurface_sys::available()?;
    cm_sys::available()?;
    vt_sys::available()?;
    Ok(())
}

/// What the output callback produced for the last frame.
#[derive(Default)]
struct Output {
    annexb: Vec<u8>,
    keyframe: bool,
    status: OSStatus,
    /// The callback ran for the current frame.
    produced: bool,
    ltr_token: Option<u64>,
}

pub struct VideoToolbox {
    session: VTCompressionSessionRef,
    /// The size the session encodes (a surface of another size recreates it).
    session_size: (usize, usize),
    /// The I420 path's pixel buffer, at `width` x `height`.
    pixel_buffer: CVPixelBufferRef,
    out: Box<Mutex<Output>>,
    width: usize,
    height: usize,
    fps: u32,
    baseline: bool,
    /// Long-term references on (`with_ltr`): the session enables LTR and each frame carries the
    /// viewer's acknowledged tokens. Off, the session is a plain IDR-recovery encoder.
    ltr: bool,
    kbps: u32,
    /// The color tag the session carries (surface path); `None` until set.
    color: Option<ColorTag>,
    /// The resolution ladder's picture size: larger surfaces are scaled down to it
    /// (surface.rs), and DataRateLimits is loose (`loose_budget`). `None`: no ladder.
    picture: Option<(usize, usize)>,
    /// Scales surfaces to `picture` on the GPU; made at the first scaled frame.
    scaler: Option<surface::Scaler>,
    /// The QP ceiling asked for, and the one the current session has.
    max_qp: Option<u8>,
    max_qp_on_session: Option<u8>,
    /// The encoder refused the QP ceiling once: not asked again.
    max_qp_refused: bool,
    name: String,
    acknowledged_ltr_tokens: Vec<u64>,
    ltr_token: Option<u64>,
    force_ltr_refresh: bool,
    /// The ultra profile: frame rate first ([`VideoToolbox::set_ultra`]).
    ultra: bool,
    /// Ultra's QP floor ([`ULTRA_MIN_QP`] or its override).
    ultra_min_qp: i32,
    /// Ultra settings a measurement changed ([`UltraKnobs`]); all unset by default.
    ultra_knobs: UltraKnobs,
    /// The next frame is ultra's refinement of a still screen ([`ULTRA_REFINE_BUDGETS`]).
    refine_next: bool,
    /// The frame-size guard, both profiles: each frame's QP floor from its damage and budget.
    guard: FrameGuard,
    /// Pixels of damage in the next frame (the whole picture until the caller says).
    changed_next: Option<u64>,
    /// Ultra runs the frame-size guard (`CMUX_RD_VT_ULTRA_GUARD=off` turns it off for a sweep).
    ultra_guard_on: bool,
    /// Ultra's spend ceiling: a QP ceiling that follows the rate so the encoder spends toward
    /// its frame budget ([`SpendCeiling`]). On unless `CMUX_RD_VT_ULTRA_SPEND=off` (a sweep) or a
    /// fixed `CMUX_RD_VT_ULTRA_MAX_QP` pins the ceiling.
    spend: SpendCeiling,
    ultra_spend_on: bool,
    /// Why the session was last started over: "resize", or "spend" for a new spend ceiling.
    rebuild_cause: &'static str,
    /// Standard runs the frame-size guard (`CMUX_RD_VT_STANDARD_GUARD=off` turns it off for a
    /// sweep).
    standard_guard_on: bool,
    /// Ultra's keyframe floor: [`ULTRA_IDR_MIN_QP`], raised after a keyframe over
    /// [`keyframe_max_bytes`] ([`next_keyframe_floor`]).
    idr_floor: i32,
    /// The MinAllowedFrameQP last set on the session.
    applied_min_qp: i32,
    /// When the guard last sized a changed frame (µs, the frame's pts): a longer gap than two
    /// frame intervals is a still screen ([`FrameGuard::still`]).
    last_guarded_pts: Option<i64>,
    /// The session was created with low-latency rate control (standard); an ultra session is
    /// not ([`create_session`]).
    session_low_latency: bool,
    /// Why the last frame was an IDR nobody asked for (see [`H264Encoder::idr_cause`]).
    idr_cause: Option<&'static str>,
    /// The warm-up in [`VideoToolbox::prepare`] encoded frames nobody saw: the next real frame
    /// is an IDR, so the viewer's stream starts on a keyframe as before.
    idr_after_warmup: bool,
    /// Re-warm after an idle gap (`CMUX_RD_VT_REWARM_IDLE_MS`): the threshold, `None` off.
    rewarm_idle: Option<std::time::Duration>,
    /// When the last frame was encoded and its pts, for [`H264Encoder::rewarm_if_idle`].
    last_encode: Option<(std::time::Instant, i64)>,
    /// The last frame came from `pixel_buffer` (the I420 path), so a repeat of it is the same
    /// picture; a surface frame's picture is not kept, so it is not repeated.
    last_from_pixel_buffer: bool,
}

// SAFETY: the session and buffer are used from one thread at a time (the media loop).
unsafe impl Send for VideoToolbox {}

fn number_i32(v: i32) -> CFNumberRef {
    // SAFETY: a local value read by CFNumberCreate.
    unsafe { CFNumberCreate(null(), CF_NUMBER_SINT32, (&v as *const i32).cast()) }
}

fn number_f64(v: f64) -> CFNumberRef {
    // SAFETY: as above.
    unsafe { CFNumberCreate(null(), CF_NUMBER_FLOAT64, (&v as *const f64).cast()) }
}

/// The per-frame byte budget at `kbps` and `fps`: (bytes, seconds) for DataRateLimits, one
/// frame interval's share of the rate. A frame within it leaves a paced sender in one frame
/// interval, so the send stage holds at most one frame at any rate (the encoder spends a
/// higher QP on a large change instead of a frame that queues for hundreds of ms).
fn frame_budget(kbps: u32, fps: u32) -> (i32, f64) {
    let fps = fps.max(1);
    let bytes = u64::from(kbps.min(2_000_000)) * 1000 / 8 / u64::from(fps);
    (i32::try_from(bytes.max(1)).unwrap_or(i32::MAX), 1.0 / f64::from(fps))
}

/// The resolution ladder's DataRateLimits: (bytes, seconds) of twice the average rate over
/// one second, only a safety against a runaway frame. With the ladder the picture size and
/// the QP ceiling keep frames in size; a one-frame window under a QP ceiling made the
/// encoder drop most motion frames (design D3, correction of 2026-11-16).
fn loose_budget(kbps: u32) -> (i32, f64) {
    let bytes = u64::from(kbps.min(2_000_000)) * 1000 / 8 * 2;
    (i32::try_from(bytes.max(1)).unwrap_or(i32::MAX), 1.0)
}

/// Ultra's per-frame budget at `kbps` and `fps` for a `pixels` picture: one frame interval's
/// share of the rate ([`frame_budget`]) times `budgets`, at most [`ULTRA_MAX_BITS_PER_PIXEL`].
fn ultra_frame_budget(kbps: u32, fps: u32, pixels: usize, budgets: u64) -> (i32, f64) {
    let (bytes, seconds) = frame_budget(kbps, fps);
    let ceiling = (pixels as u64).saturating_mul(ULTRA_MAX_BITS_PER_PIXEL) / 8;
    let bytes = (u64::try_from(bytes).unwrap_or(0).saturating_mul(budgets)).min(ceiling.max(1));
    (i32::try_from(bytes.max(1)).unwrap_or(i32::MAX), seconds)
}

/// The encoder's name: profile, rate control (low-latency for standard, the regular encoder's
/// frame budget for ultra) and the fixed settings.
fn session_name(baseline: bool, ultra: bool) -> String {
    format!(
        "videotoolbox {} {} realtime no-reordering gop=inf{}",
        if hevc_requested() {
            "hevc main"
        } else if baseline {
            "h264 constrained-baseline"
        } else {
            "h264 high"
        },
        if ultra { "frame-budget-rc" } else { "low-latency-rc" },
        if ultra { " ultra" } else { "" },
    )
}

/// Whether a new target replaces the session's rate. A cut applies at once (the link has
/// less room now); a rise under 5% is skipped, since every change makes the encoder
/// re-plan its rate control.
fn bitrate_change_applies(current: u32, next: u32) -> bool {
    next < current || u64::from(next - current) * 20 >= u64::from(current)
}

fn number_i64(v: i64) -> CFNumberRef {
    unsafe { CFNumberCreate(null(), 4, (&v as *const i64).cast()) }
}

fn dict(pairs: &[(CFStringRef, CFTypeRef)]) -> CFDictionaryRef {
    let keys: Vec<CFTypeRef> = pairs.iter().map(|p| p.0).collect();
    let values: Vec<CFTypeRef> = pairs.iter().map(|p| p.1).collect();
    // SAFETY: equal-length key/value arrays of CF objects with the standard callbacks.
    unsafe {
        CFDictionaryCreate(
            null(),
            keys.as_ptr(),
            values.as_ptr(),
            pairs.len() as c_long,
            kCFTypeDictionaryKeyCallBacks(),
            kCFTypeDictionaryValueCallBacks(),
        )
    }
}

extern "C" fn on_output(
    refcon: *mut c_void,
    _frame: *mut c_void,
    status: OSStatus,
    _flags: u32,
    sb: CMSampleBufferRef,
) {
    // SAFETY: refcon is the Box<Mutex<Output>> owned by the encoder, alive for the session.
    let out = unsafe { &*(refcon as *const Mutex<Output>) };
    let Ok(mut out) = out.lock() else { return };
    out.produced = true;
    out.status = status;
    out.annexb.clear();
    if status != 0 || sb.is_null() {
        return;
    }
    // SAFETY: CoreMedia getters on a valid sample buffer for the duration of the callback.
    unsafe {
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, 0);
        let not_sync = !attachments.is_null()
            && CFArrayGetCount(attachments) > 0
            && CFDictionaryContainsKey(
                CFArrayGetValueAtIndex(attachments, 0),
                kCMSampleAttachmentKey_NotSync(),
            ) != 0;
        out.keyframe = !not_sync;
        if vt_ltr_sys::available().is_ok()
            && !attachments.is_null()
            && CFArrayGetCount(attachments) > 0
        {
            let attachment = CFArrayGetValueAtIndex(attachments, 0);
            let value = CFDictionaryGetValue(
                attachment,
                vt_ltr_sys::kVTSampleAttachmentKey_RequireLTRAcknowledgementToken(),
            );
            if !value.is_null() {
                let mut token = 0i64;
                if CFNumberGetValue(value as CFNumberRef, 4, (&mut token as *mut i64).cast()) != 0 {
                    out.ltr_token = Some(token as u64);
                }
            }
        }
        if out.keyframe {
            let desc = CMSampleBufferGetFormatDescription(sb);
            let mut count = 0usize;
            let mut header = 0 as c_int;
            let mut i = 0usize;
            loop {
                let mut ptr: *const u8 = null();
                let mut size = 0usize;
                let got = if hevc_requested() && cm_hevc_sys::available().is_ok() {
                    cm_hevc_sys::CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                        desc,
                        i,
                        &mut ptr,
                        &mut size,
                        &mut count,
                        &mut header,
                    )
                } else {
                    CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                        desc,
                        i,
                        &mut ptr,
                        &mut size,
                        &mut count,
                        &mut header,
                    )
                };
                if got != 0 {
                    break;
                }
                out.annexb.extend_from_slice(&[0, 0, 0, 1]);
                out.annexb.extend_from_slice(std::slice::from_raw_parts(ptr, size));
                i += 1;
                if i >= count {
                    break;
                }
            }
        }
        let block = CMSampleBufferGetDataBuffer(sb);
        let len = CMBlockBufferGetDataLength(block);
        let mut avcc = vec![0u8; len];
        if CMBlockBufferCopyDataBytes(block, 0, len, avcc.as_mut_ptr().cast()) != 0 {
            out.status = -1;
            return;
        }
        // Length-prefixed (4 bytes, big-endian) NAL units to Annex-B start codes.
        let mut at = 0usize;
        while at + 4 <= avcc.len() {
            let n =
                u32::from_be_bytes([avcc[at], avcc[at + 1], avcc[at + 2], avcc[at + 3]]) as usize;
            at += 4;
            if at + n > avcc.len() {
                break;
            }
            out.annexb.extend_from_slice(&[0, 0, 0, 1]);
            out.annexb.extend_from_slice(&avcc[at..at + n]);
            at += n;
        }
    }
}

/// A hardware H.264 session at `width` x `height` whose output callback writes into `out`
/// (which must outlive the session). `low_latency`: VideoToolbox's low-latency rate control
/// (standard); off, the regular hardware encoder, which honors DataRateLimits (ultra).
/// `ultra_knobs`: an ultra measurement's settings ([`UltraKnobs`]), `None` on standard.
#[allow(clippy::too_many_arguments)]
fn create_session(
    width: usize,
    height: usize,
    fps: u32,
    baseline: bool,
    ltr: bool,
    low_latency: bool,
    ultra_knobs: Option<UltraKnobs>,
    out: &Mutex<Output>,
) -> Res<VTCompressionSessionRef> {
    let mut session: VTCompressionSessionRef = null_mut();
    let hevc = hevc_requested() && cm_hevc_sys::available().is_ok();
    // SAFETY: CF statics from the frameworks; the dictionary is released after use.
    let status = unsafe {
        let low_latency = if low_latency { kCFBooleanTrue() } else { kCFBooleanFalse() };
        let spec = dict(&[
            (kVTVideoEncoderSpecification_EnableLowLatencyRateControl(), low_latency),
            (
                kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder(),
                kCFBooleanTrue(),
            ),
        ]);
        let s = VTCompressionSessionCreate(
            null(),
            width as i32,
            height as i32,
            if hevc { CODEC_HEVC } else { CODEC_H264 },
            spec,
            null(),
            null(),
            on_output,
            (out as *const Mutex<Output>).cast_mut().cast(),
            &mut session,
        );
        CFRelease(spec);
        s
    };
    if status != 0 || session.is_null() {
        return Err(format!("VTCompressionSessionCreate failed: {status}").into());
    }
    // SAFETY: setting properties on our live session with CF values we release.
    unsafe {
        let set = |k: CFStringRef, v: CFTypeRef| VTSessionSetProperty(session, k, v);
        if ltr && vt_ltr_sys::available().is_ok() {
            set(vt_ltr_sys::kVTCompressionPropertyKey_EnableLTR(), kCFBooleanTrue());
        }
        set(kVTCompressionPropertyKey_RealTime(), kCFBooleanTrue());
        set(kVTCompressionPropertyKey_AllowFrameReordering(), kCFBooleanFalse());
        // HEVC (a measurement) keeps VideoToolbox's default profile, Main.
        if !hevc {
            let profile = if baseline {
                kVTProfileLevel_H264_ConstrainedBaseline_AutoLevel()
            } else {
                kVTProfileLevel_H264_High_AutoLevel()
            };
            set(kVTCompressionPropertyKey_ProfileLevel(), profile);
        }
        let gop = number_i32(i32::MAX);
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval(), gop);
        CFRelease(gop);
        let rate = number_f64(f64::from(fps.max(1)));
        set(kVTCompressionPropertyKey_ExpectedFrameRate(), rate);
        CFRelease(rate);
        // Lower latency per frame: speed over quality (as the app's SurfaceFrameEncoder sets),
        // and no frame held back inside the encoder. Optional: an OS without the keys, or an
        // encoder that refuses one, keeps the session as built above.
        // An ultra measurement may ask for the session without it (`CMUX_RD_VT_ULTRA_SPEED=0`).
        let knobs = ultra_knobs.unwrap_or_default();
        if vt_speed_sys::available().is_ok() {
            if knobs.speed != Some(false) {
                set(
                    vt_speed_sys::kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality(),
                    kCFBooleanTrue(),
                );
            }
            let no_delay = number_i32(0);
            set(vt_speed_sys::kVTCompressionPropertyKey_MaxFrameDelayCount(), no_delay);
            CFRelease(no_delay);
        }
        // Power efficiency, for a measurement only: CMUX_RD_VT_POWER_EFFICIENT=1 asks for it, 0
        // asks against it, unset leaves VideoToolbox's default (the session as before). A screen
        // share encodes a frame per change, often hundreds of ms apart, so the encoder idles
        // between frames; the encode self-test's gap-ms measures what each setting costs then.
        let power = power_efficiency(std::env::var("CMUX_RD_VT_POWER_EFFICIENT").ok().as_deref());
        if let Some(efficient) = power.filter(|_| vt_power_sys::available().is_ok()) {
            set(
                vt_power_sys::kVTCompressionPropertyKey_MaximizePowerEfficiency(),
                if efficient { kCFBooleanTrue() } else { kCFBooleanFalse() },
            );
        }
        // The Quality hint, for an ultra measurement only (`CMUX_RD_VT_ULTRA_QUALITY`).
        if let Some(quality) = knobs.quality.filter(|_| vt_quality_sys::available().is_ok()) {
            let q = number_f64(quality);
            set(vt_quality_sys::kVTCompressionPropertyKey_Quality(), q);
            CFRelease(q);
        }
    }
    Ok(session)
}

impl VideoToolbox {
    /// `baseline`: constrained baseline (for openh264-decoded checks); otherwise High.
    /// Long-term references stay off; see [`VideoToolbox::with_ltr`].
    pub fn new(width: u32, height: u32, fps: u32, kbps: u32, baseline: bool) -> Res<Self> {
        Self::with_ltr(width, height, fps, kbps, baseline, false)
    }

    /// [`VideoToolbox::new`] with long-term references on when `ltr` is true and this macOS has
    /// them: only for a session whose viewer negotiated the `video.ltr` cap.
    pub fn with_ltr(
        width: u32,
        height: u32,
        fps: u32,
        kbps: u32,
        baseline: bool,
        ltr: bool,
    ) -> Res<Self> {
        frameworks()?;
        let out: Box<Mutex<Output>> = Box::default();
        let session =
            create_session(width as usize, height as usize, fps, baseline, ltr, true, None, &out)?;
        let mut pixel_buffer: CVPixelBufferRef = null_mut();
        // SAFETY: creating an IOSurface-backed 420v buffer; attrs released after use.
        let pb_status = unsafe {
            let empty = dict(&[]);
            let attrs = dict(&[(kCVPixelBufferIOSurfacePropertiesKey(), empty)]);
            let r = CVPixelBufferCreate(
                null(),
                width as usize,
                height as usize,
                PIXEL_420V,
                attrs,
                &mut pixel_buffer,
            );
            CFRelease(attrs);
            CFRelease(empty);
            r
        };
        if pb_status != 0 {
            // SAFETY: invalidating and releasing the session we created.
            unsafe {
                VTCompressionSessionInvalidate(session);
                CFRelease(session as CFTypeRef);
            }
            return Err(format!("CVPixelBufferCreate failed: {pb_status}").into());
        }
        let mut this = Self {
            session,
            session_size: (width as usize, height as usize),
            pixel_buffer,
            out,
            width: width as usize,
            height: height as usize,
            fps,
            baseline,
            ltr,
            kbps: kbps.max(100),
            color: None,
            picture: None,
            scaler: None,
            max_qp: None,
            max_qp_on_session: None,
            max_qp_refused: false,
            idr_cause: None,
            name: session_name(baseline, false),
            ultra: false,
            ultra_min_qp: ultra_min_qp(std::env::var("CMUX_RD_VT_ULTRA_MIN_QP").ok().as_deref()),
            ultra_knobs: UltraKnobs::from_env(),
            refine_next: false,
            guard: FrameGuard::default(),
            changed_next: None,
            idr_floor: ULTRA_IDR_MIN_QP,
            ultra_guard_on: guard_enabled(std::env::var("CMUX_RD_VT_ULTRA_GUARD").ok().as_deref()),
            spend: SpendCeiling::default(),
            ultra_spend_on: guard_enabled(std::env::var("CMUX_RD_VT_ULTRA_SPEND").ok().as_deref()),
            rebuild_cause: "resize",
            standard_guard_on: guard_enabled(
                std::env::var("CMUX_RD_VT_STANDARD_GUARD").ok().as_deref(),
            ),
            acknowledged_ltr_tokens: Vec::new(),
            ltr_token: None,
            force_ltr_refresh: false,
            applied_min_qp: NO_MIN_QP,
            last_guarded_pts: None,
            session_low_latency: true,
            idr_after_warmup: false,
            rewarm_idle: rewarm_idle_ms(std::env::var("CMUX_RD_VT_REWARM_IDLE_MS").ok().as_deref())
                .map(|ms| std::time::Duration::from_millis(u64::from(ms))),
            last_encode: None,
            last_from_pixel_buffer: false,
        };
        this.apply_bitrate(this.kbps);
        Ok(this)
    }

    /// Makes the session encode `width` x `height` with the profile's rate control, recreating
    /// it on a change, and for ultra's changed spend ceiling once it is due (the encoder takes
    /// a QP ceiling only when its session starts, [`SpendCeiling`]). Returns true when it was
    /// recreated (the next frame must be an IDR); [`Self::rebuild_cause`] says why.
    fn ensure_session(&mut self, width: usize, height: usize) -> Res<bool> {
        let low_latency = !self.ultra;
        let same = self.session_size == (width, height) && self.session_low_latency == low_latency;
        let spend_due = self.spend_active() && self.spend.due();
        if same && !spend_due {
            return Ok(false);
        }
        self.rebuild_cause = if same { "spend" } else { "resize" };
        // The new session starts with the spend ceiling decided on, and settles before it is
        // measured again.
        self.spend.rebuilt();
        let session = create_session(
            width,
            height,
            self.fps,
            self.baseline,
            self.ltr,
            low_latency,
            (!low_latency).then_some(self.ultra_knobs),
            &self.out,
        )?;
        // SAFETY: invalidating and releasing our previous session once.
        unsafe {
            VTCompressionSessionInvalidate(self.session);
            CFRelease(self.session as CFTypeRef);
        }
        self.session = session;
        self.session_size = (width, height);
        self.session_low_latency = low_latency;
        self.color = None;
        self.apply_bitrate(self.kbps);
        // A new session has no QP floor or ceiling: set them again when asked for, the floor
        // under the ceiling.
        self.applied_min_qp = NO_MIN_QP;
        self.max_qp_on_session = None;
        self.apply_max_qp();
        if self.ultra_min_qp != NO_MIN_QP && self.ultra {
            self.apply_min_qp(floor_under_ceiling(self.ultra_min_qp, self.max_qp_on_session));
        }
        Ok(true)
    }

    /// Builds the session for the profile set now and has VideoToolbox allocate the encoder's
    /// resources, so the first frame (the session's keyframe) does not pay for either. A session
    /// opened during the link's handshake (`cmux-rd serve`) does this before the viewer starts.
    /// Best effort: a refusal leaves the session to set itself up on the first frame, as before.
    pub fn prepare(&mut self) -> Res<()> {
        self.ensure_session(self.width, self.height)?;
        // SAFETY: preparing our live session; it has no frame in flight.
        let _ = unsafe { VTCompressionSessionPrepareToEncodeFrames(self.session) };
        self.warm_up(keepwarm_frames(std::env::var("CMUX_RD_VT_KEEPWARM").ok().as_deref()));
        Ok(())
    }

    /// Keep-warm, for a measurement only (`CMUX_RD_VT_KEEPWARM`): encodes `frames` throwaway
    /// frames, a keyframe and the frames after it, before the viewer's first frame, and drops
    /// their output. The r12 pair runs' encode tail is the ~10 frames after a keyframe (10-11 ms
    /// against 6-7 ms); this pays that settling during the handshake instead of on the first key
    /// presses. The next real frame is an IDR. It moves the settling off the presses, it does not
    /// remove it: a keyframe the viewer asks for mid-stream still settles.
    fn warm_up(&mut self, frames: u32) {
        if frames == 0 {
            return;
        }
        let interval_us = 1_000_000 / i64::from(self.fps.max(1));
        let pb = self.pixel_buffer;
        let mut scratch = Vec::new();
        for i in 0..frames {
            // Before any capture time (µs since boot), so the real frames' pts stay increasing.
            let pts = i64::from(i) * interval_us;
            if self.encode_buffer_at(pb, i == 0, pts, &mut scratch).is_err() {
                break;
            }
        }
        self.ltr_token = None;
        self.idr_after_warmup = true;
    }

    /// Encodes captured surfaces scaled down to `size` (the resolution ladder's picture,
    /// design D5; surface.rs scales on the GPU), or at their own size with `None`. A size
    /// that is not smaller than a surface encodes the surface as it is. While a size is set,
    /// DataRateLimits is only a loose safety (`loose_budget`) and the QP ceiling
    /// ([`VideoToolbox::set_max_qp`]) and the ladder keep frames in size; `None` keeps the
    /// one-frame budget (`frame_budget`).
    pub fn set_picture_size(&mut self, size: Option<(u32, u32)>) {
        let size = size.map(|(w, h)| (w as usize, h as usize));
        if size == self.picture {
            return;
        }
        let loose_changed = size.is_some() != self.picture.is_some();
        self.picture = size;
        if loose_changed {
            self.apply_bitrate(self.kbps);
        }
    }

    /// The encoder's QP ceiling (kVTCompressionPropertyKey_MaxAllowedFrameQP), kept across
    /// session changes. `None`: no ceiling (a new session gets none set; a session that had
    /// one gets H.264's largest QP). An encoder that refuses it (or an OS before macOS 12)
    /// is remembered and not asked again: [`VideoToolbox::max_qp_refused`].
    pub fn set_max_qp(&mut self, qp: Option<u8>) {
        self.max_qp = qp;
        self.apply_max_qp();
    }

    /// The encoder refused the QP ceiling; frames encode without one.
    pub fn max_qp_refused(&self) -> bool {
        self.max_qp_refused
    }

    /// The ceiling the session should have: the one asked for, under ultra's measurement
    /// ceiling (`CMUX_RD_VT_ULTRA_MAX_QP`) on an ultra session. Every floor is held under it
    /// ([`floor_under_ceiling`]), the keyframe's QP 30 included. Under both, ultra's spend
    /// ceiling the session was started with ([`SpendCeiling::on_session`]).
    fn wanted_max_qp(&self) -> Option<u8> {
        let fixed = lower_ceiling(self.max_qp, self.ultra_knobs.max_qp.filter(|_| self.ultra));
        let spend = self.spend.on_session().filter(|_| self.spend_active());
        lower_ceiling(fixed, spend)
    }

    /// Why the session was last started over: "resize" or "spend".
    fn rebuild_cause(&self) -> &'static str {
        self.rebuild_cause
    }

    /// Ultra's spend ceiling runs: an ultra session, not turned off, no fixed ceiling pinned.
    fn spend_active(&self) -> bool {
        self.ultra && self.ultra_spend_on && self.ultra_knobs.max_qp.is_none()
    }

    /// Ultra's spend ceiling on the session now ([`SpendCeiling`]), `None` when there is none
    /// or it is off.
    pub fn spend_ceiling(&self) -> Option<u8> {
        self.spend.on_session().filter(|_| self.spend_active())
    }

    fn apply_max_qp(&mut self) {
        let wanted = self.wanted_max_qp();
        if self.max_qp_refused || self.max_qp_on_session == wanted {
            return;
        }
        if vt_qp_sys::available().is_err() {
            self.max_qp_refused = true;
            return;
        }
        // A floor already on the session comes down to the new ceiling first: a ceiling under
        // the floor is refused, and the floor over it fails every frame (-12902).
        if let Some(ceiling) = wanted {
            let floor = floor_under_ceiling(self.applied_min_qp, Some(ceiling));
            if floor != self.applied_min_qp {
                self.apply_min_qp(floor);
            }
        }
        // H.264's largest QP lifts a ceiling the session already has.
        let qp = number_i32(i32::from(wanted.unwrap_or(H264_MAX_QP)));
        // SAFETY: our live session and a CF number released after use (the session keeps
        // its own value).
        let status = unsafe {
            let s = VTSessionSetProperty(
                self.session,
                vt_qp_sys::kVTCompressionPropertyKey_MaxAllowedFrameQP(),
                qp,
            );
            CFRelease(qp);
            s
        };
        if status != 0 {
            self.max_qp_refused = true;
            return;
        }
        self.max_qp_on_session = wanted;
    }

    /// Turns the ultra profile on or off from the next frame, which recreates the session (and
    /// so is an IDR): on, the regular hardware encoder, each frame one frame interval's share
    /// of the target within a per-pixel ceiling; off, today's low-latency session.
    pub fn set_ultra(&mut self, on: bool) {
        if self.ultra == on {
            return;
        }
        self.ultra = on;
        self.refine_next = false;
        self.guard = FrameGuard::default();
        self.spend.reset();
        self.last_guarded_pts = None;
        self.idr_floor = ULTRA_IDR_MIN_QP;
        self.name = session_name(self.baseline, on);
    }

    /// Pixels of damage in the next frame, for the frame-size guard. Without it the guard
    /// takes the whole picture as changed.
    pub fn set_changed_pixels(&mut self, pixels: u64) {
        self.changed_next = Some(pixels);
    }

    /// Turns the frame-size guard on (the default) or off on both profiles, for a measurement.
    pub fn set_guard(&mut self, on: bool) {
        self.ultra_guard_on = on;
        self.standard_guard_on = on;
    }

    /// The frame-size guard: the floor it set for the last frame and its learned bytes per
    /// changed pixel at QP 0.
    pub fn guard(&self) -> &FrameGuard {
        &self.guard
    }

    /// Ultra only: the next frame refines a still screen with [`ULTRA_REFINE_BUDGETS`] frame
    /// budgets and no QP floor.
    pub fn set_refine(&mut self, on: bool) {
        self.refine_next = on && self.ultra;
    }

    /// The configured QP floor: ultra's [`ULTRA_MIN_QP`] or its override, none on standard.
    fn configured_min_qp(&self) -> i32 {
        if self.ultra { self.ultra_min_qp } else { NO_MIN_QP }
    }

    /// The configured QP floor, `None` when there is none (standard, and ultra by default).
    /// The frame-size guard's per-frame floor is apart ([`Self::guard`]).
    pub fn min_qp(&self) -> Option<i32> {
        (self.ultra && self.ultra_min_qp != NO_MIN_QP).then_some(self.ultra_min_qp)
    }

    /// Ultra's per-frame byte budget now (DataRateLimits bytes), `None` when standard.
    pub fn ultra_frame_bytes(&self) -> Option<usize> {
        self.ultra.then(|| {
            let pixels = self.session_size.0 * self.session_size.1;
            ultra_frame_budget(self.kbps, self.fps, pixels, 1).0 as usize
        })
    }

    /// Sets the session's QP floor. Optional like the speed keys: an OS without the key, or an
    /// encoder that refuses it, keeps the frame budget alone.
    fn apply_min_qp(&mut self, qp: i32) -> bool {
        if vt_min_qp_sys::available().is_err() {
            return false;
        }
        let value = number_i32(qp);
        // SAFETY: our live session; the number is released after the session retains it.
        let status = unsafe {
            let s = VTSessionSetProperty(
                self.session,
                vt_min_qp_sys::kVTCompressionPropertyKey_MinAllowedFrameQP(),
                value,
            );
            CFRelease(value);
            s
        };
        if status == 0 {
            self.applied_min_qp = qp;
        }
        status == 0
    }

    /// Tags the session's output with `color` (primaries, transfer, matrix).
    fn apply_color(&mut self, color: ColorTag) {
        if self.color == Some(color) {
            return;
        }
        // SAFETY: CF statics from the frameworks set on our live session.
        unsafe {
            let primaries = match color {
                ColorTag::Srgb => kCVImageBufferColorPrimaries_ITU_R_709_2(),
                ColorTag::DisplayP3 => kCVImageBufferColorPrimaries_P3_D65(),
            };
            VTSessionSetProperty(
                self.session,
                kVTCompressionPropertyKey_ColorPrimaries(),
                primaries,
            );
            // Screen pixels are sRGB-encoded (the capture asks for sRGB, and Display P3
            // uses the same curve), so the stream says sRGB (H.264 transfer 13), as
            // crate::color::SCREEN does: a BT.709 transfer tag makes a colour-managed
            // viewer apply a camera curve to them.
            let transfer = if cv_srgb_sys::available().is_ok() {
                cv_srgb_sys::kCVImageBufferTransferFunction_sRGB()
            } else {
                kCVImageBufferTransferFunction_ITU_R_709_2()
            };
            VTSessionSetProperty(
                self.session,
                kVTCompressionPropertyKey_TransferFunction(),
                transfer,
            );
            VTSessionSetProperty(
                self.session,
                kVTCompressionPropertyKey_YCbCrMatrix(),
                kCVImageBufferYCbCrMatrix_ITU_R_709_2(),
            );
        }
        self.color = Some(color);
    }

    /// Sets the average rate and the per-frame byte budget (`frame_budget`): VideoToolbox's
    /// DataRateLimits over one frame interval, so one frame drains within one frame interval
    /// at the current rate. With the resolution ladder (a picture size is set) the limit is
    /// only a loose safety (`loose_budget`). Ultra: the same one frame interval's share,
    /// within the per-pixel ceiling ([`ultra_frame_budget`]). A budget the encoder refuses
    /// leaves only the average rate.
    fn apply_bitrate(&mut self, kbps: u32) {
        self.apply_rate(kbps, 1);
    }

    /// [`Self::apply_bitrate`] with ultra's frame budget `budgets` times as large (the
    /// refinement frame).
    fn apply_rate(&mut self, kbps: u32, budgets: u64) {
        let bps = number_i32((kbps.min(2_000_000) * 1000) as i32);
        let pixels = self.session_size.0 * self.session_size.1;
        let (bytes, seconds) = if self.picture.is_some() {
            loose_budget(kbps)
        } else if self.ultra {
            ultra_frame_budget(kbps, self.fps, pixels, budgets)
        } else {
            frame_budget(kbps, self.fps)
        };
        // SAFETY: our live session; every CF object is released after use (the array
        // retains its numbers, the session retains the array).
        unsafe {
            VTSessionSetProperty(self.session, kVTCompressionPropertyKey_AverageBitRate(), bps);
            CFRelease(bps);
            let bytes = number_i32(bytes);
            let seconds = number_f64(seconds);
            let pair = [bytes, seconds];
            let limits = CFArrayCreate(null(), pair.as_ptr(), 2, kCFTypeArrayCallBacks());
            if !limits.is_null() {
                VTSessionSetProperty(
                    self.session,
                    kVTCompressionPropertyKey_DataRateLimits(),
                    limits,
                );
                CFRelease(limits);
            }
            CFRelease(bytes);
            CFRelease(seconds);
        }
        self.kbps = kbps;
    }

    /// Copies I420 into the NV12 (420v) pixel buffer.
    fn fill(&mut self, pic: &I420) -> Res<()> {
        let (w, h) = (self.width.min(pic.width), self.height);
        let cw = pic.width / 2;
        // SAFETY: lock, write within each plane's rows and bytes-per-row, unlock.
        unsafe {
            if CVPixelBufferLockBaseAddress(self.pixel_buffer, 0) != 0 {
                return Err("CVPixelBufferLockBaseAddress failed".into());
            }
            let y = CVPixelBufferGetBaseAddressOfPlane(self.pixel_buffer, 0);
            let ys = CVPixelBufferGetBytesPerRowOfPlane(self.pixel_buffer, 0);
            for row in 0..h.min(pic.y.len() / pic.width.max(1)) {
                std::ptr::copy_nonoverlapping(
                    pic.y.as_ptr().add(row * pic.width),
                    y.add(row * ys),
                    w,
                );
            }
            let uv = CVPixelBufferGetBaseAddressOfPlane(self.pixel_buffer, 1);
            let uvs = CVPixelBufferGetBytesPerRowOfPlane(self.pixel_buffer, 1);
            for row in 0..(h / 2).min(pic.u.len() / cw.max(1)) {
                let dst = uv.add(row * uvs);
                for col in 0..(w / 2) {
                    *dst.add(2 * col) = pic.u[row * cw + col];
                    *dst.add(2 * col + 1) = pic.v[row * cw + col];
                }
            }
            CVPixelBufferUnlockBaseAddress(self.pixel_buffer, 0);
        }
        Ok(())
    }
}

impl H264Encoder for VideoToolbox {
    fn encode(&mut self, pic: &I420, force_idr: bool, pts: i64, out: &mut Vec<u8>) -> Res<bool> {
        self.idr_cause = None;
        // A surface of another size may have resized the session.
        let resized = self.ensure_session(self.width, self.height)?;
        // The pictures are BT.709 video range from sRGB (crate::color::SCREEN): the same
        // matrix and primaries as a captured surface, so tag them the same way.
        self.apply_color(ColorTag::Srgb);
        self.fill(pic)?;
        let pb = self.pixel_buffer;
        self.idr_cause = (resized && !force_idr).then_some(self.rebuild_cause());
        let r = self.encode_buffer(pb, force_idr || resized, pts, out);
        self.last_from_pixel_buffer = true;
        r
    }

    /// The idle-gap tail (r12k: 3024x1964 at a 150 ms gap, p95 47 ms unset, 24 ms with the
    /// keep-warm, against 14 ms back to back) is the encoder idling between presses. This keeps
    /// it from idling: while no picture comes, a repeat of the last picture every threshold, no
    /// damage, so it is a small P-frame the caller sends. The press then lands on an encoder that
    /// encoded within the threshold.
    fn rewarm_if_idle(&mut self, out: &mut Vec<u8>) -> Res<bool> {
        let (Some(idle), Some((at, pts))) = (self.rewarm_idle, self.last_encode) else {
            return Ok(false);
        };
        if !self.last_from_pixel_buffer || at.elapsed() < idle {
            return Ok(false);
        }
        // Just after the last frame, so the next real frame's pts stays increasing.
        let pb = self.pixel_buffer;
        self.changed_next = Some(0);
        self.encode_buffer(pb, false, pts + 1, out)?;
        self.idr_cause = None;
        Ok(!out.is_empty())
    }

    fn set_bitrate(&mut self, kbps: u32) {
        let kbps = kbps.max(100);
        if bitrate_change_applies(self.kbps, kbps) {
            self.apply_bitrate(kbps);
        }
    }

    fn kbps(&self) -> u32 {
        self.kbps
    }

    fn name(&self) -> String {
        self.name.clone()
    }

    fn set_acknowledged_ltr_tokens(&mut self, tokens: &[u64]) {
        self.acknowledged_ltr_tokens.clear();
        self.acknowledged_ltr_tokens.extend_from_slice(tokens);
    }

    fn set_force_ltr_refresh(&mut self, refresh: bool) {
        self.force_ltr_refresh = refresh;
    }

    fn ltr_token(&self) -> Option<u64> {
        self.ltr_token
    }

    fn idr_cause(&self) -> Option<&'static str> {
        self.idr_cause
    }
}

impl VideoToolbox {
    /// Encodes one pixel buffer synchronously: the output callback has run
    /// when this returns.
    fn encode_buffer(
        &mut self,
        pixel_buffer: CVPixelBufferRef,
        force_idr: bool,
        pts: i64,
        out: &mut Vec<u8>,
    ) -> Res<bool> {
        self.ltr_token = None;
        if let Ok(mut o) = self.out.lock() {
            *o = Output::default();
        }
        // The first real frame after a keep-warm warm-up is the viewer's keyframe.
        if std::mem::take(&mut self.idr_after_warmup) && !force_idr {
            self.idr_cause = Some("warmup");
            return self.encode_buffer(pixel_buffer, true, pts, out);
        }
        // Ultra's keyframe: this frame alone with a high floor, then back. VideoToolbox does not
        // hold an IDR to DataRateLimits (the fleet sweep's 1080p keyframes ran 2.4 MB on text and
        // 3.6 MB on noise at a one-frame-interval budget), so the floor is what keeps it small;
        // the frames after it, and the still screen's refinement, bring the detail back.
        let idr = force_idr && self.ultra;
        // Ultra's refinement: this frame alone with a larger budget and no floor, then back.
        let refine = std::mem::take(&mut self.refine_next) && self.ultra && !idr;
        let pixels = self.session_size.0 * self.session_size.1;
        let changed = self.changed_next.take().unwrap_or(pixels as u64).min(pixels as u64);
        // Every other frame, on either profile: the floor the guard picks from its damage and
        // one frame's budget, never under a configured floor. A floor only ever makes a frame
        // smaller. It is never a QP ceiling, which made the low-latency encoder drop frames
        // instead of shrinking them. Standard's low-latency encoder refuses DataRateLimits, so
        // without the guard a change after a still screen spends the saved-up rate (257/199/148
        // KB against an 8.3 KB budget at 512x256, 2 Mbps, 30 fps on a fleet Mac).
        let guard_on = if self.ultra { self.ultra_guard_on } else { self.standard_guard_on };
        let guarded = guard_on && !force_idr && !refine;
        let floor = if idr {
            self.idr_floor.max(self.ultra_min_qp)
        } else if refine {
            self.apply_rate(self.kbps, ULTRA_REFINE_BUDGETS);
            NO_MIN_QP
        } else if guarded {
            let budget = if self.ultra {
                ultra_frame_budget(self.kbps, self.fps, pixels, 1).0
            } else {
                frame_budget(self.kbps, self.fps).0
            };
            // The engine sends nothing while the screen is still, so a gap of more than two
            // frame intervals since the last guarded frame is a still screen: the change after
            // it is sized from the high side of what the session sent.
            let interval_us = 1_000_000 / i64::from(self.fps.max(1));
            if self.last_guarded_pts.is_some_and(|last| pts - last > 2 * interval_us) {
                self.guard.still();
            }
            if changed > 0 {
                self.last_guarded_pts = Some(pts);
            }
            self.guard.before(changed, budget as usize).max(self.configured_min_qp())
        } else {
            // Standard's keyframe, and any frame with the guard off: the configured floor (none
            // on standard, as before the guard).
            self.configured_min_qp()
        };
        self.apply_max_qp();
        // Never above the session's QP ceiling (the resolution ladder's): VideoToolbox fails a
        // frame whose MinAllowedFrameQP passes its MaxAllowedFrameQP (-12902, kVTParameterErr).
        let floor = floor_under_ceiling(floor, self.max_qp_on_session);
        if floor != self.applied_min_qp {
            self.apply_min_qp(floor);
        }
        let started = std::time::Instant::now();
        let result = self.encode_buffer_at(pixel_buffer, force_idr, pts, out);
        if result.is_ok() {
            self.last_encode = Some((std::time::Instant::now(), pts));
        }
        // The spend ceiling learns from motion frames only: a keyframe and a refinement have
        // their own budgets and floors.
        if self.spend_active() && !idr && !refine && result.is_ok() && !out.is_empty() {
            let interval = std::time::Duration::from_micros(1_000_000 / u64::from(self.fps.max(1)));
            let budget = ultra_frame_budget(self.kbps, self.fps, pixels, 1).0 as usize;
            self.spend.observe(out.len(), budget, started.elapsed() > interval);
        }
        if refine {
            self.apply_bitrate(self.kbps);
        }
        if guarded && result.is_ok() {
            self.guard.after(changed, out.len());
        }
        if idr && result.is_ok() && !out.is_empty() {
            let max = keyframe_max_bytes(pixels);
            self.idr_floor = next_keyframe_floor(self.idr_floor, out.len(), max, ULTRA_IDR_MIN_QP);
        }
        result
    }

    fn encode_buffer_at(
        &mut self,
        pixel_buffer: CVPixelBufferRef,
        force_idr: bool,
        pts: i64,
        out: &mut Vec<u8>,
    ) -> Res<bool> {
        // `pts` is the capture time in microseconds (the trait's contract).
        let time =
            CMTime { value: pts, timescale: 1_000_000, flags: K_CM_TIME_FLAGS_VALID, epoch: 0 };
        // SAFETY: encoding our pixel buffer on our session; CompleteFrames runs the output
        // callback before it returns, so the result is ready afterwards.
        let status = unsafe {
            let mut owned_arrays = Vec::new();
            let mut pairs = Vec::new();
            if force_idr {
                pairs.push((kVTEncodeFrameOptionKey_ForceKeyFrame(), kCFBooleanTrue()));
            }
            if self.ltr && vt_ltr_sys::available().is_ok() {
                if !self.acknowledged_ltr_tokens.is_empty() {
                    let values: Vec<CFTypeRef> = self
                        .acknowledged_ltr_tokens
                        .iter()
                        .map(|token| number_i64(*token as i64) as CFTypeRef)
                        .collect();
                    let array = CFArrayCreate(
                        null(),
                        values.as_ptr(),
                        values.len() as c_long,
                        kCFTypeArrayCallBacks(),
                    );
                    owned_arrays.push((array, values));
                    pairs
                        .push((vt_ltr_sys::kVTEncodeFrameOptionKey_AcknowledgedLTRTokens(), array));
                }
                if self.force_ltr_refresh && !force_idr && !self.acknowledged_ltr_tokens.is_empty()
                {
                    pairs.push((
                        vt_ltr_sys::kVTEncodeFrameOptionKey_ForceLTRRefresh(),
                        kCFBooleanTrue(),
                    ));
                }
            }
            let props = if pairs.is_empty() { null() } else { dict(&pairs) };
            let mut info = 0u32;
            let s = VTCompressionSessionEncodeFrame(
                self.session,
                pixel_buffer,
                time,
                INVALID_TIME,
                props,
                null_mut(),
                &mut info,
            );
            if !props.is_null() {
                CFRelease(props);
            }
            for (array, values) in owned_arrays {
                CFRelease(array as CFTypeRef);
                for value in values {
                    CFRelease(value);
                }
            }
            if s == 0 { VTCompressionSessionCompleteFrames(self.session, INVALID_TIME) } else { s }
        };
        if status != 0 {
            return Err(format!("VideoToolbox encode failed: {status}").into());
        }
        let result = self.out.lock().map_err(|_| "output lock poisoned")?;
        if !result.produced {
            // No callback for this frame (dropped): nothing to send.
            out.clear();
            return Ok(false);
        }
        if result.status != 0 {
            return Err(format!("VideoToolbox output status {}", result.status).into());
        }
        out.clear();
        out.extend_from_slice(&result.annexb);
        self.ltr_token = result.ltr_token;
        Ok(result.keyframe && !out.is_empty())
    }
}

impl Drop for VideoToolbox {
    fn drop(&mut self) {
        // SAFETY: invalidating and releasing our own session and buffer once.
        unsafe {
            VTCompressionSessionInvalidate(self.session);
            CFRelease(self.session as CFTypeRef);
            CFRelease(self.pixel_buffer as CFTypeRef);
        }
    }
}

#[cfg(test)]
#[path = "videotoolbox_tests.rs"]
mod tests;
