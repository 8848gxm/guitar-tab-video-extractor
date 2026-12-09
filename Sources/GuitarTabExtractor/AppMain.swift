import AppKit
import SwiftUI
import UniformTypeIdentifiers
import CoreGraphics
import CoreText
import AVFoundation
import PDFKit
import ImageIO

struct StitchTimelineEntry: Codable, Identifiable {
    var id: Int { frameIndex }
    let frameIndex: Int
    let sourceFile: String
    let captureStartSeconds: Double
    let captureEndSeconds: Double
    let estimatedVideoStartSeconds: Double?
    let estimatedVideoEndSeconds: Double?
    let canvasX: Int
    let canvasY: Int
    let width: Int
    let height: Int
    let confidence: Double
}

struct StitchResult {
    let image: NSImage
    let direction: String
    let confidence: Double
    let warnings: [String]
    let sourceFrames: [NSImage]
    let sourceFrameURLs: [URL]
    let timeline: [StitchTimelineEntry]
    let timelineBasis: String
    let isComplete: Bool

    init(image: NSImage, direction: String, confidence: Double, warnings: [String], sourceFrames: [NSImage],
         sourceFrameURLs: [URL] = [], timeline: [StitchTimelineEntry] = [], timelineBasis: String = "未提供播放器时间戳", isComplete: Bool = true) {
        self.image = image; self.direction = direction; self.confidence = confidence; self.warnings = warnings
        self.sourceFrames = sourceFrames; self.sourceFrameURLs = sourceFrameURLs; self.timeline = timeline; self.timelineBasis = timelineBasis; self.isComplete = isComplete
    }
}

struct SendableImages: @unchecked Sendable { let values: [NSImage] }

struct ProgressReporter: @unchecked Sendable {
    let handler: @Sendable (Double) -> Void
    func report(_ value: Double) { handler(min(1, max(0, value))) }
}

/// Sampling the whole video at a coarser interval is not proof that all score
/// movement was captured; keep that limitation attached to the resulting project.
func localVideoCoverageWarning(duration: Double, sampleInterval: Double, decodeFailures: Int) -> String? {
    guard sampleInterval > 0.241 || duration > 86_400 || decodeFailures > 0 else { return nil }
    return String(format: "本地视频存在采样间隔过大、超过时长上限或抽帧失败（间隔 %.2f 秒，失败 %d 帧）；不能确认谱面完整，请分段处理并核对原视频。", sampleInterval, decodeFailures)
}

func writePaginatedPDF(_ cg: CGImage, to url: URL) throws {
    let pageW: CGFloat = 792, pageH: CGFloat = 612, margin: CGFloat = 24
    let tileW = Int(pageW - margin * 2), tileH = Int(pageH - margin * 2)
    // Retain context across page edges so symbols split by a tile remain readable.
    // The footer explicitly identifies the overlap to avoid repeating notes in practice.
    let overlap = 32
    func starts(_ length: Int, _ tile: Int) -> [Int] {
        var result = [0]
        while result.last! + tile < length { result.append(result.last! + tile - overlap) }
        return result
    }
    let xStarts = starts(cg.width, tileW), yStarts = starts(cg.height, tileH)
    // Render the pagination note once at 2x, avoiding an unused broken font
    // cross-reference emitted by Quartz when embedding this CJK font.
    let footerContext = CGContext(data:nil, width:tileW * 2, height:48, bitsPerComponent:8, bytesPerRow:tileW * 8, space:CGColorSpaceCreateDeviceRGB(), bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)
    guard let footerContext else { throw NSError(domain:"PDF",code:3) }
    let footerFont = CTFontCreateWithName("PingFang SC" as CFString, 16, nil)
    let footerText = NSAttributedString(string:"分页交界重复 32 像素，仅供衔接，请勿重复演奏", attributes:[NSAttributedString.Key(kCTFontAttributeName as String):footerFont])
    footerContext.textPosition = CGPoint(x:0,y:8); footerContext.setFillColor(NSColor.darkGray.cgColor)
    CTLineDraw(CTLineCreateWithAttributedString(footerText), footerContext)
    guard let footerImage = footerContext.makeImage() else { throw NSError(domain:"PDF",code:4) }
    let data = NSMutableData()
    guard let consumer = CGDataConsumer(data: data as CFMutableData) else { throw NSError(domain: "PDF", code: 1) }
    var media = CGRect(x: 0, y: 0, width: pageW, height: pageH)
    guard let ctx = CGContext(consumer: consumer, mediaBox: &media, nil) else { throw NSError(domain: "PDF", code: 2) }
    for (row, y0) in yStarts.enumerated() {
        for (column, x0) in xStarts.enumerated() {
            ctx.beginPDFPage(nil); ctx.setFillColor(NSColor.white.cgColor); ctx.fill(media)
            let width = min(tileW, cg.width - x0), height = min(tileH, cg.height - y0)
            if let slice = cg.cropping(to: CGRect(x: x0, y: y0, width: width, height: height)) {
                ctx.draw(slice, in: CGRect(x: margin, y: pageH - margin - CGFloat(height), width: CGFloat(width), height: CGFloat(height)))
            }
            if row > 0 || column > 0 {
                ctx.draw(footerImage, in:CGRect(x:margin,y:4,width:CGFloat(tileW),height:24))
            }
            ctx.endPDFPage()
        }
    }
    ctx.closePDF(); try data.write(to: url, options: .atomic)
}

enum Stitcher {
    // Searches a bounded overlap range using sampled luminance correlation. The conservative
    // confidence threshold prevents unrelated page changes from being silently joined.
    static func stitch(_ frames: [NSImage], overlapRange: ClosedRange<Double> = 0.15...0.96, sampleSeconds: [Double] = [], sourceFile: String = "", endSeconds: Double? = nil) throws -> StitchResult {
        guard !frames.isEmpty else { throw NSError(domain: "拼接", code: 1, userInfo: [NSLocalizedDescriptionKey: "没有可拼接的画面。"] ) }
        let allCG = try frames.map { try bitmap($0) }
        var cg: [CGImage] = []
        var skipped = 0
        var keptIndices: [Int] = []
        for (originalIndex, frame) in allCG.enumerated() {
            if let previous = cg.last, previous.width == frame.width, previous.height == frame.height,
               frameDifference(previous, frame) < 0.0004 { skipped += 1; continue }
            cg.append(frame); keptIndices.append(originalIndex)
        }
        if cg.count == 1 {
            let one = NSImage(cgImage: cg[0], size: NSSize(width: cg[0].width, height: cg[0].height))
            let note = skipped > 0 ? "检测到画面停留或重复，已去重保留一张；没有检测到滚动内容。" : "只有一张有效画面，已保留原图。"
            let timeline: [StitchTimelineEntry]
            if sampleSeconds.count == frames.count, let first = sampleSeconds.first {
                let end = max(first, endSeconds ?? sampleSeconds.last ?? first)
                timeline = [StitchTimelineEntry(frameIndex: 1, sourceFile: sourceFile.isEmpty ? "导入帧 #1" : "\(sourceFile)#1",
                                               captureStartSeconds: first, captureEndSeconds: end,
                                               estimatedVideoStartSeconds: first, estimatedVideoEndSeconds: end,
                                               canvasX: 0, canvasY: 0, width: cg[0].width, height: cg[0].height, confidence: 1)]
            } else { timeline = [] }
            let markerAudit = TransientMarkerAudit.inspect(cg[0])
            var singleWarnings = [note]
            if let warning = markerAudit.warning { singleWarnings.append(warning) }
            return StitchResult(image: one, direction: "静止", confidence: 1, warnings: singleWarnings, sourceFrames: frames,
                                timeline: timeline, timelineBasis: timeline.isEmpty ? "未提供播放器时间戳" : "本地视频文件解码时间戳；不依赖屏幕录制时钟", isComplete: false)
        }
        var selectedAxis: Int = 0
        var selectedScore = -1.0
        var selectedOffsets: [Int] = []
        var selectedConf: [Double] = []
        var selectedErrors: [Double] = []
        for axis in 0...1 {
            var offsets: [Int] = []
            var scores: [Double] = [], errors: [Double] = []
            for pair in 0..<(cg.count - 1) {
                let found = bestOffset(cg[pair], cg[pair + 1], axis: axis, overlapRange: overlapRange)
                offsets.append(found.offset)
                scores.append(found.confidence)
                errors.append(found.error)
            }
            let quality = scores.reduce(0, +) / Double(max(1, scores.count))
            if axis == 0 || quality > selectedScore { selectedAxis = axis; selectedScore = quality; selectedOffsets = offsets; selectedConf = scores; selectedErrors = errors }
        }
        var brightCandidate = false
        let horizontalUnsafe = selectedAxis == 0 && firstUnsafePair(offsets: selectedOffsets, confidence: selectedConf, errors: selectedErrors) != nil
        if (selectedAxis == 1 || horizontalUnsafe) && stableHorizontalStaff(cg.first!, cg.last!),
           let candidate = BrightMatcher.consistentOffsets(count: cg.count, image: { cg[$0] }) {
            selectedAxis = 0; selectedOffsets = candidate.offsets
            selectedConf = Array(repeating: candidate.confidence, count: candidate.offsets.count)
            selectedErrors = Array(repeating: 0, count: candidate.offsets.count)
            brightCandidate = true
        }
        let axisName = selectedAxis == 0 ? "横向" : "纵向"
        let motionCutoff = firstUnsafePair(offsets: selectedOffsets, confidence: brightCandidate ? Array(repeating: 1, count: selectedOffsets.count) : selectedConf, errors: brightCandidate ? Array(repeating: 0, count: selectedOffsets.count) : selectedErrors)
        // Three-frame matching independently checked the bridge. Preserve its
        // candidate across a discontinuity for inspection, never as complete.
        let candidateJump = brightCandidate && motionCutoff != nil
        let cutoff = candidateJump ? nil : motionCutoff
        // A vertical match is not sufficient when horizontal staff lines did not move.
        // Such patterns also arise in repeated vertical pages, so fail closed instead of
        // forcing a horizontal interpretation without independent evidence.
        let axisAmbiguous = selectedAxis == 1 && stableHorizontalStaff(cg.first!, cg.last!)
        let acceptedCount = axisAmbiguous ? 1 : (cutoff.map { $0 + 1 } ?? cg.count)
        var warnings: [String] = []
        if brightCandidate { warnings.append("亮色透明谱面采用多帧候选对齐；动态背景与谱面完整性尚需人工核对，结果未确认完整。") }
        if let jump = motionCutoff, candidateJump { warnings.append("第\(jump + 1)与第\(jump + 2)帧位移突变；图像仅为跨帧匹配候选，不保证小节连续，必须对照原始帧核对。") }
        if axisAmbiguous { warnings.append("谱线在画面中保持同一高度，但匹配方向为纵向；方向存在歧义，结果未确认完整，请核对原始帧。") }
        if let cutoff {
            warnings.append("第\(cutoff + 1)与第\(cutoff + 2)张有效画面不能可靠对齐（\(Int(selectedConf[cutoff] * 100))%）；已停止连续拼接。后续画面未并入结果，所有原始帧仍保留供检查。")
        }
        if skipped > 0 { warnings.append("已自动跳过 \(skipped) 张近似重复画面（可能为暂停或采样重复）。") }
        let acceptedOffsets = Array(selectedOffsets.prefix(max(0, acceptedCount - 1)))
        let stitched = try compose(Array(cg.prefix(acceptedCount)), axis: selectedAxis, offsets: acceptedOffsets)
        let markerAudit = TransientMarkerAudit.inspect(stitched)
        if let warning = markerAudit.warning { warnings.append(warning) }
        let acceptedConfidence = Array(selectedConf.prefix(max(0, acceptedCount - 1)))
        let confidence = axisAmbiguous ? 0.0 : (acceptedConfidence.isEmpty ? (cutoff == nil ? 1.0 : 0.0) : acceptedConfidence.reduce(0, +) / Double(acceptedConfidence.count))
        var timeline: [StitchTimelineEntry] = []
        if sampleSeconds.count == frames.count {
            var position = 0
            for index in 0..<acceptedCount {
                let original = keptIndices[index]
                let start = sampleSeconds[original]
                let nextIndex = index + 1 < keptIndices.count ? keptIndices[index + 1] : original
                let end = max(start, index + 1 < keptIndices.count ? sampleSeconds[nextIndex] : (endSeconds ?? start))
                timeline.append(StitchTimelineEntry(frameIndex: original + 1, sourceFile: sourceFile.isEmpty ? "导入帧 #\(original + 1)" : "\(sourceFile)#\(original + 1)",
                                                    captureStartSeconds: start, captureEndSeconds: end,
                                                    estimatedVideoStartSeconds: start, estimatedVideoEndSeconds: end,
                                                    canvasX: selectedAxis == 0 ? position : 0,
                                                    canvasY: selectedAxis == 1 ? position : 0,
                                                    width: cg[index].width, height: cg[index].height,
                                                    confidence: index == 0 ? 1 : selectedConf[index - 1]))
                if index < acceptedOffsets.count { position += acceptedOffsets[index] }
            }
        }
        return StitchResult(image: NSImage(cgImage: stitched, size: NSSize(width: stitched.width, height: stitched.height)), direction: axisName, confidence: confidence,
                            warnings: warnings, sourceFrames: frames, timeline: timeline,
                            timelineBasis: timeline.isEmpty ? "未提供播放器时间戳" : "本地视频文件解码时间戳；不依赖屏幕录制时钟", isComplete: cutoff == nil && !markerAudit.needsReview && !axisAmbiguous && !brightCandidate)
    }

