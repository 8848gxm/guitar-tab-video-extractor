import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation

@main
struct ScoreFixtureGenerator {
    static let width = 960
    static let height = 540
    static let fps: Int32 = 10
    static let frameCount = 72

    static func main() throws {
        let output = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "tests/fixtures/generated", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        if CommandLine.arguments.contains("--vertical-only") {
            let source = makeContinuousVerticalCanvas()
            let expected = source.cropping(to: CGRect(x: 0, y: 0, width: width, height: 1440))!
            try NSBitmapImageRep(cgImage: expected).representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent("vertical-truth.png"), options: .atomic)
            try writeMovie(to: output.appendingPathComponent("score-vertical-continuous.mov")) { index in
                let y = min(900, max(0, index - 5) * 14)
                return source.cropping(to: CGRect(x: 0, y: y, width: width, height: height))!
            }
            print("Wrote continuous vertical H.264 fixture and independent 960x1440 truth")
            return
        }
        if CommandLine.arguments.contains("--truth-only") {
            let source = makeCanvas(width: 2160, height: height)
            let expected = source.cropping(to: CGRect(x: 0, y: 0, width: 2010, height: height))!
            try NSBitmapImageRep(cgImage: expected).representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent("horizontal-truth.png"), options: .atomic)
            print("Wrote independent horizontal content truth at \(output.path)")
            return
        }
        try makeHorizontal(to: output.appendingPathComponent("score-horizontal.mov"), includePlayhead: false, pageJump: false)
        try makeHorizontal(to: output.appendingPathComponent("score-playhead.mov"), includePlayhead: true, pageJump: false)
        try makeHorizontal(to: output.appendingPathComponent("score-page-jump.mov"), includePlayhead: false, pageJump: true)
        try makeVertical(to: output.appendingPathComponent("score-vertical.mov"))
        let truth: [String: Any] = [
            "width": width, "height": height, "frames": frameCount, "fps": fps,
            "horizontalScrollPixels": 1050, "verticalScrollPixels": 900,
            "knownMeasures": (1...12).map { String(format: "M%02d", $0) },
            "knownTokens": ["0", "3", "5h7", "7p5", "/", "b", "~"],
            "pageJumpAtFrame": 36,
            "notice": "Local deterministic test fixture. No real song or platform stream."
        ]
        let json = try JSONSerialization.data(withJSONObject: truth, options: [.prettyPrinted, .sortedKeys])
        try json.write(to: output.appendingPathComponent("ground-truth.json"), options: .atomic)
        print("Generated four local H.264 score test movies and ground-truth.json at \(output.path)")
    }

    static func makeCanvas(width: Int, height: Int, page: Int = 0) -> CGImage {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let graphics = NSGraphicsContext(bitmapImageRep: rep)!
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = graphics
        NSColor.white.setFill(); NSRect(x: 0, y: 0, width: width, height: height).fill()
        NSColor.black.setStroke(); NSColor.black.setFill()
        let top = height - 110
        for string in 0..<6 {
            let y = top - string * 34
            let path = NSBezierPath(); path.move(to: NSPoint(x: 0, y: y)); path.line(to: NSPoint(x: width, y: y)); path.lineWidth = 1.2; path.stroke()
        }
        for measure in 0...12 {
            let x = measure * 180
            let bar = NSBezierPath(); bar.move(to: NSPoint(x: x, y: top - 170)); bar.line(to: NSPoint(x: x, y: top + 10)); bar.lineWidth = 2; bar.stroke()
            if measure < 12 {
                let label = NSString(string: String(format: "M%02d", measure + 1))
                label.draw(at: NSPoint(x: x + 9, y: top + 20), withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 14, weight: .bold), .foregroundColor: NSColor.black])
                let tokens = ["0", "3", "5h7", "7p5", "/", "b", "~"]
                let token = NSString(string: tokens[(measure + page * 3) % tokens.count])
                token.draw(at: NSPoint(x: x + 20, y: top - 20 - (measure % 6) * 28), withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 22, weight: .bold), .foregroundColor: NSColor.black])
                let note = NSString(string: String((measure * 3 + page) % 10))
                note.draw(at: NSPoint(x: x + 105, y: top - 25 - ((measure + 2) % 6) * 28), withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 23, weight: .regular), .foregroundColor: NSColor.black])
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        return rep.cgImage!
    }

    static func makeContinuousVerticalCanvas() -> CGImage {
        let canvasHeight = 1500
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: canvasHeight,
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let gc = NSGraphicsContext(bitmapImageRep: rep)!
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = gc
        NSColor.white.setFill(); NSRect(x: 0, y: 0, width: width, height: canvasHeight).fill()
        NSColor.black.setStroke()
        for row in 0..<17 {
            let top = canvasHeight - 18 - row * 87
            for string in 0..<6 {
                let line = NSBezierPath(); line.move(to: NSPoint(x: 0, y: top - string * 11))
                line.line(to: NSPoint(x: width, y: top - string * 11)); line.lineWidth = 1; line.stroke()
            }
            for measure in 0..<8 {
                let x = measure * 120
                let bar = NSBezierPath(); bar.move(to: NSPoint(x: x, y: top + 4))
                bar.line(to: NSPoint(x: x, y: top - 56)); bar.lineWidth = 1.5; bar.stroke()
                NSString(string: String(format: "V%02d-%d", row + 1, measure + 1)).draw(at: NSPoint(x: x + 5, y: top - 25),
                    withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .bold), .foregroundColor: NSColor.black])
                NSString(string: ["5h7", "7p5", "3", "~", "b", "/"][(row * 5 + measure) % 6]).draw(at: NSPoint(x: x + 24, y: top - 48),
                    withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular), .foregroundColor: NSColor.black])
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        return rep.cgImage!
    }

    static func makeHorizontal(to url: URL, includePlayhead: Bool, pageJump: Bool) throws {
        let canvasA = makeCanvas(width: 2160, height: height)
        let canvasB = makeCanvas(width: 2160, height: height, page: 1)
        try writeMovie(to: url) { index in
            let movement = min(1050, max(0, index - 5) * 16)
            let selected = pageJump && index >= frameCount / 2 ? canvasB : canvasA
            let cropX = pageJump && index >= frameCount / 2 ? max(0, movement - 1050) : movement
            guard let frame = selected.cropping(to: CGRect(x: cropX, y: 0, width: width, height: height)) else { throw NSError(domain: "fixture", code: 1) }
            return includePlayhead ? overlayPlayhead(frame, position: (index * 37) % width) : frame
        }
    }

    static func makeVertical(to url: URL) throws {
        let canvas = makeCanvas(width: width, height: 1500)
        try writeMovie(to: url) { index in
            let y = min(900, max(0, index - 5) * 14)
            guard let frame = canvas.cropping(to: CGRect(x: 0, y: y, width: width, height: height)) else { throw NSError(domain: "fixture", code: 2) }
            return frame
        }
    }

    static func overlayPlayhead(_ source: CGImage, position: Int) -> CGImage {
        let rep = NSBitmapImageRep(cgImage: source)
        let graphics = NSGraphicsContext(bitmapImageRep: rep)!
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = graphics
        NSColor.systemRed.withAlphaComponent(0.72).setStroke()
        let path = NSBezierPath(); path.move(to: NSPoint(x: position, y: 20)); path.line(to: NSPoint(x: position, y: height - 20)); path.lineWidth = 3; path.stroke()
        NSGraphicsContext.restoreGraphicsState()
        return rep.cgImage!
    }

    static func writeMovie(to url: URL, frame: (Int) throws -> CGImage) throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let settings: [String: Any] = [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
                                       AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 1_200_000, AVVideoExpectedSourceFrameRateKey: fps]]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings); input.expectsMediaDataInRealTime = false
        let attributes: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                                         kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
                                         kCVPixelBufferCGImageCompatibilityKey as String: true,
                                         kCVPixelBufferCGBitmapContextCompatibilityKey as String: true]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: attributes)
        guard writer.canAdd(input) else { throw NSError(domain: "fixture", code: 3, userInfo: [NSLocalizedDescriptionKey: "AVAssetWriter rejected video input"]) }
        writer.add(input); writer.startWriting(); writer.startSession(atSourceTime: .zero)
        for index in 0..<frameCount {
            while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.002) }
            guard let pool = adaptor.pixelBufferPool else { throw NSError(domain: "fixture", code: 4) }
            var pixelBuffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer)
            guard let pixelBuffer else { throw NSError(domain: "fixture", code: 5) }
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            guard let base = CVPixelBufferGetBaseAddress(pixelBuffer),
                  let context = CGContext(data: base, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer), space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue) else {
                CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
                throw NSError(domain: "fixture", code: 6)
            }
            context.draw(try frame(index), in: CGRect(x: 0, y: 0, width: width, height: height))
            let appended = adaptor.append(pixelBuffer, withPresentationTime: CMTime(value: Int64(index), timescale: fps))
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
            guard appended else {
                throw writer.error ?? NSError(domain: "fixture", code: 7, userInfo: [NSLocalizedDescriptionKey: "AVAssetWriter append failed"])
            }
        }
        input.markAsFinished()
        let semaphore = DispatchSemaphore(value: 0)
        writer.finishWriting { semaphore.signal() }
        semaphore.wait()
        guard writer.status == .completed else { throw writer.error ?? NSError(domain: "fixture", code: 8) }
    }
}
