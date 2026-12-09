import Foundation
import ImageIO
import Vision

for path in CommandLine.arguments.dropFirst() {
    let url = URL(fileURLWithPath: path)
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
          let crop = image.cropping(to: CGRect(x: 0, y: 860, width: image.width, height: 170)) else { continue }
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = false
    request.minimumTextHeight = 0.006
    do {
        try VNImageRequestHandler(cgImage: crop).perform([request])
        print("\n\(url.lastPathComponent)")
        for observation in request.results ?? [] {
            guard let text = observation.topCandidates(1).first?.string else { continue }
            print(String(format: "x=%.3f y=%.3f %@", observation.boundingBox.midX, 1 - observation.boundingBox.midY, text))
        }
    } catch { fputs("OCR error \(url.lastPathComponent): \(error)\n", stderr) }
}