    // Disk-backed path: compare adjacent files in a first pass, then composite in a second
    // pass. At most two decoded source frames are retained while working with long sessions.
    static func stitchFiles(_ urls: [URL], records: [CaptureFrameRecord], region: CGRect, duration: Double? = nil, progress: @Sendable (Double) -> Void = { _ in }) throws -> StitchResult {
        guard !urls.isEmpty else { throw NSError(domain: "拼接", code: 20, userInfo: [NSLocalizedDescriptionKey: "采集项目没有可处理的帧。"] ) }
        let recordMap = Dictionary(uniqueKeysWithValues: records.map { ($0.filename, $0) })
        var keptURLs: [URL] = []
        var keptRecords: [CaptureFrameRecord?] = []
        var horizontal: [(Int, Double, Double)] = []
        var vertical: [(Int, Double, Double)] = []
        var previous: CGImage?
        var skipped = 0
        for (fileIndex, url) in urls.enumerated() {
            progress(0.42 * Double(fileIndex) / Double(urls.count))
            guard let full = loadCGImage(url), let current = crop(full, normalizedRegion: region) else {
                throw NSError(domain: "拼接", code: 25, userInfo: [NSLocalizedDescriptionKey: "原始帧无法读取或裁剪：\(url.lastPathComponent)。已停止处理，原始素材仍保留；请检查该帧后重试。"])
            }
            if let previous, previous.width == current.width, previous.height == current.height,
               frameDifference(previous, current) < 0.0004 { skipped += 1; continue }
            if let previous {
                let h = bestOffset(previous, current, axis: 0, overlapRange: 0.15...0.96)
                let v = bestOffset(previous, current, axis: 1, overlapRange: 0.15...0.96)
                horizontal.append((h.offset, h.confidence, h.error)); vertical.append((v.offset, v.confidence, v.error))
            }
            keptURLs.append(url); keptRecords.append(recordMap[url.lastPathComponent]); previous = current
            progress(0.42 * Double(fileIndex + 1) / Double(urls.count))
        }
        guard let firstURL = keptURLs.first, let firstFull = loadCGImage(firstURL), let first = crop(firstFull, normalizedRegion: region) else {
            if let firstURL = keptURLs.first, let full = loadCGImage(firstURL), let one = crop(full, normalizedRegion: region) {
                return StitchResult(image: NSImage(cgImage: one, size: NSSize(width: one.width, height: one.height)), direction: "静止", confidence: 1,
                                    warnings: ["采集项目仅有一张有效画面；保留原始帧。"], sourceFrames: [], sourceFrameURLs: urls)
            }
            throw NSError(domain: "拼接", code: 21, userInfo: [NSLocalizedDescriptionKey: "采集项目内没有可解码的 PNG 帧。"] )
        }
        if keptURLs.count < 2 {
            let onlyRecord = keptRecords.first ?? nil
            let end = max(onlyRecord?.captureSeconds ?? 0, duration ?? onlyRecord?.captureSeconds ?? 0)
            let oneTimeline: [StitchTimelineEntry] = onlyRecord.map { record in
                [StitchTimelineEntry(frameIndex: record.index, sourceFile: record.filename, captureStartSeconds: record.captureSeconds,
                                     captureEndSeconds: end, estimatedVideoStartSeconds: record.estimatedVideoSeconds,
                                     estimatedVideoEndSeconds: record.estimatedVideoSeconds.map { $0 + max(0, end - record.captureSeconds) },
                                     canvasX: 0, canvasY: 0, width: first.width, height: first.height, confidence: 1)]
            } ?? []
            let basis = records.first?.estimatedVideoSeconds == nil ? "仅采集相对时间，播放器时间未经校准" : "起始时间 + 有效采集时长估算"
            let markerAudit = TransientMarkerAudit.inspect(first)
            var singleWarnings = ["采集画面停留或重复；去重后仅剩一张有效帧。"]
            if let warning = markerAudit.warning { singleWarnings.append(warning) }
            return StitchResult(image: NSImage(cgImage: first, size: NSSize(width: first.width, height: first.height)), direction: "静止", confidence: 1,
                                warnings: singleWarnings, sourceFrames: [], sourceFrameURLs: urls,
                                timeline: oneTimeline, timelineBasis: basis, isComplete: false)
        }
        let hConfidence = horizontal.map(\.1).reduce(0, +) / Double(horizontal.count)
        let vConfidence = vertical.map(\.1).reduce(0, +) / Double(vertical.count)
        var axis = hConfidence >= vConfidence ? 0 : 1
        var selected = axis == 0 ? horizontal : vertical
        var brightCandidate = false
        let horizontalUnsafe = axis == 0 && firstUnsafePair(offsets: selected.map(\.0), confidence: selected.map(\.1), errors: selected.map(\.2)) != nil
        if (axis == 1 || horizontalUnsafe) && previous.map({ stableHorizontalStaff(first, $0) }) == true,
           let candidate = BrightMatcher.consistentOffsets(count: keptURLs.count, image: { index in
               guard let full = loadCGImage(keptURLs[index]) else { return nil }
               return crop(full, normalizedRegion: region)
           }) {
            axis = 0; brightCandidate = true
            selected = candidate.offsets.map { ($0, candidate.confidence, 0.0) }
        }
        let axisAmbiguous = axis == 1 && previous.map { stableHorizontalStaff(first, $0) } == true
        let motionCutoff = firstUnsafePair(offsets: selected.map(\.0), confidence: brightCandidate ? Array(repeating: 1, count: selected.count) : selected.map(\.1), errors: brightCandidate ? Array(repeating: 0, count: selected.count) : selected.map(\.2))
        let candidateJump = brightCandidate && motionCutoff != nil
        let cutoff = candidateJump ? nil : motionCutoff
        let acceptedCount = axisAmbiguous ? 1 : (cutoff.map { $0 + 1 } ?? keptURLs.count)
        let activeURLs = Array(keptURLs.prefix(acceptedCount))
        let activeRecords = Array(keptRecords.prefix(acceptedCount))
        let activeSelected = Array(selected.prefix(max(0, acceptedCount - 1)))
        let offsets = activeSelected.map(\.0)
        let confidence = axisAmbiguous ? 0.0 : (activeSelected.isEmpty ? (cutoff == nil ? 1.0 : 0.0) : activeSelected.map(\.1).reduce(0, +) / Double(activeSelected.count))
        let widths = try activeURLs.enumerated().map { index, url -> (Int, Int) in
            guard let image = loadCGImage(url), let part = crop(image, normalizedRegion: region) else { throw NSError(domain: "图像", code: 22) }
            progress(0.42 + 0.12 * Double(index + 1) / Double(activeURLs.count))
            return (part.width, part.height)
        }
        var total = axis == 0 ? widths[0].0 : widths[0].1
        for offset in offsets { total += offset }
        let cross = axis == 0 ? widths.map(\.1).max()! : widths.map(\.0).max()!
        let outputWidth = axis == 0 ? total : cross, outputHeight = axis == 0 ? cross : total
        guard outputWidth > 0, outputHeight > 0, outputWidth <= 50_000_000 / outputHeight else {
            throw NSError(domain: "图像", code: 23, userInfo: [NSLocalizedDescriptionKey: "拼接画布超过 5000 万像素保护上限。请重新框选更窄的谱面区域或分段采集。"] )
        }
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: outputWidth, pixelsHigh: outputHeight, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let graphics = NSGraphicsContext(bitmapImageRep: rep)!
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = graphics
        NSColor.white.setFill(); NSRect(x: 0, y: 0, width: outputWidth, height: outputHeight).fill()
        var position = 0
        var placements: [(Int, Int, Int, Int)] = []
        for (index, url) in activeURLs.enumerated() {
            guard let full = loadCGImage(url), let image = crop(full, normalizedRegion: region) else { continue }
            let x = axis == 0 ? position : 0
            let y = axis == 0 ? 0 : outputHeight - position - image.height
            NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height)).draw(in: NSRect(x: x, y: y, width: image.width, height: image.height), from: .zero, operation: .copy, fraction: 1)
            placements.append((x, axis == 0 ? 0 : position, image.width, image.height))
            if index < offsets.count { position += offsets[index] }
            progress(0.54 + 0.46 * Double(index + 1) / Double(activeURLs.count))
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let drawn = rep.cgImage else { throw NSError(domain: "图像", code: 24) }
        let output = cleanTransientColors(drawn, frameCount: activeURLs.count, axis: axis, offsets: offsets) { index in
            guard let full = loadCGImage(activeURLs[index]) else { return nil }
            return crop(full, normalizedRegion: region)
        }
        let manifestRecords = activeRecords.compactMap { $0 }
        var timeline: [StitchTimelineEntry] = []
        for (index, placement) in placements.enumerated() where index < manifestRecords.count {
            let current = manifestRecords[index]
            let next = index + 1 < manifestRecords.count ? manifestRecords[index + 1].captureSeconds : (cutoff.flatMap { keptRecords[$0 + 1]?.captureSeconds } ?? duration ?? current.captureSeconds)
            let end = max(current.captureSeconds, next)
            let nextVideo = current.estimatedVideoSeconds.map { $0 + (end - current.captureSeconds) }
            timeline.append(StitchTimelineEntry(frameIndex: current.index, sourceFile: current.filename,
                                               captureStartSeconds: current.captureSeconds, captureEndSeconds: end,
                                               estimatedVideoStartSeconds: current.estimatedVideoSeconds, estimatedVideoEndSeconds: nextVideo,
                                               canvasX: placement.0, canvasY: placement.1, width: placement.2, height: placement.3,
                                               confidence: index == 0 ? 1 : activeSelected[min(index - 1, activeSelected.count - 1)].1))
        }
        var warnings: [String] = []
        if brightCandidate { warnings.append("亮色透明谱面采用多帧候选对齐；动态背景与谱面完整性尚需人工核对，结果未确认完整。") }
        if let jump = motionCutoff, candidateJump { warnings.append("第\(jump + 1)与第\(jump + 2)帧位移突变；图像仅为跨帧匹配候选，不保证小节连续，必须对照原始帧核对。") }
        if axisAmbiguous { warnings.append("谱线在画面中保持同一高度，但匹配方向为纵向；方向存在歧义，结果未确认完整，请核对原始帧。") }
        if let cutoff { warnings.append("采集帧 \(cutoff + 1) 与 \(cutoff + 2) 不能可靠对齐（\(Int(selected[cutoff].1 * 100))%）；已停止当前连续片段。后续原始帧仍在采集目录。") }
        if skipped > 0 { warnings.append("采集过程中跳过 \(skipped) 张近似重复画面。") }
        let markerAudit = TransientMarkerAudit.inspect(output)
        if let warning = markerAudit.warning { warnings.append(warning) }
        let basis = records.first?.estimatedVideoSeconds == nil ? "仅采集相对时间，播放器时间未经校准" : "播放器时间为起始时间 + 有效采集时间的估算值；要求 1× 连续播放并同步暂停采集"
        return StitchResult(image: NSImage(cgImage: output, size: NSSize(width: output.width, height: output.height)), direction: axis == 0 ? "横向" : "纵向",
                            confidence: confidence, warnings: warnings, sourceFrames: [], sourceFrameURLs: urls,
                            timeline: timeline, timelineBasis: basis, isComplete: cutoff == nil && !markerAudit.needsReview && !axisAmbiguous && !brightCandidate)
    }

    // Stop on weak overlap or a sudden large jump relative to established movement.
    static func firstUnsafePair(offsets: [Int], confidence: [Double], errors: [Double]) -> Int? {
        var recent: [Int] = []
        for i in offsets.indices {
            if confidence[i] < 0.90 || errors[i] > 0.019 { return i }
            let shift = offsets[i]
            if shift > 0, !recent.isEmpty {
                let sorted = recent.sorted(), median = sorted[sorted.count / 2]
                if shift > max(median * 3, median + 100) { return i }
            }
            if shift > 0 { recent.append(shift); if recent.count > 5 { recent.removeFirst() } }
        }
        return nil
    }

    static func loadCGImage(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary)
    }

    static func crop(_ image: CGImage, normalizedRegion: CGRect) -> CGImage? {
        let r = normalizedRegion.standardized.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard r.width > 0.005, r.height > 0.005 else { return image }
        // RegionSelectionView reports coordinates from the displayed image's top edge.
        // CGImage.cropping(to:) also uses image rows from the top edge.
        let pixelRect = CGRect(x: r.minX * CGFloat(image.width), y: r.minY * CGFloat(image.height),
                               width: r.width * CGFloat(image.width), height: r.height * CGFloat(image.height)).integral
        return image.cropping(to: pixelRect.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height)))
    }

    static func bitmap(_ image: NSImage) throws -> CGImage {
        var rect = CGRect(origin: .zero, size: image.size)
        guard let cg = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else {
            throw NSError(domain: "图像", code: 2, userInfo: [NSLocalizedDescriptionKey: "无法读取图像数据。"])
        }
        return cg
    }

    // Match translated score content, not the white background or a coloured playhead.
    // Compact edge profiles find candidate shifts; a two-dimensional ink comparison verifies them.
    static func bestOffset(_ a: CGImage, _ b: CGImage, axis: Int, overlapRange: ClosedRange<Double>) -> (offset: Int, confidence: Double, error: Double) {
        guard a.width == b.width, a.height == b.height else { return (0, 0, 1) }
        let w = a.width, h = a.height, length = axis == 0 ? w : h
        let lo = 0 // Include sub-4% movement and static H.264 frames.
        let hi = min(length - 1, Int(Double(length) * (1 - overlapRange.lowerBound)))
        guard lo <= hi else { return (0, 0, 1) }
        let (inkA, maskA) = scoreInkAndMask(a), (inkB, maskB) = scoreInkAndMask(b)
        let bands = 12
        let cross = axis == 0 ? h : w
        let crossStep = max(1, cross / 180)
        func profile(_ ink: [UInt8]) -> [Float] {
            var values = [Float](repeating: 0, count: length * bands)
            for along in 2..<length {
                for other in stride(from: 0, to: cross, by: crossStep) {
                    let band = min(bands - 1, other * bands / cross)
                    let index = axis == 0 ? other * w + along : along * w + other
                    let prior = axis == 0 ? index - 2 : index - 2 * w
                    let edge = abs(Int(ink[index]) - Int(ink[prior]))
                    // Edges make digits and barlines count, while darkness preserves note shapes.
                    values[along * bands + band] += Float(edge * 3 + Int(ink[index]))
                }
            }
            return values
        }
        let pa = profile(inkA), pb = profile(inkB)
        var candidates: [(Int, Double)] = []
        for shift in lo...hi {
            let overlap = length - shift
            var difference = 0.0, support = 0.0
            for position in 2..<overlap {
                let ia = (position + shift) * bands, ib = position * bands
                for band in 0..<bands {
                    let av = Double(pa[ia + band]), bv = Double(pb[ib + band])
                    difference += abs(av - bv)
                    support += av + bv
                }
            }
            // A blank overlap cannot establish correspondence, even if its error is zero.
            let normalized = support > Double(overlap * bands) * 25 ? difference / support : 1.0
            candidates.append((shift, normalized))
        }
        candidates.sort { $0.1 < $1.1 }
        var shortlisted: [Int] = []
        for item in candidates where shortlisted.count < 8 {
            if shortlisted.allSatisfy({ abs($0 - item.0) > 4 }) { shortlisted.append(item.0) }
        }
        var bestShift = lo, bestError = 1.0, bestSupport = 0.0
        var verified: [(Int, Double)] = []
        for shift in shortlisted {
            let overlap = length - shift
            let stepX = max(1, w / 240), stepY = max(1, h / 135)
            var difference = 0.0, support = 0.0, n = 0
            for y in stride(from: 0, to: axis == 0 ? h : overlap, by: stepY) {
                for x in stride(from: 0, to: axis == 0 ? overlap : w, by: stepX) {
                    let aIndex = (y + (axis == 1 ? shift : 0)) * w + x + (axis == 0 ? shift : 0)
                    let bIndex = y * w + x
                    if maskA[aIndex] != 0 || maskB[bIndex] != 0 { continue }
                    let av = Double(inkA[aIndex])
                    let bv = Double(inkB[bIndex])
                    difference += abs(av - bv)
                    support += av + bv
                    n += 1
                }
            }
            let error = support > Double(n) * 3 ? difference / support : 1.0
            verified.append((shift, error))
            if error < bestError { bestError = error; bestShift = shift; bestSupport = support / Double(max(1, n)) }
        }
        // Require substantial agreeing content. Tiny variations on a blank score are ambiguous.
        let ambiguous = bestShift != 0 && verified.contains { candidate in
            abs(candidate.0 - bestShift) >= 10 && Double(length - candidate.0) >= Double(length) * 0.40 &&
            candidate.1 <= bestError + 0.004 && candidate.1 <= max(0.01, bestError * 1.25)
        }
        let confidence = bestSupport > 4 && !ambiguous ? max(0, min(1, 1 - bestError * 2.5)) : 0
        return (bestShift, confidence, bestError)
    }

    static func scoreInk(_ cg: CGImage) -> [UInt8] { scoreInkAndMask(cg).0 }

    static func scoreInkAndMask(_ cg: CGImage) -> ([UInt8], [UInt8]) {
        let w = cg.width, h = cg.height, bpr = w * 4
        var bytes = [UInt8](repeating: 255, count: bpr * h)
        bytes.withUnsafeMutableBytes { raw in
            if let context = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                       bytesPerRow: bpr, space: CGColorSpaceCreateDeviceRGB(),
                                       bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                context.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
        }
        var out = [UInt8](repeating: 0, count: w * h)
        var mask = [UInt8](repeating: 0, count: w * h)
        // Dark footage with bright notation needs the opposite polarity. Estimate
        // the background from a sparse luminance sample rather than counting a
        // dark background as ink; keep colour overlays masked as before.
        let sampleStep = max(1, (w * h) / 4096)
        var luminanceSum = 0, samples = 0
        for i in stride(from: 0, to: w * h, by: sampleStep) {
            let p = i * 4
            luminanceSum += (Int(bytes[p]) * 77 + Int(bytes[p + 1]) * 150 + Int(bytes[p + 2]) * 29) >> 8
            samples += 1
        }
        let darkBackground = luminanceSum / max(1, samples) < 120
        for i in 0..<(w * h) {
            let p = i * 4
            let r = Int(bytes[p]), g = Int(bytes[p + 1]), b = Int(bytes[p + 2])
            // Playback markers can cover real ink; ignore the tinted observation
            // when comparing positions, but never invent the covered content.
            let redMarker = r > g + 45 && r > b + 45
            let yellowMarker = r >= 135 && g >= 135 && min(r, g) > b + 35 && abs(r - g) < 65
            if redMarker || yellowMarker { mask[i] = 1; continue }
            let ink = darkBackground ? max(0, min(r, min(g, b)) - 105) : 255 - max(r, max(g, b))
            out[i] = ink < 22 ? 0 : UInt8(ink)
        }
        return (out, mask)
    }

    static func gray(_ cg: CGImage) -> [UInt8] {
        let w = cg.width, h = cg.height, bpr = w * 4
        var bytes = [UInt8](repeating: 255, count: bpr * h)
        bytes.withUnsafeMutableBytes { raw in
            if let context = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                       bytesPerRow: bpr, space: CGColorSpaceCreateDeviceRGB(),
                                       bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                context.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
        }
        var out = [UInt8](repeating: 255, count: w * h)
        for i in 0..<(w * h) {
            let p = i * 4
            out[i] = UInt8((UInt16(bytes[p]) * 77 + UInt16(bytes[p + 1]) * 150 + UInt16(bytes[p + 2]) * 29) >> 8)
        }
        return out
    }

    /// Returns true only for multiple strong horizontal lines staying at the same y.
    /// This is an ambiguity warning, not proof of either scroll direction.
    static func stableHorizontalStaff(_ a: CGImage, _ b: CGImage) -> Bool {
        guard a.width == b.width, a.height == b.height, a.width >= 32, a.height >= 20 else { return false }
        let ga = gray(a), gb = gray(b), w = a.width, h = a.height
        let step = max(1, w / 300)
        func rowMeans(_ values: [UInt8]) -> [Double] {
            (0..<h).map { y in
                var total = 0, count = 0
                for x in stride(from: 0, to: w, by: step) { total += Int(values[y * w + x]); count += 1 }
                return Double(total) / Double(max(1, count))
            }
        }
        let ra = rowMeans(ga), rb = rowMeans(gb)
        // The cue was established for bright notation on a dark background.
        // Light multi-row pages can repeat staff lines at the same y during a
        // valid vertical scroll, so do not apply this heuristic to them.
        guard ra.reduce(0, +) / Double(h) < 120, rb.reduce(0, +) / Double(h) < 120 else { return false }
        var peaks = 0, last = -10
        for y in 3..<(h - 3) {
            let fa = ra[y] - (ra[y-3] + ra[y+3]) / 2
            let fb = rb[y] - (rb[y-3] + rb[y+3]) / 2
            if abs(fa) > 25 && abs(fb) > 25 && fa * fb > 0 && y - last >= 4 {
                peaks += 1; last = y
            }
        }
        return peaks >= 4
    }

    static func frameDifference(_ a: CGImage, _ b: CGImage) -> Double {
        let ga = gray(a), gb = gray(b)
        let width = min(a.width, b.width), height = min(a.height, b.height)
        let stepX = max(1, width / 64), stepY = max(1, height / 48)
        var sum = 0.0, count = 0
        for y in stride(from: 0, to: height, by: stepY) {
            for x in stride(from: 0, to: width, by: stepX) {
                let indexA = y * a.width + x, indexB = y * b.width + x
                sum += abs(Double(ga[indexA]) - Double(gb[indexB])) / 255; count += 1
            }
        }
        return count == 0 ? 1 : sum / Double(count)
    }

    static func compose(_ frames: [CGImage], axis: Int, offsets: [Int]) throws -> CGImage {
        let maxCross = axis == 0 ? frames.map(\.height).max()! : frames.map(\.width).max()!
        var total = axis == 0 ? frames[0].width : frames[0].height
        for offset in offsets { total += offset }
        let width = axis == 0 ? total : maxCross, height = axis == 0 ? maxCross : total
        guard width * height <= 50_000_000 else { throw NSError(domain: "图像", code: 3, userInfo: [NSLocalizedDescriptionKey: "拼接结果过大，已停止以保护内存。请缩小谱面区域或分段采集。"] ) }
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let context = NSGraphicsContext(bitmapImageRep: rep)!
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
        NSColor.white.setFill(); NSRect(x: 0, y: 0, width: width, height: height).fill()
        var pos = 0
        for (idx, cg) in frames.enumerated() {
            let x = axis == 0 ? pos : 0
            let y = axis == 1 ? height - pos - cg.height : 0
            NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)).draw(in: NSRect(x: x, y: y, width: cg.width, height: cg.height), from: .zero, operation: .copy, fraction: 1)
            if idx < offsets.count { pos += offsets[idx] }
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let out = rep.cgImage else { throw NSError(domain: "图像", code: 4, userInfo: [NSLocalizedDescriptionKey: "生成拼接图失败。"] ) }
        return cleanTransientColors(out, frameCount: frames.count, axis: axis, offsets: offsets) { frames[$0] }
    }

    // Choose the least colour-tinted observation in overlap. Moving red playheads and yellow
    // highlights disappear where another frame shows the same underlying score in grayscale.
    // Original pixels remain in source frames for manual comparison.
    static func cleanTransientColors(_ output: CGImage, frameCount: Int, axis: Int, offsets: [Int], frame: (Int) -> CGImage?) -> CGImage {
        // Use the existing canvas safety limit; silently skipping fusion above 15 MP
        // left recoverable playback lines inside otherwise valid large scores.
        guard output.height > 0, output.width <= 50_000_000 / output.height, frameCount > 1 else { return output }
        func rgba(_ image: CGImage) -> [UInt8] {
            let w = image.width, h = image.height
            var bytes = [UInt8](repeating: 255, count: w * h * 4)
            bytes.withUnsafeMutableBytes { raw in
                if let context = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                           bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                           bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                    context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
                }
            }
            return bytes
        }
        var result = rgba(output)
        var position = 0
        for index in 0..<frameCount {
            guard let image = frame(index) else { continue }
            let source = rgba(image)
            let startX = axis == 0 ? position : 0
            let startY = axis == 1 ? position : 0
            guard startX + image.width <= output.width, startY + image.height <= output.height else { continue }
            for y in 0..<image.height {
                for x in 0..<image.width {
                    let destination = ((startY + y) * output.width + startX + x) * 4
                    let original = (y * image.width + x) * 4
                    let dr = Int(result[destination]), dg = Int(result[destination + 1]), db = Int(result[destination + 2])
                    let sr = Int(source[original]), sg = Int(source[original + 1]), sb = Int(source[original + 2])
                    let currentTint = max(dr, max(dg, db)) - min(dr, min(dg, db))
                    let sourceTint = max(sr, max(sg, sb)) - min(sr, min(sg, sb))
                    if currentTint > 25 && sourceTint + 12 < currentTint {
                        result[destination] = source[original]
                        result[destination + 1] = source[original + 1]
                        result[destination + 2] = source[original + 2]
                        result[destination + 3] = source[original + 3]
                    }
                }
            }
            if index < offsets.count { position += offsets[index] }
        }
        let data = Data(result)
        guard let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(width: output.width, height: output.height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: output.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return output }
        return image
    }

    static func crop(_ image: NSImage, rect: CGRect) throws -> NSImage {
        let cg = try bitmap(image)
        let scaleX = CGFloat(cg.width) / image.size.width, scaleY = CGFloat(cg.height) / image.size.height
        let pixelRect = CGRect(x: rect.minX * scaleX, y: (image.size.height - rect.maxY) * scaleY, width: rect.width * scaleX, height: rect.height * scaleY).integral
        guard let cropped = cg.cropping(to: pixelRect.intersection(CGRect(x: 0, y: 0, width: cg.width, height: cg.height))) else { return image }
        return NSImage(cgImage: cropped, size: NSSize(width: cropped.width, height: cropped.height))
    }
}

