import AppKit
import CoreGraphics
import CoreText
import Foundation
import ImageIO

struct FrameRecord: Decodable {
    let index: Int
    let filename: String
    let captureSeconds: Double
    let estimatedVideoSeconds: Double?
}
struct CaptureManifest: Decodable {
    let sourceApplication: String
    let sourceWindow: String
    let captureDurationSeconds: Double?
    let assumedVideoStartSeconds: Double?
    let timelineBasis: String
    let frames: [FrameRecord]
}
struct Strip {
    let record: FrameRecord
    let image: CGImage
    let edgeSignature: [UInt8]
}

guard CommandLine.arguments.count >= 3 else {
    fputs("用法：export_real_capture_strips CAPTURE_DIR OUTPUT_BASE [END_VIDEO_SECONDS]\n", stderr); exit(64)
}
let captureDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
var outputBase = URL(fileURLWithPath: CommandLine.arguments[2])
let endVideoSeconds = CommandLine.arguments.count > 3 ? Double(CommandLine.arguments[3]) : nil
let manifestURL = captureDir.appendingPathComponent("manifest.json")
let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
let manifest = try decoder.decode(CaptureManifest.self, from: Data(contentsOf: manifestURL))
let frameWidth = 1920
let cropTop = 892
let cropHeight = 124
let sampleStep = 2
let stateChangeThreshold = 0.022

func timeString(_ seconds: Double?) -> String {
    guard let seconds, seconds.isFinite else { return "未校准" }
    let value = max(0, Int(seconds.rounded()))
    return String(format: "%02d:%02d", value / 60, value % 60)
}

func scoreBand(_ url: URL) -> (CGImage, [UInt8], Int)? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let full = CGImageSourceCreateImageAtIndex(source, 0, nil), full.width == frameWidth,
          full.height > cropTop + cropHeight,
          let crop = full.cropping(to: CGRect(x: 0, y: cropTop, width: full.width, height: cropHeight)) else { return nil }
    let w = crop.width, h = crop.height
    var rgba = [UInt8](repeating: 0, count: w * h * 4)
    rgba.withUnsafeMutableBytes { ptr in
        if let ctx = CGContext(data: ptr.baseAddress, width: w, height: h, bitsPerComponent: 8,
                               bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
            ctx.draw(crop, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
    }
    var bright = [UInt8](repeating: 0, count: w * h)
    var signal = 0
    for y in 0..<h {
        for x in 0..<w {
            let p = (y * w + x) * 4
            let r = Int(rgba[p]), g = Int(rgba[p + 1]), b = Int(rgba[p + 2])
            if r > g + 45 && r > b + 45 { continue }
            let neutral = min(r, min(g, b))
            let value = UInt8(max(0, min(255, neutral - 65)))
            bright[y * w + x] = value
            if value > 45 { signal += 1 }
        }
    }
    var edges = [UInt8](repeating: 0, count: w * h)
    for y in 0..<h {
        for x in 1..<w {
            let i = y * w + x
            edges[i] = UInt8(min(255, abs(Int(bright[i]) - Int(bright[i - 1]))))
        }
    }
    return (crop, edges, signal)
}

func stateDifference(_ a: [UInt8], _ b: [UInt8]) -> Double {
    var changed = 0, count = 0
    for y in stride(from: 0, to: cropHeight, by: sampleStep) {
        for x in stride(from: 0, to: frameWidth, by: sampleStep) {
            if abs(Int(a[y * frameWidth + x]) - Int(b[y * frameWidth + x])) > 35 { changed += 1 }
            count += 1
        }
    }
    return Double(changed) / Double(max(1, count))
}

var strips: [Strip] = []
var anchor: [UInt8]?
var candidate: Strip?
var skippedLowSignal = 0
var skippedPastEnd = 0
for record in manifest.frames {
    if let endVideoSeconds, let estimated = record.estimatedVideoSeconds, estimated >= endVideoSeconds {
        skippedPastEnd += 1
        continue
    }
    let url = captureDir.appendingPathComponent(record.filename)
    guard let (image, edge, signal) = scoreBand(url) else { continue }
    // A near-black ending screen has no reliable TAB content; keep its original frame in the capture project.
    guard signal > 3_000 else { skippedLowSignal += 1; continue }
    let current = Strip(record: record, image: image, edgeSignature: edge)
    guard let currentAnchor = anchor, let prior = candidate else {
        anchor = edge; candidate = current; continue
    }
    let difference = stateDifference(currentAnchor, edge)
    if difference >= stateChangeThreshold {
        // Keep the last observed frame from each stable view; frames are never warped or synthesized.
        strips.append(prior)
        anchor = edge
        candidate = current
    } else {
        // Prefer the latest matching frame so transient center play controls fade out.
        candidate = current
    }
}
if let candidate { strips.append(candidate) }
guard !strips.isEmpty else { fputs("没有找到可见谱面条带。\n", stderr); exit(1) }

func uniqueOutput(_ base: URL) -> URL {
    var candidate = base
    var suffix = 2
    while ["png", "pdf", "json"].contains(where: { FileManager.default.fileExists(atPath: candidate.appendingPathExtension($0).path) }) {
        candidate = URL(fileURLWithPath: base.path + "-\(suffix)"); suffix += 1
    }
    return candidate
}
outputBase = uniqueOutput(outputBase)
let pageRows = 100
let rowHeight = cropHeight + 34
let pageCount = Int(ceil(Double(strips.count) / Double(pageRows)))

func drawLabel(_ text: String, at point: CGPoint, size: CGFloat, color: NSColor) {
    let attrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedSystemFont(ofSize: size, weight: .medium),
        .foregroundColor: color
    ]
    NSAttributedString(string: text, attributes: attrs).draw(at: point)
}

