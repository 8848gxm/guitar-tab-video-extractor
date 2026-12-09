import Foundation
import ImageIO
import CoreGraphics

let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let urls = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
    .filter { $0.lastPathComponent.hasPrefix("frame-") && $0.pathExtension == "png" }
    .sorted { $0.lastPathComponent < $1.lastPathComponent }
let height = 100
let top = 900
let sampleStep = 4
let maxShift = 1400

func image(_ url: URL) throws -> [UInt8] {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let full = CGImageSourceCreateImageAtIndex(source, 0, nil),
          let crop = full.cropping(to: CGRect(x: 0, y: top, width: full.width, height: height)) else {
        throw NSError(domain: "probe", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法读取或裁剪 \(url.lastPathComponent)"])
    }
    let w = crop.width, h = crop.height
    var rgba = [UInt8](repeating: 0, count: w * h * 4)
    rgba.withUnsafeMutableBytes { ptr in
        if let ctx = CGContext(data: ptr.baseAddress, width: w, height: h, bitsPerComponent: 8,
                               bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
            ctx.draw(crop, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
    }
    var feature = [UInt8](repeating: 0, count: w * h)
    for y in 0..<h {
        for x in 0..<w {
            let p = (y * w + x) * 4
            let white = min(Int(rgba[p]), Int(rgba[p + 1]), Int(rgba[p + 2]))
            feature[y * w + x] = UInt8(max(0, min(255, white - 65)))
        }
    }
    // Horizontal derivatives emphasize fret digits and stems, while suppressing long staff lines.
    var edges = [UInt8](repeating: 0, count: w * h)
    for y in 0..<h {
        for x in 1..<w {
            let i = y * w + x
            let a = Int(feature[i]), b = Int(feature[i - 1])
            edges[i] = UInt8(min(255, abs(a - b)))
        }
    }
    return edges
}

func bestShift(_ a: [UInt8], _ b: [UInt8], width: Int, shiftLimit: Int) -> [(Int, Double)] {
    let h = height
    var scores: [(Int, Double)] = []
    for shift in 0...min(shiftLimit, width - 100) {
        var dot = 0.0, aa = 0.0, bb = 0.0
        for y in stride(from: 0, to: h, by: sampleStep) {
            let row = y * width
            for x in stride(from: 0, to: width - shift, by: sampleStep) {
                let av = Double(a[row + x + shift]), bv = Double(b[row + x])
                dot += av * bv; aa += av * av; bb += bv * bv
            }
        }
        scores.append((shift, aa > 0 && bb > 0 ? dot / sqrt(aa * bb) : 0))
    }
    return scores.sorted { $0.1 > $1.1 }
}

let frameIndices = [0, 1, 100, 110, 300, 310, 600, 610, 1000, 1010].filter { $0 < urls.count }
var cache: [[UInt8]] = []
for index in frameIndices { cache.append(try image(urls[index])) }
let width = 1778
for i in stride(from: 0, to: frameIndices.count - 1, by: 2) {
    let best = bestShift(cache[i], cache[i + 1], width: width, shiftLimit: maxShift)
    var changed = 0, count = 0
    for y in stride(from: 0, to: height, by: sampleStep) {
        for x in stride(from: 0, to: width, by: sampleStep) {
            if abs(Int(cache[i][y * width + x]) - Int(cache[i + 1][y * width + x])) > 35 { changed += 1 }
            count += 1
        }
    }
    print("\(urls[frameIndices[i]].lastPathComponent) -> \(urls[frameIndices[i + 1]].lastPathComponent): diff=\(String(format: "%.3f", Double(changed) / Double(count))) " + best.prefix(5).map { "\($0.0)=\(String(format: "%.3f", $0.1))" }.joined(separator: ", "))
}