@MainActor final class AppModel: ObservableObject {
    @Published var title = ""
    @Published var status = "选择包含采集画面的文件夹，或导入图像帧。"
    @Published var frames: [NSImage] = []
    @Published var result: StitchResult?
    @Published var recoveryProject: RecoveryProject?
    @Published var recoveryDirectory: URL?
    @Published var isBusy = false
    @Published var processingProgress = 0.0
    @Published var cropText = ""
    @Published var videoURL = ""
    @Published var includePDF = false
    @Published var isSamplingVideo = false
    private var samplingTask: Task<Void, Never>?
    @Published var videoFrameURLs: [URL] = []
    var videoFrameRecords: [CaptureFrameRecord] = []
    var videoFrameTimes: [Double] = []
    var videoDurationSeconds: Double?
    var videoCoverageWarning: String?
    @Published var captureSourceApplication = ""
    @Published var captureSourceWindow = ""

    func importFrames() {
        let panel = NSOpenPanel(); panel.title = "选择采集画面"; panel.canChooseFiles = true; panel.canChooseDirectories = true; panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.png, .jpeg, .tiff, .bmp]
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls.flatMap { url -> [URL] in
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                return (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil).filter { ["png","jpg","jpeg","tif","tiff"].contains($0.pathExtension.lowercased()) }.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) ?? []
            }
            return [url]
        }
        frames = urls.compactMap(NSImage.init(contentsOf:)); videoFrameTimes = []; videoFrameURLs = []; videoFrameRecords = []; videoDurationSeconds = nil; videoURL = ""; captureSourceApplication = ""; captureSourceWindow = ""; result = nil
        let missing = urls.count - frames.count
        videoCoverageWarning = missing > 0 ? "有 \(missing) 张导入画面无法读取；不能确认谱面完整，请检查原始文件。" : nil
        status = videoCoverageWarning ?? "已载入 \(frames.count) 张画面。可先预览首帧并填写裁剪坐标 x,y,宽,高；留空则使用整张画面。"
    }

    func extractVideoFrames() {
        let panel = NSOpenPanel(); panel.title = "选择本地视频"; panel.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let root = FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask).first!
            .appendingPathComponent("吉他谱视频提取器/本地视频抽帧",isDirectory:true)
        let directory = root.appendingPathComponent(UUID().uuidString,isDirectory:true)
        sampleLocalVideo(url, directory:directory, resume:false)
    }

    func resumeLocalVideoFrames() {
        let panel = NSOpenPanel(); panel.title = "选择要继续抽帧的本地视频项目"; panel.canChooseFiles = false; panel.canChooseDirectories = true
        panel.directoryURL = FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask).first?
            .appendingPathComponent("吉他谱视频提取器/本地视频抽帧",isDirectory:true)
        guard panel.runModal() == .OK, let directory = panel.url else { return }
        do {
            let state = try JSONDecoder().decode(DiskVideoSampler.Checkpoint.self,from:Data(contentsOf:directory.appendingPathComponent("video-checkpoint.json")))
            guard let source = URL(string:state.sourceURL), source.isFileURL else { throw NSError(domain:"本地视频",code:9) }
            sampleLocalVideo(source,directory:directory,resume:true)
        } catch { status = "无法读取抽帧恢复记录：\(error.localizedDescription)" }
    }

    private func sampleLocalVideo(_ url: URL, directory: URL, resume: Bool) {
        videoURL = url.absoluteString; isBusy = true; isSamplingVideo = true; videoCoverageWarning = nil; result = nil; processingProgress = 0
        frames = []; videoFrameURLs = []; videoFrameRecords = []; videoFrameTimes = []
        captureSourceApplication = "本地视频"; captureSourceWindow = url.lastPathComponent
        status = "正在逐帧保存本地视频，源分辨率不缩小；素材保留在 \(directory.path)。"
        let reporter = ProgressReporter { value in Task { @MainActor in self.processingProgress = value } }
        samplingTask = Task.detached {
            do {
                let sampled = try await DiskVideoSampler.extract(source:url,directory:directory,resume:resume) { progress, count in
                    if count % 25 == 0 { reporter.report(progress) }
                }
                let urls = sampled.records.map { directory.appendingPathComponent($0.filename) }
                let preview = SendableImages(values: urls.prefix(2).compactMap(NSImage.init(contentsOf:)))
                guard preview.values.count == 2 else { throw NSError(domain:"视频",code:2,userInfo:[NSLocalizedDescriptionKey:"视频可读取的画面不足两张，原始抽帧已保留。"]) }
                await MainActor.run {
                    self.frames = preview.values; self.videoFrameURLs = urls; self.videoFrameRecords = sampled.records
                    self.videoFrameTimes = sampled.records.map(\.captureSeconds); self.videoDurationSeconds = sampled.duration
                    self.videoCoverageWarning = sampled.warning; self.isBusy = false; self.isSamplingVideo = false; self.samplingTask = nil; self.processingProgress = 1
                    self.status = (sampled.warning ?? "本地视频已按约 0.24 秒采样并保存 \(urls.count) 帧；尾部与谱面完整性仍需核对。") + " 项目：\(directory.path)"
                }
            } catch { await MainActor.run { self.isBusy = false; self.isSamplingVideo = false; self.samplingTask = nil; self.status = "抽帧已停止：\(error.localizedDescription)。已保存的素材位于 \(directory.path)，可尝试继续抽帧。" } }
        }
    }

    func cancelLocalVideoFrames() { samplingTask?.cancel(); status = "正在停止抽帧，已保存的画面会保留。" }

    func stitch() {
        guard frames.count >= 2 else { status = "请先载入至少两张画面。"; return }
        isBusy = true
        let sourceFrames = frames
        let diskURLs = videoFrameURLs
        let diskRecords = videoFrameRecords
        let cropCoordinates = cropText
        let sourceTimes = videoFrameTimes
        let videoDurationSeconds = self.videoDurationSeconds
        let coverageWarning = videoCoverageWarning
        let sourceName = URL(string: videoURL)?.lastPathComponent ?? ""
        Task.detached {
            do {
                let stitched: StitchResult
                if !diskURLs.isEmpty {
                    var region = CGRect(x:0,y:0,width:1,height:1)
                    if !cropCoordinates.isEmpty {
                        let n = cropCoordinates.split(separator:",").compactMap { Double($0.trimmingCharacters(in:.whitespaces)) }
                        guard n.count == 4, n[2] > 0, n[3] > 0, let first = sourceFrames.first else { throw NSError(domain:"裁剪",code:1,userInfo:[NSLocalizedDescriptionKey:"请输入有效的 x,y,宽,高。"] ) }
                        let w=first.size.width,h=first.size.height
                        guard n[0] >= 0, n[1] >= 0, n[0] + n[2] <= w, n[1] + n[3] <= h else { throw NSError(domain:"裁剪",code:2,userInfo:[NSLocalizedDescriptionKey:"裁剪区域超出原始画面；请重新填写。"] ) }
                        guard n[2]/w > 0.005, n[3]/h > 0.005 else { throw NSError(domain:"裁剪",code:3,userInfo:[NSLocalizedDescriptionKey:"裁剪区域过小，无法安全处理。"] ) }
                        region = CGRect(x:n[0]/w,y:(h-n[1]-n[3])/h,width:n[2]/w,height:n[3]/h)
                    }
                    let raw = try Stitcher.stitchFiles(diskURLs,records:diskRecords,region:region,duration:videoDurationSeconds)
                    stitched = StitchResult(image:raw.image,direction:raw.direction,confidence:raw.confidence,warnings:raw.warnings,
                                            sourceFrames:[],sourceFrameURLs:diskURLs,timeline:raw.timeline,
                                            timelineBasis:"本地视频文件解码时间戳；谱面完整性需另行核对",isComplete:raw.isComplete)
                } else {
                    var input = sourceFrames
                    if !cropCoordinates.isEmpty {
                        let n = cropCoordinates.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                        guard n.count == 4, n[2] > 0, n[3] > 0 else { throw NSError(domain:"裁剪",code:1,userInfo:[NSLocalizedDescriptionKey:"请输入有效的 x,y,宽,高。"] ) }
                        guard input.allSatisfy({ n[0] >= 0 && n[1] >= 0 && n[0] + n[2] <= $0.size.width && n[1] + n[3] <= $0.size.height }) else { throw NSError(domain:"裁剪",code:2,userInfo:[NSLocalizedDescriptionKey:"裁剪区域超出原始画面；请重新填写。"] ) }
                        input = try input.map { try Stitcher.crop($0, rect: CGRect(x:n[0],y:n[1],width:n[2],height:n[3])) }
                    }
                    stitched = try Stitcher.stitch(input, sampleSeconds: sourceTimes, sourceFile: sourceName, endSeconds: videoDurationSeconds)
                }
                let output: StitchResult
                if let coverageWarning {
                    output = StitchResult(image: stitched.image, direction: stitched.direction, confidence: stitched.confidence,
                                          warnings: stitched.warnings + [coverageWarning], sourceFrames: stitched.sourceFrames,
                                          sourceFrameURLs: stitched.sourceFrameURLs, timeline: stitched.timeline,
                                          timelineBasis: stitched.timelineBasis, isComplete: false)
                } else { output = stitched }
                await MainActor.run {
                    self.result = output; self.isBusy = false
                    let state = output.isComplete ? "已完成" : "在不可靠边界停止，结果仅含已确认片段"
                    self.status = "\(state)：检测为\(output.direction)滚动，平均匹配置信度 \(Int(output.confidence * 100))%。\(output.warnings.count) 项待检查。"
                }
            } catch { await MainActor.run { self.isBusy = false; self.status = "拼接失败：\(error.localizedDescription)" } }
        }
    }

    func chooseRecoveryProject() {
        let panel=NSOpenPanel();panel.title="选择采集项目文件夹或 manifest.json";panel.canChooseFiles=true;panel.canChooseDirectories=true
        guard panel.runModal() == .OK,let selected=panel.url else { return }
        let source=selected.hasDirectoryPath ? selected : selected.deletingLastPathComponent()
        let decoder=JSONDecoder();decoder.dateDecodingStrategy = .iso8601
        do {
            let manifest=try decoder.decode(CaptureManifest.self,from:Data(contentsOf:source.appendingPathComponent("manifest.json")))
            guard let crop=manifest.cropRegion,crop.count==4 else { status="采集项目没有保存谱面选区，请先在窗口预览中框选。";return }
            let rect=CGRect(x:crop[0],y:crop[1],width:crop[2],height:crop[3])
            let root=FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask).first!.appendingPathComponent("吉他谱视频提取器/分段恢复",isDirectory:true)
            let output=root.appendingPathComponent(UUID().uuidString,isDirectory:true);isBusy=true;processingProgress=0;status="正在分段分析；不确定边界保持独立，原始帧不变。"
            let reporter=ProgressReporter { v in Task { @MainActor in self.processingProgress=v } }
            Task.detached {
                do { let project=try LongSequenceRecovery.recover(source:source,manifest:manifest,region:rect,output:output) { reporter.report($0) }
                    await MainActor.run { self.recoveryDirectory=output;self.recoveryProject=project;self.isBusy=false;self.processingProgress=1;self.status="已保存 \(project.segments.count) 个独立片段；连接与完整性待检查。项目：\(output.path)" }
                } catch { await MainActor.run { self.isBusy=false;self.status="分段恢复中断：\(error.localizedDescription)。已保存内容位于 \(output.path)。" } }
            }
        } catch { status="无法读取采集项目：\(error.localizedDescription)" }
    }
    func openRecoveryProject() {
        let panel=NSOpenPanel();panel.title="选择分段项目文件夹或 recovery.json";panel.canChooseFiles=true;panel.canChooseDirectories=true
        panel.directoryURL=FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask).first?.appendingPathComponent("吉他谱视频提取器/分段恢复",isDirectory:true)
        guard panel.runModal() == .OK,let selected=panel.url else { return }
        let directory=selected.hasDirectoryPath ? selected : selected.deletingLastPathComponent()
        do { let project=try LongSequenceRecovery.load(directory);recoveryDirectory=directory;recoveryProject=project;status="已打开 \(project.segments.count) 个片段；请逐个核对连接。" }
        catch { status="无法打开分段恢复项目：\(error.localizedDescription)" }
    }

    func stitchCaptureProject(directory: URL, region: CGRect) {
        let manifestURL = directory.appendingPathComponent("manifest.json")
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: manifestURL), let manifest = try? decoder.decode(CaptureManifest.self, from: data) else {
            status = "采集项目记录无法读取；请先停止并保存采集，再选择该目录。"; return
        }
        captureSourceApplication = manifest.sourceApplication
        captureSourceWindow = manifest.sourceWindow
        if manifest.sourceApplication == "本地视频" { videoURL = manifest.sourceWindow }
        let urls = manifest.frames.map { directory.appendingPathComponent($0.filename) }.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard urls.count == manifest.frames.count else {
            status = "采集记录缺少 \(manifest.frames.count - urls.count) 张原始帧；已停止处理，请检查原始项目。"; return
        }
        guard !urls.isEmpty else { status = "采集项目中没有可处理的 PNG 帧。"; return }
        isBusy = true; processingProgress = 0; status = "正在从磁盘逐帧分析 \(urls.count) 张采集图像…"
        let records = manifest.frames
        let progress = ProgressReporter { value in Task { @MainActor in self.processingProgress = value } }
        Task.detached {
            do {
                let stitched = try Stitcher.stitchFiles(urls, records: records, region: region, duration: manifest.captureDurationSeconds, progress: progress.handler)
                let output: StitchResult
                if manifest.sourceApplication == "本地视频" {
                    let incomplete = manifest.timelineBasis.contains("抽帧未完成")
                    output = StitchResult(image:stitched.image,direction:stitched.direction,confidence:stitched.confidence,
                                          warnings:stitched.warnings + (incomplete ? ["本地视频抽帧未完成，不能标记完整；可继续抽帧。"] : []),
                                          sourceFrames:[],sourceFrameURLs:urls,timeline:stitched.timeline,
                                          timelineBasis:manifest.timelineBasis,isComplete:stitched.isComplete && !incomplete)
                } else { output = stitched }
                await MainActor.run {
                    self.result = output; self.frames = []; self.videoFrameURLs = []; self.videoFrameRecords = []; self.isBusy = false; self.processingProgress = 1
                    let state = output.isComplete ? "采集拼接完成" : "采集拼接在不可靠边界停止，结果仅含已确认片段"
                    self.status = "\(state)：\(output.timeline.count) 段时间映射。\(output.timelineBasis)；\(output.warnings.count) 项待检查。"
                }
            } catch {
                await MainActor.run { self.isBusy = false; self.status = "采集项目拼接失败：\(error.localizedDescription)" }
            }
        }
    }

    func export() {
        guard let result else { return }
        let panel = NSSavePanel(); panel.nameFieldStringValue = safeName(title.isEmpty ? "未命名歌曲" : title) + ".png"; panel.allowedContentTypes = [.png]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let pdfURL = url.deletingPathExtension().appendingPathExtension("pdf")
        let jsonURL = url.deletingPathExtension().appendingPathExtension("json")
        let targets = [url, jsonURL] + (includePDF ? [pdfURL] : [])
        if let existing = targets.first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
            status = "为避免覆盖已有成果，取消导出；文件已存在：\(existing.lastPathComponent)。请换一个名称。"
            return
        }
        do {
            let rep = NSBitmapImageRep(cgImage: try Stitcher.bitmap(result.image)); guard let data = rep.representation(using: .png, properties: [:]) else { throw NSError(domain: "导出", code: 1) }
            try data.write(to: url, options: .atomic)
            if includePDF { try exportPDF(result.image, to: pdfURL) }
            let videoTimeType = result.timelineBasis.hasPrefix("本地视频文件") ? "本地视频解码时间戳" : "播放器时间估算或未校准"
            let mappedFrames: [[String: Any]] = result.timeline.map { item in
                ["帧序号": item.frameIndex, "原始帧": item.sourceFile, "采集开始秒": item.captureStartSeconds,
                 "采集结束秒": item.captureEndSeconds, "估算视频开始秒": item.estimatedVideoStartSeconds.map { $0 as Any } ?? NSNull(),
                 "估算视频结束秒": item.estimatedVideoEndSeconds.map { $0 as Any } ?? NSNull(),
                 "视频开始秒": item.estimatedVideoStartSeconds.map { $0 as Any } ?? NSNull(),
                 "视频结束秒": item.estimatedVideoEndSeconds.map { $0 as Any } ?? NSNull(),
                 "拼接图X": item.canvasX, "拼接图Y": item.canvasY, "区域宽": item.width, "区域高": item.height,
                 "匹配置信度": item.confidence]
            }
            let info: [String: Any] = ["歌曲名称": title, "原视频": videoURL, "来源应用": captureSourceApplication, "来源窗口": captureSourceWindow,
                                       "画面数": max(frames.count, result.sourceFrameURLs.count),
                                       "滚动方向": result.direction, "匹配置信度": result.confidence, "拼接完整": result.isComplete, "待检查": result.warnings,
                                       "时间轴依据": result.timelineBasis, "视频时间类型": videoTimeType, "谱面时间映射": mappedFrames,
                                       "采集原始帧路径": result.sourceFrameURLs.map(\.path)]
            let json = try JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .withoutEscapingSlashes]); try json.write(to: url.deletingPathExtension().appendingPathExtension("json"), options: .atomic)
            let formats = includePDF ? "PNG、分页 PDF 和项目记录" : "PNG 和项目记录"
            status = result.isComplete ? "已导出\(formats)：\(url.deletingLastPathComponent().path)" : "已导出部分结果和项目记录；拼接未完成，请按原始帧核对：\(url.deletingLastPathComponent().path)"
        } catch { status = "导出失败：\(error.localizedDescription)" }
    }

    func convertSavedScoreToWhite() {
        let open=NSOpenPanel();open.title="选择已导出的谱面图片（保留原图）";open.allowedContentTypes=[.png,.jpeg,.tiff]
        guard open.runModal() == .OK, let source=open.url else { return }
        let save=NSSavePanel();save.title="保存白底黑谱副本（需人工核对）";save.allowedContentTypes=[.png]
        save.nameFieldStringValue=source.deletingPathExtension().lastPathComponent + "-白底待核对.png"
        guard save.runModal() == .OK, let destination=save.url else { return }
        guard source.standardizedFileURL != destination.standardizedFileURL, !FileManager.default.fileExists(atPath:destination.path) else { status="请选择不存在的新文件名；原图和现有文件均未更改。"; return }
        isBusy=true; status="正在生成白底副本；处理结果需要对照原图检查。"
        Task.detached {
            do {
                guard let input=Stitcher.loadCGImage(source) else { throw NSError(domain:"白底谱面",code:8,userInfo:[NSLocalizedDescriptionKey:"无法读取源图片。"] ) }
                let output=try WhiteScoreConverter.convert(input)
                guard let png=NSBitmapImageRep(cgImage:output).representation(using:.png,properties:[:]) else { throw NSError(domain:"白底谱面",code:9) }
                // .withoutOverwriting rejects races with another writer too.
                try png.write(to:destination,options:.withoutOverwriting)
                await MainActor.run { self.isBusy=false; self.status="已生成白底副本：\(destination.path)。背景可能残留，细线或数字可能丢失；请对照原图检查。" }
            } catch { await MainActor.run { self.isBusy=false; self.status="白底转换未完成：\(error.localizedDescription)。原图未更改。" } }
        }
    }

    func exportPDF(_ image: NSImage, to url: URL) throws {
        let cg = try Stitcher.bitmap(image)
        try writePaginatedPDF(cg, to: url)
    }
    func safeName(_ s: String) -> String { s.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_") }
}

