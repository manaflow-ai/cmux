//! OpenH264 video decoder (`OpenH264Decoder`) behind [`crate::VideoDecoder`].

use std::ffi::c_int;

use openh264_sys2::{
    API as _, DECODER_OPTION_ERROR_CON_IDC, DECODER_OPTION_TRACE_LEVEL, ERROR_CON_DISABLE,
    ISVCDecoder, ISVCDecoderVtbl, SBufferInfo, SDecodingParam, VIDEO_BITSTREAM_AVC, WELS_LOG_QUIET,
};

use super::{OpenH264Api, ok};
use crate::{I420, Res};

/// OpenH264's decoder behind [`crate::VideoDecoder`], on the same entry points as the encoder:
/// Cisco's binary loaded at run time (`cmux-rd view`, the Linux viewer) or the source build
/// (tests). It decodes Constrained Baseline, the profile a host sends a viewer that offers
/// the `h264.baseline` cap.
pub struct OpenH264Decoder {
    api: OpenH264Api,
    dec: *mut ISVCDecoder,
    /// The conversion the last SPS's VUI asks for (untagged until the first SPS).
    color: crate::color::Yuv,
    /// Refuses a High-profile stream, which OpenH264 decodes to wrong pictures with no error
    /// (cmux#50591).
    gate: crate::h264_profile::ProfileGate,
}

// SAFETY: the decoder instance is used from one thread at a time (owned by the viewer's loop).
unsafe impl Send for OpenH264Decoder {}

impl OpenH264Decoder {
    pub fn new(api: OpenH264Api) -> Res<Self> {
        let mut dec: *mut ISVCDecoder = std::ptr::null_mut();
        // SAFETY: WelsCreateDecoder writes one decoder pointer to `dec`.
        ok(
            c_int::try_from(unsafe { api.0.WelsCreateDecoder(&mut dec) }).unwrap_or(-1),
            "WelsCreateDecoder",
        )?;
        if dec.is_null() {
            return Err("openh264 WelsCreateDecoder returned no decoder".into());
        }
        let this = Self { api, dec, color: crate::color::UNTAGGED.yuv(), gate: Default::default() };
        // SAFETY: a zeroed SDecodingParam is the library's "defaults" (its own tests do the same).
        let mut param: SDecodingParam = unsafe { std::mem::zeroed() };
        param.sVideoProperty.eVideoBsType = VIDEO_BITSTREAM_AVC;
        let vtbl = this.vtbl()?;
        let initialize = vtbl.Initialize.ok_or("openh264 decoder has no Initialize")?;
        // SAFETY: a live decoder and an initialized parameter block.
        ok(
            c_int::try_from(unsafe { initialize(this.dec, &param) }).unwrap_or(-1),
            "decoder Initialize",
        )?;
        if let Some(set_option) = vtbl.SetOption {
            let mut quiet: c_int = WELS_LOG_QUIET as c_int;
            // Error concealment off: a frame with a hole is not shown; the viewer asks for
            // recovery instead of drawing a smeared picture.
            let mut conceal: c_int = ERROR_CON_DISABLE as c_int;
            // SAFETY: each option takes a pointer to an int.
            unsafe {
                set_option(this.dec, DECODER_OPTION_TRACE_LEVEL, (&mut quiet as *mut c_int).cast());
                set_option(
                    this.dec,
                    DECODER_OPTION_ERROR_CON_IDC,
                    (&mut conceal as *mut c_int).cast(),
                );
            }
        }
        Ok(this)
    }

    fn vtbl(&self) -> Res<&ISVCDecoderVtbl> {
        // SAFETY: a live decoder points at its vtable pointer, which points at the vtable.
        unsafe { (*self.dec).as_ref() }.ok_or_else(|| "openh264 decoder has no vtable".into())
    }
}

impl Drop for OpenH264Decoder {
    fn drop(&mut self) {
        // SAFETY: the decoder was created by this API and is destroyed once.
        unsafe {
            if let Ok(Some(uninitialize)) = self.vtbl().map(|v| v.Uninitialize) {
                uninitialize(self.dec);
            }
            self.api.0.WelsDestroyDecoder(self.dec);
        }
    }
}

