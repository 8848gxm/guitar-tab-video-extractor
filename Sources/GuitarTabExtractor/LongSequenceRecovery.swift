import AppKit
import Foundation
import CoreGraphics

/// A recovery project never asserts that separate fragments are contiguous.
struct RecoverySegment: Codable, Identifiable, Sendable {
    let id: Int
    let firstIndex: Int
    let lastIndex: Int
    let inputCount: Int
    let imageFile: String?
    let width: Int
    let height: Int
    let direction: String
    let warnings: [String]
    let timeline: [StitchTimelineEntry]
    let sourceFiles: [String]
    /// Keep every source timestamp, including frames skipped as duplicates.
    let sourceRecords: [CaptureFrameRecord]?
    let error: String?
}
struct RecoveryProject: Codable, Sendable {
    let schemaVersion: Int
    let sourceDirectory: String
    let cropRegion: [Double]
    let timelineBasis: String
    let segments: [RecoverySegment]
    let finished: Bool
}
struct RecoveryCorrection: Codable, Sendable {
    let leftSegment: Int
    let rightSegment: Int
    let offsetX: Int
    let gapPixels: Int
    let confirmedAt: Date
}

enum LongSequenceRecovery {
    /// Persist after every segment; failures and uncertain boundaries never stop later frames.
    static func recover(source: URL, manifest: CaptureManifest, region: CGRect, output: URL, chunkSize: Int = 12,
                        progress: @Sendable (Double) -> Void = { _ in }) throws -> RecoveryProject {
        guard chunkSize >= 2, !manifest.frames.isEmpty else { throw NSError(domain:"分段恢复",code:1,userInfo:[NSLocalizedDescriptionKey:"采集项目为空。"] ) }
        guard !FileManager.default.fileExists(atPath:output.path) else { throw NSError(domain:"分段恢复",code:2,userInfo:[NSLocalizedDescriptionKey:"恢复目录已存在；为保护已有文件，未覆盖。"] ) }
        try FileManager.default.createDirectory(at:output,withIntermediateDirectories:true)
        let records=manifest.frames.sorted { $0.index < $1.index };var segments=[RecoverySegment](),cursor=0
        let rect=region.standardized.intersection(CGRect(x:0,y:0,width:1,height:1))
        guard rect.width>0.005,rect.height>0.005 else { throw NSError(domain:"分段恢复",code:3,userInfo:[NSLocalizedDescriptionKey:"谱面选区无效。"] ) }
        let savedRegion=[Double(rect.minX),Double(rect.minY),Double(rect.width),Double(rect.height)]
        func checkpoint(_ finished:Bool) throws -> RecoveryProject {
            let state=RecoveryProject(schemaVersion:1,sourceDirectory:source.path,cropRegion:savedRegion,timelineBasis:manifest.timelineBasis,segments:segments,finished:finished)
            let encoder=JSONEncoder();encoder.outputFormatting=[.prettyPrinted,.sortedKeys];encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(state).write(to:output.appendingPathComponent("recovery.json"),options:.atomic);return state
        }
        _ = try checkpoint(false)
        while cursor < records.count {
            try Task.checkCancellation()
            let end=min(records.count,cursor+chunkSize), batch=Array(records[cursor..<end])
            let urls=batch.map { source.appendingPathComponent($0.filename) }
            var consumed=1,part:RecoverySegment
            do {
                let result=try Stitcher.stitchFiles(urls,records:batch,region:rect,duration:batch.last?.captureSeconds)
                let boundary=result.warnings.contains { $0.contains("停止") || $0.contains("方向存在歧义") }
                if boundary, let last=result.timeline.last?.frameIndex, let index=batch.firstIndex(where:{$0.index==last}) { consumed=index+1 }
                else if !boundary { consumed=batch.count }
                var image=try Stitcher.bitmap(result.image), timeline=result.timeline, notes=result.warnings, segmentDirection=result.direction
                if boundary && consumed == 1 && batch.count > 1,
                   let first=Stitcher.loadCGImage(urls[0]).flatMap({ Stitcher.crop($0,normalizedRegion:rect) }),
                   var previous=BrightMatcher.feature(first) {
                    var stableImages=[first], stableScores=[Double]()
                    for index in 1..<batch.count {
                        guard let image=Stitcher.loadCGImage(urls[index]).flatMap({ Stitcher.crop($0,normalizedRegion:rect) }),
                              let feature=BrightMatcher.feature(image),let peak=BrightMatcher.peak(BrightMatcher.scores(previous,feature)),
                              peak.shift == 0, peak.score >= 0.97, peak.margin >= 0.08 else { break }
                        stableImages.append(image);stableScores.append(Double(peak.score));previous=feature
                    }
                    if stableImages.count > 1 {
                        consumed=stableImages.count;segmentDirection="静止候选"
                        image=try Stitcher.compose(stableImages,axis:0,offsets:Array(repeating:0,count:consumed-1))
                        timeline=(0..<consumed).map { i in
                            let current=batch[i], next=i+1<consumed ? batch[i+1].captureSeconds : current.captureSeconds
                            return StitchTimelineEntry(frameIndex:current.index,sourceFile:current.filename,captureStartSeconds:current.captureSeconds,captureEndSeconds:max(current.captureSeconds,next),estimatedVideoStartSeconds:current.estimatedVideoSeconds,estimatedVideoEndSeconds:current.estimatedVideoSeconds.map { $0+max(0,next-current.captureSeconds) },canvasX:0,canvasY:0,width:image.width,height:image.height,confidence:i==0 ? 1 : stableScores[i-1])
                        }
                        notes=["多帧高相似零位移候选；重复小节可能相似，需对照原始帧核对。"]
                    }
                }
                let used=Array(batch.prefix(consumed))
                let name=String(format:"segment-%05d.png",segments.count+1)
                guard let png=NSBitmapImageRep(cgImage:image).representation(using:.png,properties:[:]) else { throw NSError(domain:"分段恢复",code:4) }
                try png.write(to:output.appendingPathComponent(name),options:.withoutOverwriting)
                // stitchFiles examined the entire batch before stopping; its skipped
                // count may include frames after this segment. Count only the prefix.
                notes=notes.filter { !$0.contains("采集过程中跳过") }.map { $0.hasPrefix("采集帧 ") ? "批内"+$0 : $0 }
                let skipped=max(0,used.count-timeline.count)
                if skipped>0 { notes.append("本片段有 \(skipped) 张近似重复帧未进入拼接时间线，原始记录仍保留。") }
                if consumed<batch.count { notes.append("原始帧 \(used.last!.index) 与 \(batch[consumed].index) 的边界未合并，需检查。") }
                notes.append("与相邻片段的连接尚未确认；原始帧和时间记录均已保留。")
                part=RecoverySegment(id:segments.count+1,firstIndex:used.first!.index,lastIndex:used.last!.index,inputCount:used.count,imageFile:name,width:image.width,height:image.height,direction:segmentDirection,warnings:notes,timeline:timeline,sourceFiles:used.map(\.filename),sourceRecords:used,error:nil)
            } catch is CancellationError { throw CancellationError() }
              catch {
                let current=batch[0],detail=error.localizedDescription
                // A later corrupt frame can fail a batch. Do not mislabel a valid
                // first frame as corrupt: isolate and preserve it on its own.
                if let whole=Stitcher.loadCGImage(urls[0]),let image=Stitcher.crop(whole,normalizedRegion:rect),
                   let png=NSBitmapImageRep(cgImage:image).representation(using:.png,properties:[:]) {
                    let name=String(format:"segment-%05d.png",segments.count+1)
                    try png.write(to:output.appendingPathComponent(name),options:.withoutOverwriting)
                    let entry=StitchTimelineEntry(frameIndex:current.index,sourceFile:current.filename,captureStartSeconds:current.captureSeconds,captureEndSeconds:current.captureSeconds,estimatedVideoStartSeconds:current.estimatedVideoSeconds,estimatedVideoEndSeconds:current.estimatedVideoSeconds,canvasX:0,canvasY:0,width:image.width,height:image.height,confidence:0)
                    part=RecoverySegment(id:segments.count+1,firstIndex:current.index,lastIndex:current.index,inputCount:1,imageFile:name,width:image.width,height:image.height,direction:"未知",warnings:["批次中有错误；已单独保存此帧，后续帧会继续检查：\(detail)"],timeline:[entry],sourceFiles:[current.filename],sourceRecords:[current],error:nil)
                } else {
                    part=RecoverySegment(id:segments.count+1,firstIndex:current.index,lastIndex:current.index,inputCount:1,imageFile:nil,width:0,height:0,direction:"未知",warnings:["该帧不可读取；已保留引用并继续后续帧。"],timeline:[],sourceFiles:[current.filename],sourceRecords:[current],error:detail)
                }
            }
            segments.append(part);cursor += consumed;_ = try checkpoint(false);progress(Double(cursor)/Double(records.count))
        }
        return try checkpoint(true)
    }
    static func load(_ directory: URL) throws -> RecoveryProject {
        let decoder=JSONDecoder();decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(RecoveryProject.self,from:Data(contentsOf:directory.appendingPathComponent("recovery.json")))
    }
    static func saveCorrection(_ correction: RecoveryCorrection, directory: URL) throws {
        let file=directory.appendingPathComponent("corrections.json"),decoder=JSONDecoder();decoder.dateDecodingStrategy = .iso8601
        var current: [RecoveryCorrection] = []
        if FileManager.default.fileExists(atPath:file.path) { current=try decoder.decode([RecoveryCorrection].self,from:Data(contentsOf:file)) }
        current.removeAll { $0.leftSegment==correction.leftSegment && $0.rightSegment==correction.rightSegment }
        current.append(correction);let encoder=JSONEncoder();encoder.outputFormatting=[.prettyPrinted,.sortedKeys];encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(current).write(to:file,options:.atomic)
    }
    static func removeCorrection(left: Int, right: Int, directory: URL) throws {
        let file=directory.appendingPathComponent("corrections.json")
        guard FileManager.default.fileExists(atPath:file.path) else { return }
        let remaining=try corrections(directory).filter { !($0.leftSegment==left && $0.rightSegment==right) }
        let encoder=JSONEncoder();encoder.outputFormatting=[.prettyPrinted,.sortedKeys];encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(remaining).write(to:file,options:.atomic)
    }
    static func corrections(_ directory: URL) throws -> [RecoveryCorrection] {
        let file=directory.appendingPathComponent("corrections.json");guard FileManager.default.fileExists(atPath:file.path) else { return [] }
        let decoder=JSONDecoder();decoder.dateDecodingStrategy = .iso8601;return try decoder.decode([RecoveryCorrection].self,from:Data(contentsOf:file))
    }
}