struct ContentView: View {
    @StateObject var model = AppModel()
    @StateObject var capture = WindowCaptureModel()
    @State private var videoStartText = ""
    @State private var showRecoveryReview = false
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack { Image(systemName: "waveform.path").font(.system(size: 28)); VStack(alignment: .leading) { Text("吉他谱视频提取器").font(.title2.bold()); Text("本地处理 · 不上传视频").font(.caption).foregroundStyle(.secondary) }; Spacer() }
            Divider()
            GroupBox("视频来源与窗口采集") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Button("从 B 站提取", systemImage: "play.rectangle", action: capture.openBilibili)
                        Button("系统选择窗口", systemImage: "rectangle.dashed.and.paperclip", action: capture.presentSystemWindowPicker)
                            .disabled(capture.isPreviewing)
                        Button("预览选中窗口", systemImage: "rectangle.inset.filled", action: { capture.startPreview(videoStartText: videoStartText) })
                            .disabled((capture.selectedWindowID == nil && !capture.hasSystemSelectedWindow) || capture.isPreviewing)
                        Button("刷新可选窗口", systemImage: "arrow.clockwise", action: capture.refreshWindows)
                        Button("打开采集项目…", systemImage: "folder", action: capture.loadCaptureProject)
                        Button("分段恢复…", systemImage:"rectangle.split.3x1",action:model.chooseRecoveryProject).disabled(model.isBusy)
                        Button("打开恢复项目…", systemImage:"folder.badge.gearshape",action:model.openRecoveryProject).disabled(model.isBusy)
                    }
                    HStack {
                        Picker("视频窗口", selection: Binding(get: { capture.selectedWindowID }, set: { capture.selectLegacyWindow($0) })) {
                            Text(capture.hasSystemSelectedWindow ? "已由系统选择器选择窗口" : "请选择窗口").tag(Optional<CGWindowID>.none)
                            ForEach(capture.windows) { window in Text(window.label).tag(Optional(window.id)) }
                        }
                        .frame(maxWidth: .infinity).disabled(capture.isPreviewing)
                        TextField("视频起始时间 mm:ss（可空）", text: $videoStartText).frame(width: 200).disabled(capture.isPreviewing)
                    }
                    if capture.hasSystemSelectedWindow {
                        Text("系统选中的窗口：\(capture.systemSelectedWindowSummary)")
                            .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    if let preview = capture.previewImage {
                        Text("拖动框选谱面区域；选区使用采集帧实际像素比例。视频窗口只在本机处理。")
                            .font(.caption).foregroundStyle(.secondary)
                        RegionSelectionView(image: preview, region: $capture.selectedRegion)
                            .frame(maxHeight: 300).background(Color.black.opacity(0.04)).disabled(capture.isRecording)
                    }
                    HStack {
                        Button("开始采集", systemImage: "record.circle", action: capture.beginRecording)
                            .disabled(!capture.isPreviewing || capture.isRecording)
                        Button(capture.isPaused ? "继续采集" : "暂停采集", systemImage: capture.isPaused ? "play.fill" : "pause.fill", action: capture.togglePause)
                            .disabled(!capture.isRecording)
                        Button("停止并保存", systemImage: "stop.fill", action: capture.stop)
                            .disabled(!capture.isPreviewing)
                        if capture.isRecording {
                            Text("采集 \(Self.time(capture.elapsedSeconds)) · 有效帧 \(capture.frameCount)").font(.caption.monospacedDigit())
                        }
                        if capture.captureManifest != nil && !capture.isRecording {
                            Button("按当前选区重拼", systemImage: "arrow.trianglehead.2.clockwise.rotate.90") {
                                if let directory = capture.sessionDirectory { model.stitchCaptureProject(directory: directory, region: capture.selectedRegion) }
                            }
                        }
                    }
                    Text(capture.message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }.padding(.vertical, 4)
            }
            HStack { TextField("歌曲名称（可选）", text: $model.title); TextField("原视频链接（可选）", text: $model.videoURL) }
            HStack {
                Button("导入画面帧…", systemImage: "photo.on.rectangle.angled", action: model.importFrames).disabled(model.isBusy)
                Button("读取本地视频…", systemImage: "film", action: model.extractVideoFrames).disabled(model.isBusy)
                Button("白底黑谱副本…", systemImage: "doc.on.doc", action: model.convertSavedScoreToWhite).disabled(model.isBusy)
                Button("继续本地抽帧…", systemImage: "arrow.clockwise", action: model.resumeLocalVideoFrames).disabled(model.isBusy)
                if model.isSamplingVideo { Button("停止抽帧", systemImage:"stop.fill", action:model.cancelLocalVideoFrames) }
                Text("已载入 \(model.videoFrameURLs.isEmpty ? model.frames.count : model.videoFrameURLs.count) 帧").foregroundStyle(.secondary)
            }
            HStack {
                TextField("裁剪区域 x,y,宽,高（图像像素；留空用全画面）", text: $model.cropText)
                Button("拼接谱面", systemImage: "rectangle.connected.to.line.below", action: model.stitch).disabled(model.isBusy || model.frames.count < 2)
                Toggle("附带分页 PDF", isOn: $model.includePDF).toggleStyle(.checkbox)
                Button("导出 PNG", systemImage: "square.and.arrow.down", action: model.export).disabled(model.result == nil)
            }
            if model.isBusy { ProgressView(value: model.processingProgress).progressViewStyle(.linear) }
            if let project=model.recoveryProject {
                Button("校正 / 查看 \(project.segments.count) 个片段…",systemImage:"rectangle.split.2x1") { showRecoveryReview=true }
            }
            if let result = model.result {
                HStack { Text("\(result.isComplete ? "完整" : "未完成，需检查") · 方向：\(result.direction) · 匹配：\(Int(result.confidence * 100))% · 原始帧：\(result.sourceFrames.count + result.sourceFrameURLs.count)").font(.caption); Spacer(); Text("PNG / PDF / JSON").font(.caption).foregroundStyle(.secondary) }
                LongScoreViewer(image: result.image).id(ObjectIdentifier(result.image)).frame(minHeight: 160, maxHeight: .infinity)
                if !result.timeline.isEmpty {
                    Text("谱面时间轴 · \(result.timelineBasis)").font(.caption.bold())
                    ScrollView { LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(result.timeline) { item in
                            Text("\(Self.time(item.estimatedVideoStartSeconds ?? item.captureStartSeconds))–\(Self.time(item.estimatedVideoEndSeconds ?? item.captureEndSeconds)) · \(item.sourceFile) · 拼接图 x\(item.canvasX), y\(item.canvasY)")
                                .font(.caption.monospaced()).textSelection(.enabled)
                        }
                    } }.frame(maxHeight: 130)
                }
                if !result.warnings.isEmpty { ScrollView { ForEach(result.warnings, id: \.self) { Text("⚠︎ \($0)").font(.caption).foregroundStyle(.orange) } }.frame(maxHeight: 70) }
            } else if let first = model.frames.first {
                Text("首帧预览 · 本地视频按约 0.24 秒采样并保存至磁盘，或载入已有图像帧").font(.caption).foregroundStyle(.secondary)
                Image(nsImage: first).resizable().scaledToFit().frame(maxHeight: 470).frame(maxWidth: .infinity).background(Color.gray.opacity(0.08))
            } else {
                VStack(spacing: 10) { Image(systemName: "guitars").font(.system(size: 34)); Text("从画面帧开始").font(.headline); Text("载入视频或采集截图序列。第一阶段重点验证滚动画面的重叠识别与拼接。") }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack { if model.isBusy { ProgressView().controlSize(.small) }; Text(model.status).font(.caption).foregroundStyle(.secondary); Spacer() }
            Text("提示：此原型不抓取网页或绕过平台保护。受保护视频请使用合法可访问的本地视频或用户授权的画面帧。拼接置信度低时会标记待检查，并保留原始帧。")
                .font(.caption2).foregroundStyle(.secondary)
        }.padding(20).frame(minWidth: 900, minHeight: 900)
            .sheet(isPresented:$showRecoveryReview) {
                if let project=model.recoveryProject,let directory=model.recoveryDirectory {
                    VStack(alignment:.trailing) {
                        Button("关闭") { showRecoveryReview=false }
                        RecoveryReviewView(project:project,directory:directory).id(directory)
                    }.padding().frame(minWidth:750,minHeight:500)
                }
            }
            .onChange(of: capture.completedSessionDirectory) { directory in
                guard let directory else { return }
                model.stitchCaptureProject(directory: directory, region: capture.selectedRegion)
            }
    }

    static func time(_ value: Double) -> String {
        let seconds = max(0, Int(value)); return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
}