func pngData(for page: [Strip], firstIndex: Int) throws -> Data {
    let height = page.count * rowHeight
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: frameWidth, pixelsHigh: height,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = ctx
    NSColor.white.setFill(); NSRect(x: 0, y: 0, width: frameWidth, height: height).fill()
    for (idx, strip) in page.enumerated() {
        let y = height - (idx + 1) * rowHeight
        NSImage(cgImage: strip.image, size: NSSize(width: frameWidth, height: cropHeight))
            .draw(in: NSRect(x: 0, y: y, width: frameWidth, height: cropHeight), from: .zero, operation: .copy, fraction: 1)
        let label = String(format: "段 %03d  估算视频 %@  采集 %@  帧 %@", firstIndex + idx + 1,
                           timeString(strip.record.estimatedVideoSeconds), timeString(strip.record.captureSeconds), strip.record.filename)
        drawLabel(label, at: CGPoint(x: 10, y: y + cropHeight + 8), size: 14, color: .darkGray)
        NSColor(white: 0.88, alpha: 1).setFill(); NSRect(x: 0, y: y, width: frameWidth, height: 1).fill()
    }
    NSGraphicsContext.restoreGraphicsState()
    guard let cg = rep.cgImage, let data = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else {
        throw NSError(domain: "export", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法生成高分辨率 PNG。"])
    }
    return data
}

for page in 0..<pageCount {
    let start = page * pageRows
    let end = min(strips.count, start + pageRows)
    let data = try pngData(for: Array(strips[start..<end]), firstIndex: start)
    let suffix = pageCount == 1 ? "" : String(format: "-第%02d段", page + 1)
    try data.write(to: outputBase.appendingPathExtension("png").deletingLastPathComponent()
        .appendingPathComponent(outputBase.lastPathComponent + suffix).appendingPathExtension("png"), options: .atomic)
}

// A paginated companion PDF keeps each original-width score strip readable when zoomed.
let pdfURL = outputBase.appendingPathExtension("pdf")
guard let consumer = CGDataConsumer(url: pdfURL as CFURL) else { throw NSError(domain: "export", code: 2) }
var mediaBox = CGRect(x: 0, y: 0, width: 842, height: 595)
guard let pdf = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else { throw NSError(domain: "export", code: 3) }
let pdfRows = 6
let margin: CGFloat = 18
let titleHeight: CGFloat = 30
let imageScale = (mediaBox.width - margin * 2) / CGFloat(frameWidth)
let imageHeight = CGFloat(cropHeight) * imageScale
let labelHeight: CGFloat = 18
let pdfRowHeight = imageHeight + labelHeight + 8
let pdfPageCount = Int(ceil(Double(strips.count) / Double(pdfRows)))
for page in 0..<pdfPageCount {
    pdf.beginPDFPage([kCGPDFContextMediaBox as String: mediaBox] as CFDictionary)
    let nsContext = NSGraphicsContext(cgContext: pdf, flipped: false)
    NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = nsContext
    drawLabel("(manifest.sourceWindow) · 高清原始谱面条带预览 · 第 \(page + 1)/\(pdfPageCount) 页", at: CGPoint(x: margin, y: mediaBox.height - margin - 15), size: 13, color: .black)
    let start = page * pdfRows
    let end = min(strips.count, start + pdfRows)
    for index in start..<end {
        let local = index - start
        let topY = mediaBox.height - margin - titleHeight - CGFloat(local) * pdfRowHeight
        let imageY = topY - imageHeight
        pdf.draw(strips[index].image, in: CGRect(x: margin, y: imageY, width: CGFloat(frameWidth) * imageScale, height: imageHeight))
        let label = String(format: "段 %03d   视频 %@（估算）   采集 %@   %@", index + 1,
                           timeString(strips[index].record.estimatedVideoSeconds), timeString(strips[index].record.captureSeconds), strips[index].record.filename)
        drawLabel(label, at: CGPoint(x: margin, y: imageY - labelHeight), size: 9, color: .darkGray)
    }
    let note = "由授权窗口原始画面裁出；各条带按采集顺序排列，未做不可靠的重叠拼接，不能视为完整连续谱。"
    drawLabel(note, at: CGPoint(x: margin, y: margin / 2), size: 8, color: .darkGray)
    NSGraphicsContext.restoreGraphicsState()
    pdf.endPDFPage()
}
pdf.closePDF()

let jsonURL = outputBase.appendingPathExtension("json")
let jsonObject: [String: Any] = [
    "歌曲": "ヨルシカ - 八月、某、月明かり（电吉他）",
    "来源应用": manifest.sourceApplication,
    "来源窗口": manifest.sourceWindow,
    "采集时长秒": manifest.captureDurationSeconds as Any? ?? NSNull(),
    "时间轴依据": manifest.timelineBasis,
    "视频时长截止秒": endVideoSeconds as Any? ?? NSNull(),
    "截止说明": "桌面预览在 B 站出现下一曲预告遮挡谱面前停止；完整原始采集仍保留在采集项目目录。",
    "输出说明": "每条均为授权窗口采集的原始像素裁剪，按采集时间排列；未做自动拼接，重复或断页可能存在；不推测缺失音符。",
    "条带数量": strips.count,
    "跳过的无谱黑画面": skippedLowSignal,
    "跳过截止时间之后的画面": skippedPastEnd,
    "条带": strips.enumerated().map { i, strip in
        ["序号": i + 1, "原始帧": strip.record.filename, "采集秒": strip.record.captureSeconds,
         "估算视频秒": strip.record.estimatedVideoSeconds.map { $0 as Any } ?? NSNull()]
    },
    "原始采集目录": captureDir.path
]
let jsonData = try JSONSerialization.data(withJSONObject: jsonObject, options: [.prettyPrinted, .withoutEscapingSlashes])
try jsonData.write(to: jsonURL, options: .atomic)
print("条带数：\(strips.count)；跳过无谱画面：\(skippedLowSignal)；跳过截止时间之后：\(skippedPastEnd)；PNG 页数：\(pageCount)；PDF 页数：\(pdfPageCount)")
print("输出基名：\(outputBase.path)")