/// Manual-only output. A positive unobserved gap is painted visibly; source segments remain intact.
enum RecoveryJoin {
    static func render(left: CGImage, right: CGImage, offset: Int) throws -> CGImage {
        guard offset>=0, offset <= left.width+5000 else { throw NSError(domain:"拼接校正",code:1,userInfo:[NSLocalizedDescriptionKey:"连接位置超出范围。"] ) }
        let width=max(left.width,offset+right.width),height=max(left.height,right.height)
        guard width>0,height>0,width<=50_000_000/height else { throw NSError(domain:"拼接校正",code:2,userInfo:[NSLocalizedDescriptionKey:"合并画布超过 5000 万像素上限。"] ) }
        guard let rep=NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:width,pixelsHigh:height,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0),let ctx=NSGraphicsContext(bitmapImageRep:rep) else { throw NSError(domain:"拼接校正",code:3) }
        NSGraphicsContext.saveGraphicsState();NSGraphicsContext.current=ctx
        NSColor.white.setFill();NSRect(x:0,y:0,width:width,height:height).fill()
        if offset>left.width { NSColor.systemPink.withAlphaComponent(0.25).setFill();NSRect(x:left.width,y:0,width:offset-left.width,height:height).fill() }
        NSImage(cgImage:left,size:NSSize(width:left.width,height:left.height)).draw(in:NSRect(x:0,y:height-left.height,width:left.width,height:left.height),from:.zero,operation:.copy,fraction:1)
        NSImage(cgImage:right,size:NSSize(width:right.width,height:right.height)).draw(in:NSRect(x:offset,y:height-right.height,width:right.width,height:right.height),from:.zero,operation:.copy,fraction:1)
        NSGraphicsContext.restoreGraphicsState();guard let image=rep.cgImage else { throw NSError(domain:"拼接校正",code:4) };return image
    }
}

