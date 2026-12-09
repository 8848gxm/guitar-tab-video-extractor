import AppKit
import Foundation

struct SecondRoundCase: Codable {
    let name: String
    let status: String
    let expectedWidth: Int
    let expectedHeight: Int
    let actualWidth: Int
    let actualHeight: Int
    let inkError: Double
    let note: String
}

func runSecondRoundTests() throws {
    let output = URL(fileURLWithPath: "tests/reports/second_round/scenarios", isDirectory: true)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    let viewportW = 360, viewportH = 240
    func canvas(_ alternate: Bool = false) -> CGImage {
        let w = 2100, h = 1500
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        let gc = NSGraphicsContext(bitmapImageRep: rep)!
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = gc
        NSColor.white.setFill(); NSRect(x: 0, y: 0, width: w, height: h).fill()
        NSColor.black.setStroke(); NSColor.black.setFill()
        for row in 0..<18 {
            let base = 25 + row * 82
            for string in 0..<6 {
                let line = NSBezierPath(); line.move(to: NSPoint(x: 0, y: base + string * 10))
                line.line(to: NSPoint(x: w, y: base + string * 10)); line.lineWidth = 1; line.stroke()
            }
        }
        for column in 0..<50 {
            let x = column * 42 + 8
            let bar = NSBezierPath(); bar.move(to: NSPoint(x: x, y: 0)); bar.line(to: NSPoint(x: x, y: h)); bar.lineWidth = 1; bar.stroke()
            for row in 0..<18 {
                let y = row * 82 + 42
                let token = ["0", "3", "5h7", "7p5", "b", "~", "/"][(column * 11 + row * 3 + (alternate ? 3 : 0)) % 7]
                NSString(string: "\(column % 10)\(token)").draw(at: NSPoint(x: x + 4, y: y),
                    withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 11, weight: .bold), .foregroundColor: NSColor.black])
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        return rep.cgImage!
    }
    func periodicCanvas() -> CGImage {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2100, pixelsHigh: 1500, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        let gc = NSGraphicsContext(bitmapImageRep: rep)!
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = gc
        NSColor.white.setFill(); NSRect(x: 0, y: 0, width: 2100, height: 1500).fill()
        NSColor.black.setStroke()
        for row in 0..<18 {
            let y = 25 + row * 82
            for string in 0..<6 {
                let line = NSBezierPath(); line.move(to: NSPoint(x: 0, y: y + string * 10)); line.line(to: NSPoint(x: 2100, y: y + string * 10)); line.stroke()
            }
        }
        for measure in 0..<35 {
            let x = measure * 60
            let bar = NSBezierPath(); bar.move(to: NSPoint(x: x, y: 0)); bar.line(to: NSPoint(x: x, y: 1500)); bar.stroke()
            for row in 0..<18 {
                NSString(string: "5h7").draw(at: NSPoint(x: x + 10, y: row * 82 + 42),
                    withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 11, weight: .bold), .foregroundColor: NSColor.black])
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        return rep.cgImage!
    }
    let base = canvas(), different = canvas(true), periodic = periodicCanvas()
    func frame(_ source: CGImage, _ offset: Int, _ axis: Int, _ overlay: String = "", _ index: Int = 0) -> NSImage {
        let rect = axis == 0 ? CGRect(x: offset, y: 0, width: viewportW, height: viewportH) : CGRect(x: 0, y: offset, width: viewportW, height: viewportH)
        let cropped = source.cropping(to: rect)!
        if overlay.isEmpty { return NSImage(cgImage: cropped, size: NSSize(width: viewportW, height: viewportH)) }
        let rep = NSBitmapImageRep(cgImage: cropped)
        let gc = NSGraphicsContext(bitmapImageRep: rep)!
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = gc
        if overlay == "line" {
            NSColor.red.setStroke(); let line = NSBezierPath()
            let x = 15 + (index * 37) % (viewportW - 30)
            line.move(to: NSPoint(x: x, y: 0)); line.line(to: NSPoint(x: x, y: viewportH)); line.lineWidth = 2; line.stroke()
        } else if overlay == "highlight" {
            NSColor.yellow.withAlphaComponent(0.35).setFill()
            NSRect(x: 16 + (index * 29) % (viewportW - 65), y: 55, width: 45, height: 65).fill()
        } else if overlay == "noise" {
            NSColor.black.setFill()
            for j in 0..<24 { NSRect(x: (index * 29 + j * 89) % viewportW, y: (index * 17 + j * 47) % viewportH, width: 1, height: 1).fill() }
        }
        NSGraphicsContext.restoreGraphicsState()
        return NSImage(cgImage: rep.cgImage!, size: NSSize(width: viewportW, height: viewportH))
    }
    func inkError(_ actual: CGImage, _ expected: CGImage) -> Double {
        let aa = Stitcher.scoreInk(actual), bb = Stitcher.scoreInk(expected)
        guard aa.count == bb.count else { return 1 }
        var mismatch = 0
        for i in aa.indices where abs(Int(aa[i]) - Int(bb[i])) > 40 { mismatch += 1 }
        return Double(mismatch) / Double(aa.count)
    }
    let scenarios: [(String, [Int], Int, String, String)] = [
        ("水平正常", [0, 45, 90, 135, 180], 0, "", "exact"),
        ("纵向正常", [0, 40, 80, 120, 160], 1, "", "exact"),
        ("水平快速", [0, 185, 370, 555], 0, "", "exact"),
        ("纵向快速", [0, 120, 240, 360], 1, "", "exact"),
        ("水平慢速", [0, 5, 10, 15, 20, 25], 0, "", "exact"),
        ("纵向慢速", [0, 4, 8, 12, 16], 1, "", "exact"),
        ("静止重复", [0, 0, 0, 0, 45, 90], 0, "", "exact"),
        ("重复小节", [0, 42, 84, 126, 168], 0, "", "exact"),
        ("高相似小节", [0, 41, 82, 123, 164], 0, "", "exact"),
        ("播放指示线", [0, 40, 80, 120, 160], 0, "line", "exact"),
        ("高亮音符", [0, 40, 80, 120, 160], 0, "highlight", "exact"),
        ("少量噪声", [0, 40, 80, 120, 160], 0, "noise", "exact"),
        ("长谱面", Array(stride(from: 0, through: 1500, by: 50)), 0, "", "exact"),
        ("中途缺帧", [0, 40, 80, 160, 200], 0, "", "exact"),
        ("画面跳转", [0, 40, 80, 700, 740], 0, "", "reject"),
        ("向后跳转", [0, 40, 80, 40, 80], 0, "", "reject"),
        ("页面切换", [0, 40, 80, 120, 160], 0, "", "switch"),
        ("完全重复小节歧义", [0, 30, 60, 90], 0, "", "ambiguous")
    ]
    var results: [SecondRoundCase] = []
    for (name, positions, axis, overlay, mode) in scenarios {
        let images = positions.enumerated().map { index, position in frame(mode == "ambiguous" ? periodic : (mode == "switch" && index >= 3 ? different : base), position, axis, overlay, index) }
        let times = positions.indices.map { Double($0) * 0.25 }
        do {
            let result = try Stitcher.stitch(images, sampleSeconds: times, sourceFile: "synthetic.mov")
            let actual = try Stitcher.bitmap(result.image)
            let expectedW = axis == 0 ? viewportW + positions.last! : viewportW
            let expectedH = axis == 1 ? viewportH + positions.last! : viewportH
            let truth = base.cropping(to: CGRect(x: 0, y: 0, width: expectedW, height: expectedH))!
            let error = actual.width == expectedW && actual.height == expectedH ? inkError(actual, truth) : 1
            let correct: Bool
            if mode == "exact" {
                let extentError = abs(Double((axis == 0 ? actual.width - expectedW : actual.height - expectedH))) / Double(axis == 0 ? expectedW : expectedH)
                correct = result.isComplete && result.direction == (axis == 0 ? "横向" : "纵向") && extentError <= 0.02 && error <= (overlay == "noise" ? 0.008 : 0.003) &&
                          result.timeline.first?.canvasX == 0 && result.timeline.first?.estimatedVideoStartSeconds == 0 &&
                          result.timeline.last?.estimatedVideoStartSeconds == times.last
            } else { correct = !result.isComplete && !result.warnings.isEmpty && result.sourceFrames.count == images.count }
            let status = correct ? "PASS" : "FAIL"
            results.append(SecondRoundCase(name: name, status: status, expectedWidth: expectedW, expectedHeight: expectedH,
                                           actualWidth: actual.width, actualHeight: actual.height, inkError: error,
                                           note: "direction=\(result.direction); complete=\(result.isComplete); confidence=\(result.confidence); offsets=\(try (0..<(images.count-1)).map { i in Stitcher.bestOffset(try! Stitcher.bitmap(images[i]), try! Stitcher.bitmap(images[i+1]), axis: axis, overlapRange: 0.15...0.96).offset }); errors=\(try (0..<(images.count-1)).map { i in Stitcher.bestOffset(try! Stitcher.bitmap(images[i]), try! Stitcher.bitmap(images[i+1]), axis: axis, overlapRange: 0.15...0.96).error }); warnings=\(result.warnings.joined(separator: " | "))"))
            if ["水平正常", "纵向正常", "播放指示线", "画面跳转", "页面切换"].contains(name) || !correct {
                let safe = name.replacingOccurrences(of: " ", with: "_")
                let data = NSBitmapImageRep(cgImage: actual).representation(using: .png, properties: [:])!
                try data.write(to: output.appendingPathComponent("\(safe)-actual.png"), options: .atomic)
                if name == "水平正常" || name == "纵向正常" || name == "播放指示线" {
                    try NSBitmapImageRep(cgImage: truth).representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent("\(safe)-truth.png"), options: .atomic)
                }
            }
        } catch {
            results.append(SecondRoundCase(name: name, status: "FAIL", expectedWidth: axis == 0 ? viewportW + positions.last! : viewportW,
                                           expectedHeight: axis == 1 ? viewportH + positions.last! : viewportH, actualWidth: 0, actualHeight: 0,
                                           inkError: 1, note: error.localizedDescription))
        }
    }
    // The size guard must reject a huge canvas before allocating it.
    do {
        let image = try Stitcher.bitmap(frame(base, 0, 0))
        _ = try Stitcher.compose(Array(repeating: image, count: 1100), axis: 0, offsets: Array(repeating: 250, count: 1099))
        results.append(SecondRoundCase(name: "画布上限", status: "FAIL", expectedWidth: 0, expectedHeight: 0, actualWidth: 0, actualHeight: 0, inkError: 0, note: "未拒绝超过 5000 万像素的结果"))
    } catch {
        results.append(SecondRoundCase(name: "画布上限", status: "PASS", expectedWidth: 0, expectedHeight: 0, actualWidth: 0, actualHeight: 0, inkError: 0, note: error.localizedDescription))
    }
    // A long capture project exercises the disk-backed path without keeping decoded frames.
    let longDir = output.appendingPathComponent("disk-180-frames", isDirectory: true)
    try FileManager.default.createDirectory(at: longDir, withIntermediateDirectories: true)
    do {
        var urls: [URL] = [], records: [CaptureFrameRecord] = []
        for index in 0..<180 {
            let image = try Stitcher.bitmap(frame(base, index * 5, 0))
            let filename = String(format: "frame-%04d.png", index)
            let url = longDir.appendingPathComponent(filename)
            try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!.write(to: url, options: .atomic)
            urls.append(url)
            let seconds = Double(index) * 0.25
            records.append(CaptureFrameRecord(index: index, filename: filename, wallTime: Date(timeIntervalSince1970: 1_800_000_000 + seconds),
                                              captureSeconds: seconds, estimatedVideoSeconds: 30 + seconds, width: viewportW, height: viewportH))
        }
        let result = try Stitcher.stitchFiles(urls, records: records, region: CGRect(x: 0, y: 0, width: 1, height: 1), duration: 45)
        let actual = try Stitcher.bitmap(result.image)
        let expectedWidth = viewportW + 179 * 5
        let truth = base.cropping(to: CGRect(x: 0, y: 0, width: expectedWidth, height: viewportH))!
        let error = actual.width == expectedWidth ? inkError(actual, truth) : 1
        let good = result.isComplete && actual.width == expectedWidth && actual.height == viewportH && error < 0.003 &&
                   result.timeline.count == 180 && result.timeline.last?.estimatedVideoStartSeconds == 30 + 179 * 0.25
        results.append(SecondRoundCase(name: "磁盘180帧重分析", status: good ? "PASS" : "FAIL", expectedWidth: expectedWidth,
                                       expectedHeight: viewportH, actualWidth: actual.width, actualHeight: actual.height,
                                       inkError: error, note: "timeline=\(result.timeline.count); complete=\(result.isComplete); rawFiles=\(urls.count)"))
        try NSBitmapImageRep(cgImage: actual).representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent("disk-180-actual.png"), options: .atomic)
        // Keep the result, first/last frames, and record; remove bulky intermediate raw test frames.
        let first = try Data(contentsOf: urls.first!), last = try Data(contentsOf: urls.last!)
        try first.write(to: output.appendingPathComponent("disk-180-first.png"), options: .atomic)
        try last.write(to: output.appendingPathComponent("disk-180-last.png"), options: .atomic)
        for url in urls { try FileManager.default.removeItem(at: url) }
        try FileManager.default.removeItem(at: longDir)
    } catch {
        results.append(SecondRoundCase(name: "磁盘180帧重分析", status: "FAIL", expectedWidth: viewportW + 179 * 5,
                                       expectedHeight: viewportH, actualWidth: 0, actualHeight: 0, inkError: 1, note: error.localizedDescription))
    }
    let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(results).write(to: output.appendingPathComponent("results.json"), options: .atomic)
    for result in results { print("\(result.status) \(result.name) expected=\(result.expectedWidth)x\(result.expectedHeight) actual=\(result.actualWidth)x\(result.actualHeight) inkError=\(String(format: "%.5f", result.inkError))") }
    print("SCENARIOS total=\(results.count) pass=\(results.filter { $0.status == "PASS" }.count) fail=\(results.filter { $0.status == "FAIL" }.count)")
    if results.contains(where: { $0.status == "FAIL" }) { throw NSError(domain: "second-round", code: 1, userInfo: [NSLocalizedDescriptionKey: "场景回归失败，详见 results.json"]) }
}

