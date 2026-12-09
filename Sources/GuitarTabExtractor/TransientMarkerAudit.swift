import CoreGraphics
import Foundation

/// A conservative check, not notation recognition. Any retained red playback line or
/// yellow highlight may hide a fret digit. Never recolour pixels or infer hidden notes.
enum TransientMarkerAudit {
    struct Result {
        let possibleMarkerPixels: Int
        let minX: Int?
        let maxX: Int?
        let inspectionFailed: Bool

        var needsReview: Bool { inspectionFailed || possibleMarkerPixels > 0 }
        var warning: String? {
            if inspectionFailed { return "无法检查输出中的播放线或高亮；请核对原始帧，结果未确认完整。" }
            guard possibleMarkerPixels > 0, let minX, let maxX else { return nil }
            return "输出 x=\(minX)–\(maxX) 仍含疑似红色播放线或黄色高亮，可能遮挡谱面；请核对原始帧，结果未确认完整。"
        }
    }

    static func inspect(_ image: CGImage) -> Result {
        // Bounded tiles avoid allocating a second full 50 MP output image.
        let tileWidth = 512, tileHeight = 256
        var count = 0, minX = image.width, maxX = -1
        for y in stride(from: 0, to: image.height, by: tileHeight) {
            let h = min(tileHeight, image.height - y)
            for x in stride(from: 0, to: image.width, by: tileWidth) {
                let w = min(tileWidth, image.width - x)
                guard let tile = image.cropping(to: CGRect(x: x, y: y, width: w, height: h)) else {
                    return Result(possibleMarkerPixels: count, minX: count > 0 ? minX : nil, maxX: count > 0 ? maxX : nil, inspectionFailed: true)
                }
                var bytes = [UInt8](repeating: 0, count: w * h * 4)
                let drawn = bytes.withUnsafeMutableBytes { raw -> Bool in
                    guard let context = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                                  bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
                    context.draw(tile, in: CGRect(x: 0, y: 0, width: w, height: h))
                    return true
                }
                if !drawn { return Result(possibleMarkerPixels: count, minX: count > 0 ? minX : nil, maxX: count > 0 ? maxX : nil, inspectionFailed: true) }
                for i in 0..<(w * h) {
                    let p = i * 4, r = Int(bytes[p]), g = Int(bytes[p + 1]), b = Int(bytes[p + 2])
                    let red = r >= 150 && r > g + 60 && r > b + 60
                    let yellow = r >= 135 && g >= 135 && min(r, g) > b + 35 && abs(r - g) < 65
                    if red || yellow {
                        let pixelX = x + i % w
                        minX = min(minX, pixelX); maxX = max(maxX, pixelX); count += 1
                    }
                }
            }
        }
        return Result(possibleMarkerPixels: count, minX: count > 0 ? minX : nil, maxX: count > 0 ? maxX : nil, inspectionFailed: false)
    }
}