struct RecoveryChainExport: Codable {
    let schemaVersion: Int
    let sourceDirectory: String
    let recoveryDirectory: String
    let timelineBasis: String
    let segments: [RecoverySegment]
    let corrections: [RecoveryCorrection]
    let canvasPositions: [Int]
    let warning: String
}
extension RecoveryJoin {
    static func confirmedChain(project: RecoveryProject, corrections: [RecoveryCorrection], start: Int) -> (segments: [RecoverySegment], links: [RecoveryCorrection]) {
        guard start>=0,start<project.segments.count else { return ([],[]) }
        var segments=[project.segments[start]],links=[RecoveryCorrection](),i=start
        while i+1<project.segments.count {
            let a=project.segments[i],b=project.segments[i+1]
            guard let link=corrections.first(where:{$0.leftSegment==a.id && $0.rightSegment==b.id}) else { break }
            links.append(link);segments.append(b);i+=1
        }
        return (segments,links)
    }
    /// Only an explicitly confirmed adjacent chain may be exported.
    static func renderChain(images: [CGImage], offsets: [Int]) throws -> (image: CGImage, positions: [Int]) {
        guard images.count >= 2, offsets.count == images.count-1 else { throw NSError(domain:"拼接校正",code:10,userInfo:[NSLocalizedDescriptionKey:"至少需要两段已确认的连续片段。"] ) }
        var positions=[0]
        for i in offsets.indices {
            guard offsets[i]>=0,offsets[i]<=images[i].width+5000,positions[i]<=Int.max-offsets[i] else { throw NSError(domain:"拼接校正",code:11,userInfo:[NSLocalizedDescriptionKey:"连接位置无效。"] ) }
            positions.append(positions[i]+offsets[i])
        }
        guard zip(positions,images).allSatisfy({ $0 <= Int.max-$1.width }) else { throw NSError(domain:"拼接校正",code:12) }
        let width=zip(positions,images).map{$0+$1.width}.max()!,height=images.map(\.height).max()!
        guard height>0,width>0,width<=50_000_000/height else { throw NSError(domain:"拼接校正",code:13,userInfo:[NSLocalizedDescriptionKey:"已确认连续组超过 5000 万像素上限。"] ) }
        guard let rep=NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:width,pixelsHigh:height,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0),let context=NSGraphicsContext(bitmapImageRep:rep) else { throw NSError(domain:"拼接校正",code:14) }
        NSGraphicsContext.saveGraphicsState();NSGraphicsContext.current=context
        NSColor.white.setFill();NSRect(x:0,y:0,width:width,height:height).fill()
        for i in images.indices {
            if i>0,offsets[i-1]>images[i-1].width { let start=positions[i-1]+images[i-1].width;NSColor.systemPink.withAlphaComponent(0.25).setFill();NSRect(x:start,y:0,width:positions[i]-start,height:height).fill() }
            let image=images[i];NSImage(cgImage:image,size:NSSize(width:image.width,height:image.height)).draw(in:NSRect(x:positions[i],y:height-image.height,width:image.width,height:image.height),from:.zero,operation:.copy,fraction:1)
        }
        NSGraphicsContext.restoreGraphicsState();guard let image=rep.cgImage else { throw NSError(domain:"拼接校正",code:15) };return (image,positions)
    }
}