private struct RegionSelectionView: View {
    let image: NSImage
    @Binding var region: CGRect
    @State private var dragStart: CGPoint?
    @State private var dragCurrent: CGPoint?

    var body: some View {
        GeometryReader { geometry in
            let imageRect = fittedImageRect(imageSize: image.size, container: geometry.size)
            ZStack {
                Image(nsImage: image).resizable().scaledToFit()
                Rectangle().fill(Color.clear).contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 2)
                        .onChanged { value in
                            if dragStart == nil { dragStart = normalized(value.startLocation, in: imageRect) }
                            dragCurrent = normalized(value.location, in: imageRect)
                            if let dragStart, let dragCurrent { region = rect(from: dragStart, to: dragCurrent) }
                        }
                        .onEnded { _ in dragStart = nil; dragCurrent = nil })
                Rectangle().stroke(Color.orange, lineWidth: 2)
                    .background(Color.orange.opacity(0.10))
                    .frame(width: max(2, imageRect.width * region.width), height: max(2, imageRect.height * region.height))
                    .position(x: imageRect.minX + imageRect.width * region.midX, y: imageRect.minY + imageRect.height * region.midY)
                    .allowsHitTesting(false)
            }
        }.clipped()
    }

    private func fittedImageRect(imageSize: CGSize, container: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0 else { return CGRect(origin: .zero, size: container) }
        let scale = min(container.width / imageSize.width, container.height / imageSize.height)
        let size = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        return CGRect(x: (container.width - size.width) / 2, y: (container.height - size.height) / 2, width: size.width, height: size.height)
    }
    private func normalized(_ point: CGPoint, in rect: CGRect) -> CGPoint {
        CGPoint(x: min(1, max(0, (point.x - rect.minX) / max(rect.width, 1))), y: min(1, max(0, (point.y - rect.minY) / max(rect.height, 1))))
    }
    private func rect(from a: CGPoint, to b: CGPoint) -> CGRect {
        CGRect(x: min(a.x,b.x), y: min(a.y,b.y), width: max(0.01, abs(a.x-b.x)), height: max(0.01, abs(a.y-b.y)))
    }
}

