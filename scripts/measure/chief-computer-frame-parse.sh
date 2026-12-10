#!/usr/bin/env bash
# Measures: the main-thread cost, per frame, of the Chief's computer's polled screen before
# HomeChiefComputerRoute.machineCapture moved it off the main actor: the exec output's line splits, the
# base64 decode and the image decode of one 1920x1200 JPEG (q72) frame, median and max of 20.
# Run: cmux-ci run --os macos --class light --measurement --label measure --ref <sha> --script scripts/measure/chief-computer-frame-parse.sh
set -euo pipefail
D="$(mktemp -d)"
trap 'rm -rf "$D"' EXIT
cat > "$D/b.swift" <<'SW'
import Foundation
import CoreGraphics
import ImageIO
// A 1920x1200 noisy frame encoded as JPEG q72, the size the Cloud desktop sends.
let w = 1920, h = 1200
let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w*4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
let buf = ctx.data!.bindMemory(to: UInt8.self, capacity: w*h*4)
var s: UInt32 = 1
for i in 0..<(w*h*4) { s = s &* 1664525 &+ 1013904223; buf[i] = UInt8(truncatingIfNeeded: (s >> 24) & 0x7f | UInt32((i / (w*4)) % 128)) }
let img = ctx.makeImage()!
let data = NSMutableData()
let dst = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil)!
CGImageDestinationAddImage(dst, img, [kCGImageDestinationLossyCompressionQuality: 0.72] as CFDictionary)
CGImageDestinationFinalize(dst)
let output = "frame:" + (data as Data).base64EncodedString() + "\n{\"x\": 10, \"y\": 20}\n"
print("frame base64 bytes:", output.utf8.count)
func once() -> Double {
  let t = DispatchTime.now().uptimeNanoseconds
  // the old main-actor path: machinePointer's split+join, machineFrame's split, base64 decode, image decode
  let rest = output.split(separator: "\n").filter { !$0.hasPrefix("frame:") }.joined(separator: "\n")
  _ = rest.firstIndex(of: "{")
  var frame = ""
  for line in output.split(separator: "\n", omittingEmptySubsequences: true) where line.hasPrefix("frame:") { frame = line.dropFirst(6).trimmingCharacters(in: .whitespacesAndNewlines); break }
  let d = Data(base64Encoded: frame)!
  let src = CGImageSourceCreateWithData(d as CFData, nil)!
  _ = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
  return Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6
}
func onceParseOnly() -> Double {
  let t = DispatchTime.now().uptimeNanoseconds
  let rest = output.split(separator: "\n").filter { !$0.hasPrefix("frame:") }.joined(separator: "\n")
  _ = rest.firstIndex(of: "{")
  var frame = ""
  for line in output.split(separator: "\n", omittingEmptySubsequences: true) where line.hasPrefix("frame:") { frame = line.dropFirst(6).trimmingCharacters(in: .whitespacesAndNewlines); break }
  _ = Data(base64Encoded: frame)!
  return Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6
}
_ = once()
var a: [Double] = []; var b: [Double] = []
for _ in 0..<20 { a.append(once()); b.append(onceParseOnly()) }
a.sort(); b.sort()
print(String(format: "main-thread work per frame before the fix (splits, base64, image decode): median %.1f ms, max %.1f ms", a[10], a[19]))
print(String(format: "split+base64 only: median %.1f ms, max %.1f ms", b[10], b[19]))
SW
swiftc -O "$D/b.swift" -o "$D/b" 2>&1 | tail -5
"$D/b"