func compareScoreImages(_ actualURL: URL, _ truthURL: URL) throws {
    guard let actual = Stitcher.loadCGImage(actualURL), let truth = Stitcher.loadCGImage(truthURL) else {
        throw NSError(domain: "image-compare", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法读取对比图像"])
    }
    guard actual.width == truth.width, actual.height == truth.height else {
        throw NSError(domain: "image-compare", code: 2, userInfo: [NSLocalizedDescriptionKey: "尺寸不符：\(actual.width)x\(actual.height) vs \(truth.width)x\(truth.height)"])
    }
    let aa = Stitcher.scoreInk(actual), bb = Stitcher.scoreInk(truth)
    var mismatched = 0, truthInk = 0, missingInk = 0, extraInk = 0
    for i in aa.indices {
        if abs(Int(aa[i]) - Int(bb[i])) > 75 { mismatched += 1 }
        if bb[i] > 140 {
            truthInk += 1
            if aa[i] < 100 { missingInk += 1 }
        }
        if aa[i] > 140 && bb[i] < 100 { extraInk += 1 }
    }
    let pixelError = Double(mismatched) / Double(aa.count)
    let recall = truthInk == 0 ? 0 : 1 - Double(missingInk) / Double(truthInk)
    print("COMPARE actual=\(actualURL.lastPathComponent) width=\(actual.width) height=\(actual.height) pixelError=\(pixelError) inkRecall=\(recall) missingInk=\(missingInk) extraInk=\(extraInk)")
    guard pixelError < 0.035, recall > 0.93 else {
        throw NSError(domain: "image-compare", code: 3, userInfo: [NSLocalizedDescriptionKey: "拼接内容未达到完整度门槛"])
    }
}