@main struct GuitarTabExtractorApp: App {
    init() {
        if let index = CommandLine.arguments.firstIndex(of: "--test-working-directory"), CommandLine.arguments.count > index + 1 {
            guard FileManager.default.changeCurrentDirectoryPath(CommandLine.arguments[index + 1]) else {
                fputs("无法切换到测试工作目录。\n", stderr); exit(74)
            }
        }
        if CommandLine.arguments.contains("--screen-capture-status") {
            print("bundleIdentifier=\(Bundle.main.bundleIdentifier ?? "<none>")")
            print("bundlePath=\(Bundle.main.bundleURL.path)")
            print("screenCapturePreflight=\(CGPreflightScreenCaptureAccess())")
            exit(0)
        }
        if let index = CommandLine.arguments.firstIndex(of: "--compare-score-images"), CommandLine.arguments.count > index + 2 {
            do { try compareScoreImages(URL(fileURLWithPath: CommandLine.arguments[index + 1]), URL(fileURLWithPath: CommandLine.arguments[index + 2])); exit(0) }
            catch { fputs("\(error.localizedDescription)\n", stderr); exit(1) }
        }
        if CommandLine.arguments.contains("--second-round-test") {
            runCLITest("second-round") { try runSecondRoundTests() }
        }
        if CommandLine.arguments.contains("--self-test") {
            runCLITest("self-test") { try runSelfTest() }
        }
        if let index = CommandLine.arguments.firstIndex(of: "--movie-test"), CommandLine.arguments.count > index + 1 {
            runCLITest("movie-test") { try runMovieTest(URL(fileURLWithPath: CommandLine.arguments[index + 1])) }
        }
    }
    var body: some Scene { WindowGroup { ContentView() }.windowResizability(.contentSize) }
}

