import Foundation
import Vision
import ImageIO
// ocr IMAGE [SCALE]: Vision text recognition; prints JSON [{text, frame:[x,y,w,h] in image px / SCALE, top-left origin}].
let args = CommandLine.arguments
guard args.count > 1, let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: args[1]) as CFURL, nil),
      let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { print("[]"); exit(1) }
let scale = args.count > 2 ? Double(args[2]) ?? 1 : 1
let w = Double(image.width), h = Double(image.height)
let request = VNRecognizeTextRequest()
request.recognitionLevel = .accurate
request.usesLanguageCorrection = false
try VNImageRequestHandler(cgImage: image).perform([request])
var out: [[String: Any]] = []
for obs in request.results ?? [] {
    guard let top = obs.topCandidates(1).first else { continue }
    let b = obs.boundingBox
    out.append(["text": top.string, "confidence": top.confidence,
                "frame": [b.minX * w / scale, (1 - b.maxY) * h / scale, b.width * w / scale, b.height * h / scale]])
}
print(String(data: try JSONSerialization.data(withJSONObject: ["width": w / scale, "height": h / scale, "items": out]), encoding: .utf8)!)