impl crate::VideoDecoder for OpenH264Decoder {
    fn decode(&mut self, au: &[u8], out: &mut I420) -> Res<bool> {
        if let Some(vui) = crate::color::sps_vui(au) {
            self.color = vui.yuv();
        }
        self.gate.check(au)?;
        let decode =
            self.vtbl()?.DecodeFrameNoDelay.ok_or("openh264 decoder has no DecodeFrameNoDelay")?;
        let mut planes = [std::ptr::null_mut::<u8>(); 3];
        // SAFETY: zeroed SBufferInfo is the empty answer the decoder fills.
        let mut info: SBufferInfo = unsafe { std::mem::zeroed() };
        // SAFETY: `au` stays alive for the call; `planes` and `info` are ours to fill.
        let state = unsafe {
            decode(
                self.dec,
                au.as_ptr(),
                c_int::try_from(au.len()).unwrap_or(c_int::MAX),
                planes.as_mut_ptr(),
                &mut info,
            )
        };
        if state != 0 {
            return Err(format!("openh264 decode failed: state {state:#x}").into());
        }
        if info.iBufferStatus != 1 {
            return Ok(false);
        }
        // SAFETY: with iBufferStatus 1 the system buffer describes the three planes.
        let sys = unsafe { info.UsrData.sSystemBuffer };
        let (w, h) =
            (usize::try_from(sys.iWidth).unwrap_or(0), usize::try_from(sys.iHeight).unwrap_or(0));
        let (ys, cs) = (
            usize::try_from(sys.iStride[0]).unwrap_or(0),
            usize::try_from(sys.iStride[1]).unwrap_or(0),
        );
        if w == 0 || h == 0 || planes.iter().any(|p| p.is_null()) {
            return Ok(false);
        }
        if out.width != w || out.y.len() != w.saturating_mul(h) {
            *out = I420::new(w, h);
        }
        let (cw, ch) = (w / 2, h / 2);
        for (i, (dst, pw, ph, stride)) in
            [(&mut out.y, w, h, ys), (&mut out.u, cw, ch, cs), (&mut out.v, cw, ch, cs)]
                .into_iter()
                .enumerate()
        {
            for row in 0..ph {
                let Some(&plane_ptr) = planes.get(i) else { continue };
                // SAFETY: OpenH264's plane `i` covers `stride * ph` bytes until the next call.
                let src = unsafe {
                    std::slice::from_raw_parts(plane_ptr.add(row.saturating_mul(stride)), pw)
                };
                if let Some(d) =
                    dst.get_mut(row.saturating_mul(pw)..row.saturating_add(1).saturating_mul(pw))
                {
                    d.copy_from_slice(src);
                }
            }
        }
        Ok(true)
    }

    fn codec(&self) -> crate::Codec {
        crate::Codec::H264
    }

    fn name(&self) -> String {
        "openh264 decoder".into()
    }

    fn color(&self) -> crate::color::Yuv {
        self.color
    }
}

#[cfg(all(test, feature = "openh264-source"))]
mod decoder_tests {
    use super::super::*;
    use super::*;
    use crate::{VideoDecoder, VideoEncoder};

    /// The encoder's own stream decodes back to its size, and the picture is close to the source.
    #[test]
    fn decodes_what_the_encoder_makes() {
        let (w, h) = (64usize, 48usize);
        let cfg = EncCfg {
            width: w as u32,
            height: h as u32,
            fps: 30,
            kbps: 2000,
            threads: 1,
            screen_content: true,
        };
        let mut enc = OpenH264::new(&cfg, OpenH264Api::from_source()).expect("encoder");
        let mut dec = OpenH264Decoder::new(OpenH264Api::from_source()).expect("decoder");
        let mut src = I420::new(w, h);
        src.y.iter_mut().enumerate().for_each(|(i, p)| *p = 16 + (i % 200) as u8);
        let mut out = I420::new(2, 2);
        let mut decoded = 0;
        let mut au = Vec::new();
        for frame in 0..5 {
            au.clear();
            if !enc.encode(&src, frame == 0, frame, &mut au).expect("encode") || au.is_empty() {
                continue;
            }
            if dec.decode(&au, &mut out).expect("decode") {
                decoded += 1;
            }
        }
        assert!(decoded > 0, "no picture came out");
        assert_eq!((out.width, out.y.len()), (w, w * h));
        let err: u64 = out.y.iter().zip(&src.y).map(|(a, b)| u64::from(a.abs_diff(*b))).sum();
        assert!(err / (w * h) as u64 <= 8, "mean luma error {}", err / (w * h) as u64);
    }
}

#[cfg(all(test, feature = "openh264-source"))]
mod linux_host_tests {
    use super::super::*;

    /// The Linux host codes screen content in camera usage, says so in its name, and
    /// `usage=screen` over its settings (the host's toggle) codes in screen usage again.
    #[test]
    fn linux_host_codes_in_camera_usage_and_toggles_back_to_screen() {
        let cfg =
            EncCfg { width: 64, height: 64, fps: 30, kbps: 500, threads: 1, screen_content: true };
        let host = OpenH264Options::linux_host();
        assert_eq!(host.usage, Usage::Camera);
        let enc = OpenH264::with_options(&cfg, OpenH264Api::from_source(), &host).expect("encoder");
        assert!(enc.name().contains("camera-realtime"), "{}", enc.name());
        assert!(enc.name().ends_with("usage=camera"), "{}", enc.name());
        assert_eq!(host.camera_min_qp, LINUX_HOST_CAMERA_MIN_QP);
        assert_eq!(qp_range(&host, false), (Some(LINUX_HOST_CAMERA_MIN_QP), Some(CAMERA_MAX_QP)));
        assert_eq!(qp_range(&OpenH264Options::default(), false).0, Some(CAMERA_MIN_QP));
        let screen = OpenH264Options::parse_over(host, "usage=screen").expect("parse");
        assert_eq!(
            screen,
            OpenH264Options {
                usage: Usage::Screen,
                camera_min_qp: LINUX_HOST_CAMERA_MIN_QP,
                ..OpenH264Options::default()
            }
        );
        // Screen usage keeps OpenH264's own range.
        assert_eq!(qp_range(&screen, true), (None, None));
        let enc =
            OpenH264::with_options(&cfg, OpenH264Api::from_source(), &screen).expect("encoder");
        assert!(enc.name().contains("screen-realtime"), "{}", enc.name());
    }
}