private func runCLITest(_ name: String, operation: () throws -> Void) -> Never {
    do {
        try operation()
        writeCLITestOutcome(name, status: "PASS", message: "完成")
        exit(0)
    } catch {
        writeCLITestOutcome(name, status: "FAIL", message: error.localizedDescription)
        fputs("\(error.localizedDescription)\n", stderr)
        exit(1)
    }
}

private func writeCLITestOutcome(_ name: String, status: String, message: String) {
    guard let index = CommandLine.arguments.firstIndex(of: "--test-result-file"), CommandLine.arguments.count > index + 1 else { return }
    let url = URL(fileURLWithPath: CommandLine.arguments[index + 1])
    let result: [String: String] = ["test": name, "status": status, "message": message]
    guard let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) else { return }
    try? data.write(to: url, options: .atomic)
}

// Synthetic test: deterministic score-like texture laid out on a large canvas and sampled
// through overlapping viewports. Confirms detected extent and preservation at known landmarks.
func runSelfTest() throws {
    let w = 420, h = 180, canvasW = 1060, canvasH = 720
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: canvasW, pixelsHigh: canvasH, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!; NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = ctx
    NSColor.white.setFill(); NSRect(x: 0, y: 0, width: canvasW, height: canvasH).fill()
    for y in stride(from: 20, to: canvasH, by: 28) {
        NSColor.black.setStroke(); let line = NSBezierPath(); line.move(to: NSPoint(x: 0, y: y)); line.line(to: NSPoint(x: canvasW, y: y)); line.lineWidth = 1; line.stroke()
    }
    for i in 0..<50 {
        let x = 16 + i * 21, y = 28 + (i * 37) % (canvasH - 60)
        let box = NSRect(x: x, y: y, width: 10 + i % 5, height: 12)
        NSColor.black.setFill(); NSBezierPath(ovalIn: box).fill()
        let label = "\(i % 10)" as NSString; label.draw(at: NSPoint(x: x + 3, y: y + 3), withAttributes: [.font: NSFont.systemFont(ofSize: 9), .foregroundColor: NSColor.black])
    }
    NSGraphicsContext.restoreGraphicsState()
    let whole = rep.cgImage!
    let xPositions = [0, 190, 380, 570, 640]
    let frames = xPositions.compactMap { whole.cropping(to: CGRect(x: $0, y: 0, width: w, height: h)) }.map { NSImage(cgImage: $0, size: NSSize(width: w, height: h)) }
    let result = try Stitcher.stitch(frames)
    let out = try Stitcher.bitmap(result.image)
    print("横向位移检测：" + zip(frames, frames.dropFirst()).map { pair in String(Stitcher.bestOffset(try! Stitcher.bitmap(pair.0), try! Stitcher.bitmap(pair.1), axis: 0, overlapRange: 0.15...0.96).offset) }.joined(separator: ", "))
    guard result.direction == "横向", abs(out.width - (w + 190 * 3 + 70)) <= 3, out.height == h else {
        throw NSError(domain: "自测失败", code: 9, userInfo: [NSLocalizedDescriptionKey: "横向结果尺寸不符合预期：\(out.width)x\(out.height)，匹配方向：\(result.direction)。"])
    }
    print("横向合成样本：PASS | 5 帧 | 结果 \(out.width)x\(out.height) | 置信度 \(Int(result.confidence * 100))%")
    let verticalRects = [0, 135, 270, 405].compactMap { whole.cropping(to: CGRect(x: 0, y: $0, width: 420, height: 180)) }
    let verticalFrames = verticalRects.map { NSImage(cgImage: $0, size: NSSize(width: 420, height: 180)) }
    let vertical = try Stitcher.stitch(verticalFrames)
    let verticalCG = try Stitcher.bitmap(vertical.image)
    guard vertical.direction == "纵向", abs(verticalCG.height - 585) <= 3 else {
        throw NSError(domain: "自测失败", code: 10, userInfo: [NSLocalizedDescriptionKey: "纵向滚动结果不符合预期：\(verticalCG.width)x\(verticalCG.height)，方向：\(vertical.direction)。"])
    }
    print("纵向合成样本：PASS | 4 帧 | 结果 \(verticalCG.width)x\(verticalCG.height) | 置信度 \(Int(vertical.confidence * 100))%")

    let paused = try Stitcher.stitch([frames[0], frames[0], frames[0]])
    let pausedCG = try Stitcher.bitmap(paused.image)
    guard paused.direction == "静止", paused.sourceFrames.count == 3, pausedCG.width == 420, pausedCG.height == 180 else {
        throw NSError(domain: "自测失败", code: 11, userInfo: [NSLocalizedDescriptionKey: "重复画面去重失败。"])
    }
    print("暂停/重复帧：PASS | 3 张相同画面折叠为 1 张原图")

    let pageA = NSImage(size: NSSize(width: 420, height: 180)); pageA.lockFocus(); NSColor.white.setFill(); NSRect(x: 0, y: 0, width: 420, height: 180).fill(); NSColor.black.setFill(); NSRect(x: 15, y: 20, width: 55, height: 120).fill(); pageA.unlockFocus()
    let pageB = NSImage(size: NSSize(width: 420, height: 180)); pageB.lockFocus(); NSColor.white.setFill(); NSRect(x: 0, y: 0, width: 420, height: 180).fill(); NSColor.black.setFill(); NSRect(x: 330, y: 25, width: 70, height: 110).fill(); pageB.unlockFocus()
    let pageSwitch = try Stitcher.stitch([pageA, pageB])
    guard pageSwitch.confidence < 0.56 || !pageSwitch.warnings.isEmpty else {
        throw NSError(domain: "自测失败", code: 12, userInfo: [NSLocalizedDescriptionKey: "整页切换未产生待检查提示。"])
    }
    print("整页切换：PASS | 结果含低置信度或待检查提示")

    let temp = FileManager.default.temporaryDirectory.appendingPathComponent("TabExtractor-self-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temp) }
    let pngURL = temp.appendingPathComponent("result.png")
    let pngRep = NSBitmapImageRep(cgImage: out)
    guard let png = pngRep.representation(using: .png, properties: [:]) else { throw NSError(domain: "自测失败", code: 13) }
    try png.write(to: pngURL)
    guard let pngReload = NSImage(contentsOf: pngURL), try Stitcher.bitmap(pngReload).width == out.width else { throw NSError(domain: "自测失败", code: 14, userInfo: [NSLocalizedDescriptionKey: "PNG 写入/读取校验失败。"]) }
    let pdfURL = temp.appendingPathComponent("result.pdf")
    try writePaginatedPDF(out, to: pdfURL)
    let pdfCheck = try Data(contentsOf: pdfURL)
    guard String(data: pdfCheck.prefix(4), encoding: .ascii) == "%PDF", let pdfDocument = PDFDocument(url: pdfURL), pdfDocument.pageCount == 2 else { throw NSError(domain: "自测失败", code: 15, userInfo: [NSLocalizedDescriptionKey: "PDF 文件或分页校验失败。"] ) }
    print("PNG / PDF：PASS | PNG 可重新打开；\(pdfDocument.pageCount) 页 PDF 可解析并通过分页校验")

    let captureDir = temp.appendingPathComponent("capture", isDirectory: true)
    try FileManager.default.createDirectory(at: captureDir, withIntermediateDirectories: true)
    var records: [CaptureFrameRecord] = []
    for (index, frame) in frames.enumerated() {
        let cg = try Stitcher.bitmap(frame)
        let name = String(format: "frame-%06d.png", index + 1)
        let rep = NSBitmapImageRep(cgImage: cg)
        guard let bytes = rep.representation(using: .png, properties: [:]) else { throw NSError(domain: "自测失败", code: 16) }
        try bytes.write(to: captureDir.appendingPathComponent(name))
        let seconds = Double(index) * 0.2
        records.append(CaptureFrameRecord(index: index + 1, filename: name, wallTime: Date(timeIntervalSince1970: 1_800_000_000 + seconds),
                                          captureSeconds: seconds, estimatedVideoSeconds: 15 + seconds, width: cg.width, height: cg.height))
    }
    let cropProbe = Stitcher.crop(try Stitcher.bitmap(frames[0]), normalizedRegion: CGRect(x: 0.1, y: 0.2, width: 0.6, height: 0.5))!
    guard cropProbe.width == 252, cropProbe.height == 90 else { throw NSError(domain: "自测失败", code: 18, userInfo: [NSLocalizedDescriptionKey: "归一化框选坐标未映射到预期像素。"] ) }
    // A bottom-half selection must contain the bottom half of the capture, not the player chrome at the top.
    var cropPixels = [UInt8](repeating: 0, count: 20 * 20 * 4)
    for y in 0..<20 {
        for x in 0..<20 {
            let p = (y * 20 + x) * 4
            let luminance: UInt8 = y < 10 ? 255 : 0
            cropPixels[p] = luminance; cropPixels[p + 1] = luminance; cropPixels[p + 2] = luminance; cropPixels[p + 3] = 255
        }
    }
    let cropData = Data(cropPixels)
    let cropProvider = CGDataProvider(data: cropData as CFData)!
    let captureProbe = CGImage(width: 20, height: 20, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 80,
                               space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                               provider: cropProvider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    let selectedBottom = Stitcher.crop(captureProbe, normalizedRegion: CGRect(x: 0, y: 0.5, width: 1, height: 0.5))!
    let expectedBottom = captureProbe.cropping(to: CGRect(x: 0, y: 10, width: 20, height: 10))!
    let incorrectTop = captureProbe.cropping(to: CGRect(x: 0, y: 0, width: 20, height: 10))!
    guard Stitcher.frameDifference(selectedBottom, expectedBottom) < 0.01,
          Stitcher.frameDifference(selectedBottom, incorrectTop) > 0.9 else {
        throw NSError(domain: "自测失败", code: 25, userInfo: [NSLocalizedDescriptionKey: "预览底部框选错误映射到采集帧顶部。"])
    }
    print("窗口预览框选方向：PASS | 底部选区映射到采集帧底部")
    let testManifest = CaptureManifest(schemaVersion: 1, sourceApplication: "合成测试", sourceWindow: "测试窗口",
                                       captureStartedAt: Date(timeIntervalSince1970: 1_800_000_000), assumedVideoStartSeconds: 15,
                                       captureDurationSeconds: 0.8, cropRegion: [0, 0, 1, 1], timelineBasis: "测试：起始时间 + 有效采集时长", frames: records)
    let manifestEncoder = JSONEncoder(); manifestEncoder.dateEncodingStrategy = .iso8601
    let manifestURL = captureDir.appendingPathComponent("manifest.json")
    try manifestEncoder.encode(testManifest).write(to: manifestURL)
    let manifestDecoder = JSONDecoder(); manifestDecoder.dateDecodingStrategy = .iso8601
    let restoredManifest = try manifestDecoder.decode(CaptureManifest.self, from: Data(contentsOf: manifestURL))
    guard restoredManifest.frames.count == 5, restoredManifest.cropRegion?.count == 4 else { throw NSError(domain: "自测失败", code: 19, userInfo: [NSLocalizedDescriptionKey: "采集项目记录重新载入失败。"] ) }
    let fileResult = try Stitcher.stitchFiles(records.map { captureDir.appendingPathComponent($0.filename) }, records: records,
                                              region: CGRect(x: 0, y: 0, width: 1, height: 1), duration: restoredManifest.captureDurationSeconds)
    let fileCG = try Stitcher.bitmap(fileResult.image)
    guard fileResult.direction == "横向", fileCG.width == out.width, fileResult.timeline.count == frames.count,
          fileResult.timeline.first?.estimatedVideoStartSeconds == 15,
          fileResult.timeline.last?.captureEndSeconds == 0.8 else {
        throw NSError(domain: "自测失败", code: 17, userInfo: [NSLocalizedDescriptionKey: "磁盘帧拼接或时间轴映射校验失败。"])
    }
    print("磁盘采集帧贯通：PASS | PNG 项目重新载入、区域像素映射、拼接尺寸和 5 段时间映射（视频从 15 秒开始）")
    print("说明：这些是确定性合成画面的算法自测，不代表真实视频验收；本阶段未测试屏幕采集。")
}



func runMovieTest(_ url: URL) throws {
    let asset = AVAsset(url: url)
    let duration = CMTimeGetSeconds(asset.duration)
    let generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true
    generator.maximumSize = CGSize(width: 960, height: 540)
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = .zero
    let interval = max(0.24, duration / 240.0)
    var frames: [NSImage] = []
    var sampleTimes: [Double] = []
    var decodeFailures = 0
    for seconds in stride(from: 0.0, to: duration, by: interval) {
        let time = CMTime(seconds: seconds, preferredTimescale: 600)
        var actual = CMTime.zero
        if let cg = try? generator.copyCGImage(at: time, actualTime: &actual) {
            frames.append(NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)))
            sampleTimes.append(CMTimeGetSeconds(actual))
        } else { decodeFailures += 1 }
    }
    guard frames.count > 1 else { throw NSError(domain: "movie-test", code: 1, userInfo: [NSLocalizedDescriptionKey: "视频可解码帧不足。"]) }
    let cgA = try Stitcher.bitmap(frames[0]), cgB = try Stitcher.bitmap(frames[1])
    for index in 0..<min(8, frames.count - 1) {
        let a = try Stitcher.bitmap(frames[index]), b = try Stitcher.bitmap(frames[index + 1])
        let h = Stitcher.bestOffset(a, b, axis: 0, overlapRange: 0.15...0.96)
        let v = Stitcher.bestOffset(a, b, axis: 1, overlapRange: 0.15...0.96)
        print("PAIR_\(index)=h:\(h.offset),\(h.confidence),\(h.error) v:\(v.offset),\(v.confidence),\(v.error) diff:\(Stitcher.frameDifference(a,b))")
    }
    let stitched = try Stitcher.stitch(frames, overlapRange: 0.15...0.96, sampleSeconds: sampleTimes, sourceFile: url.lastPathComponent, endSeconds: duration)
    let result: StitchResult
    if let warning = localVideoCoverageWarning(duration:duration,sampleInterval:interval,decodeFailures:decodeFailures) {
        result = StitchResult(image:stitched.image,direction:stitched.direction,confidence:stitched.confidence,
                              warnings:stitched.warnings+[warning],sourceFrames:stitched.sourceFrames,
                              sourceFrameURLs:stitched.sourceFrameURLs,timeline:stitched.timeline,timelineBasis:stitched.timelineBasis,isComplete:false)
    } else { result = stitched }
    let output = try Stitcher.bitmap(result.image)
    let artifactDir = URL(fileURLWithPath: "tests/reports/artifacts", isDirectory: true)
    try FileManager.default.createDirectory(at: artifactDir, withIntermediateDirectories: true)
    let baseName = url.deletingPathExtension().lastPathComponent
    let pngURL = artifactDir.appendingPathComponent("\(baseName)-result.png")
    let pdfURL = artifactDir.appendingPathComponent("\(baseName)-result.pdf")
    let jsonURL = artifactDir.appendingPathComponent("\(baseName)-result.json")
    let rep = NSBitmapImageRep(cgImage: output)
    try rep.representation(using: .png, properties: [:])!.write(to: pngURL, options: .atomic)
    try writePaginatedPDF(output, to: pdfURL)
    let export: [String: Any] = ["视频素材": url.path, "采样间隔秒": interval, "时长秒": duration,
                                 "采样帧数": frames.count, "方向": result.direction, "匹配置信度": result.confidence,
                                 "拼接宽": output.width, "拼接高": output.height, "拼接完整": result.isComplete, "时间轴依据": result.timelineBasis,
                                 "视频时间类型": "本地视频解码时间戳", "待检查": result.warnings,
                                 "时间轴映射": result.timeline.map { ["帧序号": $0.frameIndex, "来源帧": $0.sourceFile,
                                     "采集开始秒": $0.captureStartSeconds, "采集结束秒": $0.captureEndSeconds,
                                     "视频起始估算秒": $0.estimatedVideoStartSeconds.map { $0 as Any } ?? NSNull(),
                                     "视频结束估算秒": $0.estimatedVideoEndSeconds.map { $0 as Any } ?? NSNull(),
                                     "视频开始秒": $0.estimatedVideoStartSeconds.map { $0 as Any } ?? NSNull(),
                                     "视频结束秒": $0.estimatedVideoEndSeconds.map { $0 as Any } ?? NSNull(),
                                     "拼接图X": $0.canvasX, "拼接图Y": $0.canvasY, "区域宽": $0.width, "区域高": $0.height,
                                     "匹配置信度": $0.confidence] as [String: Any] }]
    try JSONSerialization.data(withJSONObject: export, options: [.prettyPrinted, .sortedKeys]).write(to: jsonURL, options: .atomic)
    print("VIDEO_TEST file=\(baseName) duration=\(duration) interval=\(interval) frames=\(frames.count)")
    print("FRAME_DIFF_1=\(Stitcher.frameDifference(cgA, cgB))")
    print("STITCH direction=\(result.direction) confidence=\(result.confidence) dimensions=\(output.width)x\(output.height) warnings=\(result.warnings.count)")
}
