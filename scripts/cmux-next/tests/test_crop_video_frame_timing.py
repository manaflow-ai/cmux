#!/usr/bin/env python3
"""media/crop-video.swift keeps the recording's own frame timing, so a proof video shows a one- or two-frame jump.

cmux#81235 (2026-12-12): a two-frame (~33 ms) scroll jump on opening a bottom tool call never showed in its proof
video. CuaDriver records the display with ScreenCaptureKit, which writes a frame only when the screen changes: a look
of mostly still screen has a burst of 60 fps frames around each click and next to nothing between. crop-video took its
output rate from the track's nominalFrameRate, the average over the whole clip (about 1 for a 110 s look), so every
look's video came back at 1 fps and the burst around each input was thrown away.

This test writes such a clip (a frame at 0 s, a 30-frame 60 fps burst at 5 s, a frame at 10 s), cuts it with
crop-video as hot-verify.py does, and counts the frames: every frame of the burst stays, and no still stretch is
padded to 60 fps (the file stays small). macOS only (AVFoundation, xcrun swiftc).

    python3 -I scripts/cmux-next/tests/test_crop_video_frame_timing.py
"""
from __future__ import annotations

import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
CROP = HERE.parent / "media" / "crop-video.swift"

# Writes a variable-frame-rate clip (`make OUT`) or prints each video frame's time (`times IN`).
CLIP_TOOL = r'''
import AVFoundation
import CoreVideo
import Foundation

func fail(_ message: String) -> Never { FileHandle.standardError.write((message + "\n").data(using: .utf8)!); exit(1) }
let args = CommandLine.arguments
guard args.count == 3 else { fail("usage: clip make OUT | clip times IN") }
let url = URL(fileURLWithPath: args[2])

if args[1] == "make" {
    try? FileManager.default.removeItem(at: url)
    let (w, h) = (320, 200)
    let writer = try! AVAssetWriter(outputURL: url, fileType: .mp4)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h])
    input.expectsMediaDataInRealTime = false
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h])
    writer.add(input)
    guard writer.startWriting() else { fail("writer: \(String(describing: writer.error))") }
    writer.startSession(atSourceTime: .zero)
    // ScreenCaptureKit's shape: a frame at the start, a 60 fps burst around an input at 5 s, a frame at the end.
    var times = [CMTime(value: 0, timescale: 600)]
    for i in 0..<30 { times.append(CMTime(value: 3000 + Int64(i) * 10, timescale: 600)) }
    times.append(CMTime(value: 6000, timescale: 600))
    for (index, time) in times.enumerated() {
        while !input.isReadyForMoreMediaData { usleep(1000) }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
        guard let pixels = buffer else { fail("no pixel buffer") }
        CVPixelBufferLockBaseAddress(pixels, [])
        let base = CVPixelBufferGetBaseAddress(pixels)!.assumingMemoryBound(to: UInt8.self)
        let row = CVPixelBufferGetBytesPerRow(pixels)
        for y in 0..<h { for x in 0..<w {
            let p = base + y * row + x * 4
            // A bar that moves each frame: every frame differs from the one before.
            let lit = abs(x - (index * 9) % w) < 12
            p[0] = lit ? 255 : 30; p[1] = lit ? 255 : 30; p[2] = lit ? 255 : 30; p[3] = 255
        } }
        CVPixelBufferUnlockBaseAddress(pixels, [])
        guard adaptor.append(pixels, withPresentationTime: time) else { fail("append: \(String(describing: writer.error))") }
    }
    input.markAsFinished()
    writer.endSession(atSourceTime: CMTime(value: 6010, timescale: 600))
    let done = DispatchSemaphore(value: 0)
    writer.finishWriting { done.signal() }
    done.wait()
    guard writer.status == .completed else { fail("finish: \(String(describing: writer.error))") }
} else {
    let asset = AVURLAsset(url: url)
    guard let track = asset.tracks(withMediaType: .video).first else { fail("no video track") }
    let reader = try! AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
    reader.add(output)
    reader.startReading()
    while let sample = output.copyNextSampleBuffer() {
        if CMSampleBufferGetNumSamples(sample) > 0 { print(CMSampleBufferGetPresentationTimeStamp(sample).seconds) }
    }
}
'''


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("xcrun"), "AVFoundation and xcrun swiftc: macOS only")
class CropVideoFrameTimingTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.dir = Path(tempfile.mkdtemp(prefix="crop-video-fps-"))
        for name, source in (("clip", None), ("crop-video", CROP)):
            if source is None:
                source = cls.dir / "clip.swift"
                source.write_text(CLIP_TOOL)
            subprocess.run(["xcrun", "swiftc", "-O", str(source), "-o", str(cls.dir / name)], check=True,
                           timeout=600)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.dir, ignore_errors=True)

    def frame_times(self, video: Path) -> list[float]:
        done = subprocess.run([str(self.dir / "clip"), "times", str(video)], capture_output=True, text=True,
                              check=True, timeout=120)
        return sorted(float(line) for line in done.stdout.split())

    def test_burst_around_an_input_keeps_every_frame(self):
        source, cut = self.dir / "source.mp4", self.dir / "cut.mp4"
        subprocess.run([str(self.dir / "clip"), "make", str(source)], check=True, timeout=120)
        self.assertEqual(len(self.frame_times(source)), 32, "the fixture clip: 1 + 30 burst + 1 frames")
        # As hot-verify.py's cut_to_window does: the window's box, at scale 1.
        subprocess.run([str(self.dir / "crop-video"), str(source), str(cut), "0.1", "0.1", "0.8", "0.8", "1"],
                       check=True, capture_output=True, timeout=660)
        times = self.frame_times(cut)
        burst = [t for t in times if 4.99 <= t < 5.5]
        # 1 fps (the old nominalFrameRate rate, 3 fps here) keeps one or two of the burst's 30 frames: the jump is gone.
        self.assertGreaterEqual(len(burst), 28, f"frames in the 0.5 s burst: {len(burst)} of 30 ({times[:40]})")
        # Still stretches are not padded to 60 fps: about the source's 32 frames, not 600.
        self.assertLessEqual(len(times), 64, f"{len(times)} frames for a clip of 32")


if __name__ == "__main__":
    unittest.main()
